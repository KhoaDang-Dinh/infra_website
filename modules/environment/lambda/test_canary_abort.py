"""Unit tests for canary_abort.py (no AWS, no boto3): python3 -m unittest."""

import json
import os
import unittest

os.environ.update({
    "LISTENER_ARN": "arn:listener",
    "STABLE_TARGET_GROUP_ARN": "arn:tg/stable",
    "CANARY_TARGET_GROUP_ARN": "arn:tg/canary",
    "CANARY_PARAMETER_PREFIX": "/axoview/prod/canary",
    "ALERT_TOPIC_ARN": "arn:sns:alerts",
    "ENVIRONMENT": "prod",
})

import canary_abort  # noqa: E402


class FakeElbv2:
    def __init__(self, canary_weight):
        self.canary_weight = canary_weight
        self.modified = []

    def describe_listeners(self, ListenerArns):
        return {"Listeners": [{"DefaultActions": [{"Type": "forward", "ForwardConfig": {"TargetGroups": [
            {"TargetGroupArn": "arn:tg/stable", "Weight": 100 - self.canary_weight},
            {"TargetGroupArn": "arn:tg/canary", "Weight": self.canary_weight},
        ]}}]}]}

    def modify_listener(self, ListenerArn, DefaultActions):
        self.modified.append((ListenerArn, DefaultActions))
        self.canary_weight = 0


class FakeSsm:
    def __init__(self):
        self.values = {"/axoview/prod/canary/image": "master-" + "a" * 40}

    def get_parameter(self, Name):
        if Name not in self.values:
            raise KeyError(Name)
        return {"Parameter": {"Value": self.values[Name]}}

    def put_parameter(self, Name, Value, Type, Overwrite):
        self.values[Name] = Value


class FakeSns:
    def __init__(self):
        self.messages = []

    def publish(self, **kwargs):
        self.messages.append(kwargs)


def alarm(state="ALARM"):
    return {"alarmData": {"alarmName": "axoview-prod-canary-errors",
                          "state": {"value": state, "reason": "5xx above stable"}}}


class CanaryAbortTest(unittest.TestCase):
    def setUp(self):
        self.elbv2, self.ssm, self.sns = FakeElbv2(25), FakeSsm(), FakeSns()
        self.clients = {"elbv2": self.elbv2, "ssm": self.ssm, "sns": self.sns}

    def test_alarm_moves_all_traffic_to_stable_and_stores_weight_zero(self):
        result = canary_abort.handler(alarm(), None, self.clients)
        self.assertTrue(result["aborted"])
        listener, actions = self.elbv2.modified[0]
        self.assertEqual(listener, "arn:listener")
        groups = actions[0]["ForwardConfig"]["TargetGroups"]
        self.assertEqual({g["TargetGroupArn"]: g["Weight"] for g in groups},
                         {"arn:tg/stable": 100, "arn:tg/canary": 0})
        self.assertFalse(actions[0]["ForwardConfig"]["TargetGroupStickinessConfig"]["Enabled"])
        self.assertEqual(self.ssm.values["/axoview/prod/canary/weight"], "0")
        record = json.loads(self.ssm.values["/axoview/prod/canary/aborted"])
        self.assertEqual(record["image"], "master-" + "a" * 40)
        self.assertEqual(record["weightBefore"], 25)
        self.assertEqual(len(self.sns.messages), 1)
        self.assertIn("canary aborted", self.sns.messages[0]["Subject"])

    def test_second_alarm_is_a_no_op_for_traffic_and_email(self):
        canary_abort.handler(alarm(), None, self.clients)
        result = canary_abort.handler(alarm(), None, self.clients)
        self.assertFalse(result["aborted"])
        self.assertEqual(len(self.elbv2.modified), 1)
        self.assertEqual(len(self.sns.messages), 1)
        self.assertEqual(json.loads(self.ssm.values["/axoview/prod/canary/aborted"])["weightBefore"], 25)

    def test_ok_transition_changes_nothing(self):
        result = canary_abort.handler(alarm("OK"), None, self.clients)
        self.assertFalse(result["aborted"])
        self.assertEqual(self.elbv2.modified, [])
        self.assertNotIn("/axoview/prod/canary/weight", self.ssm.values)

    def test_missing_image_record_still_aborts(self):
        del self.ssm.values["/axoview/prod/canary/image"]
        result = canary_abort.handler(alarm(), None, self.clients)
        self.assertTrue(result["aborted"])
        self.assertEqual(result["image"], "unknown")


if __name__ == "__main__":
    unittest.main()

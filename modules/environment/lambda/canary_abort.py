"""Abort the API canary when one of its CloudWatch alarms fires.

Invoked directly by the canary alarms (alarms.tf -> canary.tf). On ALARM:
  1. the ALB listener sends 100% of /api back to the stable pods (weights
     100/0, stickiness off), at once;
  2. the stored weight /<project>/<env>/canary/weight becomes 0, so the next
     Terraform apply keeps it there instead of restoring the split;
  3. /<project>/<env>/canary/aborted records the image and alarm, so the
     scheduled canary workflow never proposes promoting that release;
  4. one email through the alerts SNS topic says what happened.

Idempotent: a second alarm (or a retry) finds weight 0 and changes nothing
but the record. Only boto3 from the Lambda runtime.
"""

import json
import os
from datetime import datetime, timezone

LISTENER_ARN = os.environ.get("LISTENER_ARN", "")
STABLE_TG_ARN = os.environ.get("STABLE_TARGET_GROUP_ARN", "")
CANARY_TG_ARN = os.environ.get("CANARY_TARGET_GROUP_ARN", "")
PARAM_PREFIX = os.environ.get("CANARY_PARAMETER_PREFIX", "")  # /axoview/prod/canary
TOPIC_ARN = os.environ.get("ALERT_TOPIC_ARN", "")
ENVIRONMENT = os.environ.get("ENVIRONMENT", "")


def _clients():
    import boto3  # Lambda runtime; tests inject fakes instead

    return {
        "elbv2": boto3.client("elbv2"),
        "ssm": boto3.client("ssm"),
        "sns": boto3.client("sns"),
    }


def _param(ssm, name, default=""):
    try:
        return ssm.get_parameter(Name=name)["Parameter"]["Value"]
    except Exception:  # missing or unreadable: the abort must still happen
        return default


def stable_only_actions():
    """The listener default action with all traffic on the stable group."""
    return [{
        "Type": "forward",
        "ForwardConfig": {
            "TargetGroups": [
                {"TargetGroupArn": STABLE_TG_ARN, "Weight": 100},
                {"TargetGroupArn": CANARY_TG_ARN, "Weight": 0},
            ],
            "TargetGroupStickinessConfig": {"Enabled": False, "DurationSeconds": 3600},
        },
    }]


def current_canary_weight(elbv2):
    listener = elbv2.describe_listeners(ListenerArns=[LISTENER_ARN])["Listeners"][0]
    for action in listener.get("DefaultActions", []):
        for group in (action.get("ForwardConfig") or {}).get("TargetGroups", []):
            if group.get("TargetGroupArn") == CANARY_TG_ARN:
                return int(group.get("Weight", 0))
    return 0


def handler(event, _context=None, clients=None):
    clients = clients or _clients()
    elbv2, ssm, sns = clients["elbv2"], clients["ssm"], clients["sns"]

    state = ((event.get("alarmData") or {}).get("state") or {}).get("value")
    alarm = (event.get("alarmData") or {}).get("alarmName", "unknown alarm")
    reason = ((event.get("alarmData") or {}).get("state") or {}).get("reason", "")
    if state != "ALARM":
        return {"aborted": False, "reason": f"alarm state is {state}"}

    weight_before = current_canary_weight(elbv2)
    if weight_before > 0:
        elbv2.modify_listener(ListenerArn=LISTENER_ARN, DefaultActions=stable_only_actions())
    ssm.put_parameter(Name=f"{PARAM_PREFIX}/weight", Value="0", Type="String", Overwrite=True)

    image = _param(ssm, f"{PARAM_PREFIX}/image", "unknown")
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    record = {"image": image, "alarm": alarm, "at": now, "weightBefore": weight_before}
    # Keep the first abort's record when a later alarm finds traffic already off.
    if weight_before > 0 or _param(ssm, f"{PARAM_PREFIX}/aborted", "-") in ("", "-"):
        ssm.put_parameter(
            Name=f"{PARAM_PREFIX}/aborted", Value=json.dumps(record), Type="String", Overwrite=True
        )

    if TOPIC_ARN and weight_before > 0:
        sns.publish(
            TopicArn=TOPIC_ARN,
            Subject=f"Axoview {ENVIRONMENT}: canary aborted ({image})"[:100],
            Message=(
                f"The {ENVIRONMENT} API canary was aborted at {now}.\n\n"
                f"Image: {image}\n"
                f"Alarm: {alarm}\n"
                f"Reason: {reason}\n\n"
                f"All /api traffic is back on the stable pods (canary weight {weight_before}% -> 0%), "
                "and the stored weight is 0, so later applies keep it there. This release will not be "
                "proposed for promotion. The canary pod keeps running with no traffic and moves to the "
                "next release when one is built.\n\n"
                "To try again after a fix: run Apply infrastructure for prod with api_canary_weight set."
            ),
        )
    print(json.dumps({"aborted": weight_before > 0, **record}))
    return {"aborted": weight_before > 0, **record}

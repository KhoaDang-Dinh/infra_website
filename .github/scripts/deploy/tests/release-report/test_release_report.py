"""Unit tests for deploy/k8s/base/release-report.py (no cluster, no network)."""

import importlib.util
import pathlib
import unittest
from datetime import datetime, timezone

SCRIPT = pathlib.Path(__file__).resolve().parents[5] / "deploy/k8s/base/release-report.py"
spec = importlib.util.spec_from_file_location("release_report", SCRIPT)
rr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rr)

SHA = "2b267892dcadf6811003657ee63db1e5e4f616e9"
NOW = datetime(2026, 11, 10, 3, 4, 5, tzinfo=timezone.utc)


def deployment(image, revision="7", available=2, replicas=2):
    return {
        "metadata": {"annotations": {rr.REVISION: revision}},
        "spec": {"replicas": replicas, "template": {"spec": {"containers": [{"name": "api", "image": image}]}}},
        "status": {"availableReplicas": available},
    }


class DescribeCommit(unittest.TestCase):
    def test_merge_commit_gives_the_pr_and_its_title(self):
        message = f"Merge pull request #53 from KhoaDang-Dinh/fix/stable-page-id-on-open\n\nfix(app): keep the page id stable"
        self.assertEqual(rr.describe_commit(message), ("53", "fix(app): keep the page id stable"))

    def test_merge_commit_without_a_body_keeps_its_subject(self):
        self.assertEqual(
            rr.describe_commit("Merge pull request #9 from a/b"), ("9", "Merge pull request #9 from a/b")
        )

    def test_squash_merge(self):
        self.assertEqual(rr.describe_commit("feat(api): mobile sign-in (#31)\n\nbody"), ("31", "feat(api): mobile sign-in"))

    def test_plain_commit(self):
        self.assertEqual(rr.describe_commit("chore: bump\n\nmore"), ("-", "chore: bump"))

    def test_empty(self):
        self.assertEqual(rr.describe_commit(""), ("-", "-"))

    def test_title_is_one_line_and_bounded(self):
        title = rr.clean_title("a  b\tc " + "x" * 300)
        self.assertTrue(title.startswith("a b c x"))
        self.assertEqual(len(title), rr.TITLE_MAX)
        self.assertTrue(title.endswith("…"))


def no_api():
    return None


def boom(*_args):
    raise OSError("unreachable")


class PullRequest(unittest.TestCase):
    def test_the_api_release_wins_and_github_is_not_asked(self):
        calls = []
        result = rr.pull_request(
            f"dev-{SHA}", fetch=calls.append,
            from_api=lambda: {"commit": SHA, "pr": "53", "title": "fix(app): keep the page id  stable"},
        )
        self.assertEqual((result, calls), (("53", "fix(app): keep the page id stable"), []))

    def test_an_api_release_of_another_commit_is_ignored(self):
        result = rr.pull_request(
            f"dev-{SHA}", fetch=lambda sha: "Merge pull request #54 from x/y\n\nT",
            from_api=lambda: {"commit": "0" * 40, "pr": "52", "title": "old pods"},
        )
        self.assertEqual(result, ("54", "T"))

    def test_github_when_the_api_has_no_release_or_cannot_be_reached(self):
        seen = []
        github = lambda sha: seen.append(sha) or "Merge pull request #53 from x/y\n\nT"  # noqa: E731
        self.assertEqual(rr.pull_request(f"dev-{SHA}", fetch=github, from_api=no_api), ("53", "T"))
        self.assertEqual(rr.pull_request(f"dev-{SHA}", fetch=github, from_api=boom), ("53", "T"))
        self.assertEqual(seen, [SHA, SHA])

    def test_an_api_release_without_a_pr(self):
        result = rr.pull_request(f"dev-{SHA}", fetch=boom, from_api=lambda: {"commit": SHA, "pr": None, "title": None})
        self.assertEqual(result, ("-", "-"))

    def test_no_lookup_for_a_tag_without_a_commit(self):
        calls = []
        self.assertEqual(rr.pull_request("latest", fetch=calls.append, from_api=boom), ("-", "-"))
        self.assertEqual(calls, [])

    def test_neither_answering_never_fails_the_report(self):
        self.assertEqual(rr.pull_request(f"dev-{SHA}", fetch=boom, from_api=boom), ("-", "-"))


class DisplayTime(unittest.TestCase):
    def test_gmt_plus_7(self):
        self.assertEqual(rr.display_time(NOW, "+07:00"), "2026-11-10T10:04:05+07:00")
        self.assertEqual(rr.display_time(NOW, "+0700"), "2026-11-10T10:04:05+07:00")

    def test_negative_and_unreadable_offsets(self):
        self.assertEqual(rr.display_time(NOW, "-05:30"), "2026-11-09T21:34:05-05:30")
        self.assertEqual(rr.display_time(NOW, "Asia/Saigon"), "2026-11-10T03:04:05+00:00")


class ReportLine(unittest.TestCase):
    def lookup(self, _tag):
        return "53", "fix(app): keep the page id stable"

    def test_heartbeat_line_carries_time_pr_and_title_last(self):
        line = rr.report("heartbeat", deployment(f"repo/axoview-backend:dev-{SHA}"), [], None, NOW,
                         lookup=self.lookup, offset="+07:00")
        self.assertEqual(
            line,
            f"axoview_release change=current api=dev-{SHA} frontend=- commit={SHA[:12]} revision=7 previous_api=- "
            "ready=2/2 at=2026-11-10T10:04:05+07:00 pr=53 title=fix(app): keep the page id stable",
        )

    def test_failed_line_puts_the_reason_before_the_title(self):
        line = rr.report("failed", deployment(f"repo/axoview-backend:dev-{SHA}", available=0), [], None, NOW,
                         reason="api_pods:ImagePullBackOff", lookup=self.lookup, offset="+07:00")
        self.assertIn(" change=failed ", line)
        self.assertTrue(line.endswith(" pr=53 reason=api_pods:ImagePullBackOff title=fix(app): keep the page id stable"))

    def test_the_dashboard_regex_still_matches(self):
        # The fixed part the dashboard parses (modules/observability/dashboard.tf, release_parse).
        import re
        line = rr.report("completed", deployment(f"repo/axoview-backend:dev-{SHA}"), [], None, NOW,
                         lookup=self.lookup, offset="+07:00")
        fixed = re.search(
            r"change=(?P<change>[a-z]+) api=(?P<api>\S+) frontend=(?P<frontend>\S+) commit=(?P<commit>\S+) "
            r"revision=(?P<revision>[0-9]+) previous_api=(?P<previous_api>\S+) ready=(?P<ready>[0-9]+/[0-9]+)", line)
        extra = re.search(r" at=(?P<at>\S+) pr=(?P<pr>\S+)", line)
        title = re.search(r" title=(?P<title>.+)", line)
        self.assertEqual(fixed.group("ready"), "2/2")
        self.assertEqual((extra.group("at"), extra.group("pr")), ("2026-11-10T10:04:05+07:00", "53"))
        self.assertEqual(title.group("title"), "fix(app): keep the page id stable")


if __name__ == "__main__":
    unittest.main()

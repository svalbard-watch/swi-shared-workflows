"""Tests for scripts/ruleset_merge.py (standard library only: python3 -m unittest)."""

import copy
import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import ruleset_merge as rm  # noqa: E402

TEMPLATE = json.loads((ROOT / "templates/rulesets/default-branch.json").read_text(encoding="utf-8"))

# swi-titiller's "Main" ruleset (2026-12-07), trimmed.
TITILLER = {
    "id": 24882701,
    "name": "Main",
    "target": "branch",
    "source_type": "Repository",
    "source": "svalbard-watch/swi-titiller",
    "enforcement": "active",
    "node_id": "RRS_x",
    "_links": {},
    "conditions": {"ref_name": {"exclude": [], "include": ["~DEFAULT_BRANCH"]}},
    "bypass_actors": [{"actor_id": 16367985, "actor_type": "Team", "bypass_mode": "always"}],
    "rules": [
        {"type": "deletion"},
        {
            "type": "pull_request",
            "parameters": {
                "required_approving_review_count": 1,
                "require_last_push_approval": True,
                "require_code_owner_review": True,
            },
        },
        {
            "type": "required_status_checks",
            "parameters": {
                "strict_required_status_checks_policy": False,
                "required_status_checks": [
                    {"context": "build", "integration_id": 15368},
                    {"context": "CodeQL", "integration_id": 57789},
                ],
            },
        },
        {"type": "code_scanning", "parameters": {"code_scanning_tools": []}},
    ],
}

# swi-cron-base: one ruleset, empty target, no approvals.
CRON_BASE = {
    "id": 2,
    "name": "main",
    "target": "branch",
    "enforcement": "active",
    "conditions": {"ref_name": {"exclude": [], "include": []}},
    "rules": [{"type": "pull_request", "parameters": {"required_approving_review_count": 0}}],
}


def rule(ruleset, rule_type):
    return next(r for r in ruleset["rules"] if r["type"] == rule_type)


def contexts(ruleset):
    return [c["context"] for c in rule(ruleset, "required_status_checks")["parameters"]["required_status_checks"]]


class PickTest(unittest.TestCase):
    def test_prefers_the_ruleset_on_the_default_branch(self):
        staging = dict(CRON_BASE, id=7, conditions={"ref_name": {"include": ["refs/heads/staging/*"]}})
        self.assertEqual(rm.pick([staging, TITILLER], "main")["id"], TITILLER["id"])

    def test_explicit_branch_name_counts(self):
        named = dict(CRON_BASE, conditions={"ref_name": {"include": ["refs/heads/main"]}})
        self.assertEqual(rm.pick([named], "main")["id"], 2)

    def test_single_untargeted_ruleset_is_the_intended_one(self):
        self.assertEqual(rm.pick([CRON_BASE], "main")["id"], 2)

    def test_untargeted_ruleset_next_to_others_is_not_guessed(self):
        staging = dict(CRON_BASE, id=7, conditions={"ref_name": {"include": ["refs/heads/staging/*"]}})
        self.assertIsNone(rm.pick([CRON_BASE, staging], "main"))

    def test_ignores_tag_and_organisation_rulesets(self):
        tag = dict(TITILLER, target="tag")
        org = dict(TITILLER, source_type="Organization")
        self.assertIsNone(rm.pick([tag, org], "main"))

    def test_nothing(self):
        self.assertIsNone(rm.pick([], "main"))


class DesiredTest(unittest.TestCase):
    def test_existing_ruleset_is_kept_and_only_raised(self):
        original = copy.deepcopy(TITILLER)
        after = rm.desired(TITILLER, TEMPLATE, ["build", "smoke", "smoke"], "main")
        self.assertEqual(TITILLER, original, "input must not be modified")
        for key in rm.READ_ONLY:
            self.assertNotIn(key, after)
        self.assertEqual(after["name"], "Main")
        self.assertEqual(after["bypass_actors"], TITILLER["bypass_actors"])
        self.assertEqual(contexts(after), ["build", "CodeQL", "smoke"])
        new = rule(after, "required_status_checks")["parameters"]["required_status_checks"][-1]
        self.assertEqual(new["integration_id"], rm.ACTIONS_APP_ID)
        self.assertTrue(rule(after, "pull_request")["parameters"]["require_code_owner_review"])
        self.assertIn({"type": "code_scanning", "parameters": {"code_scanning_tools": []}}, after["rules"])
        self.assertEqual(after["conditions"]["ref_name"]["include"], ["~DEFAULT_BRANCH"])

    def test_untargeted_ruleset_gets_the_default_branch_and_the_bar(self):
        after = rm.desired(CRON_BASE, TEMPLATE, ["test"], "main")
        self.assertEqual(after["conditions"]["ref_name"]["include"], ["~DEFAULT_BRANCH"])
        params = rule(after, "pull_request")["parameters"]
        self.assertEqual(params["required_approving_review_count"], 1)
        self.assertTrue(params["require_last_push_approval"])
        self.assertEqual(contexts(after), ["test"])

    def test_more_approvals_are_kept(self):
        strict = copy.deepcopy(CRON_BASE)
        strict["rules"][0]["parameters"]["required_approving_review_count"] = 2
        after = rm.desired(strict, TEMPLATE, ["test"], "main")
        self.assertEqual(rule(after, "pull_request")["parameters"]["required_approving_review_count"], 2)

    def test_ruleset_without_pull_request_rule_gets_the_template_one(self):
        bare = {"name": "bare", "rules": [{"type": "deletion"}]}
        after = rm.desired(bare, TEMPLATE, ["test"], "main")
        self.assertEqual(after["target"], "branch")
        self.assertEqual(after["enforcement"], "active")
        self.assertEqual(
            rule(after, "pull_request")["parameters"]["allowed_merge_methods"], ["merge", "squash"]
        )

    def test_disabled_ruleset_is_activated(self):
        after = rm.desired(dict(CRON_BASE, enforcement="disabled"), TEMPLATE, ["test"], "main")
        self.assertEqual(after["enforcement"], "active")

    def test_no_ruleset_starts_from_the_template(self):
        after = rm.desired(None, TEMPLATE, ["build"], "main")
        self.assertEqual(after["name"], TEMPLATE["name"])
        self.assertEqual(contexts(after), ["build"])
        self.assertEqual(contexts(TEMPLATE), [], "template must not be modified")

    def test_no_checks_is_refused(self):
        with self.assertRaises(ValueError):
            rm.desired(TITILLER, TEMPLATE, [], "main")


class MainTest(unittest.TestCase):
    def run_main(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = rm.main([str(a) for a in args])
        return code, out.getvalue().strip(), err.getvalue()

    def test_update_writes_before_and_after(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "rs.json").write_text(json.dumps(TITILLER), encoding="utf-8")
            code, out, _ = self.run_main(
                "--template", ROOT / "templates/rulesets/default-branch.json",
                "--checks", "build, smoke ,",
                "--default-branch", "main",
                "--out-dir", tmp / "out",
                tmp / "rs.json",
            )
            self.assertEqual((code, out), (0, "24882701"))
            before = json.loads((tmp / "out/before.json").read_text(encoding="utf-8"))
            after = json.loads((tmp / "out/after.json").read_text(encoding="utf-8"))
            self.assertNotIn("id", before)
            self.assertEqual(contexts(after), ["build", "CodeQL", "smoke"])
            self.assertNotIn(b"\r\n", (tmp / "out/after.json").read_bytes())

    def test_create_when_there_is_no_ruleset(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, out, _ = self.run_main(
                "--template", ROOT / "templates/rulesets/default-branch.json",
                "--checks", "build",
                "--default-branch", "main",
                "--out-dir", Path(tmp),
            )
            self.assertEqual((code, out), (0, "new"))
            self.assertEqual(json.loads((Path(tmp) / "before.json").read_text(encoding="utf-8")), {})

    def test_no_checks_exits_2(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, out, err = self.run_main(
                "--template", ROOT / "templates/rulesets/default-branch.json",
                "--checks", " , ",
                "--default-branch", "main",
                "--out-dir", Path(tmp),
            )
            self.assertEqual((code, out), (2, ""))
            self.assertIn("no required checks", err)


if __name__ == "__main__":
    unittest.main()

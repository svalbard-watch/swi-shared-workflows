"""Compute the default-branch ruleset a repository needs before it is enrolled in auto-merge.

Used by enroll-repo.sh; standard library only. The existing ruleset is kept and only raised to
the enrolment bar, never weakened:
  - it targets the default branch (adds ~DEFAULT_BRANCH; an empty target matches nothing);
  - it is active;
  - pull requests need at least 1 approval, and an approval after the last push;
  - every required check is required (checks the ruleset already requires stay).
Without a usable ruleset, templates/rulesets/default-branch.json is the starting point.

usage: ruleset_merge.py --template FILE --checks "a,b" --default-branch main --out-dir DIR
                        [RULESET.json ...]
Writes DIR/before.json (the chosen existing ruleset, or {} when one is created) and
DIR/after.json, and prints the chosen ruleset id, or "new".
"""

from __future__ import annotations

import argparse
import copy
import json
import sys
from pathlib import Path
from typing import Any

# The GitHub Actions app: every check the enrolment bar names is a workflow job.
ACTIONS_APP_ID = 15368
READ_ONLY = (
    "id",
    "source",
    "source_type",
    "node_id",
    "created_at",
    "updated_at",
    "_links",
    "current_user_can_bypass",
)


def targets_default_branch(ruleset: dict[str, Any], default_branch: str) -> bool:
    include = ruleset.get("conditions", {}).get("ref_name", {}).get("include", [])
    return any(ref in ("~DEFAULT_BRANCH", "~ALL", f"refs/heads/{default_branch}") for ref in include)


def pick(rulesets: list[dict[str, Any]], default_branch: str) -> dict[str, Any] | None:
    """The repository's own branch ruleset for the default branch. A single branch ruleset that
    targets nothing (an empty include, as on swi-cron-base) is taken as the intended one."""
    own = [
        r
        for r in rulesets
        if r.get("target") == "branch" and r.get("source_type", "Repository") == "Repository"
    ]
    for ruleset in own:
        if targets_default_branch(ruleset, default_branch):
            return ruleset
    untargeted = [r for r in own if not r.get("conditions", {}).get("ref_name", {}).get("include")]
    if len(own) == 1 and untargeted:
        return untargeted[0]
    return None


def writable(ruleset: dict[str, Any]) -> dict[str, Any]:
    return {k: copy.deepcopy(v) for k, v in ruleset.items() if k not in READ_ONLY}


def _rule(rules: list[dict[str, Any]], rule_type: str) -> dict[str, Any] | None:
    return next((r for r in rules if r.get("type") == rule_type), None)


def desired(
    existing: dict[str, Any] | None,
    template: dict[str, Any],
    checks: list[str],
    default_branch: str,
) -> dict[str, Any]:
    if not checks:
        raise ValueError("no required checks: auto-merge would merge without CI")
    result = writable(existing if existing is not None else template)
    result["target"] = "branch"
    result["enforcement"] = "active"

    ref_name = result.setdefault("conditions", {}).setdefault("ref_name", {})
    ref_name.setdefault("exclude", [])
    include = ref_name.setdefault("include", [])
    if not targets_default_branch(result, default_branch):
        include.append("~DEFAULT_BRANCH")

    rules = result.setdefault("rules", [])
    pull_request = _rule(rules, "pull_request")
    if pull_request is None:
        pull_request = copy.deepcopy(_rule(template["rules"], "pull_request"))
        rules.append(pull_request)
    params = pull_request.setdefault("parameters", {})
    params["required_approving_review_count"] = max(1, params.get("required_approving_review_count") or 0)
    params["require_last_push_approval"] = True

    status = _rule(rules, "required_status_checks")
    if status is None:
        status = {
            "type": "required_status_checks",
            "parameters": {"strict_required_status_checks_policy": False, "required_status_checks": []},
        }
        rules.append(status)
    required = status.setdefault("parameters", {}).setdefault("required_status_checks", [])
    present = {c["context"] for c in required}
    for check in checks:
        if check not in present:
            required.append({"context": check, "integration_id": ACTIONS_APP_ID})
            present.add(check)
    return result


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--template", type=Path, required=True)
    parser.add_argument("--checks", required=True, help="comma-separated check names")
    parser.add_argument("--default-branch", required=True)
    parser.add_argument("--out-dir", type=Path, required=True)
    parser.add_argument("rulesets", nargs="*", type=Path, help="the repository's rulesets (JSON)")
    args = parser.parse_args(argv)

    template = json.loads(args.template.read_text(encoding="utf-8"))
    rulesets = [json.loads(p.read_text(encoding="utf-8")) for p in args.rulesets]
    checks = [c.strip() for c in args.checks.split(",") if c.strip()]
    chosen = pick(rulesets, args.default_branch)
    try:
        after = desired(chosen, template, checks, args.default_branch)
    except ValueError as err:
        print(err, file=sys.stderr)
        return 2
    before = writable(chosen) if chosen is not None else {}
    args.out_dir.mkdir(parents=True, exist_ok=True)
    for name, data in (("before.json", before), ("after.json", after)):
        with (args.out_dir / name).open("w", encoding="utf-8", newline="\n") as handle:
            json.dump(data, handle, indent=2, sort_keys=True)
            handle.write("\n")
    print(chosen["id"] if chosen is not None else "new")
    return 0


if __name__ == "__main__":
    sys.exit(main())

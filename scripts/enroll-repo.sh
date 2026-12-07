#!/usr/bin/env bash
# Enrol public repositories in Dependabot and release auto-merge. Dry run unless --apply.
#
# For each repository:
#   - the default-branch ruleset is raised to the enrolment bar (scripts/ruleset_merge.py):
#     it targets the default branch, needs 1 approval after the last push, and requires every
#     check given. The existing ruleset is updated in place, never weakened; a repository
#     without one gets templates/rulesets/default-branch.json;
#   - auto-merge is allowed and merged branches are deleted.
# A dry run prints the setting changes and a diff of the ruleset. Private repositories are
# skipped (GitHub Free: no rulesets, no auto-merge), and so is a repository with no required
# checks, where auto-merge would merge without CI, or one whose inventory entry says
# `automerge: manual`.
#
# Needs `gh` with a token that has Administration: write on the repositories (for --apply),
# and python3. The checks come from --checks, or from swi-maintenance's repos.yml with
# --inventory (needs PyYAML: point PYTHON at swi-maintenance's venv).
#
#   scripts/enroll-repo.sh --checks "build,smoke,security / Image scan" swi-titiller
#   PYTHON=../swi-maintenance/.venv/bin/python scripts/enroll-repo.sh \
#     --inventory ../swi-maintenance/repos.yml swi-titiller swi-mapproxy
#   scripts/enroll-repo.sh --apply --inventory ../swi-maintenance/repos.yml swi-titiller
set -euo pipefail

ORG="${ORG:-svalbard-watch}"
PYTHON="${PYTHON:-python3}"
HERE="$(cd "$(dirname "$0")" && pwd)"
TEMPLATE="$HERE/../templates/rulesets/default-branch.json"
MERGE="$HERE/ruleset_merge.py"

usage() {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

apply=false
checks=""
inventory=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --apply) apply=true ;;
    --checks) checks="${2:?--checks needs a value}"; shift ;;
    --inventory) inventory="${2:?--inventory needs a file}"; shift ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "unknown option: $1" >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done
if [ "$#" -eq 0 ] || { [ -z "$checks" ] && [ -z "$inventory" ]; }; then
  usage >&2
  exit 2
fi

# Prints "<automerge decision><TAB><comma-separated checks>" for a repository.
inventory_entry() {
  if [ -n "$checks" ]; then
    printf 'pending\t%s\n' "$checks"
    return
  fi
  "$PYTHON" - "$inventory" "$1" <<'PY'
import sys
import yaml

with open(sys.argv[1], encoding="utf-8") as handle:
    repos = (yaml.safe_load(handle) or {}).get("repos") or {}
entry = repos.get(sys.argv[2]) or {}
print(entry.get("automerge") or "pending", ",".join(entry.get("required_checks") or []), sep="\t")
PY
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
status=0

for repo in "$@"; do
  echo "=== $repo"
  if ! info="$(gh api "repos/$ORG/$repo" --jq '[.private, .archived, .default_branch, .allow_auto_merge, .delete_branch_on_merge] | @tsv')"; then
    echo "error: cannot read $ORG/$repo" >&2
    status=1
    continue
  fi
  IFS=$'\t' read -r private archived branch auto_merge delete_branch <<<"$info"
  if [ "$private" = "true" ]; then
    echo "skip: private (GitHub Free: no rulesets, no auto-merge)"
    continue
  fi
  if [ "$archived" = "true" ]; then
    echo "skip: archived"
    continue
  fi
  IFS=$'\t' read -r decision repo_checks <<<"$(inventory_entry "$repo")"
  if [ "$decision" = "manual" ]; then
    echo "skip: automerge is manual in the inventory"
    continue
  fi
  if [ -z "$repo_checks" ]; then
    echo "skip: no required checks (auto-merge would merge without CI)"
    continue
  fi

  dir="$work/$repo"
  mkdir -p "$dir"
  files=()
  for id in $(gh api "repos/$ORG/$repo/rulesets" --jq '.[] | select(.target == "branch" and (.source_type // "Repository") == "Repository") | .id'); do
    gh api "repos/$ORG/$repo/rulesets/$id" > "$dir/ruleset-$id.json"
    files+=("$dir/ruleset-$id.json")
  done
  chosen="$("$PYTHON" "$MERGE" --template "$TEMPLATE" --checks "$repo_checks" \
    --default-branch "$branch" --out-dir "$dir" ${files[@]+"${files[@]}"})"

  settings=()
  [ "$auto_merge" = "true" ] || settings+=(-F allow_auto_merge=true)
  [ "$delete_branch" = "true" ] || settings+=(-F delete_branch_on_merge=true)

  if cmp -s "$dir/before.json" "$dir/after.json"; then
    ruleset_change="none"
  elif [ "$chosen" = "new" ]; then
    ruleset_change="create"
  else
    ruleset_change="update $chosen"
  fi

  if ! $apply; then
    echo "settings: ${settings[*]:-unchanged}"
    echo "ruleset:  $ruleset_change"
    if [ "$ruleset_change" != "none" ]; then
      diff -u --label before --label after "$dir/before.json" "$dir/after.json" || true
    fi
    continue
  fi

  case "$ruleset_change" in
    none) ;;
    create) gh api --method POST "repos/$ORG/$repo/rulesets" --input "$dir/after.json" --jq '"created ruleset " + .name' ;;
    *) gh api --method PUT "repos/$ORG/$repo/rulesets/$chosen" --input "$dir/after.json" --jq '"updated ruleset " + .name' ;;
  esac
  if [ "${#settings[@]}" -gt 0 ]; then
    gh api --method PATCH "repos/$ORG/$repo" "${settings[@]}" --jq '"auto-merge \(.allow_auto_merge), delete branch on merge \(.delete_branch_on_merge)"'
  fi
done

exit "$status"

#!/usr/bin/env bash
# Approve and auto-merge a Dependabot pull request, unless it holds a major update.
#
# Environment: GH_TOKEN (App token), PR_URL, UPDATE_TYPE (the highest update, as
# dependabot/fetch-metadata names it), DEPENDENCIES, MERGE_METHOD (squash, merge or rebase).
set -euo pipefail

case "$MERGE_METHOD" in
  squash|merge|rebase) ;;
  *) echo "::error::merge-method must be squash, merge or rebase, not '$MERGE_METHOD'"; exit 1 ;;
esac

case "$UPDATE_TYPE" in
  version-update:semver-minor|version-update:semver-patch)
    level="${UPDATE_TYPE#version-update:semver-}"
    ;;
  *)
    echo "::notice::Highest update is '${UPDATE_TYPE:-unknown}': left for a human review ($DEPENDENCIES)"
    exit 0
    ;;
esac

echo "Highest update is $level: approving and enabling auto-merge for $DEPENDENCIES"
gh pr review --approve "$PR_URL" \
  --body "Auto-approved: the highest update is $level. It merges once the required checks pass."
gh pr merge --auto "--$MERGE_METHOD" "$PR_URL"

#!/usr/bin/env bash
# Daily rescan of a repository's latest release image (used by actions/image-rescan and
# actions/image-rescan-pr, and by .github/workflows/image-rescan.yml until every repository moved).
#
#   resolve        latest release -> the image references to scan ($WORK/images.txt)
#   scan LABEL     trivy on those images (published) or on the rebuilt image (rebuilt)
#                  -> $WORK/LABEL.json, a list of {id, pkg, installed, fixed, severity, target}
#   build          rebuild main from scratch (--pull --no-cache), so apt picks up every fix
#   decide         clean | rebuild-fixes | not-fixed | not-rebuilt
#   issue OUTCOME  open, update or close the one tracking issue (label image-scan)
#   pr             open the "fix(docker)" pull request that triggers a release: one empty
#                  commit, or one commit that rewrites REBUILD_FILE when it is set
#   summary OUTCOME  markdown for the job summary
#
# Configuration comes from the environment: REPO (owner/name), IMAGES (one reference per
# line, {version} is replaced by the release tag without a leading v), DOCKERFILE, CONTEXT,
# WORK (scratch directory), DRY_RUN (true: no issue or pull request is written),
# DEFAULT_BRANCH, REBUILD_FILE (path in the repository; for a release workflow that runs only
# on path changes, the rebuild commit rewrites this file instead of being empty),
# REBUILD_SEVERAL (true: with several images, rebuild the Dockerfile once with its default
# build arguments and compare that one image; false: several images are scanned, not rebuilt).
# gh takes GH_TOKEN: GITHUB_TOKEN for issues, the App token for the pull request (pull requests
# opened with GITHUB_TOKEN get no CI).
set -euo pipefail

: "${REPO:?REPO=owner/name is required}"
# Default: the package GitHub publishes for the repository, tagged with the release version.
# (Built in two steps: the "}" of {version} would end a ${IMAGES:-...} expansion early.)
if [ -z "${IMAGES:-}" ]; then
  IMAGES="ghcr.io/${REPO,,}:{version}"
fi
WORK="${WORK:-$PWD/.image-rescan}"
DRY_RUN="${DRY_RUN:-false}"
# The default branch: DEFAULT_BRANCH if set, else what `resolve` read from the API.
if [ -n "${DEFAULT_BRANCH:-}" ]; then
  DEFAULT_BRANCH_SET=1
elif [ -f "$WORK/default-branch.txt" ]; then
  DEFAULT_BRANCH="$(cat "$WORK/default-branch.txt")"
else
  DEFAULT_BRANCH=main
fi
DOCKERFILE="${DOCKERFILE:-Dockerfile}"
REBUILD_FILE="${REBUILD_FILE:-}"
CONTEXT="${CONTEXT:-.}"
TRIVY_IMAGE="${TRIVY_IMAGE:-ghcr.io/aquasecurity/trivy:0.75.0}"
DOCKER_SOCK="${DOCKER_SOCK:-/var/run/docker.sock}"
REBUILT_TAG="image-rescan:rebuilt"
BRANCH="image-rescan/os-security-fixes"
LABEL="image-scan"
ISSUE_TITLE="Image scan: vulnerabilities a rebuild does not fix"
PR_TITLE="fix(docker): rebuild the image for OS security fixes"

mkdir -p "$WORK"

# Findings, one per vulnerability and package, from trivy's JSON report.
normalise() {
  jq '[.Results[]? | .Target as $target | .Vulnerabilities[]?
       | {id: .VulnerabilityID, pkg: .PkgName, installed: .InstalledVersion,
          fixed: (.FixedVersion // ""), severity: .Severity, target: $target}]
      | unique_by([.id, .pkg, .installed])'
}

trivy_json() {
  docker run --rm -v "$DOCKER_SOCK:/var/run/docker.sock" -v image-rescan-trivy:/root/.cache \
    "$TRIVY_IMAGE" image --quiet --timeout 15m --severity HIGH,CRITICAL --ignore-unfixed \
    --format json "$1"
}

count() { jq 'length' "$WORK/$1.json"; }

# Markdown table of a findings file; the first 40 rows, the rest counted.
table() {
  jq -r '(.[0:40][] | "| \(.id) | \(.severity) | \(.pkg) | \(.installed) | \(.fixed) |"),
         (if length > 40 then "| ... | | \(length - 40) more | | |" else empty end)' "$1"
}

table_header() {
  printf '| Vulnerability | Severity | Package | Installed | Fixed in |\n|---|---|---|---|---|\n'
}

cmd_resolve() {
  local tag version
  if ! tag="$(gh api "repos/$REPO/releases/latest" --jq .tag_name 2>/dev/null)" || [ -z "$tag" ]; then
    echo "no release in $REPO" >&2
    : > "$WORK/images.txt"
    return 0
  fi
  version="${tag#v}"
  if [ -z "${DEFAULT_BRANCH_SET:-}" ]; then
    DEFAULT_BRANCH="$(gh api "repos/$REPO" --jq .default_branch)"
    echo "$DEFAULT_BRANCH" > "$WORK/default-branch.txt"
  fi
  printf '%s\n' "$IMAGES" | sed '/^[[:space:]]*$/d; s/^[[:space:]]*//; s/[[:space:]]*$//' \
    | sed "s/{version}/$version/g" > "$WORK/images.txt"
  echo "$tag" > "$WORK/release.txt"
  echo "release $tag:"
  sed 's/^/  /' "$WORK/images.txt"
}

cmd_scan() {
  local label="$1" image
  local images=()
  if [ "$label" = rebuilt ]; then
    images=("$REBUILT_TAG")
  else
    mapfile -t images < "$WORK/images.txt"
  fi
  echo '[]' > "$WORK/$label.json"
  for image in "${images[@]}"; do
    [ "$label" = rebuilt ] || docker pull --quiet "$image" >/dev/null
    trivy_json "$image" | normalise > "$WORK/one.json"
    jq -s 'add | unique_by([.id, .pkg, .installed])' "$WORK/$label.json" "$WORK/one.json" > "$WORK/merged.json"
    mv "$WORK/merged.json" "$WORK/$label.json"
    echo "$image: $(jq length "$WORK/one.json") fixable HIGH/CRITICAL"
  done
}

cmd_build() {
  if [ "$(wc -l < "$WORK/images.txt")" -ne 1 ]; then
    if [ "${REBUILD_SEVERAL:-false}" != true ]; then
      echo "several images: no rebuild (each needs its own build arguments)"
      return 0
    fi
    # The images differ in a build argument (a Python version), not in the packages the rebuild
    # refreshes, so one build with the defaults stands for all of them.
    echo "several images: rebuilding once with the Dockerfile's default build arguments"
  fi
  docker build --pull --no-cache -f "$DOCKERFILE" -t "$REBUILT_TAG" "$CONTEXT"
}

cmd_decide() {
  if [ ! -s "$WORK/images.txt" ] || [ "$(count published)" -eq 0 ]; then
    echo clean
  elif [ ! -f "$WORK/rebuilt.json" ]; then
    echo not-rebuilt
  elif [ "$(count rebuilt)" -eq 0 ]; then
    echo rebuild-fixes
  else
    echo not-fixed
  fi
}

open_issue_number() {
  gh issue list --repo "$REPO" --label "$LABEL" --state open --json number --jq '.[0].number // empty'
}

cmd_issue() {
  local outcome="$1" number body
  number="$(open_issue_number)"
  case "$outcome" in
    not-fixed|not-rebuilt)
      local remaining="$WORK/published.json"
      [ "$outcome" = not-fixed ] && remaining="$WORK/rebuilt.json"
      body="$WORK/issue.md"
      {
        echo "The daily image scan found fixable HIGH/CRITICAL vulnerabilities that a rebuild does not remove."
        echo
        echo "Release: \`$(cat "$WORK/release.txt")\`. Images:"
        # shellcheck disable=SC2016 # literal Markdown backticks
        sed 's/^/- `/; s/$/`/' "$WORK/images.txt"
        echo
        if [ "$outcome" = not-fixed ]; then
          echo "A rebuild of \`$DEFAULT_BRANCH\` from scratch still has $(count rebuilt) of the $(count published):"
        else
          echo "No rebuild to compare with (several images, or the rebuild failed: see the run). Findings:"
        fi
        echo
        table_header
        table "$remaining"
        echo
        echo "The fix is a dependency update (Python/Node package, base image) or waiting for Debian."
        echo "This issue is updated every day and closed when the scan is clean."
        if [ -n "${GITHUB_RUN_ID:-}" ]; then
          echo "Last run: ${GITHUB_SERVER_URL:-https://github.com}/$REPO/actions/runs/$GITHUB_RUN_ID"
        fi
      } > "$body"
      if [ "$DRY_RUN" = true ]; then
        echo "dry run: would ${number:+update issue #$number}${number:-open an issue}"
        return 0
      fi
      gh label create "$LABEL" --repo "$REPO" --color B60205 \
        --description "Vulnerabilities found by the daily image scan" >/dev/null 2>&1 || true
      if [ -n "$number" ]; then
        gh issue edit "$number" --repo "$REPO" --body-file "$body" >/dev/null
        echo "updated issue #$number"
      else
        gh issue create --repo "$REPO" --title "$ISSUE_TITLE" --label "$LABEL" --body-file "$body"
      fi
      ;;
    clean|rebuild-fixes)
      [ -n "$number" ] || return 0
      local reason="The latest release image scans clean."
      [ "$outcome" = rebuild-fixes ] && reason="A rebuild removes every finding; the rebuild pull request takes it from here."
      if [ "$DRY_RUN" = true ]; then
        echo "dry run: would close issue #$number"
        return 0
      fi
      gh issue close "$number" --repo "$REPO" --comment "$reason" >/dev/null
      echo "closed issue #$number"
      ;;
    *) echo "unknown outcome $outcome" >&2; return 2 ;;
  esac
}

cmd_pr() {
  local existing head tree commit message body what
  existing="$(gh pr list --repo "$REPO" --head "$BRANCH" --state open --json number --jq '.[0].number // empty')"
  if [ -n "$existing" ]; then
    echo "pull request #$existing is already open"
    return 0
  fi
  what="This empty commit triggers a release, whose image is built fresh."
  if [ -n "$REBUILD_FILE" ]; then
    what="This commit rewrites $REBUILD_FILE, which triggers a release whose image is built fresh."
  fi
  message="$WORK/commit.txt"
  {
    echo "$PR_TITLE"
    echo
    echo "The latest release image ($(cat "$WORK/release.txt")) has $(count published) fixable HIGH/CRITICAL"
    echo "vulnerabilities, and a rebuild of $DEFAULT_BRANCH from scratch has none: the fixes are in"
    echo "newer OS packages. $what"
    echo
    jq -r '.[0:30][] | "- \(.id) \(.pkg) \(.installed) -> \(.fixed)"' "$WORK/published.json"
  } > "$message"
  body="$WORK/pr.md"
  {
    echo "The daily image scan found fixable vulnerabilities in the latest release image, and a rebuild of \`$DEFAULT_BRANCH\` from scratch removes all of them."
    if [ -n "$REBUILD_FILE" ]; then
      echo "This pull request holds one \`fix(docker)\` commit that only rewrites \`$REBUILD_FILE\` (the release workflow runs on changes to it): merging it makes a new release, and the release builds a fresh image."
    else
      echo "This pull request holds one **empty** \`fix(docker)\` commit: merging it makes a new release, and the release builds a fresh image."
    fi
    echo
    echo "Release scanned: \`$(cat "$WORK/release.txt")\`"
    echo
    table_header
    table "$WORK/published.json"
    echo
    echo "Opened by the image-rescan workflow (swi-shared-workflows). Auto-merge is on: approve it and it merges once the checks pass."
    echo "It needs one approval from a person: the App wrote this pull request, so its own approval does not count."
  } > "$body"
  if [ "$DRY_RUN" = true ]; then
    echo "dry run: would open \"$PR_TITLE\" from $BRANCH"
    return 0
  fi
  head="$(gh api "repos/$REPO/git/ref/heads/$DEFAULT_BRANCH" --jq .object.sha)"
  tree="$(gh api "repos/$REPO/git/commits/$head" --jq .tree.sha)"
  if [ -n "$REBUILD_FILE" ]; then
    rebuild_tree_request "$tree" > "$WORK/tree.json"
    tree="$(gh api --method POST "repos/$REPO/git/trees" --input "$WORK/tree.json" --jq .sha)"
  fi
  commit="$(gh api --method POST "repos/$REPO/git/commits" -F "message=@$message" -f "tree=$tree" \
    -f "parents[]=$head" --jq .sha)"
  if gh api "repos/$REPO/git/ref/heads/$BRANCH" >/dev/null 2>&1; then
    gh api --method PATCH "repos/$REPO/git/refs/heads/$BRANCH" -f "sha=$commit" -F force=true >/dev/null
  else
    gh api --method POST "repos/$REPO/git/refs" -f "ref=refs/heads/$BRANCH" -f "sha=$commit" >/dev/null
  fi
  gh pr create --repo "$REPO" --base "$DEFAULT_BRANCH" --head "$BRANCH" --title "$PR_TITLE" \
    --body-file "$body"
  # A merge commit keeps the fix(docker) commit for release-please, whatever the PR title.
  gh pr merge "$BRANCH" --repo "$REPO" --auto --merge || echo "auto-merge not enabled (repository setting?)"
}

# The git/trees request that rewrites REBUILD_FILE on top of tree $1.
rebuild_tree_request() {
  local content
  content="$(printf '%s\n%s rebuild of release %s for OS security fixes\n' \
    '# Rewritten by the daily image rescan (swi-shared-workflows) to trigger a release.' \
    "$(date -u +%Y-%m-%d)" "$(cat "$WORK/release.txt")")"
  jq -n --arg base "$1" --arg path "$REBUILD_FILE" --arg content "$content" \
    '{base_tree: $base, tree: [{path: $path, mode: "100644", type: "blob", content: ($content + "\n")}]}'
}

cmd_summary() {
  local outcome="$1"
  echo "### Image rescan: $outcome"
  echo
  if [ ! -s "$WORK/images.txt" ]; then
    echo "No release yet: nothing to scan."
    return 0
  fi
  echo "Release \`$(cat "$WORK/release.txt")\`: $(count published) fixable HIGH/CRITICAL in the published image(s)."
  if [ -f "$WORK/rebuilt.json" ]; then
    echo "Rebuilt from \`$DEFAULT_BRANCH\`: $(count rebuilt)."
  fi
  if [ "$(count published)" -gt 0 ]; then
    echo
    table_header
    table "$WORK/published.json"
  fi
}

case "${1:-}" in
  resolve) cmd_resolve ;;
  scan) cmd_scan "${2:?scan needs published or rebuilt}" ;;
  build) cmd_build ;;
  decide) cmd_decide ;;
  issue) cmd_issue "${2:?issue needs an outcome}" ;;
  pr) cmd_pr ;;
  rebuild-tree) rebuild_tree_request "${2:?rebuild-tree needs a tree sha}" ;;
  summary) cmd_summary "${2:?summary needs an outcome}" ;;
  *) sed -n '2,20p' "$0" >&2; exit 2 ;;
esac

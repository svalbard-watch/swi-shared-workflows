# release-please with the App token

Each repository keeps its own `release-please.yml` (the variants differ in their publish jobs).
Two changes to its `release-please` job enrol it in the release flow. `release-please.example.yml`
shows the result.

## Why

release-please runs with `GITHUB_TOKEN` today. GitHub does not start workflows for events made
with that token, so release pull requests get **no CI**, and the checks the ruleset requires
never report. With the `polar-night-shift` App token:

- the release pull request runs CI like any other pull request;
- the only manual step is the approval: auto-merge then merges it once the checks are green;
- the tag and release that release-please creates now trigger workflows too. None of the
  release-please repositories has a `push: tags` or `release` workflow (checked 2026-12-07), so
  nothing else starts. The `docker-publish` job stays a job of the same run, as today.

## Change 1: create a token and pass it

Add this step before `googleapis/release-please-action`:

```yaml
      - name: Get an App token for this repository
        id: app
        uses: actions/create-github-app-token@f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc # v3.4.0
        with:
          client-id: ${{ vars.SWI_APP_CLIENT_ID }}
          private-key: ${{ secrets.SWI_APP_PRIVATE_KEY }}
          repositories: ${{ github.event.repository.name }}
          permission-contents: write
          permission-pull-requests: write
          permission-issues: write
```

Then add `token: ${{ steps.app.outputs.token }}` to the action's `with:` block. The job's own
`permissions:` can then drop to `contents: read`, because the App token does the writing.
`issues: write` is there for the `autorelease: pending` / `autorelease: tagged` labels.

## Change 2: enable auto-merge on the release pull request

Add this after the action:

```yaml
      - name: Enable auto-merge on the release pull request
        if: steps.release.outputs.pr
        env:
          GH_TOKEN: ${{ steps.app.outputs.token }}
          PR_JSON: ${{ steps.release.outputs.pr }}
          REPO: ${{ github.repository }}
        run: |
          PR_NUMBER="$(jq -r '.number // empty' <<<"$PR_JSON")"
          if [ -z "$PR_NUMBER" ]; then
            echo "no release pull request in this run"
            exit 0
          fi
          gh pr merge --auto --merge "$PR_NUMBER" --repo "$REPO"
```

Don't use `fromJSON(steps.release.outputs.pr)` in the step's `env`. GitHub evaluates a step's
`env` even when its `if` skips the step. On the run that creates the release, release-please
opens no pull request, so `fromJSON('')` fails the job, and the publish job that needs it is
skipped (swi-titiller v0.1.4 lost its image this way).

The merge method must be one the default-branch ruleset allows (`allowed_merge_methods`; the
current rulesets allow `merge` and `squash`).

## Before enrolling

- The repository allows auto-merge (`scripts/enroll-repo.sh --apply`).
- The org variable `SWI_APP_CLIENT_ID` and secret `SWI_APP_PRIVATE_KEY` exist, and the App is
  installed on the repository.
- Private repositories (GitHub Free) have no auto-merge: keep change 1 only (CI on release pull
  requests) and merge by hand. Organisation secrets don't reach private repositories on Free,
  so they need `SWI_APP_CLIENT_ID` / `SWI_APP_PRIVATE_KEY` as repository variable and secret.

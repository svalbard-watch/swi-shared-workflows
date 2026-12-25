# swi-shared-workflows

Shared security CI, configuration and templates for the Svalbard Watch (SWI) repositories.
Change a check here once instead of in every repository.

## What is here

| Path | Purpose |
|---|---|
| `.github/workflows/security.yml` | Reusable workflow: secret scan (gitleaks, full history), dependency audit (`pnpm audit`, `pip-audit` on `uv.lock`/`requirements.txt`), image build + Trivy scan, workflow lint (actionlint, zizmor). Each part skips itself when the repo has nothing to check. |
| `.github/workflows/ci.yml` | This repository runs the same workflow on itself. |
| `.github/workflows/dependabot-automerge.yml`, `image-rescan.yml` | The earlier reusable workflows of the two actions below. They stay until every repository uses the new stubs. |
| `config/gitleaks.toml` | Shared gitleaks rules and the short list of reviewed allowances. |
| `actions/dependabot-automerge` | Composite action: the `polar-night-shift` App approves Dependabot pull requests whose highest update is minor or patch and enables auto-merge. |
| `templates/stubs/security.yml` | The ~15 line caller every repository copies unchanged. |
| `templates/stubs/dependabot-automerge.yml` | Workflow that makes the App token and runs the auto-merge action, for repositories enrolled in auto-merge. |
| `actions/image-rescan`, `actions/image-rescan-pr`, `scripts/image-rescan.sh` | Composite actions: daily rescan of the latest release image; when a rebuild from scratch removes the findings, the App opens an empty `fix(docker)` pull request (a release with a fresh image), otherwise one `image-scan` issue tracks them. |
| `templates/stubs/image-rescan.yml` | Daily workflow that runs the image rescan and makes the App token when a pull request is needed, for public repositories that publish an image at each release. |
| `templates/stubs/release-please-app-token.md`, `release-please.example.yml` | The two changes that give release pull requests CI and auto-merge after approval. |
| `templates/dependabot/` | `dependabot.yml` templates per stack (Dependabot has no org-level config): one grouped pull request a week. |
| `templates/rulesets/default-branch.json` | Default-branch ruleset for repositories without one. |
| `scripts/enroll-repo.sh` | Enrols public repositories in auto-merge: raises the default-branch ruleset to the bar and allows auto-merge (dry run by default). Uses `scripts/ruleset_merge.py`. |

## Using it in a repository

1. Copy `templates/stubs/security.yml` to `.github/workflows/security.yml`.
2. Copy the matching `templates/dependabot/*.yml` to `.github/dependabot.yml`.
3. Delete `renovate.json` if present.

Inputs of the reusable workflow are optional: `dockerfile`, `docker-context`, `pnpm-audit-level`, `shared-ref`, `report-only`, `runner` (JSON `runs-on`, default `["ubuntu-latest"]`).

**Rollout:** stubs start with `report-only: true` (findings are logged, builds stay green). Once a repository's findings are fixed, delete that line so the checks enforce.

## Dependency updates and auto-merge

Every Monday at 04:00 (Europe/Oslo), Dependabot opens **one** pull request per repository with all minor and patch updates (the `weekly-deps` multi-ecosystem group in the templates). Major updates come as separate pull requests. A release is only taken once it has been out for 5 days (`cooldown`), because minor and patch updates merge without a person reading them. Security updates do not wait.

In a public repository enrolled in auto-merge:

1. `scripts/enroll-repo.sh --apply` (after a dry run) makes the default-branch ruleset require the repository's checks (`required_checks` in swi-maintenance's `repos.yml`) and 1 approval after the last push, and allows auto-merge.
2. Copy `templates/stubs/dependabot-automerge.yml`: the App approves the grouped pull request and GitHub merges it once the checks pass. A pull request with a major update waits for a human.
3. Apply the two release-please changes (`templates/stubs/release-please-app-token.md`): release pull requests get CI, and your approval is the only manual step.

Private repositories (GitHub Free) have neither rulesets nor auto-merge: they get the grouped Dependabot configuration and are merged by hand.

**Python base images** stay one version behind the latest release: the `python-uv` and `docker-only` templates ignore `python` images from the newest version on (`>=3.15` today). Dependabot counts 3.13 → 3.14 as a minor update, so it lands in the weekly group and merges automatically once the checks pass. When a new Python is released (each October), raise the bound in every repository's `dependabot.yml`. Before enrolling a repository, check that a Python bump is really tested (swi-titiller is the reference):
- the Dockerfile names no Python version outside `FROM` (install into a prefix with `pip install --prefix=/install`, then `COPY --from=builder /install /usr/local`);
- the test job reads its Python from the Dockerfile's `FROM python:X.Y` line, not a fixed version.

**Images built on swi-cron-base** (metobs-caching, mapcache-seaice, aromearctic-caching, avalanche-caching) are the exception. Their runtime stage is `swi-cron-base:<version>-py3.X`, and the virtual environment built in the `python` / `astral/uv` stages is copied into it, so those stages must keep the Python of the `-py3.X` tag. Dependabot cannot change both together, so these repositories ignore **minor** updates of `python` and `astral/uv` (the commented block in `templates/dependabot/python-uv.yml`). A Python minor version moves by hand, in one commit that changes the builder stages and the cron-base tag. Dependabot still bumps the cron-base version itself, which keeps the `-py3.X` suffix.

## Daily image rescan

The security workflow scans what a pull request would build; new CVEs keep arriving after a release. In a public repository that publishes an image at each release, copy `templates/stubs/image-rescan.yml`. Every day (04:17 UTC) it scans the latest release image (Trivy, fixable HIGH/CRITICAL). If something is found, `main` is rebuilt from scratch and scanned again:

- **Rebuild clean:** the `polar-night-shift` App opens a pull request with one empty `fix(docker)` commit, with auto-merge on. It needs one approval from a person (the App wrote it, so its own approval does not count; the daily digest lists it under "waiting for review"). Then the merge makes a release, and the release builds a fresh image.
- **Rebuild still vulnerable** (a package update or a Debian fix is needed): one issue labelled `image-scan` lists the findings. It is updated daily and closed once a scan is clean.

The repository's release must start from a `fix` commit on `main` (release-please). Set `images` in the stub when the image is not `ghcr.io/<owner>/<repo>:<version>`. Several images (one per Python version) are scanned and reported, but not rebuilt, unless the stub sets `rebuild-several-images: true`: the Dockerfile is then rebuilt once with its default build arguments (right when the images differ only in a build argument) and the pull request opens as usual. A repository whose release workflow runs only on path changes (swi-mapproxy) sets `rebuild-file`: the rebuild pull request then rewrites that file (add it to the release workflow's `paths`) instead of holding an empty commit. A run started by hand is a dry run by default.

## The App token

Each repository makes its own token of the `polar-night-shift` App, in the job of its stub (`actions/create-github-app-token`): for that repository only, with `contents` and `pull-requests` write, valid for one hour at most. The shared actions receive the token, never the App's private key. The actions are referenced at `@main`, so a change of the logic needs no change in the repositories.

**Moving a repository to the new stubs:** replace `.github/workflows/dependabot-automerge.yml` and, where it exists, `image-rescan.yml` with the files in `templates/stubs/`. Keep the repository's own `images`, `rebuild-several-images` (step "Scan, rebuild, compare") and `rebuild-file` (step "Open the rebuild pull request"). Then start *Image rescan* by hand once (a dry run). A required check named after the old job changes its name: `automerge / Approve and auto-merge minor and patch updates` becomes `Approve and auto-merge minor and patch updates`.

## Principles

- No third-party services: GitHub Actions, Dependabot, and open-source CLIs run inside the job.
- Third-party actions are pinned to a commit SHA (comment holds the version); tool images are pinned by version tag.
- The workflow only has `contents: read`.
- Callers reference this repository by `@main` for now; switch the stubs to a moving `@v1` tag once the workflow is stable.

## Private repositories

Secret scanning, push protection and CodeQL are not available on private repositories on the free plan.
This workflow is their substitute (gitleaks, Trivy, audits); rulesets are not available there either.

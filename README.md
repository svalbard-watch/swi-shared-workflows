# swi-shared-workflows

Shared security CI, configuration and templates for the Svalbard Watch (SWI) repositories.
Change a check here once instead of in every repository.

## What is here

| Path | Purpose |
|---|---|
| `.github/workflows/security.yml` | Reusable workflow: secret scan (gitleaks, full history), dependency audit (`pnpm audit`, `pip-audit` on `uv.lock`/`requirements.txt`), image build + Trivy scan, workflow lint (actionlint, zizmor). Each part skips itself when the repo has nothing to check. |
| `.github/workflows/ci.yml` | This repository runs the same workflow on itself. |
| `config/gitleaks.toml` | Shared gitleaks rules and the short list of reviewed allowances. |
| `.github/workflows/dependabot-automerge.yml` | Reusable workflow: the `polar-night-shift` App approves Dependabot pull requests whose highest update is minor or patch and enables auto-merge. |
| `templates/stubs/security.yml` | The ~15 line caller every repository copies unchanged. |
| `templates/stubs/dependabot-automerge.yml` | Caller of the auto-merge workflow, for repositories enrolled in auto-merge. |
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

Every Monday at 04:00 (Europe/Oslo), Dependabot opens **one** pull request per repository with all minor and patch updates (the `weekly-deps` multi-ecosystem group in the templates). Major updates come as separate pull requests.

In a public repository enrolled in auto-merge:

1. `scripts/enroll-repo.sh --apply` (after a dry run) makes the default-branch ruleset require the repository's checks (`required_checks` in swi-maintenance's `repos.yml`) and 1 approval after the last push, and allows auto-merge.
2. Copy `templates/stubs/dependabot-automerge.yml`: the App approves the grouped pull request and GitHub merges it once the checks pass. A pull request with a major update waits for a human.
3. Apply the two release-please changes (`templates/stubs/release-please-app-token.md`): release pull requests get CI, and your approval is the only manual step.

Private repositories (GitHub Free) have neither rulesets nor auto-merge: they get the grouped Dependabot configuration and are merged by hand.

**Python base images** stay one version behind the latest release: the `python-uv` and `docker-only` templates ignore `python` images from the newest version on (`>=3.15` today). Dependabot counts 3.13 → 3.14 as a minor update, so it lands in the weekly group and merges automatically once the checks pass. When a new Python is released (each October), raise the bound in every repository's `dependabot.yml`. Before enrolling a repository, check that a Python bump is really tested (swi-titiller is the reference):
- the Dockerfile names no Python version outside `FROM` (install into a prefix with `pip install --prefix=/install`, then `COPY --from=builder /install /usr/local`);
- the test job reads its Python from the Dockerfile's `FROM python:X.Y` line, not a fixed version.

## Principles

- No third-party services: GitHub Actions, Dependabot, and open-source CLIs run inside the job.
- Third-party actions are pinned to a commit SHA (comment holds the version); tool images are pinned by version tag.
- The workflow only has `contents: read`.
- Callers reference this repository by `@main` for now; switch the stubs to a moving `@v1` tag once the workflow is stable.

## Private repositories

Secret scanning, push protection and CodeQL are not available on private repositories on the free plan.
This workflow is their substitute (gitleaks, Trivy, audits); rulesets are not available there either.

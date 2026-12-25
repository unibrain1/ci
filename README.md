# ci

Reusable GitHub Actions workflows for Claude review, `@claude` mentions,
secrets scans, Dependabot auto-merge, Node static sites, and container images.
A repo calls a workflow with a small caller file, so a fix is made one time.

## Workflows

| Workflow | Does |
| --- | --- |
| `claude-review.yml` | Claude review of a PR, on a push or on a comment |
| `claude.yml` | Claude reply to an `@claude` mention |
| `secrets-scan.yml` | trufflehog scan of the commits in a PR or a push |
| `dependabot-automerge.yml` | Merges a Dependabot PR after the required checks pass |
| `node-site.yml` | Builds, lints, and tests a Node static site |
| `container-image.yml` | Lints the Dockerfile, builds the image, and pushes it to GHCR |

Inputs, caller examples, and rules for each one:
[docs/ci-workflows.md](docs/ci-workflows.md).

## Use a workflow

Add a caller file to your repo. This one answers `@claude` mentions. Replace
`<sha>` with the full commit SHA of the release tag.

```yaml
# .github/workflows/claude.yml
name: Claude Code
on:
  issue_comment:
    types: [created]
  pull_request_review_comment:
    types: [created]
  issues:
    types: [opened, assigned]
  pull_request_review:
    types: [submitted]
jobs:
  claude:
    permissions:
      contents: read
      pull-requests: write
      issues: write
      id-token: write
      actions: read
    uses: unibrain1/ci/.github/workflows/claude.yml@<sha> # v1.13.0
    secrets:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
```

Keep the `permissions` block. Without it, the run can fail at startup.

### Set the secret

The Claude workflows hold no token. Your repo gives its own token:

1. Make a token: `claude setup-token`.
2. Set it in your repo:
   `gh secret set CLAUDE_CODE_OAUTH_TOKEN --repo <owner>/<repo>`.
3. Install the [Claude GitHub App](https://github.com/apps/claude) on your repo.

Only an owner, a member, or a collaborator can start a Claude run from a
comment. The workflows do not run Claude on a fork PR. See
[Who can start a Claude run](docs/ci-workflows.md#who-can-start-a-claude-run).

### Pin and update

Pin each caller to a full commit SHA, with the tag in a comment. See the
[pin rule](docs/ci-workflows.md#pin-rule) and
[how to move a pin](docs/ci-workflows.md#how-to-move-a-pin).

## Local tests and lint

Tests need bash 5 (on macOS, install it with Homebrew and put it first in
`PATH`), `jq`, and Ruby with `yaml` and `json`.

```bash
bash tests/run.sh
```

`TESTS_JOBS=N` sets the number of test files that run at the same time. Use
`TESTS_JOBS=1` to debug a failure.

Lint with shellcheck 0.12.0, the version that CI pins:

```bash
shellcheck tests/*.sh tests/*/*.sh .github/scripts/*.sh
actionlint
yamllint --strict .
npx markdownlint-cli2
.github/scripts/check-action-pins.sh
```

## License

[MIT](LICENSE)

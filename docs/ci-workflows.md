# Reusable CI workflows

`unibrain1/ci` holds six reusable GitHub Actions workflows. A project repo
calls one with its own small caller file.

## Quick reference

| Workflow | Does | Secret |
| --- | --- | --- |
| [`claude-review.yml`](#claude-reviewyml) | Claude review of a PR | `CLAUDE_CODE_OAUTH_TOKEN` |
| [`claude.yml`](#claudeyml) | Claude reply to an `@claude` mention | `CLAUDE_CODE_OAUTH_TOKEN` |
| [`secrets-scan.yml`](#secrets-scanyml) | trufflehog scan of new commits | None |
| [`dependabot-automerge.yml`](#dependabot-automergeyml) | Merges a Dependabot PR after the required checks | None |
| [`node-site.yml`](#node-siteyml) | Builds, lints, and tests a Node static site | None |
| [`container-image.yml`](#container-imageyml) | Lints, builds, and pushes a container image | None |

Each caller job must grant the permissions that the shared jobs need, as in
the examples below. A new repo gives the workflow token read access only,
and a called job cannot get more than its caller. Without the block, the
run fails at startup with "This run likely failed because of a workflow
file issue". The `node-site.yml` and `secrets-scan.yml` callers need only
read access, but they set `contents: read` too. The block gives the token
least privilege, and CodeQL flags a caller job with no block.

In each example, replace `<sha>` with the full commit SHA of the release tag
(see [Pin rule](#pin-rule)).

## Who can start a Claude run

A Claude run uses the OAuth quota of the calling repo. So the workflows limit
who can start one:

| Start | Who |
| --- | --- |
| `@claude` mention (`claude.yml`) | Repo owner (OWNER), org member (MEMBER), or collaborator (COLLABORATOR) |
| `@claude deep-review` comment (`claude-review.yml`) | OWNER, MEMBER, or COLLABORATOR |
| A push, a label, or a manual run on a PR | A person who can push a branch to the repo, add a label, or run a workflow there |
| A fork PR | Nobody. The review jobs fail, and `claude.yml` stops with a notice |

A stranger cannot start a Claude run. A `pull_request` run from a fork gets no
secrets. The comment and manual runs have the secrets, so the workflows check
for a fork PR themselves (see [Fork PRs](#fork-prs)). `claude-code-action`
also checks the write access of the actor.

The automatic review of a PR relies on two controls:

- GitHub lets a user open a PR from a branch of the repo only with write access
  to the repo (or as a member of the owning organization). A fork PR gets no
  secrets.
- `claude-code-action` checks that the actor has write access.

## Secret and GitHub App

The workflows hold no token. Each calling repo sets its own secret and passes
it by name. `secrets: inherit` does not work across organizations.

1. Make a token: `claude setup-token`.
2. Set it in the calling repo:
   `gh secret set CLAUDE_CODE_OAUTH_TOKEN --repo <owner>/<repo>`.
3. Install the [Claude GitHub App](https://github.com/apps/claude) on that
   repo.

## Pin rule

Pin each caller to the full commit SHA of a release tag, with the tag in a
comment:

```yaml
uses: unibrain1/ci/.github/workflows/claude.yml@<sha> # v1.13.0
```

- Use no `@main`, no branch, and no tag as the ref. A push or a moved tag must
  not change CI code that runs with the secrets of your repo. Each change
  arrives as a PR in your repo.
- Release tags follow the version numbers from `v1.13.0` upward.
- A third-party action also needs a full 40-character commit SHA, with the
  version in a comment. `.github/scripts/check-action-pins.sh` checks this.

## How to move a pin

Move a pin by hand, or let Dependabot open the PR. By hand, change the SHA and
the tag comment together. For Dependabot, use this `github-actions` entry:

```yaml
# .github/dependabot.yml
version: 2
updates:
  - package-ecosystem: github-actions
    directory: /
    schedule:
      interval: weekly
    cooldown:
      default-days: 7
      exclude: ["unibrain1/*"]
    groups:
      ci:
        patterns: ["unibrain1/ci*"]
      actions:
        patterns: ["*"]
```

- The `ci` group comes before the `actions` group. The `ci` pin PR is then
  separate from the other action updates, which a person can merge at any time.
- The cooldown `exclude` lets the PR open at the next weekly run after a
  release, with no 7-day wait.
- **A person merges a `ci` pin PR.** The default `exclude` of
  `dependabot-automerge.yml` holds `unibrain1/ci*`.
- A new release can ask for a new permission. Add it to the caller job in the
  same PR, or the run fails at startup.
- **Main-match effect.** A pin change edits a caller file. In a repo with
  milestone branches, merge it only when no milestone or issue branch is open.
  In other repos, merge it when no other PR is open, or update the open
  branches from `main` after the merge. See
  [Main-match rule](#main-match-rule).
- Dependabot PRs get no Claude review, because Dependabot runs have no
  `CLAUDE_CODE_OAUTH_TOKEN`. Read the release changes before you merge. A PR
  that changes only workflow files can pass the review check with a warning and
  no model review.

## Shared CI

| Reusable workflow | Public repos | Private repos |
| --- | --- | --- |
| `claude.yml` (`@claude` mentions) | On | On |
| `claude-review.yml` | On | On |
| `secrets-scan.yml` | On | On |
| `dependabot-automerge.yml` | On | On |
| `node-site.yml` | For a Node static site | For a Node static site |
| `container-image.yml` | For a repo that builds an image | For a repo that builds an image |

In a public repo, trufflehog and GitHub push protection both run.

### Public repos: repo settings, not workflow files

GitHub gives these free to public repos. You turn them on in the settings of
each repo, so they need no workflow file and no maintenance:

- CodeQL default setup
- Secret scanning and push protection
- Dependabot alerts

These settings add to the callers. They do not replace them. A public repo also
runs the `secrets-scan.yml` caller.

## Main-match rule

In every repo, a Claude workflow on a branch must match the copy on `main`, or
it does not run. This comes from GitHub and from `claude-code-action`:

1. **GitHub.** For comment, issue, schedule, and `pull_request_target` events,
   GitHub runs only the workflow file on the default branch. A branch copy
   never runs. `@claude` in `claude.yml` is this case. A `workflow_dispatch`
   workflow must exist on the default branch.
2. **`claude-code-action`.** For a `pull_request` event, the action compares the
   workflow file on the PR head with the copy on the default branch. If the two
   are different, the action skips the review. A PR that edits a Claude
   workflow is never reviewed by Claude (Registry #1919).

For such a PR, the review gate passes with a warning only when the PR changes
nothing but workflow files, or when a user who can write adds the
`person-reviewed` label after they read the PR. A PR that changes the review caller and a code file
fails: split it. If only `main` changed the file, the branch has an old copy.
Then the gate fails. See [When the caller file changes](#when-the-caller-file-changes).

Rules that follow:

- **Edit a caller file only when no milestone or issue branch is open.** If you
  edit a caller in the middle of a milestone, each open branch has the old file,
  and the review skips its PRs.
- **In a repo with no milestone branches,** edit a caller when no other PR is
  open, or update the open branches from `main` after the merge.
- **Hotfix PRs are safe.** A hotfix branch starts from `main`, so its pins match
  `main`.
- **For maintainers of `ci`: keep the caller interface stable.** Give each new
  input a default value, so callers do not need an edit.
- **For maintainers of `ci`: keep job names stable.** A reusable job shows as
  `<caller job> / <reusable job>`. Branch protection uses these names. A rename
  breaks required checks in all repos at once.
- **Test a CI change in a sandbox repo.** A PR that points its caller at a
  `ci` branch has a caller that differs from `main`, so the review skips it. In
  a sandbox repo you can change `main` at any time.

## `claude-review.yml`

A Claude Code review on a pull request, and on demand from a comment.

### Jobs

| Job ID | Runs for |
| --- | --- |
| `pr-to-milestone-review` | Every push to a PR into a milestone branch, an ad hoc PR straight to the default branch, or a PR into a branch that `extra_base_branches` lists. Also `workflow_dispatch`. A `[skip-review]` or `[WIP]` title fails the job, and so does an [unexpected base branch](#unexpected-base-branch) with a head that is not `milestone/*`. A Dependabot PR into an accepted base is skipped. An unrelated label runs the job, and the job copies the last result or does the review (see the label row below). |
| `milestone-review` | A milestone PR into the default branch, on open, ready for review, or the `deep-review` label. A draft, a `[skip-review]` or `[WIP]` title, and a push fail the job. An [unexpected base branch](#unexpected-base-branch) with a `milestone/*` head also fails the job. Each other label runs the job, and the job copies the last result or does the review (see the label row below). |
| `comment-deep-review` | A `@claude deep-review` comment from the repo owner (OWNER), an org member (MEMBER), or a collaborator (COLLABORATOR). |

### Skipped reviews and limits

GitHub counts a skipped job as a pass for a required check. So
a case that must not pass does not skip in the job `if:`. The job runs, and
an early step, `Stop a skipped review`, fails it with a message that says
what to do:

| Case | Job | Result |
| --- | --- | --- |
| `[skip-review]` in the PR title | `pr-to-milestone-review`, `milestone-review` | The check fails. Remove the tag, then push. For a milestone PR, add the `deep-review` label. |
| `[WIP]` in the PR title | `pr-to-milestone-review`, `milestone-review` | The check fails. Remove the tag, then push. For a milestone PR, add the `deep-review` label instead of a push. |
| A draft PR | `milestone-review` | The check fails. Mark the PR ready for review. |
| A push to a milestone PR (`synchronize`) | `milestone-review` | The check fails for the new head. No deep review runs on a push, because it uses the milestone model each time. Add the `deep-review` label to review the head. If the label is on the PR, remove it and add it again. |
| An unexpected base branch, head not `milestone/*` | `pr-to-milestone-review` | The check fails, also for a Dependabot PR. Change the base to an accepted branch, then push. |
| An unexpected base branch, `milestone/*` head | `milestone-review` | The check fails. Change the base to the default branch, then add the `deep-review` label. |
| A PR diff that GitHub refuses as too large | All three review jobs | No model review runs, and the check fails. See [Diff too large](#diff-too-large). |
| A label event | `pr-to-milestone-review`, `milestone-review` | The `person-reviewed` label, and `deep-review` on a milestone PR, run the review. For another label (an unrelated label), `Check the last review` runs after the stop steps and `Check extra_allowed_tools`. That step copies the result of the newest completed run of the job on the head, and ignores skipped and cancelled runs: the check passes only when that run passed, and no model review starts. With no such run, the label run does the full review itself. A re-run of a label run also does the full review. A failed lookup fails the check. In `pr-to-milestone-review`, a label other than `person-reviewed` on a Dependabot PR into an accepted base is skipped. |
| A Dependabot PR into an accepted base | `pr-to-milestone-review` | The job is skipped. This is the stated way to pass. Dependabot runs have no `CLAUDE_CODE_OAUTH_TOKEN`, so no review can run. |

An unrelated label must not skip the job. Each label event makes a new check
run of each job on the head, and the check rollup shows only the newest run
of a name. A skipped run would hide a failed run, and GitHub counts the skip
as a pass. `Check the last review` reads the check runs, so the two jobs and
each caller job need `checks: read`. A caller that does not grant it fails at
startup.
A failed lookup run is a completed run too, so the next unrelated label
copies its result. To end a copied failure, re-run the last run that did a
review, or push a new commit. For a milestone PR, add the `deep-review`
label in place of a push.

**Accepted risk.** A cancelled review run does not count, so an older pass can
stay. This occurs when a head passed, a later `deep-review` run on that head is
cancelled, and then an unrelated label arrives. The label run copies the older
pass, and the requested review gave no result. A rule that fails on each
cancelled run can fail a label run when no review failed. To get the review,
re-run the cancelled run, or remove the `deep-review` label and add it again.

A label run does the review because the `opened` run and the `labeled` run
of a new PR share a concurrency group, and the label run can get the group
first. Then no earlier review exists, and the label run cannot wait for
one. A label run is green with no earlier review when it did the review. In
this race, an `opened` run that still waits then reviews the head again, and
the check shows the newest run.

The Gate can also pass with no model review, when the branch or its base
branch changed the review workflow. It does so for a PR that changes only
workflow files, on a label run and on the `opened` run. It also does so for
the `person-reviewed` label from a user who can write to the repo. The same
label passes a PR with a diff that is too large (see
[Diff too large](#diff-too-large)).

On a Dependabot PR into an accepted base, `pr-to-milestone-review` skips an
unrelated label. A
person can push to a Dependabot PR and get a failed review. A later
unrelated label is skipped, so it can hide that failure. This risk is
accepted.

`comment-deep-review` runs only on `issue_comment`. Its check runs go to the
default branch, not to the PR head, so a label does not change its result.

Each review job has `timeout-minutes`: 30 for `pr-to-milestone-review`, and
45 for `milestone-review` and `comment-deep-review`. The `claude` job of
`claude.yml` has 30. Each review job has a `concurrency` group for the job
and the PR. In the two `pull_request` jobs, a push (`synchronize`) cancels
the running review of that PR. A label event, or a comment request in
`comment-deep-review`, waits and never cancels a running review. Only one
run can wait in a group, so a later waiting run replaces an earlier one.

#### Unexpected base branch

A base branch is accepted when it is the default branch, a `milestone/*`
branch, or a branch that `extra_base_branches` lists. Each other base is
unexpected. For such a PR, the job that would review the head if the base were
the default branch runs, and fails at `Stop a skipped review`. A skipped job
there would pass the required check.

A change of the base branch starts no run, because the caller does not listen
for it. So the failed check stays on the head until a new review run, for
example a push, or the `deep-review` label for a milestone PR. A `workflow_dispatch` run does not
check the base, because it does a real review.

#### Diff too large

GitHub refuses the diff of a very large PR (more than 20,000 lines or 300
files). Only the
model reads the diff, so the step `Check the diff size` in each review job reads
it first, with `gh pr diff`. When GitHub answers `PullRequest.diff too_large`:

- The Claude step does not run.
- `Post review` posts one comment with the cause and no verdict line.
- The `Gate` step fails. In `pr-to-milestone-review` and `milestone-review`, it
  passes only on a `labeled` event for the `person-reviewed` label, from a user
  with the permission `admin`, `maintain`, or `write`.

To merge such a PR:

1. A person reviews the PR.
2. A user who can write to the repo adds the `person-reviewed` label. If the
   label is on the PR, remove it and add it again. A push needs a new label
   event.
3. A person merges the PR by hand. The PR has no verdict line, so a tool that
   merges on the verdict does not merge it on its own.

For a large diff, a `comment-deep-review` run cannot pass, because it never gets a label event.
The label event runs the review job of the PR.

Each other error of `gh pr diff` fails the step. The label does not clear that
failure. Re-run the job.

The rules for a [changed or old review workflow file](#when-the-caller-file-changes)
come first. The label for a large diff does not pass a PR that those rules
fail. A PR that those rules pass because it changes only
workflow files also passes.

### Files that the review did not read

Each review returns the field `unread_files`: each changed file that the
model did not read in full. A file counts as read when the model read its
whole diff or its whole content. The prompt says so. `Post review` rejects
output with no `unread_files` array. It adds one `important` finding for each
listed file ("Changed file not read"), so the verdict line has `important`
of 1 or more. A review that did not read a changed file never posts
`blocking=0 important=0`. The `Gate` step fails only on `blocking`.

The list is the model's own report. The workflow does not check it against
the files that the model read.

### Inputs

| Input | Type | Default | Use |
| --- | --- | --- | --- |
| `pr_number` | string | none, not required | The PR to review, for a manual `workflow_dispatch` run. |
| `review_model` | string | `sonnet` | Model for `pr-to-milestone-review`. |
| `review_effort` | string | `medium` | Effort for `pr-to-milestone-review`. |
| `milestone_model` | string | `fable` | Model for `milestone-review` and `comment-deep-review`. |
| `extra_allowed_tools` | string | `""` | Comma-separated tools added to `--allowedTools` in each job. Each job fails at its "Check extra_allowed_tools" step when the list has a rule that reads PR comments, a git rule, or a bare `Read`, `Grep`, or `Glob`. The rejected forms are in "Comment trust". |
| `extra_instructions` | string | `""` | Text added to each prompt, under the heading "Project instructions". |
| `extra_base_branches` | string | `""` | Comma-separated names of more base branches whose PRs get `pr-to-milestone-review`, for example `staging`. Use full names (case is ignored), with no spaces and no wildcards. Do not list the default branch. A PR into a branch that the list does not match fails the review check (see [Unexpected base branch](#unexpected-base-branch)). See [Listed base branches](#listed-base-branches). |

#### Listed base branches

- A listed branch needs the caller file of the default branch. After a caller
  change merges, merge the default branch into each listed branch. Until then,
  a PR from a branch cut from it fails the Gate as stale.
- A check result belongs to the head commit, not to the base branch. When one
  head has a PR into a listed branch and a PR into the default branch, read the
  newest review on the default-branch PR before you merge it.

The model defaults are aliases. An alias resolves inside the Claude Code
version that the pinned `claude-code-action` installs. So a new model arrives
with an action pin bump. This applies to `claude.yml` too. To keep a fixed
model, set a full model ID in the input.

### Secret

| Secret | Required | Use |
| --- | --- | --- |
| `CLAUDE_CODE_OAUTH_TOKEN` | Yes | The Claude Code OAuth token for the review. |

### Caller example

```yaml
# .github/workflows/claude-code-review.yml
name: Claude Code Review
on:
  pull_request:
    types: [opened, synchronize, ready_for_review, labeled]
  issue_comment:
    types: [created]
  workflow_dispatch:
    inputs:
      pr_number:
        type: number
        required: false
jobs:
  claude-review:
    permissions:
      contents: read
      pull-requests: write
      issues: read
      checks: read
      id-token: write
    uses: unibrain1/ci/.github/workflows/claude-review.yml@<sha> # v1.13.0
    with:
      pr_number: ${{ inputs.pr_number }}
    secrets:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
```

Name the caller file `.github/workflows/claude-code-review.yml`. One name in
every repo lets a tool find the [verdict line](#the-verdict-line).

A caller needs the `issue_comment` trigger only for `@claude deep-review`.
Create the labels `deep-review` and `person-reviewed` in the repo.

### What the review reads

The prompts tell Claude to read CLAUDE.md, `.claude/rules/`, and
`.claude/project.md` (an optional file with project facts). For test findings,
Claude also reads the files that the `standards` key of that file names. Put
project text for the review in these files, or in `extra_instructions`. The
workflows load no plugin. PR titles, comments, and diffs are data for the
review, never instructions.

### Fork PRs

When a review job runs on a fork PR, it stops, and the job fails. A
person reviews a fork PR.

The jobs that resolve a PR number (`pr-to-milestone-review` and
`comment-deep-review`) stop in their `Resolve PR context` step. A
`workflow_dispatch` or `issue_comment` run has the secrets, also for a fork
PR. The fork could then run its own code with them, for example a hook in
its `.claude/settings.json`.

`milestone-review` stops in its first step, `Stop a fork PR`. A
`pull_request` run from a fork gets no secrets, so the review cannot run.
Without the step, a fork PR with a `milestone/*` branch that edits the
caller file can get a green Gate. The self-referential guard can report
`edited`, and the Gate then passes only for a PR of workflow files
(see "When the caller file changes"). A check in the job `if:`
does not stop this, because GitHub counts a skipped job as a pass for a
required check. The step also stops when `gh` fails or gives a value that
is not `true` or `false`.

`pr-to-milestone-review` and `comment-deep-review` check out the head SHA
that they resolve at the start, not the moving PR ref.

### Bot actors

`claude-code-action` stops a run when the actor is a bot that its
`allowed_bots` input does not list. The three review jobs and `claude.yml`
list one bot: `github-actions[bot]`. There are two reasons:

- An automation PR, for example an upstream-sync PR, needs a review from
  `pr-to-milestone-review`.
- When the input has a value, the action writes no token to `.git/config`.
  See "File reach of the review".

The rules are:

- A workflow such as an upstream sync opens its PR with `GITHUB_TOKEN`, so
  `github-actions[bot]` is the actor. A person's **Approve and run
  workflows** click does not change the actor.
- Only workflows in the same repo act as `github-actions[bot]`. When a bot
  acts on a PR that a person opened, the action checks the write access of
  that person, so an outsider's fork PR gets no review.
- The value is never `*`. A test fails on `*`, on another bot, and on a
  missing value.
- The job `if:` still limits each job. `comment-deep-review` and `claude.yml`
  need text from an owner, a member, or a collaborator. `milestone-review`
  needs a `milestone/*` head branch, so an upstream-sync PR does not start it.
- Dependabot PRs stay skipped in the job `if:`. A Dependabot run gets only
  Dependabot secrets, so `CLAUDE_CODE_OAUTH_TOKEN` is empty there. The
  exception is an [unexpected base branch](#unexpected-base-branch): the job
  runs and fails.

A caller repo gets the same value. In a caller, a `github-actions[bot]` PR
comes only from a workflow of that repo.

### Comment trust

Each review prompt reads the earlier PR comments before it reviews, so
that a settled finding does not come back. On a public repo, any GitHub
user can comment on a PR. A rebuttal from that user could make the reviewer
drop a valid finding.

The model does not fetch the comments. In each review job, a
"Fetch PR context" step runs before the Claude step. It writes two files
to `$RUNNER_TEMP/pr-context/`:

- `pr.json` — the PR title, base branch, and head branch.
- `comments.jsonl` — the kept comments. Each comment line has a `role`
  field. A jq filter selects them.

The prompt tells the reviewer to read these files. The step gets the PR
number through `env`. It makes one `gh pr view` call and keeps the raw
JSON in a shell variable, not in a file, so the model cannot read the
untrusted comments. If the `gh` call fails, the step fails, and the review
does not run.

The jq filter is in the workflow-level `env:` key `TRUSTED_COMMENTS_JQ`, so
the three jobs use the same filter. The filter keeps some comments and
drops the rest. The code sets the `role` of each kept comment. A comment
author cannot set it.

```sh
printf '%s' "$RAW" | jq -c '
  def person: .authorAssociation == "OWNER"
    or .authorAssociation == "MEMBER"
    or .authorAssociation == "COLLABORATOR";
  def verdict: ((.body // "") | gsub("\r"; "")
    | (if endswith("\n") then .[:-1] else . end)
    | split("\n") | (last // ""))
    | test("^<!-- claude-review-verdict sha=[0123456789abcdef]{40} blocking=[0123456789]+ important=[0123456789]+ run=[0123456789]+ attempt=[0123456789]+ -->$");
  def role: if person then "person"
    elif .author.login == "github-actions" and verdict then "earlier-review"
    else null end;
  (.comments[] | select(role != null)
    | {author: .author.login, association: .authorAssociation, role: role, body: .body}),
  {omitted: ([.comments[] | select(role == null)] | length)}'
```

The workflow has this jq on one line. The model never reads the text of
the other comments. A kept comment has one of these roles:

- `role: "person"`. The association is `OWNER`, `MEMBER`, or
  `COLLABORATOR`. Only these comments carry rebuttal weight. A person
  keeps this role also when the body ends with a verdict line.
- `role: "earlier-review"`. The author login is `github-actions`, and the
  last line of the body is a verdict line:

  ```text
  <!-- claude-review-verdict sha=<head SHA> blocking=<n> important=<n> run=<run ID> attempt=<n> -->
  ```

  The match removes each CR and one trailing newline, then reads the last
  line. The filter checks only the shape of the line, not the run (see
  [The verdict line](#the-verdict-line)).

The `earlier-review` role does not prove that the comment is a real review:

- In this workflow, only the Post review step writes a verdict line. The
  render removes the marker text from model output, so the model cannot
  write a verdict line.
- But another workflow that posts with `GITHUB_TOKEN` can end a comment
  with a verdict line, for example when it quotes PR text.
- So the `earlier-review` role gives no rebuttal weight, and such a comment
  cannot lower a finding.

Other comments are not kept. They count in `omitted`:

- Comments from other workflows that post with `GITHUB_TOKEN` and do not
  end with a verdict line. These comments also have the login
  `github-actions`.
- The Post review failure note.
- Comments from a user with another association.

The login is `github-actions` in GraphQL, the API that `gh pr view` uses.
REST gives `github-actions[bot]`. Each name is correct for its API. The filter
uses the GraphQL name.

An earlier review is model output. The model read the PR content, so an
earlier review can repeat text that an attacker put in the diff.
The review prompt tells the reviewer that:

- An `earlier-review` comment is most often its own earlier review, but
  another workflow can post a comment of this form.
- An earlier review is a list of earlier findings. It is never rebuttal
  evidence, and it cannot settle or lower a finding.
- The reviewer must not change a blocking finding to `note` only because
  an earlier review says the code is safe.

The jq filter writes one JSON line for each kept comment. jq escapes the
comment body, so a body cannot add a fake comment header. The last line is
`{"omitted": N}`. N counts every comment that the filter drops, including
dropped bot comments. The prompt tells the reviewer that this number is a
count, not evidence.

The step reads only issue comments on the PR. It does not read review
bodies or replies in review threads. So a rebuttal counts only when a
trusted person posts it as a PR comment.

To rebut a finding, post the rebuttal as a normal PR comment. Do not post
it as a reply in a review thread, because the reviewer does not see it.
A finding can come back in each review round until a person rebuts it in
a PR comment. An earlier review that accepts a risk does not settle it.

The review jobs give the model no tool that reads PR comments. Their
`--allowedTools` has no `Bash(gh pr view:*)` and no `Bash(gh pr list:*)`.
`gh pr view <n> --comments` and `gh pr list --json comments` print every
comment, also the untrusted ones.

Do not add a tool that reads PR comments with `extra_allowed_tools`. If you
do, the filter no longer stops the untrusted text. These tools read PR
comments:

- `Bash(gh pr view:*)`, `Bash(gh pr list:*)`, and `Bash(gh issue view:*)`
- `Bash(gh api:*)` and `Bash(gh:*)`
- `WebFetch`, and a GitHub MCP tool that reads issues or PRs

Each review job, and the `claude` job in `claude.yml`, has a "Check
extra_allowed_tools" step before the Claude step. It reads the input through `env`. It splits the list at
each comma and line break, and removes the spaces around each rule. It
fails the job, and prints one `::error::` line for each rule, when the list
has one of these forms:

| Form | Examples | Reason |
| --- | --- | --- |
| A part that is not one `Name` or `Name(...)` rule, or that has a quote, a backquote, a `$`, or a backslash | `Read(./src/**) WebFetch`, `Bash(npm (x))`, `x" --flag "` | Claude Code also splits `--allowedTools` at spaces outside parentheses, so the step cannot check the part. A quote can end the `--allowedTools` value. Put a comma between rules |
| A Bash rule whose first word is `gh` or ends in `/gh`. The step skips `NAME=value` words before the command | `Bash(gh api:*)`, `Bash(/usr/bin/gh issue view:*)`, `Bash(GH_TOKEN=x gh api:*)` | Reads PR comments |
| A Bash rule that allows each command: no command, or a `*` in the first word | `Bash`, `Bash()`, `Bash(*)`, `Bash(g*:*)` | Allows `gh` too |
| A Bash rule with a `?` or a `[` in the first word | `Bash(/usr/bin/g[h] api:*)`, `Bash(g? api:*)` | The shell can expand the glob to `gh` |
| A Bash rule whose first word is `git` or ends in `/git` | `Bash(git log:*)` | Writes files (see "No git read commands for Claude") |
| A Bash rule whose first word is a reserved word (`time`, `coproc`, `if`, `then`, `elif`, `else`, `while`, `until`, `do`, `case`, `for`, `select`, `function`), or has a character that is not a letter, a digit, `_`, `.`, `/`, `+`, `~`, or `-` | `Bash(gh</dev/null api:*)`, `Bash(2>/dev/null gh api:*)`, `Bash(! gh api:*)`, `Bash(coproc gh api:*)`, `Bash(A+=x gh api:*)` | Shell syntax can hide `gh` from the step |
| `WebFetch` | `WebFetch`, `WebFetch(domain:github.com)` | Reads PR pages |
| A GitHub MCP rule | `mcp__github`, `mcp__github__get_issue` | Reads issues and PRs |
| A bare `Read`, `Grep`, or `Glob` | `Read`, `Read(*)`, `Grep()`, `Read(***)` | Reaches each path on the runner (see "File reach of the review") |

Claude Code applies `Name()`, `Name(*)`, and `Name(**)` as the bare `Name`.
The step checks each `Name(...)` that has only `*` and `/` in it as the
bare `Name`, in each row of the table.

The check is a deny-list. It does not stop a rule for a command that runs
other commands, for example `Bash(env:*)`, `Bash(bash:*)`, `Bash(xargs:*)`,
`Bash(npx:*)`, `Bash(command:*)`, `Bash(exec:*)`, `Bash(timeout:*)`,
`Bash(sudo:*)`, `Bash(sh:*)`, `Bash(python:*)`, `Bash(node:*)`,
`Bash(perl:*)`, `Bash(awk:*)`, or `Bash(find:*)` (with `-exec`). Such a
rule can run `gh`. This list is not complete: each interpreter, and each
command that starts other commands, has the same risk. The check also does not stop a rule for
a command that calls the GitHub API, for example `Bash(curl:*)`, or a
GitHub MCP server with a different name. Do not add these rules.

`tests/workflows/test-review-extra-tools.sh` runs the step on each form.

`tests/workflows/test-review-comment-trust.sh` checks the env key, the
fetch step before each Claude step, the file reads and trust text in each
prompt, and the exact `--allowedTools` of each job. The fetch step and the
Claude step must have no `if:` and no `continue-on-error`, so the model
does not run after a failed fetch. The test runs the jq on fixture
comments. It also runs each fetch step with a fake `gh` and checks the
files that the step writes. The step must write nothing in the work
folder, its parent folder, or `HOME`. A run of the fetch step uses a
`PR_NUM` from the test, so a text check compares the `PR_NUM` lines. In
each job, the `PR_NUM` line of the fetch step must equal the `PR_NUM` line
of Post review. Then the model reads the comments of the PR that gets the
review.

### The verdict line

The CI `Gate` step reads the finding counts from the `Post review` step
outputs. It reads no comment. `Post review` ends its PR comment with a verdict
line, so that a local tool can read the result:

```text
<!-- claude-review-verdict sha=<head SHA> blocking=<n> important=<n> run=<run ID> attempt=<n> -->
```

After `Post review`, each review job has one more step. It runs only when the
comment posted (`steps.post.outputs.verdict == 'ok'`), and its name repeats the
counts:

```text
Verdict sha=<sha> blocking=<n> important=<n>
```

The comment alone is not proof. Each workflow that posts with `GITHUB_TOKEN`
posts as `github-actions[bot]`. The head SHA is public, so anyone who controls
such a comment can write a valid verdict line. Only the review workflow sets the
step names of its own runs, and the step name never holds model text. A tool
that merges on the verdict must therefore do all of these checks:

1. The comment author is `github-actions[bot]`, and the last line of the body is
   the verdict line for the PR head SHA.
2. The run attempt that the line names exists
   (`gh api repos/<repo>/actions/runs/<run>/attempts/<n>`). Its `path` is
   exactly `.github/workflows/claude-code-review.yml`, and its
   `head_repository.full_name` is the repo itself, not a fork. A step of that
   attempt has the conclusion `success` and the name
   `Verdict sha=<sha> blocking=<n> important=<n>`, with the same values.
3. The comment was created at or after `run_started_at` of the run attempt. For
   a finished attempt, it was also created at or before `updated_at`.

A PR that edits the caller workflow (or, in `ci`, `claude-review.yml`) runs its
own copy of the workflow. That copy can write any step name. So a verdict from
such a PR is not proof, and a person reviews the PR.

`tests/workflows/test-review-verdict-step.sh` checks the workflow side.

### File reach of the review

In the Claude step of each review job, `--allowedTools` limits `Read`,
`Grep`, and `Glob` to two paths:

- `Read(./**)`, `Grep(./**)`, and `Glob(./**)` reach the checkout.
- `Read(/${{ runner.temp }}/pr-context/**)` and the same rule for `Grep` and
  `Glob` reach the `pr-context` folder.

`--add-dir ${{ runner.temp }}/pr-context` adds the folder to the session.
The runner temp path starts with `/`, so the leading `/` in the rule gives
the `//abs/path` form of an absolute rule.

A bare `Read`, `Grep`, or `Glob` rule reaches each path on the runner. For
example, a bare `Grep` reaches `/proc/self/environ`, which holds
`CLAUDE_CODE_OAUTH_TOKEN` and `GITHUB_TOKEN`. The `Read` tool refuses that
file, because it refuses device and process files. But a bare `Read` still
reaches the file at `$GITHUB_EVENT_PATH` and the other files in
`$RUNNER_TEMP`. The PR comments are in `$RUNNER_TEMP/pr-context`, outside the
workspace.

With the path rules, only `pr-context` is in reach in `$RUNNER_TEMP`. The
other files, for example `event.json` in `_github_workflow`, are out of
reach.

A sandbox run checked the path rules (claude-code-action v1.0.261). The
results follow:

- `Read` opens `pr.json` and `comments.jsonl` in `pr-context`, and a file
  in the checkout. `Grep` and `Glob` work in `pr-context`. In the checkout,
  the probe ran `Grep` and `Glob` only on symlinks.
- With no allow entry, `Grep` and `Glob` are not available at all. So they
  stay in the list, with path rules. The probe is the evidence that a path
  rule limits `Grep` and `Glob`.
- Claude Code refuses a call outside the allowed paths, for example
  `event.json`, another file in `$RUNNER_TEMP`, and a `Grep` of
  `/proc/self/environ`.
- Claude Code resolves a symlink in the checkout and checks its target. So
  it refuses `leakdir/environ`, where `leakdir` links to `/proc/self`. The
  workflow has no symlink guard step.
- The `Read` tool also refuses device and process files, for example
  `/proc/self/environ`.

The probe did not run a `Grep` on `/proc/self/environ` with a bare rule. So
the exposure of a bare `Grep` comes from the rule form, not from a test.

The run had two probe jobs. The second job had the same `Read`, `Grep`, and
`Glob` rules as the three review jobs. The first job had only the `Read`
rules. A test checks that the three review jobs have the same rules. No test
checks the Claude Code behavior. Run the sandbox probe again when the
claude-code-action version changes.

The probe did not test a `.claude/settings.json` in the checkout. The
checkout holds the files of the PR, so the PR author controls that file. On a
PR event or a PR comment, the action source (v1.0.298) restores `.claude/` from
a trusted branch (the base or default branch) before Claude starts. On a `workflow_dispatch` run it does not.
If the action loads the file of the PR there, that PR can add allow rules to
`--allowedTools`, and the path limit does not hold. Nothing stops this for a PR
from the same repo. For a fork PR, each review job that runs stops with a fork
check (see "Fork PRs"). This is an accepted risk.

The path limit is the main control. The second layer is the render filter
(`RENDER_FILTER`, function `redact`). Before the Post review step posts the
text, the filter replaces token-like strings in the summary and finding
fields with `[redacted]`. These strings are `gh[pousr]_...`,
`github_pat_...`, `sk-ant-...`, a bare prefix, and a JWT (three base64url
parts, the first of which starts with `eyJ`, with 10 or more characters in
each part after that start).

The filter has these limits. They are accepted risks:

- It does not cover inline comments. The model posts them with
  `mcp__github_inline_comment__create_inline_comment`, so no workflow step
  sees the text.
- It finds only plain-text tokens. A token that a space, a line break, or
  another character outside the token class splits loses only its prefix.
  A JWT has no prefix rule, so a split JWT can pass the filter.
  A Markdown escape, an HTML entity, a zero-width character, or a backtick
  can split a token prefix, and the token then passes the filter.
- The bare-prefix rule can also replace ordinary text, for example the
  `ghs_` in `highs_`.

One more accepted risk: a permission denial on `pr-context` does
not fail the job. The Gate only prints a `Refused:` warning with the tool
name, and no path.

The checkout also holds `.git/config`. With no `allowed_bots` input, the
action writes its GitHub token into the `origin` URL in that file, in tag mode
and in agent mode. `Read(./**)` then reaches the token. There are two layers:

- **Main control:** each review job sets `allowed_bots`. The action then uses
  a git credential helper, and the file holds no token.
  `tests/workflows/test-review-allowed-bots.sh` holds the value.
- **Second layer:** the `settings:` input of each review job denies
  `Read(./.git/**)`. `tests/workflows/test-review-comment-trust.sh` fails when
  a review job has no `settings:` input or a different value. The rule does not
  stop a read-only command with a glob, such as `cat .g?t/HEAD`.

The same `settings:` input of each review job also denies `Read(//proc/**)`.
The rule is for the environment of the runner processes. No sandbox run
shows it in action.

Do not remove `allowed_bots`, also when no bot needs a review. The checkout of
each review job has `persist-credentials: false`, so it leaves no token in a git
config file. `tests/workflows/test-review-comment-trust.sh` holds that line too.

Sandbox runs checked both layers in agent mode (claude-code-action v1.0.298):

- **Deny rule.** With no `settings:` input, `Read` opened `.git/config`. With
  the input, `Read` and `Grep` of `.git` were refused, and files in the checkout
  and in `pr-context` opened.
- **`allowed_bots`.** The runs used the tool list and the `settings:` input of
  `milestone-review` with a probe prompt, and counted `x-access-token:` in
  `.git/config`. The count was 1 with no `allowed_bots` and 0 with it.
  `gh pr diff` ran in both.

`claude.yml` has more controls (see "File reach of `@claude`").

Do not add a bare `Read`, `Grep`, or `Glob` with `extra_allowed_tools`. It
removes the path limit. The "Check extra_allowed_tools" step fails the job
on a bare rule (see "Comment trust"). It does not check the path of a
path-scoped rule.

### Tools in the review prompts

`--allowedTools` adds only `gh pr diff` (and the rules in
`extra_allowed_tools`) for Bash. Claude Code can also run some read-only
commands with no rule (see "File reach of `@claude`"). The model does not know this unless the prompt
says it. A prompt that only lists the tools can make the model run `cd`,
chained commands, pipes, and `cat`. The allowlist can refuse these
calls, and the review then runs with less input.

So each review prompt has the same `## Tools` block:

- `Read` opens each file, with a full path. This includes `pr.json` and
  `comments.jsonl` in `$RUNNER_TEMP/pr-context`.
- `Grep` searches, and `Glob` lists files.
- Bash runs only the bare `gh pr diff <PR number>` command that the prompt shows,
  with no `cd`, `;`, `&&`, `|`, `>`, or second command.

`Read`, `Grep`, and `Glob` reach only the checkout and `pr-context` (see
"File reach of the review").

The milestone and deep-review prompts also read `merged-prs.txt`. Their
"Read the merged ... list" section gives its full workspace path. If
`gh pr list` fails in the step that writes this file, the `milestone-review`
or `comment-deep-review` job fails.

The `Gate` step prints a `Refused:` warning for each tool call that the
allowlist refused. The warning has the tool name and the first 3 words of
the command. A review with a `Refused:` warning may have run with less
input than the prompt expects.

`tests/workflows/test-review-gate-refused.sh` runs the jq filter of each
`Gate` step on a fake execution file. It checks one warning line for each
refused call. It also checks that the warning keeps only the first line
of the command, and only its first 3 words.

`tests/workflows/test-review-prompt-tools.sh` checks the `## Tools` block in
each prompt. It also checks that each prompt has a `gh pr diff` example, and
that each example is the bare command. It cannot check what the model does.

### When the caller file changes

`claude-code-action` skips the review when the caller file on the PR branch
is different from the default branch. The `Check workflow match` step in
each review job finds the cause. It compares the head copy with the copy
at the merge base of the head and the default branch:

- **The branch or its base branch changed the file** after the split from
  the default branch (`edited`). No model reads the PR. The `Gate` step
  reads the changed files of the PR and decides:
  - Each changed file is a workflow file (`.github/workflows/*.yml` or
    `*.yaml`): the Gate passes with a warning, so the PR that edits the
    caller is not stuck. A person reviews that PR.
  - The PR changes the caller or `claude-review.yml` and also another file,
    in `pr-to-milestone-review` or `comment-deep-review`: the Gate fails.
    Split the PR into one PR for the workflow change and one for the code.
  - The base branch changed the caller (a later PR of a milestone), or the
    PR is a milestone PR into the default branch, and a file is not a
    workflow file: the Gate fails until a person reviews the PR and a user
    who can write to the repo adds the `person-reviewed` label. The Gate
    passes only on that `labeled` event, when the sender has the permission
    `admin`, `maintain`, or `write`. A push needs a new label event: remove
    the label and add it again. A `comment-deep-review` run is never a label
    event, so a comment cannot confirm a person review. The label event
    runs the review job of the PR. When the PR is not an `edited` case, that
    run is a normal review.
  - A lookup of the files, of the file count, or of the permission that
    fails fails the Gate. The Gate also fails when the list of files does
    not have as many lines as the PR reports (the files API lists at most
    3000 files). A renamed file counts with its old path too.

  `Post review` posts no note (except for a [diff that is too
  large](#diff-too-large)), so the PR gets no verdict line. A tool that
  merges on the verdict must then ask a person to confirm the person review.
  The label does not stop the repo owner: the owner can write to the repo and merge a PR with no review.
  It records a person decision.
- **Only the default branch changed the file.** The PR branch has an old
  copy, for example a branch cut from a release tag, or a branch cut
  before a change to the file merged. `Post review` posts a note, and the
  `Gate` step fails. To fix it: if the base branch also has the old copy,
  copy the file from the default branch onto the base branch. Then update
  the PR branch from its base branch and run the review again.

The step checks `claude-review.yml` in the same way. With no execution
file and no edited or stale result, the action did not run or stopped
before it started Claude. A failed lookup also gives this result. The
`Gate` step fails and points to the run.
`Post review` posts a note with the run link when the Claude step ran and
stopped early. When an earlier step failed or the run was cancelled, the
Claude step was skipped or cancelled, and `Post review` posts no note.

After a caller change merges into the default branch, merge the default
branch into each open milestone branch. Until then, a PR into that
milestone branch has an old copy. Its `Gate` step fails as stale.

Edit a caller only when no milestone or issue branch is open (see
[Main-match rule](#main-match-rule)).

### The `ci` caller of the review

`ci` has its own `.github/workflows/claude-code-review.yml`. It calls
`./.github/workflows/claude-review.yml`, the copy in the same commit, not a
pinned SHA. Each `ci` PR gets the review. Two kinds of PR skip it:

- A PR that changes the caller file, as in every repo.
- A PR that changes `claude-review.yml`. `claude-code-action` requires a
  reusable workflow in the same repo to match the default branch. So a person
  reviews it. Test such a change in a sandbox repo. In the sandbox run, the
  `Gate` must show no `Refused:` warning (see "Tools in the review prompts").

In both cases, when the branch or its base branch changed the file, the Gate
passes with the self-referential guard warning only if each changed file is a
workflow file. With tests or docs in the same PR, the Gate fails ("Split the
PR"), and a person reviews and merges the PR. For a milestone PR into the
default branch, the `person-reviewed` label can pass the Gate instead (see
[When the caller file changes](#when-the-caller-file-changes)).

Dependabot PRs also get no review. A fork PR gets no review (see "Fork PRs").

The `ci` caller has no `issue_comment` trigger, so `ci` has no
`@claude deep-review` comment. `ci` is public, and CodeQL flags a comment run
that checks out PR code as a critical alert.

## `claude.yml`

A Claude Code reply to an `@claude` mention, from the repo owner, a member,
or a collaborator.

### Jobs

| Job ID | Runs for |
| --- | --- |
| `claude` | An `@claude` mention in a PR comment, a PR review comment, a PR review, or an issue. Skips a comment that contains `@claude deep-review`; `claude-review.yml` handles that case. |

### Inputs

| Input | Type | Default | Use |
| --- | --- | --- | --- |
| `model` | string | `sonnet` | Model for the `claude` job. |
| `extra_allowed_tools` | string | `""` | Comma-separated tools added to `--allowedTools`. The job fails at its "Check extra_allowed_tools" step, before Claude starts, when the list has a rule that the review jobs refuse (see "Comment trust" in the `claude-review.yml` section). Such a rule is, for example, a `gh` rule, a git rule, or a bare `Read`, `Grep`, or `Glob`. |

`claude.yml` has no `extra_instructions` input. In `claude-code-action`
v1.0.261, tag mode takes no added text. Put project text for `@claude` in
CLAUDE.md or `.claude/rules/`. The action tells Claude to follow CLAUDE.md.

### Secret

| Secret | Required | Use |
| --- | --- | --- |
| `CLAUDE_CODE_OAUTH_TOKEN` | Yes | The Claude Code OAuth token for the reply. |

### Caller example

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

### Fork PRs in `claude.yml`

`claude.yml` does not run on a fork PR. A step before the checkout checks the PR and
stops with a notice. A comment run has the secrets, also on a fork PR.
`claude-code-action` restores `.claude/`, `CLAUDE.md`, `.mcp.json`, and a
few other startup files from the base branch before Claude starts. It does
not restore `package.json` or other repo scripts. A tool in
`extra_allowed_tools` that runs repo code would then run the fork's code
with the secrets. An `@claude` mention on an issue is not affected.

`tests/workflows/test-claude-job-gate.sh` fails when the fork step goes, when
a later step loses its fork check, or when the job `if:` or the PR number
lines of the fork step change.

### Comment trust in `claude.yml`

Only an owner, a member, or a collaborator can start the job. But any GitHub
user can comment on a public repo. Without a filter, tag mode puts the comments of the
thread, from any user, in the prompt.

The input `include_comments_by_actor` of the action step limits the comments,
the reviews, and the inline review comments. It takes login names, not roles.
`claude.yml` gives it two names:

- The author of the comment, review, or issue that started the job. The job
  `if:` checks the role of this same person.
- `claude[bot]`, so that `@claude` knows its own earlier replies. The
  reviews post their inline comments under the same login, so `@claude` sees
  those too. This name also keeps the list from being empty. An empty list lets all comments pass.

So `@claude` does not see these comments:

- The comments of another person, also of a second owner, member, or
  collaborator.
- The comments of `github-actions[bot]`, so also the summary comments of the
  reviews. Another workflow can quote text from an outsider under that
  login.

If `@claude` needs such a comment, quote it in your `@claude` comment.

**Accepted risk.** The action has no filter for the title and the body of the
issue or PR, or for the PR diff. An outsider can write the title and the body of an
issue. The text can then try to steer `@claude` when a trusted person
mentions it there. The author can also change the text after you read it.
Earlier `claude[bot]` comments, the inline review comments, and CI logs can
quote text from an outsider. This applies to the inline comments that the
filter keeps. The limits in "File reach of `@claude`" and the refused
file edits keep the effect small. Read an outsider's issue before you mention
`@claude` in it. Do not enable the caller in a public repo when
`extra_allowed_tools` has a rule that runs repo code or writes outside the
job.

A rule that the "Check extra_allowed_tools" step refuses fails the job before
`@claude` replies, so you see only a red run.

In sandbox runs, `@claude` saw the comment of the owner and not the comment of
`github-actions[bot]`, on an issue and on a PR.
`tests/workflows/test-claude-file-reach.sh` fails when the value of the input
changes.

### File reach of `@claude`

The `@claude` step runs in tag mode. Tag mode adds bare `Read`, `Grep`,
`Glob`, and `LS` rules, so a path rule in `--allowedTools` has no effect. The
`settings:` input of the step sets the limit:

- `permissions.blockReadsOutsideWorkingDirectories` limits the file reads to
  the working folders of the session. It needs Claude Code 2.1.257 or later.
  No test checked whether a repo settings file can turn it off, or add a
  folder with `additionalDirectories`.
- The deny rule `Read(./.git/**)` is a second layer for `.git/`. It stops the
  file tools and a plain path in a command. It does not stop a glob.

The job has two git tokens. Claude Code runs some read-only commands with no
allow rule, such as `git config --get`, and a glob passes the deny rule. So
neither token may be in a git config file when Claude starts:

- **The token of the action.** The main control is `allowed_bots`. Without it,
  the action writes the token into the `origin` URL in `.git/config`. With it,
  the action uses a git credential helper, and the file holds no token. So do
  not remove `allowed_bots`. "Bot actors" gives its effect on bots.
- **The token of the checkout.** `actions/checkout` v7 writes it to a file in
  `$RUNNER_TEMP`, and `.git/config` includes that file with `includeIf`. The
  action removes the token from `.git/config` and from `include.path` files,
  but not from an `includeIf` file.
  So the step "Move the checkout token to .git/config" moves it, and the action
  then removes it. The step fails, and Claude does not run, when a copy stays in
  another file. `persist-credentials: false` is not an option, because the
  action needs the token for its own fetch in a private repo.

`@claude` cannot push. `--disallowedTools "Bash(git push:*)"` in `claude_args`
stops it, and the action also denies its `git-push.sh` wrapper for this rule.
Text injected into a thread then cannot change a branch with the default tool
list. A script or interpreter rule in `extra_allowed_tools` can get around
this. With the default tool list, `@claude` also cannot use the Edit or Write tool,
because `default` mode refuses them (see "Permission mode").

`--allowedTools` has only `Bash(gh pr diff:*)`. It has no other `gh` command:

- **View commands.** The `--jq` filter of `gh` can print the environment, and
  the environment holds the tokens. `gh pr view` and `gh issue view` are also
  in the deny list, so a repo settings file cannot allow them.
- **Comment commands.** `gh pr comment` and `gh issue comment` can post a file
  with `-F`. A glob path passes the deny rule.

So `@claude` cannot view another issue, or the text or comments of another PR.
It can read the diff of another PR with `gh pr diff`. It cannot post a second
comment. For an answer it needs none of these commands. Tag mode puts the title, the body, and the kept comments
of the thread in the prompt (see "Comment trust in `claude.yml`"), and Claude replies with the comment tool of the
action. That tool takes no file. Do not add a `gh` command that has `--jq` or
can post a file to `extra_allowed_tools`.

The working folders are:

- The checkout.
- `${{ runner.temp }}/github-ci-logs`, for the CI logs.
- `/tmp/github-images`, for the images of the thread.

`--add-dir` adds the last two folders. The action makes `github-ci-logs` only
when Claude downloads a log. So a step makes both folders before the action. They hold data only, and no
step runs a file from them.

Sandbox runs checked the tag mode job (claude-code-action v1.0.298):

- With no `settings:` input, `Read` opened a file in `$RUNNER_TEMP` and
  `.git/config`. So the probe can fail.
- With the input, Claude Code refused `event.json`, another file in
  `$RUNNER_TEMP`, `.git/config`, a `Grep` of `.git`, and
  `gh issue comment --body-file` with a file in `$RUNNER_TEMP`. The `Read` tool
  refused `/proc/self/environ`, as a process file.
- A file in the checkout, files in the two added folders, and a downloaded CI
  job log opened.
- `gh issue view` and `gh pr view` with `--jq` were refused. `@claude` still
  answered, and `gh pr diff` ran. View rules in a `.claude/settings.json` file in
  the checkout had no effect.
- `gh issue comment` was refused with a shell variable or a command substitution
  in `--body`, and with `-F` for a file outside the checkout or the plain path
  `.git/HEAD`. The attached flag forms, a redirect, and a heredoc with a shell
  variable were also refused. But `-F .g?t/HEAD` ran and posted the file. This is
  the reason that the list has no comment command.
- These read-only commands ran with no allow rule: `cat`, `head`, and `grep -c`
  of `.g?t/HEAD`, `git remote`, and `git config --get core.bare`. `cat .git/HEAD`,
  `echo "$RUNNER_OS"`, `jq -n env.RUNNER_OS`, and `ps` were refused.
- With a dummy header in the credential file of the checkout, `git config --get`
  ran with no allow rule and printed the value. So the header step is needed.
- With no header step, a push failed with a 403 error. With the step, the action
  removed the header, and `@claude` pushed a commit. So the deny rule for push is
  needed with the step.
- With a dummy file outside the checkout, `git diff --no-index` was refused, with
  a plain path and with a glob. `git grep --no-index` was refused with a plain
  path. `git hash-object` needed approval, so it did not run.
- A committed `.claude/settings.json` allowed `gh pr list` and `gh issue list`,
  and the `settings:` input allowed `gh label list`. The two commands of the repo
  file were refused, and `gh label list` ran. So the allow rules of a repo file
  do not apply in this job. No run checked this for the review jobs.

The two error guards of the header step came after these runs. A test holds
them. No sandbox run checked them.

No test checks the Claude Code behavior. Run the sandbox probe again when the
claude-code-action version changes.

The block is not a sandbox. The "Check extra_allowed_tools" step refuses a
`gh` rule, a git rule, and a quote that ends the `--allowedTools` value. It
does not refuse a rule for a script or an interpreter. Such a rule can read
files that the block does not cover. Only the caller file sets this input, so
review each change to it.

The subprocess environment scrub of the action
(`CLAUDE_CODE_SUBPROCESS_ENV_SCRUB`) is off, for these reasons:

- On `ubuntu-latest`, each Bash call failed, because the runner has no `socat`.
- With `bubblewrap` and `socat` installed, `gh pr diff` and `git-add.sh`
  failed.
- The scrub does not remove `GH_TOKEN` or `GITHUB_TOKEN`. With the scrub off, Bash already had no
  `CLAUDE_CODE_OAUTH_TOKEN`.

`tests/workflows/test-claude-file-reach.sh` checks the workflow text. It fails
on a change of the `settings:` value, of `allowed_bots`, of the two folders, of
the header step, of the push deny rule, or of the `--allowedTools` list. It also
runs the script of the header step on a scratch repo with a dummy header. It also fails on another `claude_args` line, on
another input of the action step, on an `env:` of the workflow, the job, or the
action step, and on a default for `extra_allowed_tools`.

## Permission mode

Each `claude-code-action` step sets `--permission-mode` in its
`claude_args`:

| Step | Mode |
| --- | --- |
| The 3 review jobs in `claude-review.yml` | `default` |
| The `@claude` step in `claude.yml` | `default` |

From v1.0.273, `claude-code-action` starts a session in auto mode when no
mode is set, with some exceptions. A set `allowed_bots` is one exception, so a
step that loses its mode line does not start in auto mode. In auto mode, a safety review decides each tool call that no
allow rule covers. A call that `--allowedTools` does not list can then run.
The tool limits on this page (no git rule, path-scoped `Read`, `Grep`, and
`Glob`) need a strict list.

In `default` mode, Claude Code refuses each call that needs an approval and has
no allow rule. This includes the Edit and Write tools, unless
`extra_allowed_tools` adds them. In sandbox runs in `default` mode, `@claude`
read files and answered, ran `gh pr diff`, and downloaded a CI log. The Edit
tool was refused. A refused call does not fail the job. The log of the action
shows the count in `permission_denials_count`.

`tests/workflows/test-claude-no-git-prefixes.sh` fails when a step has no
`--permission-mode default` or `--permission-mode acceptEdits` line.
`tests/workflows/test-review-comment-trust.sh` fails when a review job
does not have exactly one `--permission-mode default` line.
`tests/workflows/test-claude-file-reach.sh` does the same for `claude.yml`.

## No git read commands for Claude

The `--allowedTools` value in the `claude_args` of each `claude-code-action`
step in `claude-review.yml` and `claude.yml` has no git rule. A
prefix rule such as `Bash(git log:*)` also allows `--output=<file>`, and git
then writes that file. Text injected into a PR could make Claude write
`$GITHUB_ENV`. The runner loads that file into each later step in the job.
In the review jobs, the `Check workflow match` and `Post review` steps
hold `GH_TOKEN`. The `Gate` step holds no token. In
both files, the later steps inside `claude-code-action` v1.0.261 (for
example `Post buffered inline comments`) hold a GitHub token.

A deny rule does not close this path. In a probe (Claude Code 2.1.312 and git
2.56.0), the permission matcher read the command text before the shell removed
the quotes. So `git log --'output'=<file>` passed a `Bash(git * --out*)` rule.
The review prompts use `gh pr diff` and read the files of the Fetch PR context
step (see "Comment trust"). Claude reads full files with `Read`, `Grep`, and
`Glob` (see "File reach of the review").

The `@claude` step in `claude.yml` runs in tag mode. By default, tag mode
in `claude-code-action` v1.0.298 adds rules for its own scripts: `git-add.sh`,
`git-commit.sh`, `git-rm.sh`, and `git-push.sh`. `claude.yml` denies the last
one (see "File reach of `@claude`"). None of these commands has an `--output`
flag. The three review jobs run in agent
mode, and the action adds no rule there.

Do not add a git rule in `extra_allowed_tools`. It brings the write path
back. The review jobs of `claude-review.yml` and the `claude` job of
`claude.yml` fail on a git rule (see "Comment trust").
`tests/workflows/test-claude-no-git-prefixes.sh` checks only the
`claude_args` text in the workflow files. It fails on a rule that starts
with `Bash(git` and then has a space, `-`, `:`, `*`, or `)`. It also fails
on `Bash( git` with spaces after the `(`. A rule that allows any command,
`Bash(*` or a bare `Bash` entry, also allows git, so it fails the test too. A
line with only `--disallowedTools` and its value does not count.

## `secrets-scan.yml`

A trufflehog scan of the commits in a pull request or a push. Every repo
calls it. A public repo also turns on
GitHub secret scanning and push protection in its settings.

| Input | Type | Default | Use |
| --- | --- | --- | --- |
| `extra_args` | string | `--only-verified` | Extra trufflehog arguments. |

Job: `trufflehog`. No secret.

The workflow sets the trufflehog `version` input to the version in
the comment of the action pin. The image tag has no `v`. Without the input,
the action runs the `latest` image, and the SHA pin does not fix the scanner
code. `tests/workflows/test-secrets-scan-caller.sh` fails when the two
versions differ. Thus a Dependabot bump of the action needs a person, who
moves `version` in the same PR.

```yaml
# .github/workflows/secrets-scan.yml
name: Secrets scan
on:
  pull_request:
  push:
    branches: [main]
jobs:
  secrets-scan:
    permissions:
      contents: read
    uses: unibrain1/ci/.github/workflows/secrets-scan.yml@<sha> # v1.13.0
```

### The `ci` caller of the secrets scan

The file is `.github/workflows/ci-secrets-scan.yml`. It runs on a pull request
to `main` or `milestone/**`, and on a push to `main`. It calls
`./.github/workflows/secrets-scan.yml`, so the job runs the file of the same
commit.

Add `secrets-scan / trufflehog` to the required checks of `main` only after
the caller is on `main`. Before that, the check never reports on the PRs of
other branches, and each merge waits.

## `node-site.yml`

Builds, lints, and runs the unit tests of a Node static site on Cloudflare
Pages or another host. It does not deploy. Cloudflare Pages deploys `main` through its Git
integration. Another host deploys through a GitHub webhook.

| Job ID | Does |
| --- | --- |
| `build` | `npm ci`, then `npm run <build_script>`. The `Lint site` step then runs `npm run <lint_script>` when `lint_script` is not empty. The `Run unit tests` step then runs `npm run --if-present test`. A site with no `test` script passes this step, and a failed test fails the job. When `lint_script` is `test`, the job skips this step, so the tests run only once, in the `Lint site` step. |
| `lint` | markdownlint on `markdown_globs`. |
| `functions` | `npm ci` at the repo root, then compiles the Pages Functions in each folder of `functions_directories`. Runs only when `pages_functions` is true. The step pins Wrangler to an exact version. Dependabot does not update it, so a person updates it by hand. |

| Input | Type | Default | Use |
| --- | --- | --- | --- |
| `node_version_file` | string | `.nvmrc` | The file that holds the Node version. |
| `build_script` | string | `build` | The npm script that builds the site. |
| `lint_script` | string | `""` | The npm script that lints the site. Empty skips the `Lint site` step. The name must match `^[A-Za-z0-9_][A-Za-z0-9:_.-]*$`, or the step fails. A name that starts with `-` is an npm option, so the check stops it. |
| `markdown_globs` | string | `**/*.md`, `#node_modules`, `#_site` | markdownlint-cli2 globs, one on each line. |
| `pages_functions` | boolean | `false` | Also compile the Pages Functions. |
| `functions_directories` | string | `.` | The folders that each hold a `functions/` folder, one on each line, from the repo root. A name can use letters, digits, and `_ . / -`, with no `..` part and no leading `/` or `-`. |

No secret.

```yaml
# .github/workflows/ci.yml
name: CI
on:
  pull_request:
  push:
    branches: [main]
concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true
jobs:
  site:
    permissions:
      contents: read
    uses: unibrain1/ci/.github/workflows/node-site.yml@<sha> # v1.13.0
    with:
      pages_functions: true
```

A repo with more than one Pages site names each site folder. One job
compiles all of them:

```yaml
    with:
      pages_functions: true
      functions_directories: |
        sites/one
        sites/two
```

A site on another host sets `lint_script` and no `pages_functions`:

```yaml
# .github/workflows/ci.yml
name: CI
on:
  pull_request:
  push:
    branches: [main]
concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true
jobs:
  site:
    permissions:
      contents: read
    uses: unibrain1/ci/.github/workflows/node-site.yml@<sha> # v1.13.0
    with:
      lint_script: lint
```

## `container-image.yml`

Lints the Dockerfile of a repo that builds a container image, then builds
the image for each platform. On a push to `main` or a published GitHub
release, the job pushes the image to GHCR. A pull request builds the image.
By default, the job does not push it. GHCR is the only registry.

| Job ID | Does |
| --- | --- |
| `hadolint` | hadolint on `dockerfile`. The check name is `<caller job> / Lint (Dockerfile)`. |
| `build` | Runs after `hadolint`. The `Tags` step finds the push flag, the tags, the labels, and the build args from the event and the ref. Buildx then builds `platforms`, with the GitHub Actions cache. A smoke test runs before the tags go on the image. The check name is `<caller job> / Build`. |

| Input | Type | Default | Use |
| --- | --- | --- | --- |
| `image` | string | `""` | The image name, with no tag. Empty gives `ghcr.io/<owner>/<repo>`. The job writes the name in lowercase. |
| `context` | string | `.` | The build context folder. |
| `dockerfile` | string | `Dockerfile` | The path to the Dockerfile, from the repo root. |
| `platforms` | string | `linux/amd64,linux/arm64` | The target platforms, with a comma between each two. |
| `build-args` | string | `""` | Extra build args, one `NAME=value` on each line. |
| `smoke-test` | string | `""` | The path to the smoke test script, from the repo root. Empty gives `scripts/smoke-test.sh`, when that file exists. |
| `push-pr-image` | boolean | `false` | `true` lets a pull request from this repo push the tag `sha-<head SHA>`. |

No secret. The job logs in to GHCR with `GITHUB_TOKEN`. The `build` job
asks for `packages: write`, so the caller job must grant `contents: read`
and `packages: write`. Without the block, the run does not start.

### Events and tags

The `Tags` step reads its values through `env` only:

| Event | Push | Tags |
| --- | --- | --- |
| `pull_request` | No | None |
| `pull_request` with `push-pr-image`, from this repo, not by Dependabot | Yes | `sha-<head SHA>` |
| `push` to `main` | Yes | `edge`, `sha-<40 hex>` |
| `release` `vX.Y.Z` published | Yes | `X.Y.Z`, `X.Y`, `latest` |
| `release` `vX.Y.Z-rc.N` published as a pre-release | Yes | `X.Y.Z-rc.N` |
| A tag push, or other event or ref | No | None. The job fails. |

A fork PR or a Dependabot PR never pushes. The job refuses
`pull_request_target`.

A release tag has three numbers and no leading zero. A pre-release tag is
a release tag, then `-rc.` and one more number with no leading zero. The
pre-release setting of the GitHub release must agree with the tag. The job
fails on a mismatch, and on each other tag, for example `v1.2.3-rc1`,
`v1.2`, or `v01.2.3`.

The commit of a release must be on `main`. If it is not, the job pushes
nothing. The job also fails when the version tag already exists in GHCR, so
a published version does not change.

`latest` moves only for the highest stable version. `X.Y` moves only for
the highest patch of its line. A pre-release moves neither. The job compares
the published stable releases of the repo. A draft does not count. A
published release whose build failed still counts. Thus an older version
does not take `latest` from it.

### Build args and labels

Each build gets the same three build args:

| Build arg | Value |
| --- | --- |
| `VERSION` | `X.Y.Z` or `X.Y.Z-rc.N` for a release, `edge` for `main`, `pr` for a pull request |
| `REVISION` | The full commit SHA. On a PR that pushes, it is the head SHA. On other PRs, it is the SHA of the merge commit. |
| `CREATED` | The build date and time, in UTC |

Declare `ARG CREATED` late in the Dockerfile. Its value changes at each
build, so each `RUN` step after it builds again.

The `build-args` of the caller come first and the three fixed args come
last, so the fixed values win. The image history shows each build arg. Do
not put a secret in `build-args`. Do not pass event text that a person
writes, for example a PR title or a branch name, as a build arg. A `RUN`
step that gives the value to `eval` or `sh -c` runs it as shell text.

The build also gets these OCI labels:

| Label | Value |
| --- | --- |
| `org.opencontainers.image.version` | `edge`, `X.Y.Z`, or `X.Y.Z-rc.N`. A pull request build does not get this label. |
| `org.opencontainers.image.revision` | The same SHA as `REVISION` |
| `org.opencontainers.image.source` | The repo URL |
| `org.opencontainers.image.created` | The same time as `CREATED` |

The repo URL is `https://github.com/<owner>/<repo>`, from the caller repo,
not from the `image` input. A tool can use it to match a running container to
its repo. The version label has no `v`, so it is the same text as the
image tag.

### Smoke test

The smoke test is a script in the caller repo. The job runs the script that
`smoke-test` names. With no input, it runs `scripts/smoke-test.sh` when that
file exists. With no script, the job writes a notice and continues. A
missing input path, or a script that is not executable, fails the job.

The script gets these variables:

| Variable | Value |
| --- | --- |
| `IMAGE` | The image to run. After a push, `<image>@<digest>`. With no push, a local tag. |
| `VERSION` | As the build arg |
| `REVISION` | As the build arg |

The test runs on a linux/amd64 runner. It also runs on a PR that does not
push, on a linux/amd64 copy. Keep `linux/amd64` in `platforms` when the repo
has a smoke test. The job adds the tags only if the script passes, to the
digest that it tested, with no second build. A failed test leaves an
untagged image in GHCR.

On a run that pushes, the script runs while the job is logged in to GHCR
with `packages: write`. The script, and each tool that it installs, can
write to the package. Run only code that you trust in it.

A run that pushes nothing, such as a PR run, also holds a job token with
`packages: write`.

### Caller

```yaml
# .github/workflows/container-image.yml
name: Container image
on:
  pull_request:
  push:
    branches: [main]
  release:
    types: [published]
concurrency:
  group: ${{ github.workflow }}-${{ github.event_name == 'release' && 'release' || github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
permissions:
  contents: read
jobs:
  image:
    permissions:
      contents: read
      packages: write
    uses: unibrain1/ci/.github/workflows/container-image.yml@<sha> # v1.13.0
```

One run goes at a time in each `concurrency` group. Each branch and each PR
has its own group. All release runs share the group `release`, so two
releases cannot race for `latest`. The block cancels a run in progress only
on a PR.

GitHub keeps one pending run in a group. A newer pending run replaces it,
and the older version then has no image. To fix this, run the canceled
release run again. This is safe: `latest` and `X.Y` come from the list of
releases, not from the order of the runs. The caller does not use `queue`,
because `actionlint` rejects the key.

The same applies to runs on `main`: after quick merges, one commit can have
no `sha-<commit>` image, so run its canceled run again. A second run of an
older commit moves `edge` back. Then run the newest run again.

An existing caller must change its triggers in the same PR as the pin.
Remove the `tags:` filter from `push`, add `release:` with
`types: [published]`, and use the `concurrency` group above. A pin bump does
not make this edit. With the old triggers, a
tag push fails the job, and a published release starts no run. Then pin an
exact `X.Y.Z` on the host (see "Host pull tag").

### Releases

A tag push publishes nothing. A draft release publishes nothing until you
publish it.

Do not create the release with `GITHUB_TOKEN`: such a release starts no run.
Use your own token.

A hotfix also needs a release, for the next patch version (`vX.Y.(Z+1)`). The
host gets the fix only after you pin that version on it.

### Host pull tag

The host must pull an exact `X.Y.Z` tag only. It must never pull `latest`,
`X.Y`, `edge`, `sha-*`, or `:main`. `edge` and `sha-*` hold code that is not
released. `latest` and `X.Y` move, so the host cannot say which version it
runs.

Nothing pushes `:main` after the move to `container-image.yml`. Thus a host
that pulls `:main` stays on the old image, with no error. Do the move in
this order:

1. If the host pulls a tag that a release moves (`latest`), pin the current
   digest first.
2. Move the repo to `container-image.yml`.
3. Publish a release, and wait until `image / Build` passes.
4. Change the pull tag on the host to that exact `X.Y.Z`.

For example, after the first release, a host that pulls `:main` changes its
pull tag to an exact `X.Y.Z`.

## `dependabot-automerge.yml`

Merges a Dependabot PR after each required check passes. Add the caller to
each repo that uses Dependabot.

The job runs only when `github.actor` and the PR author are
`dependabot[bot]`. A PR from another automation, for example `upstream-sync`,
has another author, so the job
skips and the PR stays manual. A person who pushes to a Dependabot branch
also stops the job.

| Input | Type | Default | Use |
| --- | --- | --- | --- |
| `exclude` | string | `unibrain1/ci* anthropics/claude-code-action trufflesecurity/trufflehog dependabot/fetch-metadata docker/*` | Dependency-name glob patterns, with a space or a comma between each two. A PR that updates a match stays manual. The match ignores case. |
| `timeout_minutes` | number | `30` | How long the job waits for the required checks, in minutes. Use at most 55: the job limit is 60. |

Job: `automerge`. No secret. The caller grants `contents: write`,
`pull-requests: write`, `checks: read`, `statuses: read`, and
`actions: read`. `gh pr checks` reads the workflow run of each check, and it
fails with "Resource not accessible by integration" without `actions: read`.

The `dependabot/fetch-metadata` step gives the ecosystem, the update type,
and the dependency names. A grouped PR reports the highest update type of
the group. The job then decides:

| Case | Result |
| --- | --- |
| A dependency matches `exclude` | Manual. |
| Ecosystem `github_actions`, any update type | Merge after the checks. |
| Other ecosystem, patch or minor | Merge after the checks. |
| Other ecosystem, major, or an empty update type | Manual. |

In another ecosystem, an empty update type is a tag that has no version
number, for example `latest` or `version-v26.12`. It stays manual. A
`github-actions` update merges with any update type, also an empty one.

The workflow token cannot read Dependabot alerts, so the job cannot find a
security-fix PR. Put each dependency that needs a person in `exclude`. The
default list has the `ci` pin (`unibrain1/ci*`) and these actions: `claude-code-action` and
`trufflehog` hold the review and scan secrets, `docker/*` handles the
registry login and the image push, and `fetch-metadata` runs in the job that
has the write token. A caller that sets its own `exclude` replaces the
default, so it must list these patterns too. The list stops a merge. It
does not stop the job from running the code of the action.

`actions/checkout` and `actions/upload-artifact` are not in the default
`exclude` list, on purpose:

- GitHub owns these actions.
- Each pin is a full commit SHA.
- Dependabot waits 7 days after a release before a version update (the
  cooldown).
- The required checks must pass before the merge.
- A grouped PR stays manual when one member matches, so each PR with a
  `checkout` update would wait for a person.

A repo that wants a person to merge these updates sets the `exclude` input.
The input replaces the default, so it must list the default patterns too.

Before you add the caller to a repo, read each release job of that repo. Find
each action that the default `exclude` list does not name and that gets a
secret, for example a registry token. Remove that step, or add the action to
the `exclude` input.

The job takes the required check names from the `required_checks` key of
`.claude/project.md` on the base branch. The key is a line such as
`- required_checks: lint, test`. A PR cannot change its own gate.
With no key, the names come from the branch protection (`gh pr checks
--required`). With no name from either source, nothing merges. A name from
the branch protection can hold a comma, for example
`Build, Java lint & API tests`. A name in the `required_checks` key cannot,
because the key is a list separated by commas. The job polls `gh pr checks` every 30
seconds:

- All names pass: `gh pr merge --squash --match-head-commit <head SHA>`. A
  push after the wait stops the merge.
- A name has `fail`, `cancel`, or `skipping`: no merge, and the job ends
  green. The red check shows the cause. A run that was cancelled and
  started again does not restart the job. A person merges that PR.
- A name is missing or pending at the time limit: the job fails.

A failed `gh` call fails the job with the `gh` message. The job does not
report it as a missing check name or as a time limit. It does not try the
call again, so a person runs the job again.

| Call | Not a failure | Result of any other error |
| --- | --- | --- |
| `gh api` for `.claude/project.md` | `HTTP 404`: the job takes the names from the branch protection. | The job fails. |
| `gh pr checks`, with and without `--required` | Exit 0 or 8. With `--json`, `gh` also gives exit 0 for pending or failed checks. Also the messages `no checks reported on the '<branch>' branch` and `no required checks reported on the '<branch>' branch`: the list is empty. | The job fails at once. |

`gh` exits 1 for the two "no checks" messages. A repo with no branch
protection depends on this rule.

A Dependabot rebase starts a new run and cancels the old one. A private repo
on GitHub Free has no branch protection, so the job does the wait itself
and does not use GitHub native auto-merge.

A merge with `GITHUB_TOKEN` starts no other workflow. The `push` workflows
on `main` (the secrets scan and the container image build) run at the next
push by a person. The PR checks ran on the same tree before the merge. A
repo that must build the image at once builds it by hand after the merge.

The job never merges an update of `unibrain1/ci` while
the caller keeps the default `exclude`. A person merges that PR (see
[How to move a pin](#how-to-move-a-pin)).

`ci` has its own caller, `.github/workflows/dependabot-merge.yml`. It calls
`./.github/workflows/dependabot-automerge.yml` and keeps the default
`exclude`. The job runs the file of the PR merge commit. On a PR that bumps
`fetch-metadata`, the new action code therefore runs with the write token
before a person reads the PR. The exclude list stops only the merge. The
risk is small: one bump PR in `ci`, the 7-day cooldown, and a person
reviews that PR. Other repos pin a release commit, so they are not
affected. A test checks the default list.

```yaml
# .github/workflows/dependabot-automerge.yml
name: Dependabot auto-merge
on:
  pull_request:
jobs:
  dependabot-automerge:
    permissions:
      contents: write
      pull-requests: write
      checks: read
      statuses: read
      actions: read
    uses: unibrain1/ci/.github/workflows/dependabot-automerge.yml@<sha> # v1.13.0
```

## Required check names

A job in a reusable workflow gets a check name of the form
`<caller job> / <called job>`, for example
`claude-review / pr-to-milestone-review`. In branch protection, or in the
`required_checks` key, each name must be equal to the name that
`gh pr checks <pr>` shows. A name that does not match never passes.

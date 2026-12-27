# shellcheck shell=bash
# Shared fake `gh` for tests/**/test-*.sh. Source it; do not run it.
# It lives in tests/lib/ so that tests/run.sh skips it.
#
# Why one shared stub: a stub that ignores --jq hides a wrong filter. This
# stub runs the real jq on fixture JSON, the same way real gh does. So a test
# fails when a script's filter is wrong.
#
# Usage:
#   gh_stub_install "$TMPROOT/bin"
#   PATH="$TMPROOT/bin:$PATH" STUB_COMMENTS=... some-script
#
# The stub reads these variables when it runs:
#   STUB_COMMENTS       JSON file. Page 1 of an issue-comments call.
#   STUB_PAGE1/PAGE2    JSON files. Used instead of STUB_COMMENTS when
#                       STUB_PAGE1 is set. Page 2 is read only with
#                       --paginate, as real gh does.
#   STUB_PR_JSON        JSON file for `gh pr view`.
#   STUB_PR_FILES       JSON file for `gh api repos/*/pulls/*/files`: an
#                       array of {filename: ...}. Unset: the call fails.
#   STUB_CHECK_RUNS     JSON file for `gh api repos/*/commits/*/check-runs*`:
#                       an object with a check_runs array. Unset: the call
#                       fails.
#   STUB_MAIN_BLOB      The .sha for `gh api repos/*/contents/*?ref=main`.
#   STUB_HEAD_BLOB      The .sha for the same call with any other ref,
#                       except $STUB_MERGE_BASE_SHA.
#   STUB_MERGE_BASE_SHA The .merge_base_commit.sha for
#                       `gh api repos/*/compare/*`. Empty: the call fails.
#   STUB_BASE_BLOB      The .sha for a contents call with
#                       ref=$STUB_MERGE_BASE_SHA.
#   STUB_GH_FAIL=1      Every call exits 1.
#   STUB_GH_FAIL_PR_VIEW=1  Only `gh pr view` exits 1.
#   STUB_REPO           The owner/name that `gh repo view` reports. Default
#                       example-org/example-repo.
#   STUB_VISIBILITY     The visibility that `gh repo view` reports. Default
#                       PRIVATE.
#   STUB_GH_FAIL_REPO_VIEW=1  Only `gh repo view` exits 1.
#   STUB_PR_DIFF        File that `gh pr diff` prints, with exit 0.
#   STUB_PR_DIFF_ERR    Text that `gh pr diff` prints on stderr, with exit 1.
#                       It wins over STUB_PR_DIFF. With neither set, the call
#                       fails.
#   STUB_GH_FAIL_PR_COMMENT=1  Only `gh pr comment` exits 1. It saves no
#                       body.
#   STUB_RUNS_DIR       Directory of run fixtures, which gh_stub_run
#                       writes. `gh api repos/*/actions/runs/<id>/attempts/<n>`
#                       reads <id>-<n>.json, and the same call with /jobs
#                       reads <id>-<n>-jobs.json. A missing file gives
#                       HTTP 404, as real gh does.
#   STUB_GH_FAIL_RUNS=1 Only the run and jobs calls exit 1 (not a 404).
#   STUB_GH_FAIL_JOBS=1 Only the jobs call exits 1 (not a 404). The run
#                       call still works.
#   STUB_LOG            File. Each call appends one line of arguments.
#   STUB_POSTED_DIR     Directory. `gh pr comment` saves each body here as
#                       1.md, 2.md, and so on.
#   STUB_EXTRA          Executable. The stub runs it first with the call
#                       arguments. Exit 0 means it handled the call. Exit 3
#                       means it did not, and the stub goes on. Other codes
#                       are the final exit code of the stub.

# gh_stub_run <run> <attempt> <path> <conclusion> [<step name>...]
# Writes the fixtures of one run attempt into $STUB_RUNS_DIR: the run with
# its workflow path and head repository, and one job with each step name and
# the conclusion. The head repository is $STUB_RUN_HEAD_REPO, or else the
# repo that `gh repo view` reports. The run window is $STUB_RUN_STARTED to
# $STUB_RUN_UPDATED (default 2026-10-20T00:00:00Z to 2026-10-21T00:00:00Z),
# and the status is $STUB_RUN_STATUS (default completed).
gh_stub_run() {
    local run="$1" attempt="$2" path="$3" conclusion="$4"
    shift 4
    mkdir -p "${STUB_RUNS_DIR:?gh_stub_run needs STUB_RUNS_DIR}" || return 1
    jq -cn --argjson id "$run" --argjson a "$attempt" --arg p "$path" \
        --arg r "${STUB_RUN_HEAD_REPO:-${STUB_REPO-example-org/example-repo}}" \
        --arg st "${STUB_RUN_STARTED-2026-10-20T00:00:00Z}" \
        --arg up "${STUB_RUN_UPDATED:-2026-10-21T00:00:00Z}" \
        --arg status "${STUB_RUN_STATUS:-completed}" \
        '{id: $id, run_attempt: $a, path: $p, head_repository: {full_name: $r},
          status: $status, run_started_at: $st, updated_at: $up}' > "$STUB_RUNS_DIR/${run}-${attempt}.json" || return 1
    printf '%s\n' "Set up job" "$@" | jq -R . | jq -s --arg c "$conclusion" \
        '{total_count: 1, jobs: [{name: "review", steps: [.[] | {name: ., conclusion: $c}]}]}' \
        > "$STUB_RUNS_DIR/${run}-${attempt}-jobs.json"
}

# gh_stub_install <bindir>
gh_stub_install() {
    local bindir="${1:?gh_stub_install needs a directory}"
    mkdir -p "$bindir" || return 1
    cat > "$bindir/gh" <<'STUB'
#!/bin/bash
# Fake gh. See tests/lib/gh-stub.sh for the variables it reads.

[ -n "${STUB_LOG:-}" ] && printf '%s\n' "$*" >> "$STUB_LOG"

if [ "${STUB_GH_FAIL:-0}" = "1" ]; then
    echo "gh: simulated failure (stub)" >&2
    exit 1
fi

if [ -n "${STUB_EXTRA:-}" ] && [ -x "$STUB_EXTRA" ]; then
    "$STUB_EXTRA" "$@"
    rc=$?
    [ "$rc" -ne 3 ] && exit "$rc"
fi

all_args="$*"
paginate=0
filter=""
has_filter=0
body_file=""
body_text=""
has_body=0
positional=()
while [ $# -gt 0 ]; do
    case "$1" in
        --paginate) paginate=1 ;;
        --jq|-q) filter="${2-}"; has_filter=1; shift ;;
        --jq=*) filter="${1#--jq=}"; has_filter=1 ;;
        --body-file|-F)
            # -F also means "typed field" for gh api. Only gh pr comment
            # reads body_file, so the overlap does no harm.
            body_file="${2-}"; shift ;;
        --body-file=*) body_file="${1#--body-file=}" ;;
        --body|-b) body_text="${2-}"; has_body=1; shift ;;
        --body=*) body_text="${1#--body=}"; has_body=1 ;;
        # Flags with a value that real gh consumes. Skip the value so it is
        # not mistaken for an endpoint or a PR number.
        --repo|-R|--json|-H|--header|-f|--raw-field|--field|-X|--method|--hostname|--template|-t|--cache|--input)
            shift ;;
        -*) ;;
        *) positional+=("$1") ;;
    esac
    shift
done

# Print a fixture file the way real gh does: through `jq -r F` when a filter
# is given, so string output is raw.
emit_file() {
    local f="$1"
    if [ "$has_filter" = "1" ]; then
        jq -r "$filter" "$f"
    else
        cat "$f"
    fi
}

case "${positional[0]:-}" in
    api)
        endpoint="${positional[1]:-}"
        case "$endpoint" in
            repos/*/contents/*\?ref=*)
                ref="${endpoint##*\?ref=}"
                if [ -n "${STUB_MERGE_BASE_SHA:-}" ] && [ "$ref" = "$STUB_MERGE_BASE_SHA" ]; then
                    blob="${STUB_BASE_BLOB:-}"
                elif [ "$ref" = "main" ]; then
                    blob="${STUB_MAIN_BLOB:-}"
                else
                    blob="${STUB_HEAD_BLOB:-}"
                fi
                if [ -z "$blob" ]; then
                    # Real gh prints the error body on stdout, also with --jq.
                    printf '{"message":"Not Found","status":"404"}'
                    echo "gh: no blob for ref $ref (stub)" >&2
                    exit 1
                fi
                json="$(jq -cn --arg sha "$blob" '{sha: $sha}')"
                if [ "$has_filter" = "1" ]; then
                    printf '%s' "$json" | jq -r "$filter"
                else
                    printf '%s\n' "$json"
                fi
                exit $?
                ;;
            repos/*/commits/*/check-runs*)
                if [ -z "${STUB_CHECK_RUNS:-}" ]; then
                    echo "gh: no check runs fixture (stub)" >&2
                    exit 1
                fi
                emit_file "$STUB_CHECK_RUNS"
                exit $?
                ;;
            repos/*/pulls/*/files)
                if [ -z "${STUB_PR_FILES:-}" ]; then
                    echo "gh: no PR files fixture (stub)" >&2
                    exit 1
                fi
                emit_file "$STUB_PR_FILES"
                exit $?
                ;;
            repos/*/compare/*)
                if [ -z "${STUB_MERGE_BASE_SHA:-}" ]; then
                    printf '{"message":"Not Found","status":"404"}'
                    echo "gh: simulated compare failure (stub)" >&2
                    exit 1
                fi
                json="$(jq -cn --arg sha "$STUB_MERGE_BASE_SHA" '{merge_base_commit: {sha: $sha}}')"
                if [ "$has_filter" = "1" ]; then
                    printf '%s' "$json" | jq -r "$filter"
                else
                    printf '%s\n' "$json"
                fi
                exit $?
                ;;
            repos/*/actions/runs/*/attempts/*)
                if [ "${STUB_GH_FAIL_RUNS:-0}" = "1" ]; then
                    echo "gh: simulated run lookup failure (HTTP 502) (stub)" >&2
                    exit 1
                fi
                if [ "${STUB_GH_FAIL_JOBS:-0}" = "1" ] && [[ "$endpoint" == */jobs ]]; then
                    echo "gh: simulated jobs lookup failure (HTTP 502) (stub)" >&2
                    exit 1
                fi
                rest="${endpoint#*/actions/runs/}"
                run_id="${rest%%/*}"
                attempt="${rest#*/attempts/}"
                case "$attempt" in
                    */jobs) run_file="${STUB_RUNS_DIR:-/nonexistent}/${run_id}-${attempt%/jobs}-jobs.json" ;;
                    *) run_file="${STUB_RUNS_DIR:-/nonexistent}/${run_id}-${attempt}.json" ;;
                esac
                if [ ! -f "$run_file" ]; then
                    printf '{"message":"Not Found","status":"404"}'
                    echo "gh: Not Found (HTTP 404)" >&2
                    exit 1
                fi
                emit_file "$run_file"
                exit $?
                ;;
            repos/*/comments|repos/*/comments\?*)
                pages=()
                if [ -n "${STUB_PAGE1:-}" ]; then
                    pages+=("$STUB_PAGE1")
                    if [ "$paginate" = "1" ] && [ -n "${STUB_PAGE2:-}" ]; then
                        pages+=("$STUB_PAGE2")
                    fi
                elif [ -n "${STUB_COMMENTS:-}" ]; then
                    pages+=("$STUB_COMMENTS")
                else
                    echo "gh: no comment fixture (stub)" >&2
                    exit 1
                fi
                # The filter runs on each page alone. A script that needs
                # a whole-list filter must fail here, as with real gh.
                for page in "${pages[@]}"; do
                    emit_file "$page" || exit 1
                done
                exit 0
                ;;
        esac
        ;;
    repo)
        if [ "${positional[1]:-}" = "view" ]; then
            if [ "${STUB_GH_FAIL_REPO_VIEW:-0}" = "1" ]; then
                echo "gh: simulated repo view failure (stub)" >&2
                exit 1
            fi
            json="$(jq -cn --arg n "${STUB_REPO-example-org/example-repo}" \
                --arg v "${STUB_VISIBILITY:-PRIVATE}" \
                '{nameWithOwner: $n, visibility: $v}')"
            if [ "$has_filter" = "1" ]; then
                printf '%s' "$json" | jq -r "$filter"
            else
                printf '%s\n' "$json"
            fi
            exit $?
        fi
        ;;
    pr)
        case "${positional[1]:-}" in
            view)
                if [ "${STUB_GH_FAIL_PR_VIEW:-0}" = "1" ]; then
                    echo "gh: simulated pr view failure (stub)" >&2
                    exit 1
                fi
                if [ -z "${STUB_PR_JSON:-}" ]; then
                    echo "gh: no pr fixture (stub)" >&2
                    exit 1
                fi
                emit_file "$STUB_PR_JSON"
                exit $?
                ;;
            diff)
                if [ -n "${STUB_PR_DIFF_ERR:-}" ]; then
                    printf '%s\n' "$STUB_PR_DIFF_ERR" >&2
                    exit 1
                fi
                if [ -z "${STUB_PR_DIFF:-}" ]; then
                    echo "gh: no diff fixture (stub)" >&2
                    exit 1
                fi
                cat "$STUB_PR_DIFF"
                exit $?
                ;;
            comment)
                if [ "${STUB_GH_FAIL_PR_COMMENT:-0}" = "1" ]; then
                    echo "gh: simulated pr comment failure (stub)" >&2
                    exit 1
                fi
                if [ -n "${STUB_POSTED_DIR:-}" ]; then
                    mkdir -p "$STUB_POSTED_DIR" || exit 1
                    n=1
                    while [ -e "$STUB_POSTED_DIR/$n.md" ]; do n=$((n + 1)); done
                    if [ -n "$body_file" ]; then
                        cp "$body_file" "$STUB_POSTED_DIR/$n.md" || exit 1
                    elif [ "$has_body" = "1" ]; then
                        printf '%s' "$body_text" > "$STUB_POSTED_DIR/$n.md"
                    fi
                fi
                exit 0
                ;;
        esac
        ;;
esac

echo "gh: unknown call (stub): $all_args" >&2
exit 1
STUB
    chmod +x "$bindir/gh"
}

#!/bin/bash
# Decides whether a workflow's expensive jobs need to run. Prints run=true or
# run=false (append to $GITHUB_OUTPUT); reasons go to stderr.
#
# Usage: Scripts/ci-should-run.sh "<paths>" ["<schedule paths>"]
#   paths           space-separated pathspecs that matter for this workflow
#   schedule paths  for scheduled runs: run only if a commit in the last 25
#                   hours touched these (omit to always run on schedule)
# Env (from the workflow): EVENT, ACTION, BEFORE, AFTER
#
# Why: GitHub evaluates pull_request path filters against the whole PR diff,
# so every push to a PR that touched a filtered path once re-runs everything.
# For pushes to an open PR (synchronize), this checks the push itself.
set -euo pipefail

read -r -a paths <<< "${1:?usage: $0 \"<paths>\" [\"<schedule paths>\"]}"
schedule_paths="${2:-}"

decide() { echo "$2" >&2; echo "run=$1"; exit 0; }

case "${EVENT:-}" in
    pull_request)
        [ "${ACTION:-}" = "synchronize" ] || decide true "PR ${ACTION:-event}: running"
        if git cat-file -e "${BEFORE:-}^{commit}" 2>/dev/null && git cat-file -e "${AFTER:-}^{commit}" 2>/dev/null; then
            changed="$(git diff --name-only "$BEFORE" "$AFTER" -- "${paths[@]}")"
            [ -n "$changed" ] || decide false "this push touches none of: ${paths[*]}; skipping"
            decide true "changed in this push:"$'\n'"$changed"
        fi
        decide true "previous head ${BEFORE:-?} not available (force-push?); running"
        ;;
    schedule)
        [ -n "$schedule_paths" ] || decide true "scheduled: running"
        read -r -a spaths <<< "$schedule_paths"
        # -5 rather than `| head`: with pipefail, head closing the pipe would
        # SIGPIPE git log and abort the script.
        recent="$(git log -5 --since='25 hours ago' --format=%h -- "${spaths[@]}" | tr '\n' ' ')"
        [ -n "$recent" ] || decide false "no relevant commits in the last 25 hours; skipping"
        decide true "relevant commits: $recent"
        ;;
    *)
        decide true "${EVENT:-unknown} event: running"
        ;;
esac

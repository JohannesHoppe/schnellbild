#!/bin/bash
# Did a run (of CI, "Reproducible build", "Release") end only because GitHub had no free Mac for it? Then nothing
# is wrong with the commit, and the jobs without a runner can start again
# (.github/workflows/ci-rerun.yml); a release waits meanwhile (release.yml's gate).
#
#   GITHUB_REPOSITORY=owner/repo Scripts/ci_without_runner.sh <run id>
#
# Status 0: every job that didn't pass got no runner: it names none and GitHub's
# message says so (a job that ran could print that text itself). 1: a job failed or was
# cancelled for any other reason. 2: GitHub couldn't be asked. 3: a job is
# waiting or running (again).
set -uo pipefail
RUN="${1:?run id}"
REPO="${GITHUB_REPOSITORY:?owner/repo}"
MESSAGE="The job was not acquired by Runner of type hosted"

jobs=$(gh api "repos/$REPO/actions/runs/$RUN/jobs?filter=latest&per_page=100" \
  -q '.jobs[] | select(.conclusion != "success" and .conclusion != "skipped") | [.id, .status, (.runner_id // 0), .name] | @tsv') || exit 2
[ -n "$jobs" ] || { echo "Run $RUN: every job passed"; exit 1; }
if printf '%s\n' "$jobs" | cut -f2 | grep -qvx completed; then echo "Run $RUN: jobs are waiting or running"; exit 3; fi

while IFS=$'\t' read -r id _ runner name; do
  if [ "$runner" != 0 ]; then echo "$name: ran on runner $runner and ended for another reason"; exit 1; fi
  messages=$(gh api "repos/$REPO/check-runs/$id/annotations" -q '.[].message' < /dev/null) || exit 2
  case "$messages" in
    *"$MESSAGE"*) echo "$name: no runner" ;;
    *) echo "$name: ended for another reason than a missing runner"; exit 1 ;;
  esac
done <<< "$jobs"

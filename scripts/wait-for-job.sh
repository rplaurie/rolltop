#!/usr/bin/env bash
# Usage: scripts/wait-for-job.sh <job>
#
# Waits until another job of this run on GitHub has succeeded, and fails if it ends otherwise.
# For a job that has other work to do first: `needs` would keep all of it waiting. Needs
# GH_TOKEN with the permission `actions: read`.
set -euo pipefail

job="$1"
minutes=45
SECONDS=0
while ((SECONDS < minutes * 60)); do
  # Also lists the jobs that weren't run again. No answer now may be one later.
  state="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/jobs?filter=latest&per_page=100" \
    --jq ".jobs[] | select(.name == \"$job\") | .status + \" \" + (.conclusion // \"\")")" || state=""
  case "$state" in
    "completed success")
      echo "Waited $SECONDS seconds for the job \"$job\"."
      exit ;;
    "completed "*)
      echo "error: the job \"$job\" didn't succeed: ${state#* }." >&2
      exit 1 ;;
  esac
  sleep "${ROLLTOP_POLL_SECONDS:-5}"
done
echo "error: the job \"$job\" didn't finish in $minutes minutes." >&2
exit 1

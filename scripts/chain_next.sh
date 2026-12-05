#!/usr/bin/env bash
# Chain the next collect run (closes GitHub schedule gaps).
# A queued/waiting/pending run younger than STUCK_MIN minutes is a real next run: do not dispatch a duplicate.
# One older than that is stuck (e.g. GitHub outage 19 Oct 16:49-17:57 BST, 18 Oct 02:59-03:15): cancel it and
# dispatch a fresh run anyway. Another in_progress run (not this one) that started within BUSY_MIN minutes will
# chain itself, so it also blocks a duplicate dispatch; an older one is past timeout-minutes and is ignored.
# An older in_progress run than this one is assumed already chained (4fc8d0b) and must not block dispatch.
# Dispatch retries transient GitHub failures (5xx, 429, network, timeout). The */5 cron is only a sparse
# fallback — GitHub often delays it by hours — so a failed dispatch must be retried here.
set -uo pipefail
REPO="${GITHUB_REPOSITORY:-syandag112-afk/tfl-collector}"
SELF="${GITHUB_RUN_ID:-0}"
STUCK_MIN="${STUCK_MIN:-5}"
BUSY_MIN="${BUSY_MIN:-15}"
NOW="${NOW:-$(date -u +%s)}"
REF="${REF:-main}"
DISPATCH_ATTEMPTS="${DISPATCH_ATTEMPTS:-5}"
DISPATCH_BACKOFF="${DISPATCH_BACKOFF:-5 15 30 60}"

runs=$(gh run list -R "$REPO" -w collect --limit 50 --json databaseId,status,createdAt,startedAt \
  --jq '.[] | select(.status != "completed") | "\(.databaseId) \(.status) \(.createdAt) \(.startedAt // .createdAt)"') || {
  echo "::warning::could not list runs; dispatching anyway (concurrency group stops a real collision)"; runs=""; }

fresh=0; busy=0; stuck=0
while read -r id status created started; do
  [ -z "${id:-}" ] && continue
  [ "$id" = "$SELF" ] && continue
  case "$status" in
    queued|waiting|pending|requested)
      age=$(( (NOW - $(date -u -d "$created" +%s)) / 60 ))
      if [ "$age" -ge "$STUCK_MIN" ]; then
        stuck=$((stuck+1))
        echo "run $id $status for ${age} min -> stuck, cancelling"
        gh run cancel "$id" -R "$REPO" >/dev/null 2>&1 \
          || gh api -X POST "repos/$REPO/actions/runs/$id/force-cancel" >/dev/null 2>&1 \
          || echo "::warning::could not cancel stuck run $id"
      else
        fresh=$((fresh+1)); echo "run $id $status for ${age} min -> next run already queued"
      fi;;
    in_progress)
      age=$(( (NOW - $(date -u -d "$started" +%s)) / 60 ))
      if [ "$SELF" != "0" ] && [ "$id" -lt "$SELF" ]; then
        # An OLDER in_progress run has usually already chained (often it dispatched this run) and may run on for
        # minutes afterwards; counting it as busy broke the chain on 21 Oct (11:40-12:08, 14:21-14:42 UTC gaps).
        echo "run $id in_progress for ${age} min -> older than this run, assumed already chained"
      elif [ "$age" -lt "$BUSY_MIN" ]; then busy=$((busy+1)); echo "run $id in_progress for ${age} min -> it will chain itself"
      else echo "run $id in_progress for ${age} min -> past timeout, ignored"; fi;;
  esac
done <<< "$runs"

if [ "$fresh" -gt 0 ] || [ "$busy" -gt 0 ]; then
  echo "not dispatching: fresh queued=$fresh, other in_progress=$busy (stuck cancelled=$stuck)"
  echo "DISPATCHED=0"
  exit 0
fi

# Retry only transient failures. 4xx (except 429) is auth/validation and is not retried.
# Backoff after attempts 1-4 is 5, 15, 30, 60s (~110s total wait, well under timeout-minutes: 12).
http_code_from_err() {
  # $1 = gh stderr/stdout; print a 3-digit code, or 0 for network/timeout/unknown
  if [[ "$1" =~ HTTP[[:space:]]([0-9]{3}) ]]; then
    echo "${BASH_REMATCH[1]}"
  else
    echo "0"
  fi
}

should_retry() {
  case "$1" in
    0|000|429|5[0-9][0-9]) return 0 ;;
    *) return 1 ;;
  esac
}

err_oneline() {
  printf '%s' "$1" | tr '\n' ' ' | sed 's/[[:space:]]\{1,\}/ /g'
}

read -r -a BACKOFF_ARR <<< "$DISPATCH_BACKOFF"
attempt=1
dispatch_err=""
dispatch_code=""
while [ "$attempt" -le "$DISPATCH_ATTEMPTS" ]; do
  dispatch_err=$(gh workflow run collect.yml -R "$REPO" --ref "$REF" 2>&1) && dispatch_ec=0 || dispatch_ec=$?
  if [ "$dispatch_ec" -eq 0 ]; then
    echo "dispatched next run (stuck cancelled=$stuck, attempt=$attempt)"
    echo "DISPATCHED=1"
    exit 0
  fi
  dispatch_code=$(http_code_from_err "$dispatch_err")
  detail=$(err_oneline "$dispatch_err")
  if [ "$attempt" -lt "$DISPATCH_ATTEMPTS" ] && should_retry "$dispatch_code"; then
    sleep_idx=$((attempt - 1))
    if [ "$sleep_idx" -lt "${#BACKOFF_ARR[@]}" ]; then
      sleep_s="${BACKOFF_ARR[$sleep_idx]}"
    else
      sleep_s="${BACKOFF_ARR[$((${#BACKOFF_ARR[@]} - 1))]}"
    fi
    if [ "$dispatch_code" -eq 0 ]; then
      echo "::warning::dispatch attempt ${attempt}/${DISPATCH_ATTEMPTS} failed (network/timeout: ${detail}); retrying in ${sleep_s}s"
    else
      echo "::warning::dispatch attempt ${attempt}/${DISPATCH_ATTEMPTS} failed (HTTP ${dispatch_code}: ${detail}); retrying in ${sleep_s}s"
    fi
    sleep "$sleep_s"
    attempt=$((attempt + 1))
    continue
  fi
  if [ "$dispatch_code" -eq 0 ]; then
    echo "::error::dispatch failed after ${attempt} attempt(s) (network/timeout: ${detail})"
  elif should_retry "$dispatch_code"; then
    echo "::error::dispatch failed after ${attempt} attempt(s) (HTTP ${dispatch_code}: ${detail})"
  else
    echo "::error::dispatch failed with HTTP ${dispatch_code} (not retried: auth/validation): ${detail}"
  fi
  echo "DISPATCHED=0"
  exit 1
done

echo "::error::dispatch failed after ${DISPATCH_ATTEMPTS} attempt(s)"
echo "DISPATCHED=0"
exit 1

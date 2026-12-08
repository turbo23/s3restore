#!/usr/bin/env bash
#
# SmartStore restore: clears S3 Delete Markers so the protected object
# versions become current again, then optionally triggers Splunk bucket
# rediscovery so peers see the restored buckets in search.
#
# Clearing a Delete Marker is non-destructive. It only removes the marker
# that hides the object; the underlying Object Lock protected data versions
# are never touched. S3 would reject that anyway.
#
# Target: --index NAME | --all-indexes
# Time:   --days N | --all-time | --from DATE [--to DATE]
# Rediscover (cluster only): --rediscover triggers init_recreate_index on the CM.
#
# AWS needs: s3:ListBucketVersions, s3:DeleteObjectVersion.
# Splunk needs: admin on the CM (REST call to /services/cluster/master/...).
#

set -euo pipefail

VERSION="1.5"

AWS_CLI="${AWS_CLI:-aws}"
SPLUNK_URL="${SPLUNK_URL:-https://localhost:8089}"

BUCKET=""
INDEX=""
ALL_INDEXES=0
DAYS=""
ALL_TIME=0
FROM=""
TO=""
SKIP_CONFIRM=0
DRY_RUN=0
REDISCOVER=0
LOG_FILE=""
AWS_ARGS=()
SPLUNK_USER=""
SPLUNK_PASS=""

usage() {
    cat <<EOF >&2
Usage: $0 --bucket NAME (--index NAME|--all-indexes)
          (--days N | --all-time | --from DATE [--to DATE])
          [--region R] [--profile P] [--yes] [--dry-run]
          [--rediscover] [--splunk-url URL] [--log FILE]
          [--version]

Time selector:
  --days N              buckets with events in the last N days
  --all-time            no time filter
  --from DATE [--to D]  explicit window (GNU date format)

Rediscover (--rediscover, cluster only):
  After clearing markers, triggers init_recreate_index on the Cluster Manager.
  CM asks all peers to list buckets in remote storage, read receipt.json,
  rebuild buckets locally and replicate to meet RF.

  Run on the CM. Credentials asked interactively (like 'splunk login').
  WARNING: will cause significant load on peers during rebuild and
  replication. Expect cluster instability for the duration.

  For standalone indexers do NOT use --rediscover. Instead restart Splunk
  on the indexer manually after the script finishes.

Preconditions before running:
  1. Reset retention (frozenTimePeriodInSecs, maxGlobalDataSizeMB) back to
     normal values and apply, so restored buckets are not frozen again.
  2. Verify Object Lock protected versions still exist in S3.
  3. Only then run this script.

Logging:
  --log FILE appends structured key=value events to FILE (one line per event,
  ISO 8601 timestamp with timezone, Splunk-ingestable, auto-extractable
  fields with no props/transforms needed). Each run has a unique run_id
  that correlates all its lines.
  Stdout stays human-readable regardless.
EOF
    exit 1
}

# Human readable stdout. Keeps the terminal output easy to follow for the operator.
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

# Structured key=value log line for Splunk ingest. ISO 8601 timestamp with zone,
# single line per event, splunk auto-extracts key=value pairs with no config.
# Values with spaces are quoted. Pass pairs as key=value key=value ...
logkv() {
    local line
    line="time=$(date '+%Y-%m-%dT%H:%M:%S%:z') run_id=$RUN_ID script=restore-smartstore version=$VERSION"
    local kv
    for kv in "$@"; do
        line+=" $kv"
    done
    [[ -n "$LOG_FILE" ]] && echo "$line" >> "$LOG_FILE"
}

# Convenience: human stdout AND structured log file in one call.
# Usage: say "human text" event=name key1=value1 key2=value2
say() {
    local human="$1"
    shift
    log "$human"
    logkv "$@"
}

# Quote a value if it contains whitespace, else pass through. For values that
# may contain spaces (paths, messages).
q() {
    local v="$1"
    if [[ "$v" == *[[:space:]]* ]]; then
        echo "\"${v//\"/\\\"}\""
    else
        echo "$v"
    fi
}

require_commands() {
    local missing=()
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if (( ${#missing[@]} > 0 )); then
        echo "missing required command(s): ${missing[*]}" >&2
        exit 1
    fi
}

require_gnu_date() {
    date -d "1 day ago" +%s >/dev/null 2>&1 || {
        echo "GNU date required (BSD/macOS date lacks -d)" >&2
        exit 1
    }
}

# Ask for Splunk credentials interactively (like 'splunk login').
# Keeps password out of CLI args, process listing, shell history and env.
prompt_splunk_credentials() {
    if [[ ! -t 0 ]]; then
        echo "--rediscover requires interactive credential prompt but stdin is not a TTY" >&2
        exit 1
    fi
    echo "Splunk login for Cluster Manager at $SPLUNK_URL"
    read -r -p "  username: " SPLUNK_USER
    [[ -z "$SPLUNK_USER" ]] && { echo "username required" >&2; exit 1; }
    read -r -s -p "  password: " SPLUNK_PASS
    echo
    [[ -z "$SPLUNK_PASS" ]] && { echo "password required" >&2; exit 1; }

    # Verify credentials with a cheap REST call so we fail fast.
    local HTTP_CODE
    HTTP_CODE=$(curl -sk -o /dev/null -w "%{http_code}" \
        -u "${SPLUNK_USER}:${SPLUNK_PASS}" \
        "${SPLUNK_URL}/services/server/info?output_mode=json")
    case "$HTTP_CODE" in
        200) ;;
        401) echo "authentication failed (HTTP 401): wrong username or password" >&2; exit 1 ;;
        000) echo "cannot reach $SPLUNK_URL (connection refused or TLS error)" >&2; exit 1 ;;
        *)   echo "unexpected response from Splunk: HTTP $HTTP_CODE" >&2; exit 1 ;;
    esac
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bucket)       BUCKET="$2"; shift 2 ;;
        --index)        INDEX="$2"; shift 2 ;;
        --all-indexes)  ALL_INDEXES=1; shift ;;
        --days)         DAYS="$2"; shift 2 ;;
        --all-time)     ALL_TIME=1; shift ;;
        --from)         FROM="$2"; shift 2 ;;
        --to)           TO="$2"; shift 2 ;;
        --region)       AWS_ARGS+=(--region "$2"); shift 2 ;;
        --profile)      AWS_ARGS+=(--profile "$2"); shift 2 ;;
        --yes)          SKIP_CONFIRM=1; shift ;;
        --dry-run)      DRY_RUN=1; shift ;;
        --rediscover)   REDISCOVER=1; shift ;;
        --log)          LOG_FILE="$2"; shift 2 ;;
        --splunk-url)   SPLUNK_URL="$2"; shift 2 ;;
        --version)      echo "$VERSION"; exit 0 ;;
        -h|--help)      usage ;;
        *)              echo "unknown option: $1" >&2; usage ;;
    esac
done

[[ -z "$BUCKET" ]] && { echo "--bucket required" >&2; usage; }
[[ -z "$INDEX" && $ALL_INDEXES -eq 0 ]] && { echo "--index or --all-indexes required" >&2; usage; }
[[ -n "$INDEX" && $ALL_INDEXES -eq 1 ]] && { echo "--index and --all-indexes are mutex" >&2; usage; }

HAS_DAYS=0;    [[ -n "$DAYS" ]] && HAS_DAYS=1
HAS_WINDOW=0;  [[ -n "$FROM" || -n "$TO" ]] && HAS_WINDOW=1
SELECTORS=$(( HAS_DAYS + ALL_TIME + HAS_WINDOW ))
(( SELECTORS == 0 )) && { echo "one of --days, --all-time, --from/--to required" >&2; usage; }
(( SELECTORS > 1 )) && { echo "--days, --all-time and --from/--to are mutually exclusive" >&2; usage; }

require_commands "$AWS_CLI" date mktemp sed wc cp rm
require_gnu_date
(( REDISCOVER == 1 && DRY_RUN == 0 )) && require_commands curl

# Run ID lets you correlate all log lines of one invocation in Splunk later.
# Short random hex; if /dev/urandom is unavailable, fall back to pid.
RUN_ID=$(head -c 4 /dev/urandom 2>/dev/null | od -An -tx1 | tr -d ' \n' || echo "$$")

if [[ -n "$LOG_FILE" ]]; then
    touch "$LOG_FILE" || { echo "cannot write log file: $LOG_FILE" >&2; exit 1; }
    log "=== restore-smartstore v$VERSION started (run_id=$RUN_ID) ==="
    log "bucket=$BUCKET index=${INDEX:-ALL} days=${DAYS:-NA} all_time=$ALL_TIME from=${FROM:-NA} to=${TO:-NA} rediscover=$REDISCOVER"
    logkv event=start \
        bucket="$(q "$BUCKET")" \
        index="$(q "${INDEX:-ALL}")" \
        all_indexes=$ALL_INDEXES \
        days="${DAYS:-NA}" \
        all_time=$ALL_TIME \
        from="$(q "${FROM:-NA}")" \
        to="$(q "${TO:-NA}")" \
        rediscover=$REDISCOVER \
        dry_run=$DRY_RUN
fi

PREFIX=""
[[ -n "$INDEX" ]] && PREFIX="$INDEX/"

FROM_EPOCH=0
TO_EPOCH=9999999999
if (( HAS_DAYS )); then
    FROM_EPOCH=$(date -d "$DAYS days ago" +%s)
fi
if [[ -n "$FROM" ]]; then
    FROM_EPOCH=$(date -d "$FROM" +%s 2>/dev/null) || { echo "invalid --from date: $FROM" >&2; exit 1; }
fi
if [[ -n "$TO" ]]; then
    TO_EPOCH=$(date -d "$TO" +%s 2>/dev/null) || { echo "invalid --to date: $TO" >&2; exit 1; }
fi

TMPFILE=$(mktemp)
FILTERED=$(mktemp)
trap 'rm -f "$TMPFILE" "$FILTERED"' EXIT

# List delete markers under the prefix.
log "listing delete markers to clear (prefix=${PREFIX:-ALL})..."
logkv event=list_start prefix="$(q "${PREFIX:-ALL}")"
LIST_ARGS=("${AWS_ARGS[@]}" --bucket "$BUCKET")
[[ -n "$PREFIX" ]] && LIST_ARGS+=(--prefix "$PREFIX")
"$AWS_CLI" s3api list-object-versions "${LIST_ARGS[@]}" \
    --query 'DeleteMarkers[].[Key,VersionId]' --output text \
    | sed -e '/^[[:space:]]*$/d' -e '/^None$/d' > "$TMPFILE"

TOTAL=$(wc -l < "$TMPFILE")
log "in scope: $TOTAL delete markers found"
logkv event=list_done markers_total=$TOTAL
[[ "$TOTAL" -eq 0 ]] && { logkv event=exit reason=no_markers code=0; exit 0; }

# Time filter via two passes over TSIDX filenames.
# TSIDX: <newest>-<oldest>-<id>.tsidx; bucket overlaps [FROM,TO] if
# oldest <= TO and newest >= FROM.
if (( ALL_TIME )); then
    cp "$TMPFILE" "$FILTERED"
else
    declare -A KEEP
    while IFS=$'\t' read -r KEY _; do
        [[ "$KEY" =~ /([0-9]+)-([0-9]+)-[0-9]+\.tsidx$ ]] || continue
        newest="${BASH_REMATCH[1]}"
        oldest="${BASH_REMATCH[2]}"
        (( oldest > TO_EPOCH )) && continue
        (( newest < FROM_EPOCH )) && continue
        [[ "$KEY" =~ ^(.*/(db|rb)/[^/]+/[^/]+/[^/]+~[^/]+)/ ]] && KEEP["${BASH_REMATCH[1]}"]=1
    done < "$TMPFILE"

    while IFS=$'\t' read -r KEY VID; do
        [[ "$KEY" =~ ^(.*/(db|rb)/[^/]+/[^/]+/[^/]+~[^/]+)/ ]] || continue
        [[ -n "${KEEP[${BASH_REMATCH[1]}]:-}" ]] && printf '%s\t%s\n' "$KEY" "$VID" >> "$FILTERED"
    done < "$TMPFILE"
fi

TO_CLEAR=$(wc -l < "$FILTERED")
log "after time filter: $TO_CLEAR markers to clear"
logkv event=filter_done markers_in_scope=$TO_CLEAR markers_filtered_out=$((TOTAL - TO_CLEAR))
[[ "$TO_CLEAR" -eq 0 ]] && { logkv event=exit reason=nothing_after_filter code=0; exit 0; }

if (( DRY_RUN )); then
    log "dry-run: no markers will be cleared, no rediscover triggered"
    log "(clearing a marker is non-destructive; protected data versions are not touched)"
    echo "sample (first 5):"
    head -5 "$FILTERED" | while IFS=$'\t' read -r KEY VID; do
        echo "  would clear: $KEY  (version=$VID)"
    done
    [[ "$TO_CLEAR" -gt 5 ]] && echo "  ... and $((TO_CLEAR - 5)) more"
    logkv event=exit reason=dry_run code=0 markers_would_clear=$TO_CLEAR
    exit 0
fi

if (( SKIP_CONFIRM == 0 )); then
    read -p "proceed? (yes/NO): " CONFIRM
    if [[ "$CONFIRM" != "yes" ]]; then
        log "aborted by user"
        logkv event=exit reason=user_abort code=0
        exit 0
    fi
fi

# Prompt for Splunk credentials before clearing markers so we fail fast on auth.
if (( REDISCOVER )); then
    prompt_splunk_credentials
    log "splunk credentials accepted (user=$SPLUNK_USER)"
    logkv event=splunk_auth status=ok user="$(q "$SPLUNK_USER")" splunk_url="$(q "$SPLUNK_URL")"
fi

# Clear markers with periodic progress.
# Each API call removes exactly the Delete Marker version. Object Lock
# ensures the underlying data versions cannot be removed by this call.
CLEARED=0
FAILED=0
PROCESSED=0
START_TS=$(date +%s)
log "clearing markers..."
logkv event=clear_start markers_to_clear=$TO_CLEAR
while IFS=$'\t' read -r KEY VID; do
    if "$AWS_CLI" s3api delete-object "${AWS_ARGS[@]}" --bucket "$BUCKET" \
        --key "$KEY" --version-id "$VID" >/dev/null 2>&1; then
        CLEARED=$((CLEARED + 1))
    else
        FAILED=$((FAILED + 1))
        logkv event=clear_fail key="$(q "$KEY")" version_id="$(q "$VID")"
    fi
    PROCESSED=$((PROCESSED + 1))
    if (( PROCESSED % 50 == 0 )); then
        ELAPSED=$(( $(date +%s) - START_TS ))
        log "progress: $PROCESSED/$TO_CLEAR (ok=$CLEARED fail=$FAILED, ${ELAPSED}s)"
        logkv event=progress processed=$PROCESSED total=$TO_CLEAR ok=$CLEARED fail=$FAILED elapsed_s=$ELAPSED
    fi
done < "$FILTERED"

ELAPSED=$(( $(date +%s) - START_TS ))
log "clear done: cleared=$CLEARED failed=$FAILED (${ELAPSED}s)"
logkv event=clear_done cleared=$CLEARED failed=$FAILED elapsed_s=$ELAPSED

if (( REDISCOVER == 0 )); then
    log "no rediscover requested"
    log "standalone: restart Splunk manually to pick up restored buckets"
    log "cluster:    re-run with --rediscover to trigger init_recreate_index on the CM"
    logkv event=exit reason=no_rediscover code=$([ $FAILED -gt 0 ] && echo 2 || echo 0)
    [[ "$FAILED" -gt 0 ]] && exit 2
    exit 0
fi

# Trigger init_recreate_index on the CM. The CM instructs peers to list
# remote storage, read receipt.json per bucket, rebuild locally and replicate.
# This is the Splunk-recommended path for cluster recovery after restore.
log "triggering init_recreate_index on Cluster Manager at $SPLUNK_URL"
log "WARNING: this will put significant load on the cluster; expect instability during rebuild"
logkv event=rediscover_start splunk_url="$(q "$SPLUNK_URL")"

HTTP_CODE=$(curl -sk -o /tmp/init_recreate_$$.resp -w "%{http_code}" \
    -u "${SPLUNK_USER}:${SPLUNK_PASS}" \
    -X POST "${SPLUNK_URL}/services/cluster/master/control/control/init_recreate_index")
RESP_BODY=$(cat /tmp/init_recreate_$$.resp 2>/dev/null || echo "")
rm -f /tmp/init_recreate_$$.resp

if [[ "$HTTP_CODE" == "200" ]]; then
    log "init_recreate_index triggered successfully (HTTP 200)"
    log "cluster is now rebuilding buckets from remote storage; expect this to take time"
    log "verify with: splunk show cluster-status; splunk search '| dbinspect index=<name>'"
    logkv event=rediscover_done status=ok http=200
else
    log "init_recreate_index failed: HTTP $HTTP_CODE"
    [[ -n "$RESP_BODY" ]] && log "response: $(echo "$RESP_BODY" | head -c 500)"
    log "marker clear was successful, but rediscover must be triggered manually"
    logkv event=rediscover_done status=fail http=$HTTP_CODE response="$(q "$(echo "$RESP_BODY" | head -c 500 | tr '\n' ' ')")"
    logkv event=exit reason=rediscover_failed code=2
    exit 2
fi

log "=== summary: markers_cleared=$CLEARED markers_failed=$FAILED rediscover=triggered ==="
logkv event=summary markers_cleared=$CLEARED markers_failed=$FAILED rediscover=triggered
logkv event=exit reason=complete code=$([ $FAILED -gt 0 ] && echo 2 || echo 0)

[[ "$FAILED" -gt 0 ]] && exit 2
exit 0

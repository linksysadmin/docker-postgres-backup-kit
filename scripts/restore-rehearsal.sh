#!/usr/bin/env bash
# restore-rehearsal.sh - proves that the newest dump can actually be restored.
#
# A dump that nobody has ever restored is not a backup. This script starts a
# throwaway postgres container, restores the newest dump into it and compares
# row counts of key tables with the live database:
#   - a key table that is empty or missing after the restore fails the check;
#   - a live table that has grown by more than REHEARSAL_TOLERANCE_PCT since the
#     dump means the dump is outdated or incomplete.
# The throwaway container and its volume are always removed, because the
# restored copy contains real data.
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
. "$KIT_DIR/lib/common.sh"
load_config

TABLES="${REHEARSAL_TABLES:?REHEARSAL_TABLES is not set}"
TOLERANCE="${REHEARSAL_TOLERANCE_PCT:-5}"
IMAGE="${REHEARSAL_IMAGE:-postgres:16-alpine}"
NAME="restore-rehearsal-$$"
ERR_LOG="$LOG_DIR/restore-rehearsal.err"

log_to "$LOG_DIR/restore-rehearsal.log" 2000

shopt -s nullglob
dumps=("$BACKUP_DIR"/*.dump)
shopt -u nullglob
if [ "${#dumps[@]}" -eq 0 ]; then
  echo "$(ts) REHEARSAL FAIL: no dumps in $BACKUP_DIR"
  exit 1
fi
latest="${dumps[-1]}"
echo "$(ts) dump: $(basename "$latest") ($(hours_since "$latest") h old)"

trap 'docker rm -f -v "$NAME" > /dev/null 2>&1 || true' EXIT

if ! docker run -d --name "$NAME" \
    -e POSTGRES_PASSWORD=rehearsal -e POSTGRES_USER="$DB_USER" -e POSTGRES_DB="$DB_NAME" \
    "$IMAGE" > /dev/null; then
  echo "$(ts) REHEARSAL FAIL: cannot start $IMAGE"
  exit 1
fi

# TCP check on purpose: during first-time init postgres listens on the socket only.
ready=0
for _ in $(seq 1 60); do
  if docker exec "$NAME" pg_isready -h 127.0.0.1 -U "$DB_USER" > /dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 1
done
if [ "$ready" = 0 ]; then
  echo "$(ts) REHEARSAL FAIL: throwaway database did not start"
  exit 1
fi

if ! docker exec -i "$NAME" pg_restore -U "$DB_USER" -d "$DB_NAME" --no-owner \
    < "$latest" > "$ERR_LOG" 2>&1; then
  echo "$(ts) REHEARSAL FAIL: pg_restore returned an error:"
  tail -n 5 "$ERR_LOG"
  exit 1
fi

count() { # $1 = container, $2 = table
  docker exec "$1" psql -U "$DB_USER" -d "$DB_NAME" -tAc "SELECT count(*) FROM $2" 2>/dev/null
}

fail=0
for t in $TABLES; do
  live=$(count "$DB_CONTAINER" "$t")
  restored=$(count "$NAME" "$t")
  if [ -z "$restored" ] || [ "$restored" = 0 ]; then
    echo "  $t: restored=${restored:-error} - empty or missing after restore"
    fail=1
  elif [ -n "$live" ] && [ "$live" -gt $(( restored * (100 + TOLERANCE) / 100 + 10 )) ]; then
    echo "  $t: live=$live restored=$restored - dump looks outdated (more than ${TOLERANCE}% behind)"
    fail=1
  else
    echo "  $t: live=${live:-?} restored=$restored - ok"
  fi
done

if [ "$fail" = 0 ]; then
  echo "$(ts) REHEARSAL OK: $(basename "$latest") restores and key tables are readable"
  exit 0
fi
echo "$(ts) REHEARSAL FAIL"
exit 1

#!/usr/bin/env bash
# backup-db.sh - daily PostgreSQL dump with verification, encryption and offsite copy.
#
#   1. pg_dump in custom format inside the database container
#   2. pg_restore --list must be able to read the dump, otherwise it is deleted
#   3. every dump that is not offsite yet is encrypted with GPG and sent to
#      Telegram and/or an rclone remote; the .sent marker is written only after
#      success, so a failed upload is retried on the next run
#   4. only the newest KEEP_DUMPS dumps are kept locally
#
# The exit code is non-zero if anything failed, so cron and the watchdog notice it.
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
. "$KIT_DIR/lib/common.sh"
load_config

KEEP_DUMPS="${KEEP_DUMPS:-30}"
log_to "$LOG_DIR/backup-db.log" 2000

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

# Encrypt with the public key only: the private key never lives on the server.
encrypt() { # $1 = input, $2 = output
  [ -n "${GPG_RECIPIENT:-}" ] || return 1
  local args=(--batch --yes --trust-model always)
  [ -n "${GPG_HOMEDIR:-}" ] && args+=(--homedir "$GPG_HOMEDIR")
  gpg "${args[@]}" -r "$GPG_RECIPIENT" -o "$2" -e "$1" 2>/dev/null
}

# 1. Dump
stamp=$(TZ="$TZ_NAME" date +%F_%H%M)
dump="$BACKUP_DIR/${DB_NAME}-${stamp}.dump"
if ! docker exec "$DB_CONTAINER" pg_dump -U "$DB_USER" -Fc "$DB_NAME" > "$dump"; then
  echo "$(ts) FAIL: pg_dump"
  rm -f "$dump"
  exit 1
fi

# 2. A dump that cannot be read is not a backup
if ! docker exec -i "$DB_CONTAINER" pg_restore --list < "$dump" > /dev/null 2>&1; then
  echo "$(ts) FAIL: dump is not readable: $(basename "$dump")"
  rm -f "$dump"
  exit 1
fi
chmod 600 "$dump"
echo "$(ts) dump ok: $(basename "$dump") ($(du -h "$dump" | cut -f1))"

# 3. Offsite copies, including older dumps that failed to upload before
use_tg=0
tg_enabled && [ -n "${TELEGRAM_BACKUP_CHAT_ID:-}" ] && use_tg=1
sent=0
failed=0
if [ "$use_tg" = 0 ] && [ -z "${RCLONE_REMOTE:-}" ]; then
  echo "$(ts) WARN: no offsite target configured, dumps stay on this server only"
else
  for f in "$BACKUP_DIR"/*.dump; do
    [ -e "$f" ] || continue
    [ -f "$f.sent" ] && continue
    if ! encrypt "$f" "$f.gpg"; then
      echo "$(ts) FAIL: GPG encryption failed or is not configured, $(basename "$f") is not sent unencrypted"
      rm -f "$f.gpg"
      failed=$((failed + 1))
      continue
    fi
    ok=1
    if [ "$use_tg" = 1 ]; then
      caption="${BACKUP_LABEL:-$DB_NAME} database dump (GPG), $(TZ="$TZ_NAME" date -r "$f" '+%F %H:%M'), $(hostname)"
      tg_send_document "$TELEGRAM_BACKUP_CHAT_ID" "$f.gpg" "$caption" || ok=0
    fi
    if [ -n "${RCLONE_REMOTE:-}" ]; then
      rclone copyto "$f.gpg" "$RCLONE_REMOTE/$(basename "$f").gpg" || ok=0
    fi
    rm -f "$f.gpg"
    if [ "$ok" = 1 ]; then
      touch "$f.sent"
      sent=$((sent + 1))
      echo "$(ts) offsite ok: $(basename "$f")"
    else
      failed=$((failed + 1))
      echo "$(ts) FAIL: offsite copy of $(basename "$f") failed, will retry on the next run"
    fi
  done
fi

# 4. Retention: file names contain the date, so name order is age order
shopt -s nullglob
dumps=("$BACKUP_DIR"/*.dump)
shopt -u nullglob
extra=$(( ${#dumps[@]} - KEEP_DUMPS ))
if [ "$extra" -gt 0 ]; then
  for old in "${dumps[@]:0:extra}"; do
    rm -f "$old" "$old.sent"
  done
fi

echo "$(ts) result: sent $sent, failed $failed"
[ "$failed" -eq 0 ]

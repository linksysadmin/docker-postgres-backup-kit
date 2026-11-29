#!/usr/bin/env bash
# Shared helpers for the backup-kit scripts. This file is sourced, not executed.

BACKUP_ENV="${BACKUP_ENV:-/etc/backup-kit/backup.env}"

# Read the config file and set defaults for optional settings.
load_config() {
  if [ ! -r "$BACKUP_ENV" ]; then
    echo "config not found or not readable: $BACKUP_ENV" >&2
    exit 1
  fi
  # shellcheck disable=SC1090
  . "$BACKUP_ENV"
  : "${DB_CONTAINER:?DB_CONTAINER is not set}"
  : "${DB_USER:?DB_USER is not set}"
  : "${DB_NAME:?DB_NAME is not set}"
  BACKUP_DIR="${BACKUP_DIR:-/var/backups/postgres}"
  LOG_DIR="${LOG_DIR:-/var/log/backup-kit}"
  STATE_DIR="${STATE_DIR:-/var/lib/backup-kit}"
  TZ_NAME="${TZ_NAME:-UTC}"
}

ts() { TZ="$TZ_NAME" date '+%F %T'; }

# Trim a log file to its last N lines and send all further output to it.
log_to() { # $1 = log file, $2 = lines to keep
  mkdir -p "$(dirname "$1")"
  if [ -f "$1" ]; then
    tail -n "${2:-2000}" "$1" > "$1.tmp" && mv "$1.tmp" "$1"
  fi
  exec >> "$1" 2>&1
}

hours_since() { # $1 = file
  echo $(( ( $(date +%s) - $(stat -c %Y "$1") ) / 3600 ))
}

tg_enabled() { [ -n "${TELEGRAM_BOT_TOKEN:-}" ]; }

tg_send_message() { # $1 = chat id, $2 = text
  curl -s -m 15 -o /dev/null -w '%{http_code}' \
    "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=$1" --data-urlencode "text=$2" | grep -q '^200$'
}

tg_send_document() { # $1 = chat id, $2 = file, $3 = caption
  local resp
  resp=$(curl -sS --max-time 120 --retry 2 \
    -F "chat_id=$1" -F "caption=$3" -F "document=@$2" \
    "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendDocument" 2>&1) || return 1
  printf '%s' "$resp" | grep -q '"ok":true'
}

#!/usr/bin/env bash
# watchdog.sh - checks every 5 minutes what the application cannot report about itself.
#
#   app         health URL from inside the server (process alive, database answers)
#   public      the same health URL through the reverse proxy and TLS, as users see it
#   containers  listed containers are running, and healthy if they have a healthcheck
#   disk:<path> disk usage below DISK_LIMIT_PCT
#   backup      the newest dump is younger than MAX_DUMP_AGE_H
#   offsite     the last backup run delivered everything offsite ("failed 0")
#   certs       TLS certificates are valid for more than CERT_MIN_DAYS days
#   rehearsal   the last restore rehearsal passed and is not older than REHEARSAL_MAX_AGE_D
#
# Alerts go to Telegram only when a check changes state (OK -> FAIL and FAIL -> OK),
# plus a reminder every ALERT_REMIND_HOURS while a problem lasts. Without Telegram
# the alerts are written to the log only. Checks without settings are skipped.
#
# Usage: watchdog.sh           run from cron, write the log, send alerts
#        watchdog.sh --print   only show the current state of every check
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
. "$KIT_DIR/lib/common.sh"
load_config

STATE="$STATE_DIR/watchdog.state"
REMIND_SEC=$(( ${ALERT_REMIND_HOURS:-6} * 3600 ))
PRINT=0
[ "${1:-}" = "--print" ] && PRINT=1
if [ "$PRINT" = 0 ]; then
  mkdir -p "$STATE_DIR"
  log_to "$LOG_DIR/watchdog.log" 3000
fi
now=$(date +%s)

declare -A RES
CHECKS=()
check() { # $1 = name, $2 = "OK" or a description of the problem
  CHECKS+=("$1")
  RES[$1]="$2"
}

http_check() { # $1 = url; prints OK or the problem
  local out code body
  out=$(curl -s -m 12 -w '\n%{http_code}' "$1" 2>/dev/null)
  code=${out##*$'\n'}
  body=${out%$'\n'*}
  if [ "$code" != 200 ]; then
    echo "HTTP ${code:-000} from $1"
  elif [ -n "${HEALTH_EXPECT:-}" ] && ! printf '%s' "$body" | grep -qF -- "$HEALTH_EXPECT"; then
    echo "unexpected answer from $1: $(printf '%s' "$body" | head -c 120)"
  else
    echo OK
  fi
}

# --- application ---
[ -n "${HEALTH_URL_INTERNAL:-}" ] && check app "$(http_check "$HEALTH_URL_INTERNAL")"
[ -n "${HEALTH_URL_PUBLIC:-}" ] && check public "$(http_check "$HEALTH_URL_PUBLIC")"

# --- containers ---
if [ -n "${WATCH_CONTAINERS:-}" ]; then
  bad=""
  for c in $WATCH_CONTAINERS; do
    st=$(docker inspect -f '{{.State.Running}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$c" 2>/dev/null)
    case "$st" in
      "true healthy" | "true none") ;;
      *) bad="$bad $c(${st:-missing})" ;;
    esac
  done
  if [ -z "$bad" ]; then check containers OK; else check containers "containers not healthy:$bad"; fi
fi

# --- disk ---
for p in ${DISK_PATHS:-/}; do
  use=$(df --output=pcent "$p" 2>/dev/null | tail -n 1 | tr -dc '0-9')
  if [ "${use:-100}" -lt "${DISK_LIMIT_PCT:-85}" ]; then
    check "disk:$p" OK
  else
    check "disk:$p" "disk $p is ${use:-?}% full"
  fi
done

# --- backups ---
shopt -s nullglob
dumps=("$BACKUP_DIR"/*.dump)
shopt -u nullglob
if [ "${#dumps[@]}" -eq 0 ]; then
  check backup "no dumps in $BACKUP_DIR"
else
  age=$(hours_since "${dumps[-1]}")
  if [ "$age" -lt "${MAX_DUMP_AGE_H:-26}" ]; then
    check backup OK
  else
    check backup "newest dump is $age h old: $(basename "${dumps[-1]}")"
  fi
fi

if [ -n "${TELEGRAM_BACKUP_CHAT_ID:-}${RCLONE_REMOTE:-}" ]; then
  last=$(grep 'result:' "$LOG_DIR/backup-db.log" 2>/dev/null | tail -n 1)
  if printf '%s' "$last" | grep -q 'failed 0'; then
    check offsite OK
  else
    check offsite "last backup run: ${last:-no result yet}"
  fi
fi

# --- certificates ---
if [ -n "${CERT_DOMAINS:-}" ]; then
  bad=""
  for d in $CERT_DOMAINS; do
    end=$(echo | timeout 10 openssl s_client -servername "$d" -connect "${CERT_CONNECT:-127.0.0.1:443}" 2>/dev/null \
          | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
    if [ -z "$end" ]; then
      bad="$bad $d(cannot read)"
      continue
    fi
    days=$(( ( $(date -d "$end" +%s) - now ) / 86400 ))
    [ "$days" -gt "${CERT_MIN_DAYS:-14}" ] || bad="$bad $d($days days left)"
  done
  if [ -z "$bad" ]; then check certs OK; else check certs "certificates:$bad"; fi
fi

# --- restore rehearsal ---
if [ -n "${REHEARSAL_TABLES:-}" ]; then
  rl="$LOG_DIR/restore-rehearsal.log"
  if [ ! -f "$rl" ]; then
    check rehearsal "restore rehearsal has never run"
  else
    days=$(( $(hours_since "$rl") / 24 ))
    rlast=$(grep 'REHEARSAL' "$rl" | tail -n 1)
    if [ "$days" -gt "${REHEARSAL_MAX_AGE_D:-32}" ]; then
      check rehearsal "restore rehearsal has not run for $days days"
    elif printf '%s' "$rlast" | grep -q 'REHEARSAL OK'; then
      check rehearsal OK
    else
      check rehearsal "last restore rehearsal: ${rlast:-no result}"
    fi
  fi
fi

if [ "$PRINT" = 1 ]; then
  for k in "${CHECKS[@]}"; do printf '%-12s %s\n' "$k" "${RES[$k]}"; done
  exit 0
fi

# --- alerts on state changes ---
label="${ALERT_LABEL:-$(hostname)}"
notify() { # $1 = text
  local via=log
  if tg_enabled && [ -n "${TELEGRAM_ALERT_CHAT_ID:-}" ] && tg_send_message "$TELEGRAM_ALERT_CHAT_ID" "$1"; then
    via=telegram
  fi
  echo "$(ts) ALERT ($via): $1"
}

declare -A OLD_ST OLD_SINCE OLD_ALERT
if [ -f "$STATE" ]; then
  while IFS='|' read -r k st since alerted; do
    [ -n "$k" ] || continue
    OLD_ST[$k]=$st
    OLD_SINCE[$k]=$since
    OLD_ALERT[$k]=$alerted
  done < "$STATE"
fi

new=""
fails=0
for k in "${CHECKS[@]}"; do
  r=${RES[$k]}
  prev=${OLD_ST[$k]:-OK}
  since=${OLD_SINCE[$k]:-$now}
  alerted=${OLD_ALERT[$k]:-0}
  if [ "$r" = OK ]; then
    if [ "$prev" = FAIL ]; then
      notify "[RECOVERED] $label: $k (problem lasted $(( (now - since) / 60 )) min)"
    fi
    new+="$k|OK|$now|0"$'\n'
  else
    fails=$((fails + 1))
    if [ "$prev" != FAIL ]; then
      since=$now
      notify "[FAIL] $label: $r"
      alerted=$now
    elif [ $((now - alerted)) -ge "$REMIND_SEC" ]; then
      notify "[STILL FAILING, $(( (now - since) / 3600 )) h] $label: $r"
      alerted=$now
    fi
    new+="$k|FAIL|$since|$alerted"$'\n'
  fi
done
printf '%s' "$new" > "$STATE"

# One line per hour even when everything is fine: proof that the watchdog itself runs.
if [ "$fails" -gt 0 ] || [ "$(date +%M)" -lt 5 ]; then
  echo "$(ts) checks failing: $fails of ${#CHECKS[@]}"
fi

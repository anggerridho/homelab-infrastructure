#!/bin/bash

LOG_FILE="/tmp/homelab_alerts.log"
KEEP_DAYS=2

[ -f "$LOG_FILE" ] || exit 0

# Batas tanggal minimum dalam format YYYY-MM-DD (misal 7 hari lalu)
CUTOFF_DATE=$(date -d "${KEEP_DAYS} days ago" +'%Y-%m-%d')

# Ambil hanya baris yang tanggalnya >= CUTOFF_DATE
# Format awal baris: [2026-12-28 13:42:19] ...
TMP_FILE="${LOG_FILE}.tmp"
awk -v cutoff="$CUTOFF_DATE" '
  /^\[[0-9]{4}-[0-9]{2}-[0-9]{2}/ {
    log_date = substr($0, 2, 10)
    if (log_date >= cutoff) print $0
    next
  }
  { print $0 }
' "$LOG_FILE" > "$TMP_FILE" && mv "$TMP_FILE" "$LOG_FILE"

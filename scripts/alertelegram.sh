#!/bin/bash

# Pastikan variabel terisi
HOST_NAME="${STB_NAME:-$(hostname)}"
RAW_MSG="${TxT:-No message}"
NOW_HUMAN=$(date +'%Y-%m-%d %H:%M:%S')
LOG_FILE="/tmp/homelab_alerts.log"

# 1. Simpan ke file log lokal sebagai backup mentah
echo "[${NOW_HUMAN}] [${HOST_NAME}] ${RAW_MSG}" >> "${LOG_FILE}"

# 2. Tentukan severity otomatis berdasarkan isi pesan
SEVERITY="INFO"
if echo "${RAW_MSG}" | grep -qiE "ALERT|DOWN|OFFLINE|RTO|JENUH|MELEBIHI"; then
    SEVERITY="CRITICAL"
elif echo "${RAW_MSG}" | grep -qiE "WARNING|LAMBAT|BURUK"; then
    SEVERITY="WARNING"
elif echo "${RAW_MSG}" | grep -qiE "RECOVERY|ONLINE|NORMAL|CONNECTED"; then
    SEVERITY="RECOVERY"
fi

# Hapus prefix tanggal [20261228_14:24:39] - khusus untuk kolom message di InfluxDB
CLEAN_MSG=$(echo "${RAW_MSG}" | sed -E 's/^\[[0-9]{8}_[0-9]{2}:[0-9]{2}:[0-9]{2}\][[:space:]]*-[[:space:]]*//')

# Ganti newline (\n dan %0A) jadi spasi, lalu escape karakter khusus untuk InfluxDB Line Protocol
SAFE_MSG=$(echo "${CLEAN_MSG}" | tr '\n' ' ' | sed 's/%0A/ /g; s/\\/\\\\/g; s/"/\\"/g')

# 4. Kirim ke InfluxDB (measurement: system_alerts)
curl -s --connect-timeout 5 --max-time 10 \
    -XPOST "${DB_HOST}/write?db=${DB_NAME}" \
    --data-binary "system_alerts,host=${HOST_NAME},severity=${SEVERITY} message=\"${SAFE_MSG}\"" > /dev/null 2>&1

# 5. (Opsional) Tetap kirim ke Telegram tanpa loop blocking (hapus baris di bawah jika ingin full InfluxDB saja)
# if [ -n "${token}" ] && [ -n "${chat_id}" ]; then
#     RESPONSE=$(curl -s --connect-timeout 5 --max-time 10 \
#         -d "chat_id=${chat_id}" \
#         -d "text=${RAW_MSG}" \
#         "https://api.telegram.org/bot${token}/sendMessage")
#     echo "[${NOW_HUMAN}] Telegram Response: ${RESPONSE}" >> /tmp/telegram.log
# fi

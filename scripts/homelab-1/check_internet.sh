#!/bin/bash

check_internet(){
# ==========================================
# KONFIGURASI
# ==========================================
STB_NAME="STB-1"                  # Ubah menjadi STB-2 jika dipasang di STB kedua
TARGET_PING="cloudflare.com"
REDIS_KEY="internet_down_state_${STB_NAME}"
NOW=$(date +'%Y%m%d_%H:%M:%S')

# ==========================================
# PING & CEK STATUS
# ==========================================
if ping -c 4 -i 0.5 -W 1 "${TARGET_PING}" > /dev/null 2>&1; then
    STATUS_CODE=1 # Internet OK
else
    STATUS_CODE=0 # Internet Putus
fi

# Pastikan koneksi ke Redis sehat sebelum lanjut (mencegah false trigger saat Redis timeout)
if ! redis-cli -h "${REDIS_HOST}" PING > /dev/null 2>&1; then
    echo "[${NOW}] Error: Tidak dapat terhubung ke Redis (${REDIS_HOST})"
    return 1
fi

# ==========================================
# LOGIKA INITIAL & ANTI-SPAM (ATOMIC)
# ==========================================

# 1. JIKA KONDISI ONLINE (STATUS = 1)
if [ "$STATUS_CODE" -eq 1 ]; then

    # Gunakan DEL secara atomic: return 1 jika key memang ada (baru pulih dari offline)
    WAS_OFFLINE=$(redis-cli -h "${REDIS_HOST}" DEL "${REDIS_KEY}")

    if [ "$WAS_OFFLINE" -eq 1 ]; then
        MSG="[${NOW}] - ✅ RECOVERY: ${STB_NAME} berhasil konek ke internet (${TARGET_PING})."
        TxT="${MSG}" ${HOMELAB}/alertelegram.sh

        curl -s -i -XPOST "${DB_HOST}/write?db=${DB_NAME}" \
        --data-binary "internet_monitor,host=${STB_NAME} status=${STATUS_CODE}" > /dev/null 2>&1
    else
        # Tetap catat status=1 ke InfluxDB agar grafik Grafana kontinyu
        curl -s -i -XPOST "${DB_HOST}/write?db=${DB_NAME}" \
        --data-binary "internet_monitor,host=${STB_NAME} status=${STATUS_CODE}" > /dev/null 2>&1
    fi

# 2. JIKA KONDISI OFFLINE (STATUS = 0)
else

    # SET ... NX (Not Exists) bersifat atomic di level Redis:
    # Hanya proses PERTAMA yang berhasil mendapatkan nilai "OK", proses berikutnya akan dapat nilai kosong.
    LOCK_ACQUIRED=$(redis-cli -h "${REDIS_HOST}" SET "${REDIS_KEY}" "1" NX)

    if [ "$LOCK_ACQUIRED" == "OK" ]; then
        MSG="[${NOW}] - 🚨 ALERT: ${STB_NAME} gagal konek ke internet (RTO ke ${TARGET_PING})!"
        TxT="${MSG}" ${HOMELAB}/alertelegram.sh

        curl -s -i -XPOST "${DB_HOST}/write?db=${DB_NAME}" \
        --data-binary "internet_monitor,host=${STB_NAME} status=${STATUS_CODE}" > /dev/null 2>&1
    fi

fi
}

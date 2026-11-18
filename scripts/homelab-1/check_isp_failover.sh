#!/bin/bash

cek_isp_failover(){
    echo "[$(date +'%Y%m%d_%H:%M:%S')] - Memproses data status Failover dari cache..."

    # 1. KONSUMSI DARI RAW_DATA
    ISP_DATA=$(echo "$RAW_DATA" | grep "^ISP_FAILOVER|")
    
    STATUS_INDIHOME=$(echo "$ISP_DATA" | awk -F'|' '{print $2}')
    STATUS_ISPBACKUP=$(echo "$ISP_DATA" | awk -F'|' '{print $3}')

    [ -z "$STATUS_INDIHOME" ] && STATUS_INDIHOME=0
    [ -z "$STATUS_ISPBACKUP" ] && STATUS_ISPBACKUP=0

    # =========================================================================
    # --- VALIDASI ULANG KHUSUS ISP_BACKUP (ANTI FALSE ALARM REFRESH BTS) ---
    # =========================================================================
    if [ "$STATUS_ISPBACKUP" -eq 0 ]; then
        echo "[$(date +'%Y%m%d_%H:%M:%S')] - [ISP_Backup] Terdeteksi 0 di cache. Memicu validasi ulang 'check-isp2' di MikroTik..."
        
        # 1. Trigger manual script check-isp2 di MikroTik via SSH
        # Pastikan variabel MIKROTIK_PSSWD dan MIKROTIK_HOST sudah tersedia di environment script utama
        sshpass -p "$(echo ${MIKROTIK_PSSWD} | base64 -d)" ssh -o StrictHostKeyChecking=no -o ConnectTimeout=5 "${MIKROTIK_HOST}" "/system script run check-isp2" > /dev/null 2>&1

        # 2. Beri jeda 30 detik agar MikroTik selesai melakukan disable/enable interface & fetch ulang
        echo "[$(date +'%Y%m%d_%H:%M:%S')] - Menunggu 30 detik untuk proses pemulihan modem 4G..."
        sleep 30

        # 3. Ambil nilai terbaru variabel global statusISPBackup langsung dari Environment MikroTik
        RECHECK_STATUS=$(sshpass -p "$(echo ${MIKROTIK_PSSWD} | base64 -d)" ssh -o StrictHostKeyChecking=no -o ConnectTimeout=5 "${MIKROTIK_HOST}" ":put \$statusISPBackup" 2>/dev/null | tr -d '\r\n ')

        # Validasi hasil pengecekan ulang
        if [ "$RECHECK_STATUS" == "1" ]; then
            echo "[$(date +'%Y%m%d_%H:%M:%S')] - [ISP_Backup] Validasi Ulang BERHASIL (Status = 1). False alarm dibatalkan!"
            STATUS_ISPBACKUP=1
        else
            echo "[$(date +'%Y%m%d_%H:%M:%S')] - [ISP_Backup] Validasi Ulang TETAP DOWN (Status = ${RECHECK_STATUS:-0}). Melanjutkan proses alert..."
            STATUS_ISPBACKUP=0
        fi
    fi

    # FUNGSI PROCESSOR (GRAFANA + REDIS + TELEGRAM)
    process_isp() {
        local NAMA_ISP=$1
        local STATUS_CODE=$2
        local METODE=$3

        # --- A. KIRIM KE GRAFANA (INFLUXDB) ---
        curl -s -i -XPOST "${DB_HOST}/write?db=${DB_NAME}" \
        --data-binary "isp_status,provider=$NAMA_ISP value=$STATUS_CODE" > /dev/null 2>&1

        # --- B. STATE MACHINE (REDIS) ---
        local REDIS_KEY="state_isp_$NAMA_ISP"
        local LAST_STATE=$(redis-cli -h ${REDIS_HOST} GET $REDIS_KEY)

        if [ "$STATUS_CODE" -eq 0 ]; then
            # JIKA DOWN
            if [ "$LAST_STATE" != "0" ]; then
                MSG="🚨 *ALERT FAILOVER*%0A%0AISP: *$NAMA_ISP*%0AStatus: *DOWN*%0AMetode: $METODE"
                TxT="$(echo "${MSG}")" ${HOMELAB}/alertelegram.sh
                redis-cli -h ${REDIS_HOST} SET $REDIS_KEY "0" > /dev/null 2>&1
                echo "[$NAMA_ISP] DOWN! Alert terkirim."
            else
                echo "[$NAMA_ISP] Masih DOWN. (Silent Mode)"
            fi
        else
            # JIKA UP
            if [ "$LAST_STATE" == "0" ]; then
                MSG="✅ *RECOVERY SUCCESS*%0A%0AISP: *$NAMA_ISP*%0AStatus: *UP (Connected)*%0AMetode: $METODE"
                TxT="$(echo "${MSG}")" ${HOMELAB}/alertelegram.sh
                echo "[$NAMA_ISP] UP kembali! Alert Recovery terkirim."
            else
                echo "[$NAMA_ISP] Normal (UP)."
            fi
            redis-cli -h ${REDIS_HOST} SET $REDIS_KEY "1" > /dev/null 2>&1
        fi
    }

    # Eksekusi fungsi dengan parameter yang sudah disiapkan
    process_isp "IndiHome" "$STATUS_INDIHOME" "ICMP Ping (8.8.8.8)"
    process_isp "ISP_Backup" "$STATUS_ISPBACKUP" "HTTP Fetch (gstatic.com)"

    echo "[$(date +'%Y%m%d_%H:%M:%S')] - Selesai mengecek ISP."
}

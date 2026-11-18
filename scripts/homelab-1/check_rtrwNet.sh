#!/bin/bash

rtrw(){
    # --- 0. EXEC HEALTH CHECK INFLUXDB TERPISAH ---
    INFLUX_ONLINE=true
    if ! ${HOMELAB}/check_influx.sh; then
        echo "[WARNING] InfluxDB Down/Unreachable! Penulisan log ke InfluxDB di-skip sementara."
        INFLUX_ONLINE=false
    fi

    LIST_CLIENT="$(cat ${HOMELAB}/listCheck.conf | grep -E 'E1|E2' | grep -vi '#')"
    
    # Konfigurasi CCTV untuk validasi PLN
    CCTV_IPS=("192.168.88.201" "192.168.88.203" "192.168.10.13" "192.168.10.12")
    PLN_FLAG="pln_outage_flag"
    IS_PLN_DOWN=false

    echo "[$(date +'%Y%m%d_%H:%M:%S')] - Memproses status klien RTRW dari cache memori..."

    # 1. Ekstrak data RTRW dari RAW_DATA
    ALL_ACTIVE_CLIENTS=$(echo "$RAW_DATA" | awk '/---RTRW_START---/{flag=1; next} /---RTRW_END---/{flag=0} flag')

    # Menggunakan <<< agar loop berjalan di shell utama
    while read -r LOOP_CLIENT; do
        [ -z "$LOOP_CLIENT" ] && continue

        HAS_INACTIVE_ALERT="0"
        HAS_FAKE_ALERT="0"
        HAS_SLOW_ALERT="0"
        
        READ_CLIENT="$(echo "${LOOP_CLIENT}" | sed 's/|/ /g')"
        SSID="$(echo "${LOOP_CLIENT}" | awk -F'|' '{print $1}')"
        SAFE_CLIENT=$(echo "${SSID}" | tr -cd 'A-Za-z0-9_-')
        TARGET_IP="$(echo "${LOOP_CLIENT}" | awk -F'|' '{print $2}')"
            
        # Kunci Redis
        INACTIVE_FLAG="inactive_flag_${SAFE_CLIENT}"
        SLOW_FLAG="slow_flag_${SAFE_CLIENT}"
        FAKE_FLAG="fake_connect_flag_${SAFE_CLIENT}"

        CHECK_ACTIVE=$(echo "$ALL_ACTIVE_CLIENTS" | grep -E "${TARGET_IP}")
            
        STATUS_CODE=0
        FAKE_CONNECT=0
        PACKET_LOSS=100
        AVG_LATENCY=0

        # --- VALIDASI PING (FITUR FAKE CONNECT & KUALITAS JARINGAN) ---
        if [ -n "${CHECK_ACTIVE}" ]; then
            if ping -c 8 -i 0.5 -W 1 "${TARGET_IP}" > /dev/null 2>&1; then
                STATUS_CODE=1 # Benar-benar online
                
                PING_RESULT=$(ping -c 10 -s 1472 -i 0.2 -W 1 "${TARGET_IP}")
                PACKET_LOSS=$(echo "$PING_RESULT" | grep -oP '\d+(?=% packet loss)')
                AVG_LATENCY=$(echo "$PING_RESULT" | tail -1 | awk -F '/' '{print $5}' | cut -d '.' -f 1)
                
                # Fallback nilai jika output kosong
                [ -z "$PACKET_LOSS" ] && PACKET_LOSS=100
                [ -z "$AVG_LATENCY" ] && AVG_LATENCY=0
                
                HAS_SLOW_ALERT=$(redis-cli -h ${REDIS_HOST} GET $SLOW_FLAG)
                
                # --- UBAH KE RTO JIKA LOSS 100% ---
                if [ "$PACKET_LOSS" -eq 100 ]; then
                    STATUS_CODE=0
                    FAKE_CONNECT=1
                    AVG_LATENCY=0
                # elif [[ "$PACKET_LOSS" -gt 20 ]] || [[ "$AVG_LATENCY" -gt 150 ]]; then
                elif [[ "$PACKET_LOSS" -gt 50 ]]; then
                    if [ "$HAS_SLOW_ALERT" != "1" ]; then
                        MSG="[$(date +'%Y%m%d_%H:%M:%S')] - ⚠️ WARNING: Koneksi ${READ_CLIENT} (${TARGET_IP}) terindikasi lambat/buruk! Loss: ${PACKET_LOSS}% | Latency: ${AVG_LATENCY}ms"
                        echo "${MSG}"
                        TxT="$(echo "${MSG}")" ${HOMELAB}/alertelegram.sh
                        redis-cli -h ${REDIS_HOST} SET $SLOW_FLAG "1" EX 3600 > /dev/null 2>&1
                    fi
                else
                    redis-cli -h ${REDIS_HOST} DEL $SLOW_FLAG > /dev/null 2>&1
                fi
            else
                STATUS_CODE=0 # Fake Connect (Offline)
                FAKE_CONNECT=1
                PACKET_LOSS=100
                AVG_LATENCY=0
            fi
        fi

        # --- A. INTEGRASI GRAFANA (INFLUXDB) ---
        # Data tetap dikirim ke InfluxDB apapun kondisinya (PLN mati/hidup), agar grafana update
        if [ "$INFLUX_ONLINE" = true ]; then
            curl -s -i -XPOST "${DB_HOST}/write?db=${DB_NAME}" \
            --data-binary "client_hotspot,nama=${SAFE_CLIENT} status=${STATUS_CODE},loss=${PACKET_LOSS},latency=${AVG_LATENCY}" > /dev/null 2>&1
        fi

        # --- B. VALIDASI PLN MATI ---
        # Jika pelanggan RTO, cek status perangkat pembanding PLN (Xiaomi SmartPlug & CCTV)
        if [ "$STATUS_CODE" -eq 0 ]; then
            if [ "$IS_PLN_DOWN" = false ]; then
                # Perangkat Utama PLN (Xiaomi SmartPlug wajib mati untuk klaim PLN Padam)
                SMARTPLUG_IP="192.168.10.12"
                
                # Cek apakah SmartPlug PLN mati
                if ! ping -c 2 -i 0.2 -W 1 "${SMARTPLUG_IP}" > /dev/null 2>&1; then
                    # Jika SmartPlug mati, hitung CCTV lain untuk konfirmasi tambahan
                    DEAD_CCTV_COUNT=1
                    CCTV_CHECK_LIST=("192.168.88.201" "192.168.88.203" "192.168.10.11")
                    
                    for IP in "${CCTV_CHECK_LIST[@]}"; do
                        if ! ping -c 2 -i 0.2 -W 1 "${IP}" > /dev/null 2>&1; then
                            ((DEAD_CCTV_COUNT++))
                        fi
                    done

                    # Jika SmartPlug mati + minimal 1 CCTV lain mati (Total >= 2) -> VALID PLN PADAM
                    if [ "$DEAD_CCTV_COUNT" -ge 2 ]; then
                        IS_PLN_DOWN=true
                        HAS_PLN_ALERT=$(redis-cli -h ${REDIS_HOST} GET $PLN_FLAG)

                        if [ "$HAS_PLN_ALERT" != "1" ]; then
                            MSG="[$(date +'%Y%m%d_%H:%M:%S')] - 🔌 WARNING: PLN Padam / Listrik Mati! Pengecekan pelanggan di-skip."
                            echo "${MSG}"
                            TxT="$(echo "${MSG}")" ${HOMELAB}/alertelegram.sh
                            redis-cli -h ${REDIS_HOST} SET $PLN_FLAG "1" > /dev/null 2>&1
                        fi
                    fi
                else
                    # SMARTPLUG MASIH HIDUP -> PLN Normal! (Berarti EAP110 sedang Reboot Schedule)
                    # Deteksi waktu reboot (misal antara jam 04:56 - 05:02)
                    CURRENT_TIME=$(date +%H%M)
                    if [[ "$CURRENT_TIME" -ge 0456 ]] && [[ "$CURRENT_TIME" -le 0502 ]]; then
                        echo "[$(date +'%Y%m%d_%H:%M:%S')] - ${READ_CLIENT} RTO karena EAP110 Reboot Schedule (Alert ditahan)."
                        continue
                    fi
                fi
            fi
        fi
        
        # --- c. LOGIKA REDIS (ANTI-SPAM & STATE MACHINE) ---
        if [ "$STATUS_CODE" -eq 1 ]; then
            # Ambil nilai dengan fallback 0 jika null/kosong
            HAS_INACTIVE_ALERT=$(redis-cli -h ${REDIS_HOST} GET $INACTIVE_FLAG 2>/dev/null)
            HAS_FAKE_ALERT=$(redis-cli -h ${REDIS_HOST} GET $FAKE_FLAG 2>/dev/null)
            
            [ -z "$HAS_INACTIVE_ALERT" ] && HAS_INACTIVE_ALERT="0"
            [ -z "$HAS_FAKE_ALERT" ] && HAS_FAKE_ALERT="0"
                
            # Cek apakah sebelumnya pelanggan sempat Inactive ATAU Fake Connect
            if [ "$HAS_INACTIVE_ALERT" == "1" ] || [ "$HAS_FAKE_ALERT" == "1" ]; then
                MSG="[$(date +'%Y%m%d_%H:%M:%S')] - ${READ_CLIENT} Connected"
                echo "${MSG}"
                TxT="$(echo "${MSG}")" ${HOMELAB}/alertelegram.sh
                
                # Reset Flag Inactive & Fake Connect di Redis
                redis-cli -h ${REDIS_HOST} DEL $INACTIVE_FLAG > /dev/null 2>&1
                redis-cli -h ${REDIS_HOST} DEL $FAKE_FLAG > /dev/null 2>&1
            else
                echo "[$(date +'%Y%m%d_%H:%M:%S')] - ${READ_CLIENT} Connected"
            fi
                
        else
            # JIKA OFFLINE ATAU FAKE CONNECT
            
            # Bypass alert individu jika terkonfirmasi PLN Padam
            if [ "$IS_PLN_DOWN" = true ]; then
                echo "[$(date +'%Y%m%d_%H:%M:%S')] - ${READ_CLIENT} Offline karena PLN Padam (Alert ditahan)."
                # Jangan set flag FAKE_FLAG agar saat PLN nyala tidak spam 'Connected' berkali-kali jika tak diperlukan, 
                # atau biarkan kosong agar sinkron dengan grafana.
                continue
            fi
            
            # --- Jika PLN Normal, jalankan alert individu seperti biasa ---
            if [ "$FAKE_CONNECT" -eq 1 ]; then
                HAS_FAKE_ALERT=$(redis-cli -h ${REDIS_HOST} GET $FAKE_FLAG)
                if [ "$HAS_FAKE_ALERT" != "1" ]; then
                    MSG="[$(date +'%Y%m%d_%H:%M:%S')] - ⚠️ ALERT: ${READ_CLIENT} (${TARGET_IP}) is FAKE CONNECT (Timeout)!"
                    echo "${MSG}"
                    TxT="$(echo "${MSG}")" ${HOMELAB}/alertelegram.sh
                    redis-cli -h ${REDIS_HOST} SET $FAKE_FLAG "1" > /dev/null 2>&1
                else
                    echo "[$(date +'%Y%m%d_%H:%M:%S')] - ${READ_CLIENT} Fake Connect (Tertahan Anti-Spam)"
                fi
            else
                HAS_INACTIVE_ALERT=$(redis-cli -h ${REDIS_HOST} GET $INACTIVE_FLAG)
                if [ "$HAS_INACTIVE_ALERT" != "1" ]; then
                    MSG="[$(date +'%Y%m%d_%H:%M:%S')] - ${READ_CLIENT} Inactive"
                    echo "${MSG}"
                    TxT="$(echo "${MSG}")" ${HOMELAB}/alertelegram.sh
                    redis-cli -h ${REDIS_HOST} SET $INACTIVE_FLAG "1" > /dev/null 2>&1
                else
                    MSG="[$(date +'%Y%m%d_%H:%M:%S')] - ${READ_CLIENT} Inactive (Tertahan Anti-Spam)"
                    echo "${MSG}"
                fi
            fi
        fi
    done <<< "$LIST_CLIENT"
}

#!/usr/bin/env bash
###############################################################################
# server-health-check.sh
# Collects system health metrics and sends a formatted report via Telegram,
# Discord, Webhook, or Email (SMTP).
#
# PREREQUISITES (run as root):
#   apt install -y curl iproute2 procps util-linux smartmontools mdadm cron
#
# QUICK INSTALL:
#   sudo ./install.sh
#
# EXIT STATUS: 0 = everything OK, 1 = warnings or critical results,
#              2 = could not run, or a report could not be sent
###############################################################################

set -uo pipefail

# cron runs jobs with a minimal PATH (/usr/bin:/bin) that omits /usr/sbin,
# where smartctl and mdadm live. Set a known PATH so `command -v` and the
# tool calls work identically from cron and an interactive root shell.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# --- Config & Channel Validation ---------------------------------------------
NOTIFY_CHANNEL="${NOTIFY_CHANNEL:-}"
if [[ -z "$NOTIFY_CHANNEL" && -n "${TELEGRAM_BOT_TOKEN:-}" ]]; then
    # Backwards compatibility for .env files without NOTIFY_CHANNEL
    NOTIFY_CHANNEL="telegram"
fi

if [[ -z "$NOTIFY_CHANNEL" ]]; then
    printf 'Error: Set NOTIFY_CHANNEL (telegram, discord, webhook, or email) before running.\n' >&2
    exit 2
fi

# Stops with exit status 2 if setting $1, needed for channel $2, is empty.
require() {
    [[ -n "${!1:-}" ]] && return 0
    printf 'Error: Set %s for %s notifications.\n' "$1" "$2" >&2
    exit 2
}

declare -a CHANNELS=()
IFS=', ' read -r -a raw_channels <<< "$NOTIFY_CHANNEL"
for raw_ch in "${raw_channels[@]}"; do
    [[ -z "$raw_ch" ]] && continue
    ch="${raw_ch,,}"
    case "$ch" in
        telegram)
            require TELEGRAM_BOT_TOKEN Telegram
            require TELEGRAM_CHAT_ID Telegram
            ;;
        discord)
            require DISCORD_WEBHOOK_URL Discord
            ;;
        webhook)
            require WEBHOOK_URL Webhook
            ;;
        email)
            require EMAIL_SMTP_URL Email
            require EMAIL_FROM Email
            require EMAIL_TO Email
            ;;
        *)
            printf 'Error: Unsupported NOTIFY_CHANNEL value "%s". Expected telegram, discord, webhook, or email.\n' "$raw_ch" >&2
            exit 2
            ;;
    esac
    CHANNELS+=("$ch")
done

if (( ${#CHANNELS[@]} == 0 )); then
    printf 'Error: No valid notification channel configured in NOTIFY_CHANNEL.\n' >&2
    exit 2
fi

HOST="$(hostname -s)"
OSVER="$(grep PRETTY_NAME /etc/os-release 2>/dev/null | cut -d'"' -f2 || echo 'unknown')"
UPTIME_STR="$(uptime -p 2>/dev/null || uptime | sed 's/.*,//' | xargs)"

HAS_SM=$(command -v smartctl &>/dev/null && echo 1 || echo 0)
HAS_MD=$(command -v mdadm &>/dev/null && echo 1 || echo 0)
HAS_ZPOOL=$(command -v zpool &>/dev/null && echo 1 || echo 0)

# Thresholds
TEMP_WARN_C=55
TEMP_CRIT_C=70
DISK_WARN_PCT=80
DISK_CRIT_PCT=95
MEM_WARN_PCT=80
MEM_CRIT_PCT=90
LOAD_WARN_RATIO=4   # load avg per core

overall_status="OK"

RPT=""
declare -a ISSUES=()

# --- Helpers -----------------------------------------------------------------
add_result() {
    local severity="$1"
    local icon="$2"
    local text="$3"

    RPT+="${icon} ${text}"$'\n'
    printf "%s %s\n" "$icon" "$text"

    case "$severity" in
        CRITICAL)
            overall_status="CRITICAL"
            ISSUES+=("$text")
            ;;
        WARN)
            [[ "$overall_status" == "OK" ]] && overall_status="WARN"
            ISSUES+=("$text")
            ;;
    esac
}

ok_icon()   { add_result "OK" "✅" "$1"; }
info_icon() { add_result "OK" "ℹ️" "$1"; }
warn_icon() { add_result "WARN" "⚠️" "$1"; }
crit_icon() { add_result "CRITICAL" "🔴" "$1"; }

# Runs a command with a time limit in seconds, so a dead network mount or a
# failing drive cannot hang the report. Exit status is 124 or 137 on a timeout.
limit() { timeout --foreground -k 2 "$@"; }
timed_out() { [[ "$1" == 124 || "$1" == 137 ]]; }

# Virtual machines and containers have no SMART data of their own.
IS_VIRTUAL=0
systemd-detect-virt -q 2>/dev/null && IS_VIRTUAL=1

# Raw value of ATA SMART attribute $1 from `smartctl -A` output $2 (0 if absent).
smart_raw() {
    local v
    v=$(awk -v id="$1" '$1 == id { v = $10; sub(/[^0-9].*/, "", v); print v; exit }' <<< "$2")
    [[ "$v" =~ ^[0-9]+$ ]] && echo "$v" || echo 0
}

truncate_text() {
    local text="$1"
    local max_len="$2"
    local suffix=$'\n... (truncated)'
    local keep_len=$(( max_len - ${#suffix} ))

    if (( ${#text} > max_len )); then
        printf '%s%s' "${text:0:keep_len}" "$suffix"
    else
        printf '%s' "$text"
    fi
}

json_escape() {
    printf '%s' "$1" | sed \
        -e 's/\\/\\\\/g' \
        -e 's/"/\\"/g' \
        -e $'s/\r/\\\\r/g' \
        -e $'s/\t/\\\\t/g' \
    | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }'
}

# --- 1. System overview ------------------------------------------------------
RPT+="SYSTEM"$'\n'
RPT+="OS: ${OSVER}"$'\n'
RPT+="Uptime: ${UPTIME_STR}"$'\n'

CPU_MODEL="$(grep -m1 '^model name' /proc/cpuinfo | cut -d':' -f2- | xargs 2>/dev/null || echo 'unknown')"
N_CORES="$(grep -Ec '^processor' /proc/cpuinfo)"
LOAD1="$(awk '{print $1}' < /proc/loadavg)"
CUR_RATIO=$(awk "BEGIN{printf \"%.2f\", ${LOAD1}/${N_CORES}}")

RPT+="CPU: ${CPU_MODEL}"$'\n'
RPT+="Cores: ${N_CORES}"$'\n'

# Check load ratio (store awk output first to avoid nested $() issues)
LOAD_HIGH=$(awk "BEGIN{v=${LOAD1}/${N_CORES}; print (v > ${LOAD_WARN_RATIO}) ? 1 : 0}")
if [ "$LOAD_HIGH" -eq 1 ]; then
    warn_icon "Load: ${CUR_RATIO}/core (high)"
else
    ok_icon "Load: ${CUR_RATIO}/core"
fi

# --- 2. Memory ---------------------------------------------------------------
RPT+=$'\nMEMORY\n'
TOTAL_KB=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
AVAIL_KB=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null \
    || awk '/^MemFree:/ && !f{ f=1; print $2 }' /proc/meminfo)
USED_KB=$(( TOTAL_KB - AVAIL_KB ))

if (( TOTAL_KB > 0 )); then
    MEM_PCT=$(awk "BEGIN{printf \"%.0f\", (${USED_KB}/${TOTAL_KB})*100}")
else
    MEM_PCT=0
fi

TOTAL_GIB=$(awk "BEGIN{printf \"%.1f\", ${TOTAL_KB}/1024/1024}")

if (( TOTAL_KB >= 8 * 1024 * 1024 )); then
    USED_H=$(awk "BEGIN{printf \"%.1f GiB\", $USED_KB/1024/1024}")
else
    USED_H=$(awk "BEGIN{printf \"%.0f MiB\", $USED_KB/1024}")
fi

MEMORY_TEXT="Memory: ${USED_H} of ${TOTAL_GIB} GiB used (${MEM_PCT}%)"

if (( MEM_PCT >= MEM_CRIT_PCT )); then
    crit_icon "${MEMORY_TEXT} — critical"
elif (( MEM_PCT >= MEM_WARN_PCT )); then
    warn_icon "${MEMORY_TEXT} — elevated"
else
    ok_icon "$MEMORY_TEXT"
fi

# --- 3. Filesystems (df) -----------------------------------------------------
RPT+=$'\nFILESYSTEMS\n'

# Memory-backed and read-only image filesystems are left out.
DF_ARGS=(-h "--output=source,fstype,size,used,pcent,target"
    -x tmpfs -x devtmpfs -x squashfs -x efivarfs -x iso9660 -x udf)

DF_OUT="$(limit 20 df "${DF_ARGS[@]}" 2>/dev/null)"
if timed_out "$?"; then
    warn_icon "A network mount did not respond, so only local disks were checked"
    DF_OUT="$(limit 20 df -l "${DF_ARGS[@]}" 2>/dev/null)"
fi

fs_count=0
# The mount point is last so that one containing spaces is read whole.
while read -r FS_DEV FS_TYPE FS_SIZE FS_USED FS_PCT FS_MNT; do
    FS_PCT="${FS_PCT%\%}"
    [[ "$FS_PCT" =~ ^[0-9]+$ && -n "$FS_MNT" ]] || continue
    if [[ "$FS_MNT" != "/" ]]; then
        # Container layers, as Docker uses, repeat the disk they are stored on.
        [[ "$FS_TYPE" == "overlay" ]] && continue
        # Every ZFS dataset shows its pool's space, which the ZFS section
        # covers, so list only the ones that are filling up.
        [[ "$FS_TYPE" == "zfs" ]] && (( FS_PCT < DISK_WARN_PCT )) && continue
    fi
    (( fs_count += 1 ))

    if (( FS_PCT >= DISK_CRIT_PCT )); then
        crit_icon "${FS_MNT} (${FS_DEV}): ${FS_PCT}% used (${FS_USED} of ${FS_SIZE})"
    elif (( FS_PCT >= DISK_WARN_PCT )); then
        warn_icon "${FS_MNT} (${FS_DEV}): ${FS_PCT}% used (${FS_USED} of ${FS_SIZE})"
    else
        ok_icon "${FS_MNT}: ${FS_PCT}% used"
    fi
done < <(tail -n +2 <<< "$DF_OUT")

(( fs_count )) || warn_icon "Could not read disk space use"

# --- 4. SMART / drive health & temperatures ------------------------------------
RPT+=$'\nDRIVES\n'

if (( HAS_SM == 0 && IS_VIRTUAL )); then
    info_icon "Virtual server: drive health is checked on the host"
elif (( HAS_SM == 0 )); then
    warn_icon "smartctl not installed"
else
    # ZFS zvols (/dev/zd*) are virtual block devices and do not expose SMART.
    # Zero-size disks (for example an empty SD card reader) have no SMART data.
    mapfile -t smart_devices < <(
        limit 10 lsblk -dnpbo NAME,TYPE,SIZE 2>/dev/null \
            | awk '$2 == "disk" && $3 > 0 && $1 !~ /^\/dev\/zd[0-9]+$/ {print $1}'
    )

    if (( ${#smart_devices[@]} == 0 && IS_VIRTUAL )); then
        info_icon "Virtual server: no physical disks to check"
    elif (( ${#smart_devices[@]} == 0 )); then
        warn_icon "No physical disks found"
    fi

    # Drives behind a MegaRAID or Dell PERC controller, as "PATH TYPE". They are
    # found with a scan the first time a disk turns out to be a RAID volume, and
    # checked after the disks above.
    raid_drives=()
    raid_scanned=0

    for (( i = 0; i < ${#smart_devices[@]} + ${#raid_drives[@]}; i++ )); do
        if (( i < ${#smart_devices[@]} )); then
            real_dev="${smart_devices[i]}"
            smart_target=("$real_dev")
            [[ -b "$real_dev" ]] || continue
        else
            read -r raid_path raid_type <<< "${raid_drives[i - ${#smart_devices[@]}]}"
            real_dev="RAID drive ${raid_type##*,} (${raid_path})"
            smart_target=(-d "$raid_type" "$raid_path")
        fi

        # SMART overall health. Match the drive's own verdict only: "failed" also
        # appears in messages about not being able to read the drive.
        # SAS drives report "SMART Health Status: OK" instead.
        smart_out=$(limit 15 smartctl -H "${smart_target[@]}" 2>/dev/null)
        smart_status=$?
        if timed_out "$smart_status"; then
            warn_icon "${real_dev}: did not answer a SMART request"
            continue
        elif (( i < ${#smart_devices[@]} )) && grep -q 'DELL or MegaRaid controller' <<< "$smart_out"; then
            if (( raid_scanned == 0 )); then
                raid_scanned=1
                mapfile -t raid_drives < <(
                    limit 15 smartctl --scan 2>/dev/null \
                        | awk '$2 == "-d" && $3 ~ /megaraid,[0-9]+$/ {print $1, $3}'
                )
            fi
            if (( ${#raid_drives[@]} > 0 )); then
                info_icon "${real_dev}: hardware RAID volume, its drives are checked below"
            else
                warn_icon "${real_dev}: hardware RAID volume, and its drives could not be found"
            fi
            continue
        elif echo "$smart_out" | grep -Eqi 'test result:[[:space:]]*PASSED|SMART Health Status:[[:space:]]*OK'; then
            ok_icon "${real_dev}: SMART passed"
        elif echo "$smart_out" | grep -Eqi 'test result:[[:space:]]*FAILED|SMART Health Status:[[:space:]]*[^[:space:]]'; then
            crit_icon "${real_dev}: SMART FAILED — replace drive!"
        elif (( IS_VIRTUAL )); then
            # A virtual disk has no SMART data. The host checks the real drive.
            info_icon "${real_dev}: virtual disk, no SMART data"
            continue
        else
            # Say why, using the message smartctl gave.
            reason=$(grep -Eim1 'failed|unable|unknown|unavailable|not support|lacks|disabled' <<< "$smart_out" || true)
            warn_icon "${real_dev}: SMART status unavailable${reason:+ (${reason:0:150})}"
        fi

        # NVMe reports "Temperature: 35 Celsius" and SAS "Current Drive
        # Temperature: 35 C". ATA drives keep it at the start of the raw value
        # (column 10) of attribute 194, or 190 if there is no 194. Other numbers
        # can follow it, such as "36 (Min/Max 20/53)".
        smart_attrs=$(limit 15 smartctl -A "${smart_target[@]}" 2>/dev/null || true)
        temp=$(awk '
            /^[[:space:]]*Temperature:[[:space:]]*[0-9]+/ { print $2; found = 1; exit }
            /^Current Drive Temperature:[[:space:]]*[0-9]+/ { print $4; found = 1; exit }
            $1 == 194 || $1 == 190 { v = $10; sub(/[^0-9].*/, "", v); if (v != "") ata[$1] = v }
            END { if (!found) print (194 in ata) ? ata[194] : ata[190] }
        ' <<< "$smart_attrs")
        # A value outside this range is not a temperature.
        [[ "$temp" =~ ^[0-9]+$ ]] && (( temp >= 1 && temp <= 150 )) || temp=""

        if [[ "$temp" =~ ^[0-9]+$ ]]; then
            if (( temp >= TEMP_CRIT_C )); then
                crit_icon "🌡️ ${real_dev}: ${temp}°C"
            elif (( temp >= TEMP_WARN_C )); then
                warn_icon "🌡️ ${real_dev}: ${temp}°C"
            else
                ok_icon "🌡️ ${real_dev}: ${temp}°C"
            fi
        fi

        # The overall SMART result can still read PASSED on a drive that is
        # already failing, so also check the counters that predict failure.
        # ATA: 5 = reallocated, 197 = pending, 198 = offline uncorrectable.
        realloc=$(smart_raw 5 "$smart_attrs")
        pending=$(smart_raw 197 "$smart_attrs")
        uncorr=$(smart_raw 198 "$smart_attrs")
        sector_text="${real_dev}: ${realloc} reallocated, ${pending} pending, ${uncorr} uncorrectable sectors"
        if (( pending > 0 || uncorr > 0 )); then
            crit_icon "${sector_text} — back up and replace drive"
        elif (( realloc > 0 )); then
            warn_icon "${sector_text} — watch this drive"
        fi

        # NVMe: media errors and the controller's critical warning flags.
        media_err=$(awk -F: '/^Media and Data Integrity Errors/ {gsub(/[^0-9]/, "", $2); print $2; exit}' <<< "$smart_attrs")
        crit_warn=$(awk -F: '/^Critical Warning/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' <<< "$smart_attrs")
        if [[ "$media_err" =~ ^[0-9]+$ ]] && (( media_err > 0 )); then
            crit_icon "${real_dev}: ${media_err} NVMe media/data integrity errors"
        fi
        if [[ -n "$crit_warn" && "$crit_warn" != "0x00" ]]; then
            crit_icon "${real_dev}: NVMe critical warning ${crit_warn}"
        fi

        # Most recent SMART self-test (ATA log format: "# 1  Short offline ...").
        last_test=$(limit 15 smartctl -l selftest "${smart_target[@]}" 2>/dev/null | awk '/^# *1[[:space:]]/ {print; exit}')
        if echo "$last_test" | grep -qi 'fail' && ! echo "$last_test" | grep -qi 'without error'; then
            crit_icon "${real_dev}: last SMART self-test failed ($(echo "$last_test" | awk '{$1=$2=""; print}' | xargs))"
        fi
    done
fi

# --- 5. mdadm RAID status ----------------------------------------------------
RPT+=$'\nRAID\n'

if ! grep -q '^md' /proc/mdstat 2>/dev/null; then
    RPT+="ℹ️ No active md arrays — skipped"$'\n'
elif (( HAS_MD == 0 )); then
    warn_icon "mdadm not installed but md arrays are present"
else
    # Read current arrays from /proc/mdstat
    while IFS= read -r mdname; do
        [[ "$mdname" =~ ^md ]] || continue
        dev="/dev/${mdname}"
        [[ -e "$dev" ]] || continue

        detail=$(limit 10 mdadm --detail "$dev" 2>/dev/null || true)
        level=$(grep 'Raid Level'  <<< "$detail" | sed 's/.*: *//')
        state=$(grep 'State :'     <<< "$detail" | sed 's/.*: //')
        sync=$(grep 'Rebuild Stat' <<< "$detail" | sed 's/.*: //')
        mdstat_state=$(awk -v name="$mdname" '
            $1 == name { found=1; next }
            found && /^[[:space:]]/ { print; next }
            found { exit }
        ' /proc/mdstat 2>/dev/null)

        msg="[${level:-?}] ${state}"

        if echo "${state} ${mdstat_state}" | grep -Eqi 'degraded|failed|faulty|\[[U_]*_[U_]*\]'; then
            crit_icon "RAID ${mdname}: ${msg}"
        elif echo "${state} ${mdstat_state}" | grep -Eqi 'rebuild|resync|recover|reshape|check|repair'; then
            warn_icon "RAID ${mdname}: maintenance in progress — ${msg}"
        else
            ok_icon "RAID ${mdname}: ${msg}"
        fi

        # Show sync progress if applicable
        if [[ -n "${sync:-}" ]]; then
            RPT+="   🔧 Sync: ${sync}"$'\n'
        fi
    done < <(grep '^md' /proc/mdstat 2>/dev/null | awk '{print $1}')

fi

# --- 6. ZFS pool status -----------------------------------------------------
RPT+=$'\nZFS POOLS\n'

if (( HAS_ZPOOL == 0 )); then
    RPT+="ℹ️ zpool not installed — skipped"$'\n'
else
    zpool_count=0

    while IFS=$'\t' read -r pool health size alloc _ capacity; do
        [[ -n "$pool" ]] || continue
        (( zpool_count += 1 ))

        capacity_pct="${capacity%%%}"
        [[ "$capacity_pct" =~ ^[0-9]+$ ]] || capacity_pct=0
        pool_result="${pool}: ${health}, ${capacity_pct}% used (${alloc} of ${size})"

        if [[ "$health" != "ONLINE" ]]; then
            crit_icon "$pool_result"
        elif (( capacity_pct >= DISK_CRIT_PCT )); then
            crit_icon "$pool_result"
        elif (( capacity_pct >= DISK_WARN_PCT )); then
            warn_icon "$pool_result"
        else
            ok_icon "$pool_result"
        fi

        pool_status=$(limit 15 zpool status "$pool" 2>/dev/null || true)
        if [[ -z "$pool_status" ]]; then
            warn_icon "${pool}: unable to read detailed zpool status"
            continue
        fi

        scan_status=$(awk '
            /^[[:space:]]*scan:/ {
                sub(/^[[:space:]]*scan:[[:space:]]*/, "")
                print
                exit
            }
        ' <<< "$pool_status")

        if echo "$scan_status" | grep -Eqi 'resilver.*in progress'; then
            warn_icon "${pool}: ${scan_status}"
        elif [[ -n "$scan_status" ]]; then
            RPT+="   🔍 Scan: ${scan_status}"$'\n'
        fi

        data_errors=$(awk '
            /^[[:space:]]*errors:/ {
                sub(/^[[:space:]]*errors:[[:space:]]*/, "")
                print
                exit
            }
        ' <<< "$pool_status")

        if [[ -n "$data_errors" ]] && ! echo "$data_errors" | grep -qi 'No known data errors'; then
            crit_icon "${pool}: ${data_errors}"
        fi
    done < <(limit 15 zpool list -H -o name,health,size,alloc,free,capacity 2>/dev/null)

    if (( zpool_count == 0 )); then
        RPT+="ℹ️ No imported ZFS pools found"$'\n'
    fi
fi

# --- 7. Network ------------------------------------------------------------
RPT+=$'\nNETWORK\n'

DEFAULT_ROUTE="$(ip -4 route show default 2>/dev/null | head -1)"
GW="$(awk '{for (i=1; i<=NF; i++) if ($i == "via") {print $(i+1); exit}}' <<< "$DEFAULT_ROUTE")"
if [[ -n "$GW" ]]; then
    ok_icon "Gateway: ${GW}"
elif [[ -n "$DEFAULT_ROUTE" ]]; then
    ok_icon "Default route: ${DEFAULT_ROUTE}"
else
    warn_icon "No default route"
fi

# Active LAN interfaces with IP
while IFS= read -r iface; do
    ip=$(ip -4 addr show "$iface" 2>/dev/null | grep 'inet ' | awk '{print $2}' | head -c 32)
    [[ -n "$ip" ]] && RPT+="Interface: ${iface} → ${ip}"$'\n'
done < <(ip route show default 2>/dev/null | awk '{print $5}' | sort -u)

# DNS check
DNS_SERVERS="$(grep 'nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | head -c 128)"
if [[ -n "${DNS_SERVERS:-}" ]]; then
    while IFS= read -r dns_server; do
        [[ -n "$dns_server" ]] && RPT+="DNS: ${dns_server}"$'\n'
    done <<< "$DNS_SERVERS"
fi

# External IP (optional, skip on failure)
EXT_IP=$(curl -fsS --max-time 3 https://ifconfig.me 2>/dev/null || true)
[[ -n "$EXT_IP" ]] && RPT+="External IP: ${EXT_IP}"$'\n'

# --- 8. Swap ---------------------------------------------------------------
RPT+=$'\nSWAP\n'
SWAP_TOTAL=$(awk '/^SwapTotal:/{print $2}' /proc/meminfo)
SWAP_FREE=$(awk '/^SwapFree:/{print $2}' /proc/meminfo)
SWAP_USED=$(( SWAP_TOTAL - SWAP_FREE ))

if (( SWAP_TOTAL > 0 )); then
    SWAP_PCT=$(awk "BEGIN{printf \"%.0f\", ($SWAP_USED/$SWAP_TOTAL)*100}")
else
    SWAP_PCT=0
fi

if (( SWAP_PCT >= 80 )); then
    crit_icon "Swap: ${SWAP_USED} KiB used (${SWAP_PCT}%)"
elif (( SWAP_PCT >= 30 )); then
    warn_icon "Swap: ${SWAP_USED} KiB used (${SWAP_PCT}%)"
else
    ok_icon "Swap OK"
fi

# --- 9. Last reboot --------------------------------------------------------
RPT+=$'\nBOOT\n'
LAST_REBOOT=$(uptime -s 2>/dev/null || who -b 2>/dev/null | awk '{print $3, $4}')
RPT+="Last reboot: ${LAST_REBOOT:-unknown}"$'\n'

# --- Final status line -----------------------------------------------------
case "$overall_status" in
    CRITICAL)
        emoji="🔴"
        status_label="CRITICAL"
        discord_color=15158332
        ;;
    WARN)
        emoji="⚠️"
        status_label="WARNING"
        discord_color=16776960
        ;;
    *)
        emoji="✅"
        status_label="GOOD"
        discord_color=3066993
        ;;
esac

SUMMARY="🖥️ SERVER HEALTH — ${HOST}"$'\n'
SUMMARY+="${emoji} Overall status: ${status_label}"$'\n'

if (( ${#ISSUES[@]} > 0 )); then
    SUMMARY+="Why:"$'\n'
    for issue in "${ISSUES[@]}"; do
        SUMMARY+="• ${issue}"$'\n'
    done
fi

full_message="${SUMMARY}"$'\n'"${RPT}"

# --- Notification Delivery --------------------------------------------------
send_telegram() {
    local tg_msg resp
    tg_msg=$(truncate_text "$full_message" 4000)

    telegram_request() {
        curl -sS --connect-timeout 5 --max-time 15 \
            "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
            --form-string "chat_id=${TELEGRAM_CHAT_ID}" \
            --form-string "text=${tg_msg}"
    }

    resp=$(telegram_request || true)
    if echo "$resp" | grep -q '"ok":true'; then
        return 0
    fi

    if echo "$resp" | grep -qi 'retry'; then
        sleep 15
        resp=$(telegram_request || true)
        if echo "$resp" | grep -q '"ok":true'; then
            return 0
        fi
    fi

    printf 'Telegram API response: %s\n' "${resp:-<empty response>}" >&2
    return 1
}

send_json_post() {
    local label="$1"
    local url="$2"
    local payload="$3"
    local auth_header="${4:-}"
    local resp http_code body
    local -a curl_args=(
        -sS
        --connect-timeout 5
        --max-time 15
        -H "Content-Type: application/json"
        --data-raw "$payload"
        -w $'\n%{http_code}'
    )

    if [[ -n "$auth_header" ]]; then
        curl_args+=(-H "Authorization: ${auth_header}")
    fi

    resp=$(curl "${curl_args[@]}" "$url" || true)
    http_code="${resp##*$'\n'}"
    body="${resp%$'\n'*}"

    if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
        return 0
    fi

    if [[ "$http_code" == "429" || "$http_code" =~ ^5[0-9][0-9]$ ]]; then
        sleep 15
        resp=$(curl "${curl_args[@]}" "$url" || true)
        http_code="${resp##*$'\n'}"
        body="${resp%$'\n'*}"
        if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
            return 0
        fi
    fi

    printf '%s HTTP %s: %s\n' "$label" "${http_code:-000}" "${body:-<empty response>}" >&2
    return 1
}

send_discord() {
    local header_text body_text payload
    header_text=$(truncate_text "$SUMMARY" 1900)
    body_text=$(truncate_text "$RPT" 4000)

    payload=$(printf '{"content":"%s","embeds":[{"description":"%s","color":%d}]}' \
        "$(json_escape "$header_text")" \
        "$(json_escape "$body_text")" \
        "$discord_color")

    send_json_post "Discord webhook" "$DISCORD_WEBHOOK_URL" "$payload"
}

send_webhook() {
    local payload
    payload=$(printf '{"host":"%s","status":"%s","severity":"%s","text":"%s"}' \
        "$(json_escape "$HOST")" \
        "$(json_escape "$status_label")" \
        "$(json_escape "$overall_status")" \
        "$(json_escape "$full_message")")

    send_json_post "Webhook" "$WEBHOOK_URL" "$payload" "${WEBHOOK_AUTH_HEADER:-}"
}

send_email() {
    local subject date_hdr email_payload addr
    local -a rcpt_args=()
    local -a curl_args=(
        -sS
        --connect-timeout 10
        --max-time 30
        --url "$EMAIL_SMTP_URL"
        --mail-from "$EMAIL_FROM"
    )

    if [[ "$EMAIL_SMTP_URL" == smtps://* || "$EMAIL_SMTP_URL" == *:587 || "$EMAIL_SMTP_URL" == *:587/* ]]; then
        curl_args+=(--ssl-reqd)
    else
        curl_args+=(--ssl)
    fi

    if [[ -n "${EMAIL_USER:-}" ]]; then
        curl_args+=(--user "${EMAIL_USER}:${EMAIL_PASSWORD:-}")
    fi

    IFS=',' read -r -a raw_rcpts <<< "$EMAIL_TO"
    for addr in "${raw_rcpts[@]}"; do
        addr="$(xargs <<< "$addr")"
        [[ -n "$addr" ]] && rcpt_args+=(--mail-rcpt "$addr")
    done

    if (( ${#rcpt_args[@]} == 0 )); then
        printf 'Email delivery failed: no valid recipients in EMAIL_TO.\n' >&2
        return 1
    fi

    subject="[${status_label}] Server Health — ${HOST}"
    date_hdr="$(date -R 2>/dev/null || date)"

    email_payload="From: ${EMAIL_FROM}"$'\n'
    email_payload+="To: ${EMAIL_TO}"$'\n'
    email_payload+="Subject: ${subject}"$'\n'
    email_payload+="Date: ${date_hdr}"$'\n'
    email_payload+="MIME-Version: 1.0"$'\n'
    email_payload+="Content-Type: text/plain; charset=UTF-8"$'\n'
    email_payload+="Content-Transfer-Encoding: 8bit"$'\n\n'
    email_payload+="${full_message}"

    if printf '%s\n' "$email_payload" | sed $'s/$/\r/' | curl "${curl_args[@]}" "${rcpt_args[@]}" --upload-file -; then
        return 0
    fi

    sleep 15
    if printf '%s\n' "$email_payload" | sed $'s/$/\r/' | curl "${curl_args[@]}" "${rcpt_args[@]}" --upload-file -; then
        return 0
    fi

    printf 'Email SMTP delivery failed via %s.\n' "$EMAIL_SMTP_URL" >&2
    return 1
}

delivery_failed=0
for ch in "${CHANNELS[@]}"; do
    case "$ch" in
        telegram)
            if ! send_telegram; then
                printf 'Failed to send health report to Telegram.\n' >&2
                delivery_failed=1
            fi
            ;;
        discord)
            if ! send_discord; then
                printf 'Failed to send health report to Discord.\n' >&2
                delivery_failed=1
            fi
            ;;
        webhook)
            if ! send_webhook; then
                printf 'Failed to send health report to Webhook.\n' >&2
                delivery_failed=1
            fi
            ;;
        email)
            if ! send_email; then
                printf 'Failed to send health report via Email.\n' >&2
                delivery_failed=1
            fi
            ;;
    esac
done

if (( delivery_failed != 0 )); then
    exit 2
fi

# The report was sent. Say whether it had anything in it to act on.
[[ "$overall_status" == "OK" ]]

#!/bin/bash
#=====================================================
# Nerd Performance Watch — low-hashrate alert for AxeOS miners
#=====================================================
# Runs on: your monitoring server (Linux)
# Polls:   NerdQAxe-family miners via AxeOS /api/system/info (HTTP 80)
# Alerts:  Discord — once when a miner's 10-minute hashrate stays below
#          PERF_THRESHOLD % of its own expected hashrate for CONSECUTIVE
#          polls in a row, and once when it recovers.
# Why:     catches a miner that is online and hashing but degraded (for
#          example a bad cold boot running ~20% low). Offline and
#          zero-hashrate alerts are left to GSS Miners.
# Author:  @BaumerCrypto2.0 | https://x.com/BaumerCrypto2_0 - December 2026
#
# Install: chmod +x /home/ubuntu/nerd_perf_watch.sh
#          crontab -e → */5 * * * * /home/ubuntu/nerd_perf_watch.sh
#
# Expected hashrate comes from what each miner reports about itself:
#   frequency (MHz) × smallCoreCount × asicCount / 1000 = GH/s
# so a frequency change on a miner needs no edit here.
#
# Test:    ./nerd_perf_watch.sh --dry-run
#              prints each check; writes no state, sends nothing
#          PERF_THRESHOLD=99 CONSECUTIVE=1 ./nerd_perf_watch.sh
#              forces an alert for any miner under 99%; the next normal
#              cron run sends the matching recovery
#=====================================================

# --- Configuration ---

# Format: "DisplayName:IP" — display names must be unique
MINERS=(
    "Miner1:YOUR_MINER1_IP"
    "Miner2:YOUR_MINER2_IP"
    "Miner3:YOUR_MINER3_IP"
    "Miner4:YOUR_MINER4_IP"
)

PERF_THRESHOLD="${PERF_THRESHOLD:-88}"        # % of expected — below this counts as low
RECOVER_THRESHOLD="${RECOVER_THRESHOLD:-90}"  # % of expected — at/above this after an alert = recovered
CONSECUTIVE="${CONSECUTIVE:-3}"               # low polls in a row before alerting
POLL_MINUTES=5                                # matches the cron interval (used in the alert text)
MIN_UPTIME=900                                # seconds — miners still warming up are skipped

LOG_FILE="/home/ubuntu/nerd_perf_watch.log"
STATE_DIR="/home/ubuntu/.nerd_perf_state"
WEBHOOK_FILE="/home/ubuntu/Discord_Webhook.txt"   # alerts channel (same file as the Avalon script)
HTTP_TIMEOUT=8

# Timezone — adjust to your local timezone
TZ='UTC'
export TZ

# --- Arguments ---

DRY_RUN=0
case "$1" in
    "")          ;;
    --dry-run)   DRY_RUN=1 ;;
    -h|--help)   echo "Usage: $0 [--dry-run]"; exit 0 ;;
    *)           echo "Unknown option: $1 (use --help)"; exit 1 ;;
esac

# --- Functions ---

log_msg() {
    if [ "$DRY_RUN" = "1" ]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') | $1"
    else
        echo "$(date '+%Y-%m-%d %H:%M:%S') | $1" >> "$LOG_FILE"
    fi
}

# Writes a state file unless this is a dry run
put_state() {
    [ "$DRY_RUN" = "1" ] && return 0
    echo "$2" > "$1"
}

# Discord webhook with --max-time and HTTP status capture.
# Returns non-zero on failure so the caller does not record the alert as sent.
# The webhook URL reaches curl through a config stream, not as an argument,
# so it never shows in the process list.
send_discord() {
    local message="$1"
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] Discord: ${message}"
        return 0
    fi
    if [ -z "$DISCORD_WEBHOOK" ]; then
        log_msg "WARN | Discord webhook empty — cannot send: ${message:0:100}"
        return 1
    fi

    local content payload http_code
    content="⚠️ **Nerd Performance** ($(date '+%Y-%m-%d %H:%M'))"$'\n'"${message}"
    payload=$(jq -n --arg c "$content" '{content: $c}')
    http_code=$(curl -s -o /dev/null -w '%{http_code}' \
        --max-time 10 \
        -H "Content-Type: application/json" \
        -d "$payload" \
        -K <(printf 'url = "%s"\n' "$DISCORD_WEBHOOK") 2>/dev/null)

    if [ "$http_code" = "204" ] || [ "$http_code" = "200" ]; then
        return 0
    fi
    log_msg "WARN | Discord webhook failed HTTP=${http_code} — ${message:0:100}"
    return 1
}

# awk float comparisons — return 0 (true) / 1 (false)
lt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 <  b+0)}'; }
ge() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 >= b+0)}'; }

check_miner() {
    local name="$1"
    local ip="$2"
    local count_file="${STATE_DIR}/${name}.count"
    local alert_file="${STATE_DIR}/${name}.alerted"
    local response

    response=$(curl -s --max-time "$HTTP_TIMEOUT" "http://${ip}/api/system/info" 2>/dev/null)
    if [ -z "$response" ] || ! echo "$response" | jq empty 2>/dev/null; then
        # Offline is GSS Miners' job — no alert here, and the low count is left as it was
        log_msg "SKIP | ${name} | Host:${ip} unreachable or invalid JSON"
        return 0
    fi

    local h10 freq cores asics uptime
    read -r h10 freq cores asics uptime < <(echo "$response" | jq -r \
        '[(.hashRate_10m // 0), (.frequency // 0), (.smallCoreCount // 0), (.asicCount // 0), (.uptimeSeconds // 0)] | @tsv')
    uptime="${uptime%.*}"
    [[ "$uptime" =~ ^[0-9]+$ ]] || uptime=0

    local expected
    expected=$(awk -v f="$freq" -v c="$cores" -v a="$asics" 'BEGIN{printf "%.1f", f*c*a/1000}')
    if ! lt 0 "$expected"; then
        log_msg "WARN | ${name} | Host:${ip} cannot compute expected hashrate (freq=${freq} cores=${cores} asics=${asics})"
        return 0
    fi

    local perf h10_th exp_th detail
    perf=$(awk -v h="$h10" -v e="$expected" 'BEGIN{printf "%.1f", h/e*100}')
    h10_th=$(awk -v h="$h10" 'BEGIN{printf "%.2f", h/1000}')
    exp_th=$(awk -v e="$expected" 'BEGIN{printf "%.2f", e/1000}')
    detail="H10m:${h10_th}TH/s Expected:${exp_th}TH/s Perf:${perf}% Freq:${freq}MHz Uptime:${uptime}"

    local count=0 alerted=0
    [ -f "$count_file" ] && count=$(cat "$count_file" 2>/dev/null)
    [[ "$count" =~ ^[0-9]+$ ]] || count=0
    [ -f "$alert_file" ] && alerted=1

    # Warm-up: the 10-minute average isn't meaningful yet. A reboot lands here too,
    # which restarts the low count.
    if [ "$uptime" -lt "$MIN_UPTIME" ]; then
        put_state "$count_file" 0
        log_msg "WARMUP | ${name} | ${detail}"
        return 0
    fi

    if lt "$perf" "$PERF_THRESHOLD"; then
        count=$((count + 1))
        put_state "$count_file" "$count"
        log_msg "LOW | ${name} | ${detail} Count:${count}/${CONSECUTIVE}"
        if [ "$count" -ge "$CONSECUTIVE" ] && [ "$alerted" -eq 0 ]; then
            if send_discord "🐢 **${name}** is underperforming — ${h10_th} of ${exp_th} TH/s expected (${perf}%) for $((count * POLL_MINUTES))+ min. It is online and hashing, so GSS Miners won't flag it. A power cycle often clears this."; then
                put_state "$alert_file" "$(date +%s)"
                log_msg "ALERT | ${name} | underperforming alert sent"
            fi
        fi
        return 0
    fi

    put_state "$count_file" 0
    if [ "$alerted" -eq 1 ] && ge "$perf" "$RECOVER_THRESHOLD"; then
        if send_discord "✅ **${name}** recovered — ${h10_th} of ${exp_th} TH/s (${perf}%)."; then
            [ "$DRY_RUN" = "1" ] || rm -f "$alert_file"
            log_msg "RECOVERY | ${name} | recovery alert sent"
        fi
        return 0
    fi
    log_msg "OK | ${name} | ${detail}"
}

# --- Main ---

if ! command -v jq >/dev/null 2>&1; then
    echo "ERROR: jq not installed — install with: sudo apt install -y jq" >&2
    exit 1
fi
if ! mkdir -p "$STATE_DIR" 2>/dev/null; then
    echo "ERROR: Cannot create $STATE_DIR" >&2
    exit 1
fi
if [ "$DRY_RUN" = "0" ] && ! touch "$LOG_FILE" 2>/dev/null; then
    echo "ERROR: Cannot write to $LOG_FILE" >&2
    exit 1
fi

DISCORD_WEBHOOK=""
[ -f "$WEBHOOK_FILE" ] && DISCORD_WEBHOOK=$(tr -d '[:space:]' < "$WEBHOOK_FILE")

for miner_def in "${MINERS[@]}"; do
    name="${miner_def%%:*}"
    ip="${miner_def##*:}"
    check_miner "$name" "$ip"
done

exit 0

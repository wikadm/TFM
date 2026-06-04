#!/bin/bash
# =============================================================================
# Cryptominer Behavioral Monitor v3
# Example:
#   sudo bash monitor_v3.sh xmrig 
# =============================================================================

set -uo pipefail

MINER_NAME="${1:-unknown}"
shift || true

# Default timings (seconds)
BASELINE_DUR=300
ACTIVE_DUR=900
POST_DUR=300
INTERVAL=5
HEAVY_INTERVAL=60
SYSCALL_INTERVAL=300
PERF_INTERVAL=300
STRACE_SECONDS=5
PERF_SECONDS=5
OUTDIR=""
ENABLE_STRACE=1
ENABLE_PERF=1
ENABLE_MEMDUMP=0
ENABLE_LSOF=1
ENABLE_HEAVY=1

DATE=$(date +%F_%H-%M-%S)
HOSTNAME_SHORT=$(hostname -s 2>/dev/null || hostname)
SCENARIO="trigger-short"

usage() {
    cat <<USAGE
Usage: sudo bash monitor_v3.sh <miner_name> [options]

Options:
  --baseline SEC           Baseline duration (default: ${BASELINE_DUR})
  --active SEC             Active/mining duration (default: ${ACTIVE_DUR})
  --post SEC               Post-miner duration (default: ${POST_DUR})
  --interval SEC           Light metric sampling interval (default: ${INTERVAL})
  --heavy-interval SEC     Heavy snapshot interval (default: ${HEAVY_INTERVAL})
  --syscall-interval SEC   strace sampling interval (default: ${SYSCALL_INTERVAL})
  --perf-interval SEC      perf sampling interval (default: ${PERF_INTERVAL})
  --strace-seconds SEC     Duration of each strace sample (default: ${STRACE_SECONDS})
  --perf-seconds SEC       Duration of each perf sample (default: ${PERF_SECONDS})
  --outdir PATH            Output directory
  --scenario NAME          Scenario label written to metadata/markers (default: ${SCENARIO})
  --disable-strace         Disable strace sampling
  --disable-perf           Disable perf sampling
  --enable-memdump         Enable /proc maps+environ dump during active PID presence
  --disable-lsof           Disable lsof calls
  --disable-heavy          Disable heavy recurring snapshots
  -h, --help               Show help
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --baseline) BASELINE_DUR="$2"; shift 2 ;;
        --active) ACTIVE_DUR="$2"; shift 2 ;;
        --post) POST_DUR="$2"; shift 2 ;;
        --interval) INTERVAL="$2"; shift 2 ;;
        --heavy-interval) HEAVY_INTERVAL="$2"; shift 2 ;;
        --syscall-interval) SYSCALL_INTERVAL="$2"; shift 2 ;;
        --perf-interval) PERF_INTERVAL="$2"; shift 2 ;;
        --strace-seconds) STRACE_SECONDS="$2"; shift 2 ;;
        --perf-seconds) PERF_SECONDS="$2"; shift 2 ;;
        --outdir) OUTDIR="$2"; shift 2 ;;
        --scenario) SCENARIO="$2"; shift 2 ;;
        --disable-strace) ENABLE_STRACE=0; shift ;;
        --disable-perf) ENABLE_PERF=0; shift ;;
        --enable-memdump) ENABLE_MEMDUMP=1; shift ;;
        --disable-lsof) ENABLE_LSOF=0; shift ;;
        --disable-heavy) ENABLE_HEAVY=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "[!] Unknown option: $1"; usage; exit 1 ;;
    esac
done

if [ -z "$OUTDIR" ]; then
    OUTDIR="./monitor_v3_${MINER_NAME}_${HOSTNAME_SHORT}_${DATE}"
fi
mkdir -p "$OUTDIR" "$OUTDIR/heavy" "$OUTDIR/strace" "$OUTDIR/perf" "$OUTDIR/manifests"

SAMPLE=0
HEAVY_SAMPLE=0
LAST_HEAVY_AT=0
LAST_STRACE_AT=0
LAST_PERF_AT=0

# Metadata/markers
echo "timestamp,event,scenario,note" > "$OUTDIR/markers.csv"
cat > "$OUTDIR/experiment_meta.txt" <<EOF
monitor_version=v3
scenario=$SCENARIO
miner_name=$MINER_NAME
hostname=$HOSTNAME_SHORT
started_at=$(timestamp)
defaults_shortened_for_trigger_experiments=yes
baseline_seconds=$BASELINE_DUR
active_seconds=$ACTIVE_DUR
post_seconds=$POST_DUR
interval_seconds=$INTERVAL
heavy_interval_seconds=$HEAVY_INTERVAL
syscall_interval_seconds=$SYSCALL_INTERVAL
perf_interval_seconds=$PERF_INTERVAL
EOF
write_marker "script_start" "monitor initialized"

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

now_epoch() {
    date +%s
}

timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

csv_escape() {
    local s="${1:-}"
    s=${s//\"/\"\"}
    printf '"%s"' "$s"
}

write_marker() {
    local kind="$1"
    local note="${2:-}"
    echo "$(timestamp),$kind,$SCENARIO,$note" >> "$OUTDIR/markers.csv"
}

sep() {
    local file="$1"
    local title="$2"
    {
        echo
        echo "======== $(timestamp) | $title ========"
    } >> "$file"
}

get_pids() {
    pgrep -x "$MINER_NAME" 2>/dev/null | tr '\n' ' '
}

log_pids() {
    local pids="$1"
    local count
    count=$(echo "$pids" | wc -w)
    if [ -z "$(echo "$pids" | tr -d ' ')" ]; then
        echo "    -> PID: none found for '$MINER_NAME'"
    elif [ "$count" -gt 1 ]; then
        echo "    -> PIDs ($count processes): $pids"
    else
        echo "    -> PID: $pids"
    fi
}

cmd_exists() {
    command -v "$1" >/dev/null 2>&1
}

read_proc_value() {
    local file="$1"
    local key="$2"
    awk -v k="$key" '$1==k":" {print $2}' "$file" 2>/dev/null | head -n1
}

count_lines() {
    local path="$1"
    ls -1 "$path" 2>/dev/null | wc -l
}

write_environment() {
    local f="$OUTDIR/environment.txt"
    {
        echo "timestamp=$(timestamp)"
        echo "hostname=$(hostname 2>/dev/null)"
        echo "miner_name=$MINER_NAME"
        echo "user=$(id -un 2>/dev/null)"
        echo "uid=$(id -u 2>/dev/null)"
        echo "kernel=$(uname -a 2>/dev/null)"
        echo
        echo "--- /etc/os-release ---"
        cat /etc/os-release 2>/dev/null
        echo
        echo "--- lscpu ---"
        lscpu 2>/dev/null
        echo
        echo "--- nproc ---"
        nproc 2>/dev/null
        echo
        echo "--- free -h ---"
        free -h 2>/dev/null
        echo
        echo "--- lsblk ---"
        lsblk 2>/dev/null
        echo
        echo "--- governors ---"
        grep . /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 2>/dev/null
        echo
        echo "--- loaded modules (head) ---"
        lsmod 2>/dev/null | head -n 100
        echo
        echo "--- tool availability ---"
        for c in top ps ss netstat lsof pstree journalctl perf strace sha256sum find diff awk sed grep date timeout; do
            if cmd_exists "$c"; then
                echo "$c=present ($(command -v "$c"))"
            else
                echo "$c=missing"
            fi
        done
        echo
        echo "--- sysctl selected ---"
        sysctl kernel.perf_event_paranoid 2>/dev/null
        sysctl kernel.kptr_restrict 2>/dev/null
    } > "$f"
}

init_csv() {
    cat > "$OUTDIR/metrics.csv" <<'CSV'
timestamp,epoch,phase,sample,miner_name,pid,ppid,comm,exe_path,exe_sha256,threads,cpu_percent,rss_kb,vms_kb,vmswap_kb,read_bytes,write_bytes,syscr,syscw,fd_count,net_fd_count,tcp_conn_count,cmdline
CSV

    cat > "$OUTDIR/system_metrics.csv" <<'CSV'
timestamp,epoch,phase,sample,load1,load5,load15,mem_total_kb,mem_available_kb,swap_total_kb,swap_free_kb,proc_running,proc_total,rx_bytes,tx_bytes,tmp_exec_count,var_tmp_exec_count,dev_shm_exec_count
CSV

    cat > "$OUTDIR/syscall_summary.csv" <<'CSV'
timestamp,epoch,phase,sample,pid,seconds,total_calls,total_errors,top_syscalls
CSV

    cat > "$OUTDIR/perf_summary.csv" <<'CSV'
timestamp,epoch,phase,sample,pid,seconds,task_clock_msec,context_switches,cpu_migrations,page_faults,cycles,instructions,branches,branch_misses
CSV
}

# -----------------------------------------------------------------------------
# Snapshot helpers
# -----------------------------------------------------------------------------

snapshot_fs_manifest() {
    local tag="$1"
    local f="$OUTDIR/manifests/${tag}.txt"
    {
        echo "# manifest_tag=$tag"
        echo "# timestamp=$(timestamp)"
        find /tmp /var/tmp /dev/shm -xdev -printf '%TY-%Tm-%Td %TH:%TM:%TS|%m|%u|%g|%s|%p\n' 2>/dev/null | sort
    } > "$f"
}

compare_manifests() {
    local oldf="$1"
    local newf="$2"
    local outf="$3"
    {
        echo "# old=$oldf"
        echo "# new=$newf"
        diff -u "$oldf" "$newf" || true
    } > "$outf"
}

collect_heavy_snapshot() {
    local phase_label="$1"
    local epoch_now="$2"

    [ "$ENABLE_HEAVY" -eq 1 ] || return 0
    if [ $((epoch_now - LAST_HEAVY_AT)) -lt "$HEAVY_INTERVAL" ]; then
        return 0
    fi
    LAST_HEAVY_AT="$epoch_now"
    HEAVY_SAMPLE=$((HEAVY_SAMPLE + 1))

    local hf="$OUTDIR/heavy/heavy_${HEAVY_SAMPLE}_${epoch_now}.txt"
    {
        echo "timestamp=$(timestamp)"
        echo "phase=$phase_label"
        echo "sample=$SAMPLE"
        echo "miner_name=$MINER_NAME"
        echo
        echo "--- top (CPU sorted) ---"
        top -b -n1 -o %CPU 2>/dev/null
        echo
        echo "--- ps auxf --sort=-%cpu ---"
        ps auxf --sort=-%cpu 2>/dev/null
        echo
        echo "--- pstree -a -p ---"
        pstree -a -p 2>/dev/null
        echo
        echo "--- ss -tupn ---"
        ss -tupn 2>/dev/null
        echo
        echo "--- netstat -anp ---"
        netstat -anp 2>/dev/null
        echo
        echo "--- journalctl last 100 ---"
        journalctl -n 100 --no-pager 2>/dev/null
        echo
        echo "--- syslog/messages tails ---"
        tail -n 100 /var/log/syslog 2>/dev/null
        tail -n 100 /var/log/messages 2>/dev/null
        tail -n 50 /var/log/auth.log 2>/dev/null
        tail -n 50 /var/log/secure 2>/dev/null
        echo
        echo "--- cron/systemd ---"
        crontab -l 2>/dev/null
        systemctl list-units --type=service --state=running --no-pager 2>/dev/null
        systemctl list-unit-files --type=service --no-pager 2>/dev/null | head -n 200
        echo
        echo "--- selected systemd paths ---"
        ls -la /etc/systemd/system/ 2>/dev/null
        ls -la /etc/systemd/user/ 2>/dev/null
        ls -la /root/.config/systemd/user/ 2>/dev/null
        find /home -maxdepth 4 -path '*/.config/systemd/user/*' -ls 2>/dev/null
        echo
        echo "--- persistence related files ---"
        ls -la /etc/cron* 2>/dev/null
        ls -la /var/spool/cron 2>/dev/null
        ls -la /var/spool/cron/crontabs 2>/dev/null
        cat /etc/rc.local 2>/dev/null
        cat /etc/ld.so.preload 2>/dev/null
        sed -n '1,200p' /etc/profile 2>/dev/null
    } > "$hf"
}

collect_memdump() {
    local phase_label="$1"
    local epoch_now="$2"
    local pids="$3"

    [ "$ENABLE_MEMDUMP" -eq 1 ] || return 0
    [ -n "$(echo "$pids" | tr -d ' ')" ] || return 0

    local f="$OUTDIR/heavy/memdump_${SAMPLE}_${epoch_now}.txt"
    for pid in $pids; do
        {
            echo "======== $(timestamp) | phase=$phase_label | pid=$pid ========"
            echo "--- /proc/$pid/maps ---"
            cat "/proc/$pid/maps" 2>/dev/null
            echo "--- /proc/$pid/environ ---"
            tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null
            echo "--- strings from exe ---"
            strings "/proc/$pid/exe" 2>/dev/null | grep -iE 'xmr|wallet|pool|donate|stratum|monero|http|\.onion'
            echo
        } >> "$f"
    done
}

collect_syscalls() {
    local phase_label="$1"
    local epoch_now="$2"
    local pids="$3"

    [ "$ENABLE_STRACE" -eq 1 ] || return 0
    cmd_exists strace || return 0
    cmd_exists timeout || return 0
    [ -n "$(echo "$pids" | tr -d ' ')" ] || return 0

    if [ $((epoch_now - LAST_STRACE_AT)) -lt "$SYSCALL_INTERVAL" ]; then
        return 0
    fi
    LAST_STRACE_AT="$epoch_now"

    for pid in $pids; do
        local raw="$OUTDIR/strace/strace_${SAMPLE}_${pid}_${epoch_now}.txt"
        timeout --signal=INT "$STRACE_SECONDS" strace -c -f -qq -w -p "$pid" > "$raw" 2>&1 || true

        local total_calls total_errors top5
        total_calls=$(awk '/^100\.00/ {print $(NF-2)}' "$raw" | tail -n1)
        total_errors=$(awk '/^100\.00/ {print $(NF-1)}' "$raw" | tail -n1)
        top5=$(awk 'NF>=6 && $1 ~ /^[0-9.]+$/ && $NF != "total" {print $NF":"$(NF-2)}' "$raw" | head -n 5 | paste -sd ';' -)
        total_calls=${total_calls:-0}
        total_errors=${total_errors:-0}
        top5=${top5:-none}

        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "$(timestamp)" "$epoch_now" "$(csv_escape "$phase_label")" "$SAMPLE" "$pid" \
            "$STRACE_SECONDS" "$total_calls" "$total_errors" "$(csv_escape "$top5")" \
            >> "$OUTDIR/syscall_summary.csv"
    done
}

extract_perf_metric() {
    local label="$1"
    local file="$2"
    awk -v lbl="$label" '$0 ~ lbl {gsub(/,/, "", $1); print $1; exit}' "$file" 2>/dev/null
}

collect_perf() {
    local phase_label="$1"
    local epoch_now="$2"
    local pids="$3"

    [ "$ENABLE_PERF" -eq 1 ] || return 0
    cmd_exists perf || return 0
    cmd_exists timeout || return 0
    [ -n "$(echo "$pids" | tr -d ' ')" ] || return 0

    if [ $((epoch_now - LAST_PERF_AT)) -lt "$PERF_INTERVAL" ]; then
        return 0
    fi
    LAST_PERF_AT="$epoch_now"

    for pid in $pids; do
        local raw="$OUTDIR/perf/perf_${SAMPLE}_${pid}_${epoch_now}.txt"
        timeout "$PERF_SECONDS" perf stat -e task-clock,context-switches,cpu-migrations,page-faults,cycles,instructions,branches,branch-misses -p "$pid" sleep "$PERF_SECONDS" > "$raw" 2>&1 || true

        local task_clock context_switches cpu_migrations page_faults cycles instructions branches branch_misses
        task_clock=$(extract_perf_metric 'task-clock' "$raw")
        context_switches=$(extract_perf_metric 'context-switches' "$raw")
        cpu_migrations=$(extract_perf_metric 'cpu-migrations' "$raw")
        page_faults=$(extract_perf_metric 'page-faults' "$raw")
        cycles=$(extract_perf_metric 'cycles' "$raw")
        instructions=$(extract_perf_metric 'instructions' "$raw")
        branches=$(extract_perf_metric 'branches' "$raw")
        branch_misses=$(extract_perf_metric 'branch-misses' "$raw")

        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "$(timestamp)" "$epoch_now" "$(csv_escape "$phase_label")" "$SAMPLE" "$pid" "$PERF_SECONDS" \
            "${task_clock:-0}" "${context_switches:-0}" "${cpu_migrations:-0}" "${page_faults:-0}" \
            "${cycles:-0}" "${instructions:-0}" "${branches:-0}" "${branch_misses:-0}" \
            >> "$OUTDIR/perf_summary.csv"
    done
}

# -----------------------------------------------------------------------------
# Main collection
# -----------------------------------------------------------------------------

collect_system_metrics() {
    local phase_label="$1"
    local epoch_now="$2"

    local load1 load5 load15 proc_running proc_total
    read -r load1 load5 load15 _ < /proc/loadavg
    proc_running=$(awk '{print $4}' /proc/loadavg | cut -d/ -f1)
    proc_total=$(awk '{print $4}' /proc/loadavg | cut -d/ -f2)

    local mem_total mem_available swap_total swap_free
    mem_total=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    mem_available=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    swap_total=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)
    swap_free=$(awk '/^SwapFree:/ {print $2}' /proc/meminfo)

    local rx_bytes tx_bytes
    read -r rx_bytes tx_bytes < <(awk -F '[: ]+' 'NR>2 {rx+=$3; tx+=$11} END {print rx+0, tx+0}' /proc/net/dev)

    local tmp_exec var_tmp_exec dev_shm_exec
    tmp_exec=$(find /tmp -xdev -type f -perm /111 2>/dev/null | wc -l)
    var_tmp_exec=$(find /var/tmp -xdev -type f -perm /111 2>/dev/null | wc -l)
    dev_shm_exec=$(find /dev/shm -xdev -type f -perm /111 2>/dev/null | wc -l)

    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$(timestamp)" "$epoch_now" "$(csv_escape "$phase_label")" "$SAMPLE" \
        "$load1" "$load5" "$load15" "$mem_total" "$mem_available" "$swap_total" "$swap_free" \
        "$proc_running" "$proc_total" "$rx_bytes" "$tx_bytes" "$tmp_exec" "$var_tmp_exec" "$dev_shm_exec" \
        >> "$OUTDIR/system_metrics.csv"
}

collect_pid_metrics() {
    local phase_label="$1"
    local epoch_now="$2"
    local pids="$3"

    for pid in $pids; do
        [ -d "/proc/$pid" ] || continue

        local status_file="/proc/$pid/status"
        local io_file="/proc/$pid/io"
        local cmdline exe_path exe_sha comm ppid threads rss vms vmswap fd_count net_fd_count tcp_conn_count
        local read_bytes write_bytes syscr syscw cpu_percent

        comm=$(read_proc_value "$status_file" Name)
        ppid=$(read_proc_value "$status_file" PPid)
        threads=$(read_proc_value "$status_file" Threads)
        rss=$(read_proc_value "$status_file" VmRSS)
        vms=$(read_proc_value "$status_file" VmSize)
        vmswap=$(read_proc_value "$status_file" VmSwap)
        read_bytes=$(awk '/^read_bytes:/ {print $2}' "$io_file" 2>/dev/null | head -n1)
        write_bytes=$(awk '/^write_bytes:/ {print $2}' "$io_file" 2>/dev/null | head -n1)
        syscr=$(awk '/^syscr:/ {print $2}' "$io_file" 2>/dev/null | head -n1)
        syscw=$(awk '/^syscw:/ {print $2}' "$io_file" 2>/dev/null | head -n1)

        cpu_percent=$(ps -p "$pid" -o %cpu= 2>/dev/null | awk '{print $1}')
        cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//')
        exe_path=$(readlink -f "/proc/$pid/exe" 2>/dev/null)
        exe_sha=$(sha256sum "/proc/$pid/exe" 2>/dev/null | awk '{print $1}')
        fd_count=$(find "/proc/$pid/fd" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)

        if [ "$ENABLE_LSOF" -eq 1 ] && cmd_exists lsof; then
            net_fd_count=$(lsof -nP -p "$pid" -i 2>/dev/null | tail -n +2 | wc -l)
        else
            net_fd_count=""
        fi

        if cmd_exists ss; then
            tcp_conn_count=$(ss -tpn 2>/dev/null | grep -w "pid=$pid" | wc -l)
        else
            tcp_conn_count=""
        fi

        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "$(timestamp)" "$epoch_now" "$(csv_escape "$phase_label")" "$SAMPLE" "$(csv_escape "$MINER_NAME")" \
            "$pid" "${ppid:-}" "$(csv_escape "${comm:-}")" "$(csv_escape "${exe_path:-}")" "${exe_sha:-}" \
            "${threads:-0}" "${cpu_percent:-0}" "${rss:-0}" "${vms:-0}" "${vmswap:-0}" \
            "${read_bytes:-0}" "${write_bytes:-0}" "${syscr:-0}" "${syscw:-0}" "${fd_count:-0}" \
            "${net_fd_count:-0}" "${tcp_conn_count:-0}" "$(csv_escape "${cmdline:-}")" \
            >> "$OUTDIR/metrics.csv"
    done
}

collect_light_text_log() {
    local phase_label="$1"
    local epoch_now="$2"
    local pids="$3"
    local f="$OUTDIR/light_log.txt"

    sep "$f" "sample=$SAMPLE phase=$phase_label epoch=$epoch_now"
    {
        echo "miner_name=$MINER_NAME"
        echo "pids=${pids:-none}"
        echo "loadavg=$(cat /proc/loadavg 2>/dev/null)"
        echo "mem_available_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
        if [ -n "$(echo "$pids" | tr -d ' ')" ]; then
            for pid in $pids; do
                echo "--- pid=$pid ---"
                ps -p "$pid" -o pid,ppid,comm,%cpu,%mem,nlwp,etime,args 2>/dev/null
                awk 'BEGIN{print "io:"} /^read_bytes:|^write_bytes:|^syscr:|^syscw:/ {print}' "/proc/$pid/io" 2>/dev/null
            done
        fi
    } >> "$f"
}

collect() {
    local phase_label="$1"
    SAMPLE=$((SAMPLE + 1))
    local epoch_now
    epoch_now=$(now_epoch)
    local miner_pids
    miner_pids=$(get_pids)

    echo "[+] Sample $SAMPLE | Phase $phase_label | $(date '+%H:%M:%S')"
    log_pids "$miner_pids"

    collect_system_metrics "$phase_label" "$epoch_now"
    collect_pid_metrics "$phase_label" "$epoch_now" "$miner_pids"
    collect_light_text_log "$phase_label" "$epoch_now" "$miner_pids"
    collect_syscalls "$phase_label" "$epoch_now" "$miner_pids"
    collect_perf "$phase_label" "$epoch_now" "$miner_pids"
    collect_heavy_snapshot "$phase_label" "$epoch_now"
    collect_memdump "$phase_label" "$epoch_now" "$miner_pids"
}

run_phase() {
    local label="$1"
    local duration="$2"
    local phase_end=$((SECONDS + duration))

    echo
    echo "============================================"
    echo "  PHASE $label"
    echo "  Duration : $((duration / 60)) minutes"
    echo "  Started  : $(date)"
    echo "============================================"

    while [ $SECONDS -lt $phase_end ]; do
        collect "$label"
        local remaining=$((phase_end - SECONDS))
        echo "    -> ${remaining}s remaining in phase"
        if [ $SECONDS -lt $phase_end ]; then
            sleep "$INTERVAL"
        fi
    done

    echo "  Phase $label complete at $(date)"
    write_marker "phase_end" "$label"
}

finalize_fs_diffs() {
    snapshot_fs_manifest "post_end"
    compare_manifests "$OUTDIR/manifests/start.txt" "$OUTDIR/manifests/post_end.txt" "$OUTDIR/filesystem_diff_start_to_end.diff"
    compare_manifests "$OUTDIR/manifests/baseline_end.txt" "$OUTDIR/manifests/active_end.txt" "$OUTDIR/filesystem_diff_baseline_to_active.diff"
    compare_manifests "$OUTDIR/manifests/active_end.txt" "$OUTDIR/manifests/post_end.txt" "$OUTDIR/filesystem_diff_active_to_post.diff"
}

write_readme() {
    cat > "$OUTDIR/README.txt" <<README
Cryptominer Behavioral Monitor v3 output

Key files:
- environment.txt        : OS/kernel/tool context for the experiment
- metrics.csv            : per-PID numeric metrics for analysis/plots
- system_metrics.csv     : host-level numeric metrics
- syscall_summary.csv    : strace summary snapshots
- perf_summary.csv       : perf summary snapshots
- light_log.txt          : lightweight human-readable sample log
- heavy/                 : heavier recurring snapshots
- manifests/             : filesystem manifests for /tmp, /var/tmp, /dev/shm
- filesystem_diff_*.diff : change diffs between phases

Suggested analysis:
1. Compare baseline vs active CPU/RSS/thread count
2. Compare active network behavior across miners/OSes
3. Inspect top syscalls and perf counters during active phase
4. Compare Ubuntu vs AlmaLinux consistency
README
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

echo "============================================"
echo "  Cryptominer Behavioral Monitor v3"
echo "  Miner target : $MINER_NAME"
echo "  Output dir   : $OUTDIR"
echo "  Started at   : $(date)"
echo "============================================"

write_environment
init_csv
write_readme
snapshot_fs_manifest "start"

# PHASE 1

echo
echo "[!] PHASE 1 — BASELINE starting now."
echo "    Do NOT start the miner yet."
run_phase "1 - BASELINE" "$BASELINE_DUR"
snapshot_fs_manifest "baseline_end"

# Transition 1

echo
echo "============================================"
echo "  [ACTION REQUIRED]"
echo "  Phase 1 (Baseline) complete."
echo "  Please START your miner/workload now, then press Enter."
echo "============================================"
read -r -p "  Press Enter when miner/workload is running... "
write_marker "operator_confirm_start" "active workload started"

# PHASE 2
run_phase "2 - ACTIVE" "$ACTIVE_DUR"
snapshot_fs_manifest "active_end"

# Transition 2

echo
echo "============================================"
echo "  [ACTION REQUIRED]"
echo "  Phase 2 (Active) complete."
echo "  Please STOP your miner/workload now, then press Enter."
echo "============================================"
read -r -p "  Press Enter when miner/workload is stopped... "
write_marker "operator_confirm_stop" "active workload stopped"

# PHASE 3
run_phase "3 - POST" "$POST_DUR"

finalize_fs_diffs

# Summary

echo
echo "============================================"
echo "  Monitoring complete"
echo "  Total samples : $SAMPLE"
echo "  Files saved   : $OUTDIR/"
echo "============================================"
ls -lh "$OUTDIR/"

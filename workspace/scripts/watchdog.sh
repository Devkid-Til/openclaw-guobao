#!/usr/bin/env bash
# OpenClaw 子 Agent 看门狗巡检脚本
# 版本: 2026-05-03 v3（系统自检，不再依赖 agent 写入的 JSON 文件）
# 用法: ./watchdog.sh [--once|--daemon|--report]

set -euo pipefail

# ── 配置 ─────────────────────────────────────────
WORKSPACE_ROOT="${HOME}/.openclaw"
TASK_WATCH="${WORKSPACE_ROOT}/workspace/.task_watch.json"
LOG_DIR="${WORKSPACE_ROOT}/workspace/logs"
ALERT_LOG="${LOG_DIR}/watchdog-alerts.jsonl"
INTERVAL_SEC=60

# 告警阈值
PROGRESS_STALL=180     # 产出停滞阈值（秒）
TIMEOUT_WARN=2         # 超时预警倍数
TIMEOUT_KILL=4         # 强制终止倍数

# ── 颜色 ─────────────────────────────────────────
if [[ -t 1 ]]; then
    RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; BLUE='\033[0;34m'; NC='\033[0m'
else
    RED=''; YELLOW=''; GREEN=''; BLUE=''; NC=''
fi

# ── 工具函数 ─────────────────────────────────────
log() { echo -e "${GREEN}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
alert() { echo -e "${RED}[ALERT]${NC} $*"; }
info() { echo -e "${BLUE}[INFO]${NC} $*"; }
now_ts() { date +%s; }
iso_to_ts() { date -d "${1}" +%s 2>/dev/null || echo "0"; }
diff_sec() { echo $(($1 - $2)); }
check_file() { [[ -f "$1" && -r "$1" ]]; }

append_alert() {
    local level="$1" agent="$2" task_id="$3" msg="$4"
    local ts; ts=$(date -Iseconds)
    mkdir -p "${LOG_DIR}"
    printf '%s\n' "{\"ts\":\"${ts}\",\"level\":\"${level}\",\"agent\":\"${agent}\",\"task_id\":\"${task_id}\",\"message\":\"${msg}\"}" >> "${ALERT_LOG}"
}

# 扫描 output 目录：返回文件数量和最新 mtime
scan_output() {
    local agent="$1"
    local output_dir="${WORKSPACE_ROOT}/workspace-${agent}/output"
    if [[ -d "$output_dir" ]]; then
        local count; count=$(find "$output_dir" -type f 2>/dev/null | wc -l)
        local recent; recent=$(find "$output_dir" -type f -exec stat -c "%Y" {} \; 2>/dev/null | sort -rn | head -1)
        echo "$count $recent"
    else
        echo "0 0"
    fi
}

# ── 核心巡检 ────────────────────────────────────
inspect_task() {
    local task_json="$1"

    if ! command -v jq >/dev/null 2>&1; then
        info "跳过巡检：未安装 jq"
        return 0
    fi

    local task_id agent spawned_at expected_min max_timeout
    task_id=$(echo "$task_json" | jq -r '.task_id // "unknown"')
    agent=$(echo "$task_json" | jq -r '.agent // "unknown"')
    spawned_at=$(echo "$task_json" | jq -r '.spawned_at // ""')
    expected_min=$(echo "$task_json" | jq -r '.expected_duration_min // 30')
    max_timeout=$(echo "$task_json" | jq -r '.max_timeout_min // 120')

    local now; now=$(now_ts)
    local run_sec=0 run_min=0
    if [[ -n "$spawned_at" ]]; then
        local spawned_ts; spawned_ts=$(iso_to_ts "$spawned_at")
        if [[ $spawned_ts -gt 0 ]]; then
            run_sec=$(diff_sec "$now" "$spawned_ts")
            run_min=$((run_sec / 60))
        fi
    fi

    # 扫描产出目录
    local output_data; output_data=$(scan_output "$agent")
    local file_count="${output_data%% *}"
    local latest_mtime="${output_data##* }"

    # 模拟 subagents list（通过 openclaw CLI）
    local sub_status="unknown"
    local sub_runtime=0
    if command -v openclaw >/dev/null 2>&1; then
        local sub_out
        sub_out=$(openclaw subagents list 2>/dev/null | grep -A5 "$task_id" || true)
        # 简单解析：如果输出中包含 done/complete → 已完成
        if echo "$sub_out" | grep -qi "done\|complete"; then
            sub_status="completed"
        elif echo "$sub_out" | grep -qi "running\|active"; then
            sub_status="running"
        else
            sub_status="$([ -z "$sub_out" ] && echo "absent" || echo "running")"
        fi
        sub_runtime=$(echo "$sub_out" | grep -oP '\d+m\d+s|\d+s' | head -1 || echo "")
    fi

    # ── 终态检测 ──
    if [[ "$sub_status" == "completed" ]]; then
        if [[ $file_count -gt 0 ]]; then
            info "${agent} 任务完成！产出 ${file_count} 个文件"
        else
            warn "${agent} 任务完成但无产出（可能异常）"
        fi
        return 0
    fi

    # ── 失联检测（subagents 不存在 + output 无更新）──
    if [[ "$sub_status" == "absent" ]]; then
        local stall=0
        if [[ $latest_mtime -gt 0 ]]; then
            stall=$(diff_sec "$now" "$latest_mtime")
        fi
        if [[ $run_min -gt 1 && $stall -gt $PROGRESS_STALL ]]; then
            alert "${agent} 可能失联！运行 ${run_min} 分钟，最后产出 ${stall} 秒前，subagents 无状态"
            append_alert "red" "$agent" "$task_id" "失联 ${run_min}min"
            return 2
        fi
    fi

    # ── 超时预警 ──
    if [[ $expected_min -gt 0 && $run_min -gt $((expected_min * TIMEOUT_KILL)) ]]; then
        alert "${agent} 严重超时！运行 ${run_min} 分钟 > ${expected_min}min × ${TIMEOUT_KILL}"
        append_alert "red" "$agent" "$task_id" "严重超时 ${run_min}min"
        return 2
    fi

    if [[ $expected_min -gt 0 && $run_min -gt $((expected_min * TIMEOUT_WARN)) ]]; then
        warn "${agent} 超时预警: 运行 ${run_min} 分钟 > 预期 ${expected_min}min"
        append_alert "orange" "$agent" "$task_id" "超时预警 ${run_min}min"
        return 1
    fi

    # ── 进度停滞检测 ──
    if [[ $file_count -gt 0 && $latest_mtime -gt 0 ]]; then
        local stall; stall=$(diff_sec "$now" "$latest_mtime")
        if [[ $stall -gt $PROGRESS_STALL ]]; then
            warn "${agent} 产出停滞 ${stall} 秒（阈值 ${PROGRESS_STALL}s），${file_count} 个产出文件"
            append_alert "yellow" "$agent" "$task_id" "产出停滞 ${stall}s"
            return 1
        fi
    fi

    # ── 正常 ──
    log "${agent} 正常运行中: 已运行 ${run_min} 分钟, 产出 ${file_count} 个文件 | 预期 ${expected_min} 分钟 "
    return 0
}

# ── 单次巡检 ─────────────────────────────────────
run_once() {
    log "=== 看门狗巡检开始 ==="

    if ! check_file "$TASK_WATCH"; then
        info "无活跃任务"
        return 0
    fi

    if ! command -v jq >/dev/null 2>&1; then
        info "需要 jq，请安装: apt install jq"
        return 0
    fi

    local total; total=$(jq 'length' "$TASK_WATCH")
    if [[ $total -eq 0 ]]; then
        info "活跃任务数为 0"
        return 0
    fi

    local alerts=0
    for i in $(seq 0 $((total - 1))); do
        local task_json; task_json=$(jq -c ".[$i]" "$TASK_WATCH")
        local ret=0
        inspect_task "$task_json" || ret=$?
        [[ $ret -ne 0 ]] && alerts=$((alerts + 1))
    done

    log "=== 巡检完成: ${total} 个任务, ${alerts} 个告警 ==="
}

# ── 守护模式 ─────────────────────────────────────
run_daemon() {
    log "看门狗守护模式启动 (间隔: ${INTERVAL_SEC}秒)"
    while true; do
        run_once
        sleep "$INTERVAL_SEC"
    done
}

# ── 报告 ─────────────────────────────────────────
show_report() {
    info "=== 告警日志 ==="
    if [[ -f "$ALERT_LOG" ]]; then
        tail -10 "$ALERT_LOG" | jq . 2>/dev/null || tail -10 "$ALERT_LOG"
    fi
    info "=== 活跃任务 ==="
    cat "$TASK_WATCH" 2>/dev/null || echo "无"
}

# ── 主入口 ───────────────────────────────────────
main() {
    case "${1:-once}" in
        --once|-o) run_once ;;
        --daemon|-d) run_daemon ;;
        --report|-r) show_report ;;
        --help|-h)
            cat <<'EOF'
OpenClaw 看门狗 v3 — 系统自检模式
用法: watchdog.sh [--once|--daemon|--report|--help]

不再依赖 progress.json / heartbeat.json（agent 无需写入）
改为: subagents list + output/ 目录扫描 + .task_watch.json
EOF
            ;;
        *) echo "未知选项: $1"; exit 1 ;;
    esac
}

main "$@"

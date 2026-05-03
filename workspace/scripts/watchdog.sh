#!/usr/bin/env bash
# OpenClaw 子 Agent 看门狗巡检脚本
# 版本: 2026-05-03 v2 (升级：增加时间戳真实性验证)
# 用法: ./watchdog.sh [--once|--daemon|--report]

set -euo pipefail

# ── 配置 ─────────────────────────────────────────
WORKSPACE_ROOT="${HOME}/.openclaw"
TASK_WATCH="${WORKSPACE_ROOT}/workspace/.task_watch.json"
LOG_DIR="${WORKSPACE_ROOT}/workspace/logs"
ALERT_LOG="${LOG_DIR}/watchdog-alerts.jsonl"
INTERVAL_SEC=60

# 告警阈值（秒）
HEARTBEAT_DEAD=120      # 失联阈值
PROGRESS_STALL=180     # 进度停滞阈值
TIMEOUT_WARN=2         # 超时预警倍数
TIMEOUT_KILL=4         # 强制终止倍数
MTIME_TOLERANCE=120     # JSON last_update 与文件 mtime 误差容忍（秒）

# ── 颜色（仅在 TTY 时启用）───────────────────────────
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    YELLOW='\033[1;33m'
    GREEN='\033[0;32m'
    BLUE='\033[0;34m'
    PURPLE='\033[0;35m'
    NC='\033[0m'
else
    RED=''
    YELLOW=''
    GREEN=''
    BLUE=''
    PURPLE=''
    NC=''
fi

# ── 工具函数 ─────────────────────────────────────
log() { echo -e "${GREEN}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
alert() { echo -e "${RED}[ALERT]${NC} $*"; }
info() { echo -e "${BLUE}[INFO]${NC} $*"; }
data_integrity_alert() { echo -e "${PURPLE}[DATA-INTEGRITY]${NC} $*"; }

now_ts() { date +%s; }

# ISO 时间转时间戳
iso_to_ts() {
    local iso="$1"
    date -d "${iso}" +%s 2>/dev/null || echo "0"
}

# 计算时间差（秒）
diff_sec() {
    local t1="$1" t2="$2"
    echo $((t1 - t2))
}

# 检查文件存在且可读
check_file() {
    local f="$1"
    [[ -f "$f" && -r "$f" ]]
}

# 读取 JSON 字段（依赖 jq，无 jq 时降级）
json_get() {
    local file="$1" key="$2"
    if command -v jq >/dev/null 2>&1; then
        jq -r "${key}" "$file" 2>/dev/null || echo "null"
    else
        grep -oP '"'"${key}"'"\s*:\s*"\K[^"]+' "$file" 2>/dev/null || echo "null"
    fi
}

# 追加告警到日志
append_alert() {
    local level="$1" agent="$2" task_id="$3" msg="$4"
    local ts; ts=$(date -Iseconds)
    mkdir -p "${LOG_DIR}"
    printf '%s\n' "{\"ts\":\"${ts}\",\"level\":\"${level}\",\"agent\":\"${agent}\",\"task_id\":\"${task_id}\",\"message\":\"${msg}\"}" >> "${ALERT_LOG}"
}

# ── 数据完整性验证 ─────────────────────────────────
# 验证 progress.json 的时间戳真实性
validate_data_integrity() {
    local progress_file="$1"
    local agent="$2"
    local task_id="$3"
    
    local now; now=$(now_ts)
    local file_mtime=0
    local json_last_update=""
    local json_last_update_ts=0
    
    # 获取文件系统 mtime
    if check_file "$progress_file"; then
        file_mtime=$(stat -c "%Y" "$progress_file" 2>/dev/null || echo "0")
    fi
    
    # 获取 JSON 内的 last_update
    json_last_update=$(json_get "$progress_file" ".last_update")
    if [[ -n "$json_last_update" && "$json_last_update" != "null" ]]; then
        json_last_update_ts=$(iso_to_ts "$json_last_update")
    fi
    
    # 检查 1: last_update 不得是未来时间
    if [[ $json_last_update_ts -gt 0 && $json_last_update_ts -gt $now ]]; then
        local future_diff; future_diff=$(diff_sec "$json_last_update_ts" "$now")
        data_integrity_alert "${agent} 数据完整性崩溃: last_update (${json_last_update}) 是未来时间，超前 ${future_diff} 秒！"
        append_alert "purple" "$agent" "$task_id" "未来时间戳: ${json_last_update}"
        return 2
    fi
    
    # 检查 2: last_update 与文件 mtime 误差不得超过容忍值
    if [[ $json_last_update_ts -gt 0 && $file_mtime -gt 0 ]]; then
        local mtime_diff; mtime_diff=$(diff_sec "$file_mtime" "$json_last_update_ts")
        mtime_diff=${mtime_diff#-}  # 取绝对值
        if [[ $mtime_diff -gt $MTIME_TOLERANCE ]]; then
            data_integrity_alert "${agent} 数据完整性崩溃: last_update (${json_last_update}) 与文件 mtime 误差 ${mtime_diff} 秒 > 容忍值 ${MTIME_TOLERANCE} 秒！"
            append_alert "purple" "$agent" "$task_id" "时间戳与mtime不一致: ${mtime_diff}s"
            return 2
        fi
    fi
    
    return 0
}

# ── 核心巡检逻辑 ─────────────────────────────────
inspect_task() {
    local task_json="$1"
    
    # 解析 task 信息
    local task_id agent spawned_at expected_min progress_file heartbeat_file max_timeout
    if command -v jq >/dev/null 2>&1; then
        task_id=$(echo "$task_json" | jq -r '.task_id // "unknown"')
        agent=$(echo "$task_json" | jq -r '.agent // "unknown"')
        spawned_at=$(echo "$task_json" | jq -r '.spawned_at // ""')
        expected_min=$(echo "$task_json" | jq -r '.expected_duration_min // 30')
        progress_file=$(echo "$task_json" | jq -r '.progress_file // ""')
        heartbeat_file=$(echo "$task_json" | jq -r '.heartbeat_file // ""')
        max_timeout=$(echo "$task_json" | jq -r '.max_timeout_min // 120')
    else
        task_id=$(echo "$task_json" | grep -oP '"task_id"\s*:\s*"\K[^"]+' || echo "unknown")
        agent=$(echo "$task_json" | grep -oP '"agent"\s*:\s*"\K[^"]+' || echo "unknown")
        spawned_at=""
        expected_min=30
        progress_file=""
        heartbeat_file=""
        max_timeout=120
    fi
    
    [[ -z "$progress_file" ]] && { info "跳过 ${task_id}: 无 progress_file"; return; }
    
    # 转换相对路径为绝对路径
    if [[ ! "$progress_file" = /* ]]; then
        progress_file="${WORKSPACE_ROOT}/${progress_file}"
    fi
    if [[ ! "$heartbeat_file" = /* ]]; then
        heartbeat_file="${WORKSPACE_ROOT}/${heartbeat_file}"
    fi
    
    local now; now=$(now_ts)
    
    # ── 检查 progress.json ──
    local status="unknown" progress_pct=0 last_update="" checkpoint="" error="null"
    if check_file "$progress_file"; then
        status=$(json_get "$progress_file" ".status")
        progress_pct=$(json_get "$progress_file" ".progress_pct")
        last_update=$(json_get "$progress_file" ".last_update")
        checkpoint=$(json_get "$progress_file" ".checkpoint")
        error=$(json_get "$progress_file" ".details.error")
    fi
    
    # ── 数据完整性验证（新增，紫色告警） ──
    if check_file "$progress_file"; then
        if ! validate_data_integrity "$progress_file" "$agent" "$task_id"; then
            return 2
        fi
    fi
    
    # 终态检测（蓝）
    if [[ "$status" == "completed" || "$status" == "failed" || "$status" == "cancelled" ]]; then
        info "${agent} 任务 ${task_id} 已达终态: ${status}"
        if [[ "$status" == "failed" && "$error" != "null" ]]; then
            alert "${agent} 任务失败: ${error}"
        fi
        # 检查残余产出
        local agent_ws="${WORKSPACE_ROOT}/workspace-${agent}"
        local output_dir="${agent_ws}/output"
        if [[ -d "$output_dir" ]]; then
            local residual_count; residual_count=$(find "$output_dir" -type f -newer "${progress_file}" 2>/dev/null | wc -l)
            if [[ $residual_count -gt 0 ]]; then
                info "发现 ${residual_count} 个残余产出文件在 ${output_dir}"
            fi
        fi
        return 0
    fi
    
    # ── 检查 heartbeat.json ──
    local last_beat="" last_beat_ts=0
    if check_file "$heartbeat_file"; then
        last_beat=$(json_get "$heartbeat_file" ".last_beat")
        if [[ -z "$last_beat" || "$last_beat" == "null" ]]; then
            # 兼容旧格式：有些 agent 使用 last_update
            last_beat=$(json_get "$heartbeat_file" ".last_update")
        fi
        if [[ -n "$last_beat" && "$last_beat" != "null" ]]; then
            last_beat_ts=$(iso_to_ts "$last_beat")
        fi
    fi
    
    # ── 计算运行时间 ──
    local run_sec=0 run_min=0
    if [[ -n "$spawned_at" ]]; then
        local spawned_ts; spawned_ts=$(iso_to_ts "$spawned_at")
        if [[ $spawned_ts -gt 0 ]]; then
            run_sec=$(diff_sec "$now" "$spawned_ts")
            run_min=$((run_sec / 60))
        fi
    fi
    
    # ── 五级告警判断 ──
    
    # 1. 红色：失联（heartbeat > 120s）
    if [[ $last_beat_ts -gt 0 ]]; then
        local hb_diff; hb_diff=$(diff_sec "$now" "$last_beat_ts")
        if [[ $hb_diff -gt $HEARTBEAT_DEAD ]]; then
            alert "${agent} 失联! 任务 ${task_id} 已 ${hb_diff} 秒无心跳 (阈值: ${HEARTBEAT_DEAD}s)"
            append_alert "red" "$agent" "$task_id" "失联 ${hb_diff}s"
            return 2
        fi
    fi
    
    # 2. 红色：强制终止（运行 > 预期*4）
    if [[ $expected_min -gt 0 && $run_min -gt $((expected_min * TIMEOUT_KILL)) ]]; then
        alert "${agent} 严重超时! 运行 ${run_min} 分钟 > 预期 ${expected_min}min × ${TIMEOUT_KILL} = $((expected_min * TIMEOUT_KILL))min"
        append_alert "red" "$agent" "$task_id" "严重超时 ${run_min}min"
        return 2
    fi
    
    # 3. 橙色：超时预警（运行 > 预期*2）
    if [[ $expected_min -gt 0 && $run_min -gt $((expected_min * TIMEOUT_WARN)) ]]; then
        warn "${agent} 超时预警: 运行 ${run_min} 分钟 > 预期 ${expected_min}min × ${TIMEOUT_WARN} = $((expected_min * TIMEOUT_WARN))min"
        append_alert "orange" "$agent" "$task_id" "超时预警 ${run_min}min"
        return 1
    fi
    
    # 4. 黄色：进度停滞（progress last_update > 180s）
    if [[ -n "$last_update" && "$last_update" != "null" ]]; then
        local lu_ts; lu_ts=$(iso_to_ts "$last_update")
        if [[ $lu_ts -gt 0 ]]; then
            local prog_diff; prog_diff=$(diff_sec "$now" "$lu_ts")
            if [[ $prog_diff -gt $PROGRESS_STALL ]]; then
                warn "${agent} 进度停滞: 已 ${prog_diff} 秒无进度更新 (阈值: ${PROGRESS_STALL}s)"
                append_alert "yellow" "$agent" "$task_id" "进度停滞 ${prog_diff}s"
                return 1
            fi
        fi
    fi
    
    # 5. 绿色：正常
    log "${agent} 正常运行中: ${progress_pct}% | ${checkpoint:-无检查点} | 已运行 ${run_min} 分钟"
    return 0
}

# ── 单次巡检 ─────────────────────────────────────
run_once() {
    log "=== 看门狗巡检开始 ==="
    
    if ! check_file "$TASK_WATCH"; then
        info "无活跃任务 (.task_watch.json 不存在)"
        return 0
    fi
    
    local total=0 alerts=0
    
    if command -v jq >/dev/null 2>&1; then
        total=$(jq 'length' "$TASK_WATCH")
        if [[ $total -eq 0 ]]; then
            info "活跃任务数为 0"
            return 0
        fi
        
        for i in $(seq 0 $((total - 1))); do
            local task_json; task_json=$(jq -c ".[$i]" "$TASK_WATCH")
            local ret=0
            inspect_task "$task_json" || ret=$?
            if [[ $ret -ne 0 ]]; then
                alerts=$((alerts + 1))
            fi
        done
    else
        warn "未安装 jq，使用降级模式（精确度降低）"
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            if ! inspect_task "$line"; then
                alerts=$((alerts + $?))
            fi
            total=$((total + 1))
        done < <(cat "$TASK_WATCH")
    fi
    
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

# ── 生成报告 ─────────────────────────────────────
show_report() {
    info "=== 看门狗告警日志 ==="
    if [[ -f "$ALERT_LOG" ]]; then
        tail -20 "$ALERT_LOG" | while IFS= read -r line; do
            echo "$line" | jq . 2>/dev/null || echo "$line"
        done
    else
        echo "暂无告警记录"
    fi
    
    info "=== 当前活跃任务 ==="
    if check_file "$TASK_WATCH"; then
        cat "$TASK_WATCH" | jq . 2>/dev/null || cat "$TASK_WATCH"
    else
        echo "无活跃任务"
    fi
}

# ── 主入口 ───────────────────────────────────────
main() {
    case "${1:-once}" in
        --once|-o)
            run_once
            ;;
        --daemon|-d)
            run_daemon
            ;;
        --report|-r)
            show_report
            ;;
        --help|-h)
            cat <<'EOF'
OpenClaw 子 Agent 看门狗巡检脚本 v2

用法: ./watchdog.sh [选项]

选项:
  --once, -o     单次巡检（默认）
  --daemon, -d   守护模式，每 60 秒巡检一次
  --report, -r   显示告警日志和当前任务状态
  --help, -h     显示此帮助

新增 v2 功能:
  - 数据完整性验证（紫色告警）
  - 验证 JSON last_update 不得为未来时间
  - 验证 JSON last_update 与文件 mtime 误差 < 60s

配置文件:
  ${WORKSPACE_ROOT}/workspace/.task_watch.json   活跃任务注册表

环境依赖:
  jq (推荐)       JSON 解析
  date            时间处理

EOF
            ;;
        *)
            echo "未知选项: $1"
            echo "使用 --help 查看帮助"
            exit 1
            ;;
    esac
}

main "$@"

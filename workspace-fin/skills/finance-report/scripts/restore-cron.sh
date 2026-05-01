#!/bin/bash
# 从模板文件重建 cron 任务
# 用法: bash restore-cron.sh [daily|weekly|all]

set -e
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORKSPACE_FIN="$(dirname "$SCRIPT_DIR")"

# 从 .md 文件中提取 task 内容（去掉文件头部的元数据注释）
extract_task() {
    local file="$1"
    # 跳过第一行(# 标题行)，从 "## 任务" 开始提取
    sed -n '/^## 任务/,$ p' "$file"
}

restore_daily() {
    echo "=== 重建每日早报 cron ==="
    TASK=$(extract_task "$SCRIPT_DIR/daily-morning-task.md")
    # 此处调用 OpenClaw cron 工具，手动执行时提示
    echo "请执行以下 OpenClaw 命令："
    echo ""
    echo "cron add --schedule '0 8 * * 1-5' --tz Asia/Shanghai \\"
    echo "  --name '每日财经早报' \\"
    echo "  --description '每日8:00自动生成财经早报（交易日），静默执行' \\"
    echo "  --sessionTarget isolated \\"
    echo "  --payload '$(echo "$TASK" | python3 -c "import sys; print(sys.stdin.read().replace(chr(39), chr(39) + chr(34) + chr(39) + chr(34) + chr(39)))")'"
}

restore_weekly() {
    echo "=== 重建每周周报 cron ==="
    TASK=$(extract_task "$SCRIPT_DIR/weekly-report-task.md")
    echo "请执行以下 OpenClaw 命令："
    echo ""
    echo "cron add --schedule '0 7 * * 1' --tz Asia/Shanghai \\"
    echo "  --name '每周财经周报' \\"
    echo "  --description '每周一7:00自动生成财经周报，静默执行' \\"
    echo "  --sessionTarget isolated \\"
    echo "  --payload '$(echo "$TASK" | python3 -c "import sys; print(sys.stdin.read().replace(chr(39), chr(39) + chr(34) + chr(39) + chr(34) + chr(39)))")'"
}

case "${1:-all}" in
    daily) restore_daily ;;
    weekly) restore_weekly ;;
    all)
        restore_daily
        echo ""
        restore_weekly
        ;;
    *)
        echo "用法: $0 [daily|weekly|all]"
        exit 1
        ;;
esac

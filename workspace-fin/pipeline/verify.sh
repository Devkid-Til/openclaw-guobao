#!/bin/bash
# 链路完整性验证
ERRORS=0

echo "=== 财经报告链路验证 ==="
echo ""

# 1. curl
echo -n "curl ........ "
which curl >/dev/null 2>&1 && echo "✅" || { echo "❌"; ERRORS=$((ERRORS+1)); }

# 2. python3
echo -n "python3 ..... "
which python3 >/dev/null 2>&1 && echo "✅" || { echo "❌"; ERRORS=$((ERRORS+1)); }

# 3. edge-tts
echo -n "edge-tts .... "
~/.local/bin/edge-tts --version >/dev/null 2>&1 && echo "✅" || { echo "❌"; ERRORS=$((ERRORS+1)); }

# 4. ffmpeg
echo -n "ffmpeg ...... "
which ffmpeg >/dev/null 2>&1 && echo "✅ $(ffmpeg -version 2>&1 | head -1)" || { echo "❌"; ERRORS=$((ERRORS+1)); }

# 5. 输出目录
echo -n "reports目录 ... "
ls -d /home/para26/.openclaw/workspace-fin/reports/ >/dev/null 2>&1 && echo "✅" || { echo "❌"; ERRORS=$((ERRORS+1)); }

# 6. 任务模板
echo -n "任务模板 ..... "
ls /home/para26/.openclaw/workspace-fin/pipeline/daily-morning-task.md >/dev/null 2>&1 && echo "✅" || { echo "❌"; ERRORS=$((ERRORS+1)); }

# 7. SOP 文档
echo -n "SOP 文档 ..... "
ls /home/para26/.openclaw/workspace-fin/finance-report-playbook.md >/dev/null 2>&1 && echo "✅" || { echo "❌"; ERRORS=$((ERRORS+1)); }

echo ""
if [ $ERRORS -eq 0 ]; then
    echo "✅ 链路完整，所有组件就绪。"
else
    echo "❌ 存在 $ERRORS 个缺失组件。"
fi

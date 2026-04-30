#!/bin/bash
# 自动提交 OpenClaw 配置变更
REPO_DIR="$HOME/.openclaw"
cd "$REPO_DIR" || exit 1

# 检查工作区是否有变更
if [ -z "$(git status --porcelain)" ]; then
    exit 0
fi

# 获取变更摘要（变更文件列表）
CHANGES=$(git status --porcelain | awk '{print $2}' | tr '\n' ' ' | sed 's/ $//')
TIMESTAMP=$(date '+%Y-%m-%d %H:%M')

# 如果文件太多，只取前几个文件名
SUMMARY=$(echo "$CHANGES" | tr ' ' '\n' | head -5 | tr '\n' ', ' | sed 's/, $//')
if [ "$(echo "$CHANGES" | wc -w)" -gt 5 ]; then
    SUMMARY="${SUMMARY} ... (+$(($(echo "$CHANGES" | wc -w) - 5)) more)"
fi

git add -A
if git commit -m "auto: $TIMESTAMP $SUMMARY"; then
    git push origin main 2>/dev/null || echo "push failed (network?)"
fi

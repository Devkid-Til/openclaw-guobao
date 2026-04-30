#!/bin/bash
# 自动提交 OpenClaw 配置变更
# 安全：跳过 .env 及其他密钥文件
REPO_DIR="$HOME/.openclaw"
cd "$REPO_DIR" || exit 1

# 排除 .env、密钥文件和 .bak 目录
DIRTY=$(git status --porcelain | \
  grep -v '^?? .env$' | \
  grep -v '^ M .env$' | \
  grep -v '\.bak' | \
  grep -v '\.gitignore' | \
  grep -v 'gateway-restart-intent' | \
  grep -v 'update-check' || true)

if [ -z "$DIRTY" ]; then
    exit 0
fi

# 获取变更摘要（安全文件列表，已排除密钥）
CHANGES=$(echo "$DIRTY" | awk '{print $2}' | tr '\n' ' ' | sed 's/ $//')
TIMESTAMP=$(date '+%Y-%m-%d %H:%M')

# 摘要截取
SUMMARY=$(echo "$CHANGES" | tr ' ' '\n' | head -5 | tr '\n' ', ' | sed 's/, $//')
TOTAL=$(echo "$CHANGES" | wc -w)
if [ "$TOTAL" -gt 5 ]; then
    SUMMARY="${SUMMARY} ... (+$((TOTAL - 5)) more)"
fi

git add -A -- ':!.env' ':!.git.bak*' ':!*.bak' ':!gateway-restart-intent*' ':!update-check*'
if git commit -m "auto: $TIMESTAMP $SUMMARY"; then
    git push origin main 2>/dev/null || echo "push failed (network?)"
fi

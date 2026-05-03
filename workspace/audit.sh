#!/bin/bash
# =============================================================
# 果宝系统自检脚本
# 用法: bash audit.sh
# 覆盖：配置完整性、workspace、symlinks、cron、网关
# =============================================================

PASS=0
FAIL=0
WARN=0

check() {
    local status="$1" msg="$2" detail="$3"
    if [ "$status" = "PASS" ]; then
        echo "  ✅ $msg"
        PASS=$((PASS+1))
    elif [ "$status" = "WARN" ]; then
        echo "  ⚠️  $msg — $detail"
        WARN=$((WARN+1))
    else
        echo "  ❌ $msg — $detail"
        FAIL=$((FAIL+1))
    fi
}

echo "============================================"
echo "  果宝系统自检 $(date '+%Y-%m-%d %H:%M')"
echo "============================================"
echo ""

# 1. 网关状态
echo "--- 1. 网关 ---"
GW=$(openclaw gateway status 2>&1)
if echo "$GW" | grep -q 'Runtime: running'; then
    check PASS "网关运行中"
else
    check FAIL "网关未运行" "请检查 systemctl --user status openclaw-gateway"
fi

# 2. openclaw.json 结构
echo ""
echo "--- 2. 配置结构 ---"
python3 -c "
import json
with open('/home/para26/.openclaw/openclaw.json') as f:
    c = json.load(f)
issues = []
# agents
ids = [a['id'] for a in c.get('agents', {}).get('list', [])]
for required in ('main', 'fin', 'feishu', 'qqbot', 'weixin'):
    if required not in ids:
        issues.append(f'missing agent: {required}')
# bindings
bs = c.get('bindings') or []
if not bs:
    issues.append('bindings is empty')
# skills dirs
sd = c.get('skills', {}).get('dirs', [])
if not sd:
    issues.append('skills dirs is empty')
print('PASS' if not issues else 'FAIL:' + '; '.join(issues))
" 2>&1 | while read line; do
    if echo "$line" | grep -q 'PASS'; then
        check PASS "openclaw.json 结构"
    else
        issue=$(echo "$line" | sed 's/FAIL://')
        check FAIL "openclaw.json 结构" "$issue"
    fi
done

# 3. Workspace symlinks
echo ""
echo "--- 3. Workspace 共享规则 ---"
for ws in workspace-feishu workspace-qqbot workspace-weixin workspace-dev workspace-common workspace-scrubber; do
    path="/home/para26/.openclaw/${ws}"
    [ ! -d "$path" ] && continue
    miss=""
    for f in AGENTS.md MEMORY.md IDENTITY.md TOOLS.md USER.md; do
        [ -f "$path/$f" ] || [ -L "$path/$f" ] || miss="$miss $f"
    done
    if [ -z "$miss" ]; then
        check PASS "$ws: 共享规则完整"
    else
        check FAIL "$ws: 共享规则缺失" "$miss"
    fi
done

# 4. SOUL.md
echo ""
echo "--- 4. SOUL.md ---"
for ws in workspace-fin workspace-feishu workspace-qqbot workspace-weixin workspace-dev workspace-common workspace-scrubber; do
    path="/home/para26/.openclaw/${ws}"
    [ -d "$path" ] || continue
    if [ -f "$path/SOUL.md" ]; then
        check PASS "$ws: SOUL.md 存在"
    else
        check WARN "$ws: SOUL.md 缺失" "建议创建"
    fi
done

# 5. 报告文件
echo ""
echo "--- 5. 报告文件 ---"
RPTS=/home/para26/.openclaw/workspace-fin/reports
if [ -d "$RPTS" ]; then
    cnt=$(ls "$RPTS"/*.html 2>/dev/null | wc -l)
    audio=$(ls "$RPTS"/*.mp3 2>/dev/null | wc -l)
    check PASS "报告: $cnt 个 HTML, $audio 个音频"
else
    check WARN "报告目录不存在"
fi

# 6. 定时任务
echo ""
echo "--- 6. 定时任务 ---"
echo "  (需通过 OpenClaw cron 工具查看)"

echo ""
echo "============================================"
echo "  结果: $PASS ✅ 通过, $WARN ⚠️ 警告, $FAIL ❌ 失败"
echo "============================================"

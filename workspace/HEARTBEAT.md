# Heartbeat Tasks

## 📧 邮件监控保活

邮件由 `imap163-notify.service` 实时监控，新邮件自动推送至飞书（target: ou_0d78c0f7...）。
如发现服务未运行则尝试拉起。

---

**服务列表**：
- `imap163-proxy.service` — 163 IMAP 代理（端口 11433）
- `imap163-notify.service` — 新邮件通知推送

---

## 🔒 子 agent 工作区凭证泄露检测

检测周期：每次 spawn 完成后 + 每天一次心跳巡检

检测命令：
```bash
# 检测飞书凭证（workspace + 插件运行时路径）
find ~/.openclaw/workspace-feishu/ ~/.openclaw/feishu/ -type f \
  -not -path "*/.git/*" -not -path "*/node_modules/*" \
  -exec grep -lE "(app_secret|APP_SECRET|FEISHU_ACCESS_TOKEN|tenant_access_token|user_access_token)" {} + 2>/dev/null

# 检测 QQ bot 凭证（workspace + 插件运行时路径）
find ~/.openclaw/workspace-qqbot/ ~/.openclaw/qqbot/ -type f \
  -not -path "*/.git/*" -not -path "*/node_modules/*" \
  -exec grep -lE "(bot_secret|BOT_TOKEN|QQ_BOT|client_secret|app_secret)" {} + 2>/dev/null
```
发现匹配时立即记录并上报仙人。

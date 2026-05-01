# Heartbeat Tasks

## 📧 邮件监控保活

邮件由 `imap163-notify.service` 实时监控，新邮件自动微信推送。
如发现服务未运行则尝试拉起。

---

**服务列表**：
- `imap163-proxy.service` — 163 IMAP 代理（端口 11433）
- `imap163-notify.service` — 新邮件通知推送

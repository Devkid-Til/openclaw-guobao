# Heartbeat Tasks

## 📧 邮件检查

检查 dev163 邮箱是否有新未读邮件，有则总结告知 Suhppi。

```
himalaya envelope list --page-size 5
```

**注意**：163 邮箱需本地代理（imap163-proxy.service），代理如未启动先拉起。

## 🔮 代理保活

如 `imap163-proxy.service` 未运行则启动它。

---

Cron 定时任务也配置了 `email-check-dev163`（每30分钟），与心跳互补。

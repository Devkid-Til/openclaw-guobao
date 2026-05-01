# 163 邮箱监控 — Email Monitor

监控 3 个 163 邮箱，新邮件自动推送到微信。

## 组件

| 文件 | 说明 |
|------|------|
| `imap163-proxy.py` | IMAP 代理（注入 ID 命令绕过 Coremail 限制） |
| `imap163-notify.py` | 邮件轮询 + 微信推送 |
| `imap163-proxy.service` | systemd 代理服务 |
| `imap163-notify.service` | systemd 通知服务 |

## 依赖

- Python 3
- `openclaw` CLI（用于微信推送）
- 环境变量（写入 `~/.openclaw/.env`）：
  - `IMAP_DEV163_PASS`
  - `IMAP_SELF163_PASS`
  - `IMAP_INV163_PASS`

## 安装

```bash
# 软链接（已自动创建）
~/.local/bin/imap163-proxy.py -> workspace/scripts/email-monitor/imap163-proxy.py
~/.local/bin/imap163-notify.py -> workspace/scripts/email-monitor/imap163-notify.py
~/.config/systemd/user/imap163-proxy.service -> workspace/services/email-monitor/imap163-proxy.service
~/.config/systemd/user/imap163-notify.service -> workspace/services/email-monitor/imap163-notify.service
```

## 启动

```bash
systemctl --user daemon-reload
systemctl --user enable --now imap163-proxy.service
systemctl --user enable --now imap163-notify.service
```

## 状态检查

```bash
systemctl --user status imap163-proxy.service
systemctl --user status imap163-notify.service
```

## 安全

- 密码仅通过 `~/.openclaw/.env` 注入，脚本内使用 `os.environ.get()` 读取
- 脚本本身不存储任何凭据

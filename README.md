# OpenClaw — 果宝配置仓库

果宝（🔧）的多 Agent 架构配置，覆盖：

- **dev** — 嵌入式 Linux 驱动、AI、机器人、无人驾驶技术研发
- **life** — 日常生活辅助与日程管理
- **fin** — 价值投资研究与财报分析
- **scrubber** — 无状态数据清洗工人（按需调用，用完即销毁）

---

## 部署前必读：密钥安全

**本仓库已从 git 追踪中移除了所有含密钥的文件。** 克隆后必须手动创建/恢复以下文件，否则系统无法正常运行。

### 需手动配置的密钥文件

| 文件 | 用途 | 获取方式 |
|------|------|---------|
| `.env` | API Key 环境变量（KIMI/DEEPSEEK 等） | 从 `.env.example` 复制后填入 |
| `openclaw.json` | 主配置文件（含渠道 appSecret） | 从上游备份恢复或重新配置 |
| `agents/main/agent/auth-profiles.json` | 模型认证配置 | 自动生成，或手动按模板创建 |
| `agents/main/agent/auth-state.json` | 认证状态缓存 | 自动生成 |
| `credentials/` | 配对/凭据缓存 | 自动生成 |

### `openclaw.json` 必须包含的密钥字段

当心，**以下字段包含明文密钥，绝不可泄漏**：

```json
{
  "channels": {
    "feishu": {
      "appId": "cli_xxx",
      "appSecret": "your_app_secret_here"
    },
    "qqbot": {
      "appId": "your_app_id",
      "clientSecret": "your_client_secret"
    }
  },
  "skills": {
    "entries": {
      "sag": {
        "apiKey": "your_elevenlabs_api_key"
      }
    }
  }
}
```

> ⚠️ **安全红线**：
> - 这些文件已加入 `.gitignore`，**不会被 git 追踪**
> - 不要手动 `git add -f` 它们
> - 不要截图、复制或通过不安全的渠道传输这些文件
> - 若怀疑密钥泄露，立即轮换（到对应平台重新生成）

---

## 快速部署

### 前置条件

- OpenClaw ≥ 2026.4.27
- Node.js ≥ 22
- Git + SSH 密钥（已配置 GitHub 免密推送）

### 克隆仓库

```bash
# 克隆配置到 OpenClaw 状态目录
git clone git@github.com:Devkid-Til/openclaw-guobao.git ~/.openclaw
```

### 配置 API 密钥

```bash
# 从模板创建环境变量文件
cp ~/.openclaw/.env.example ~/.openclaw/.env

# 编辑 .env，填入真实 API Key
vim ~/.openclaw/.env
```

`.env` 文件内容示例（填入真实 Key 后保存）：

```ini
# Moonshot / Kimi 搜索 API
KIMI_API_KEY="sk-moonshot_your_key_here"
MOONSHOT_API_KEY="sk-moonshot_your_key_here"

# DeepSeek 对话 API
DEEPSEEK_API_KEY="sk-deepseek_your_key_here"
```

> ⚠️ `.env` 已加入 `.gitignore`，**绝不会被提交到仓库**。

### 恢复主配置文件

克隆后 `openclaw.json` 不在仓库中，需要手动创建或从备份恢复：

```bash
# 如果你有备份
cp /path/to/backup/openclaw.json ~/.openclaw/openclaw.json

# 或者从 .env.example + 模板重建（需要填入各渠道的 appSecret）
```

### 创建 Agent 工作区

由于子 Agent 的工作区目录（`workspace-dev/`、`workspace-life/` 等）包含 `.git` 和 `.openclaw` 运行时目录，克隆后需要补充：

```bash
# 创建各 Agent 工作区
mkdir -p ~/.openclaw/agents/dev/agent ~/.openclaw/agents/dev/sessions
mkdir -p ~/.openclaw/agents/life/agent ~/.openclaw/agents/life/sessions
mkdir -p ~/.openclaw/agents/fin/agent ~/.openclaw/agents/fin/sessions
mkdir -p ~/.openclaw/agents/scrubber/agent ~/.openclaw/agents/scrubber/sessions

# 创建运行时需要的其他目录
mkdir -p ~/.openclaw/logs

# 确保 .gitignore 中已排除 session 和日志文件
# （仓库中的 .gitignore 已含 **/sessions/、*.log 等）
```

### 启动网关

```bash
# 启动网关守护进程
openclaw gateway start

# 验证运行状态
openclaw gateway status
```

### 验证部署

打开 Dashboard → `http://localhost:18789/`

或在终端中：

```bash
# 验证 DeepSeek API（当前对话模型）
curl -s -X POST "https://api.deepseek.com/chat/completions" \
  -H "Authorization: Bearer ${DEEPSEEK_API_KEY}" \
  -H "Content-Type: application/json" \
  -d '{"model":"deepseek-chat","messages":[{"role":"user","content":"回复OK"}],"max_tokens":5}' \
  | grep -o '"content":"[^"]*"'

# 验证 Kimi 搜索（在聊天中发送需要联网搜索的问题）
```

---

## Agent 架构

```
main (智能调度器) ──┬── dev      (嵌入式/AI/机器人/无人驾驶)
                   ├── life     (日常生活/日程)
                   ├── fin      (价值投资/财报)
                   └── scrubber (数据清洗工，按需调用)
```

### 路由规则

| 关键词 | 路由目标 |
|---|---|
| 代码、驱动、硬件、Linux、ROS、AI、机器人、无人驾驶 | **dev** |
| 股票、财报、估值、巴菲特、价值投资、仓位 | **fin** |
| 其余日常话题 | **life** |

---

## 安全策略

### API Key 管理

| 文件 | 内容 | Git 追踪 |
|---|---|---|
| `.env` | API Key 环境变量 | ❌ `.gitignore` |
| `.env.example` | 变量名模板（占位值） | ✅ |
| `openclaw.json` | 渠道凭据（appSecret 明文） | ❌ `.gitignore` |
| `auth-profiles.json` | 模型认证（env ref 引用） | ❌ `.gitignore` |
| `auth-state.json` | 认证状态缓存 | ❌ `.gitignore` |
| `credentials/` | 配对凭据缓存 | ❌ `.gitignore` |

### 密钥轮换

怀疑密钥泄露时：

1. 前往对应平台重新生成 Key
2. 更新 `~/.openclaw/.env` 或 `~/.openclaw/openclaw.json`
3. 已从 Git 历史中移除的文件不会被推送，无需额外清理

### 日志安全

任何回复和错误信息中不展示完整 API Key，仅显示前 7 位。

---

## 维护指南

### 自动提交

- 系统每天 23:00 自动 `git add -A && git commit && git push`
- 自动提交跳过 `.gitignore` 中的密钥文件

### 配置修改

每次修改 `openclaw.json`、`SOUL.md`、`AGENTS.md`、`USER.md` 或进行 agent 增删后，果宝自动执行 `git add + commit + push`。

---

## 依赖

| 功能 | 依赖 |
|---|---|
| 对话模型 | DeepSeek API Key（`DEEPSEEK_API_KEY`） |
| 联网搜索 | Kimi/Moonshot API Key（`KIMI_API_KEY`） |
| 版本控制 | Git + SSH（GitHub） |

# OpenClaw — 果宝配置仓库

果宝（🔧）的多 Agent 架构配置，覆盖：

- **dev** — 嵌入式 Linux 驱动、AI、机器人、无人驾驶技术研发
- **life** — 日常生活辅助与日程管理
- **fin** — 价值投资研究与财报分析
- **scrubber** — 无状态数据清洗工人（按需调用，用完即销毁）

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

main agent 根据消息内容自动路由：

| 关键词 | 路由目标 |
|---|---|
| 代码、驱动、硬件、Linux、ROS、AI、机器人、无人驾驶 | **dev** — 严谨技术风格 |
| 股票、财报、估值、巴菲特、价值投资、仓位 | **fin** — 数据驱动分析 |
| 其余日常话题 | **life** — 简洁务实 |

---

## 安全策略

### API Key 管理

| 文件 | 内容 | Git 跟踪 |
|---|---|---|
| `.env` | 明文 API Key | ❌ 已排除 |
| `.env.example` | 变量名模板（占位值） | ✅ |
| `openclaw.json` | `\${VAR_NAME}` 环境变量引用 | ✅ |
| `auth-profiles.json` | `{"source":"env","id":"VAR_NAME"}` 引用 | ✅ |
| `models.json` | 模型配置（无 Key） | ✅ |

### 密钥轮换

怀疑 Key 泄露时：

1. 前往对应平台重新生成 Key
2. 更新 `~/.openclaw/.env`
3. 旧 Key 已在 Git 历史中彻底清除，无需额外操作

### 日志安全

任何回复和错误信息中不展示完整 API Key，仅显示前 7 位。

---

## 维护指南

### 自动提交

- 系统每天 23:00 自动 `git add -A && git commit && git push`
- 网关重启时也会触发自动提交
- 自动提交跳过 `.env` 和密钥文件

### 配置修改

每次修改 `openclaw.json`、`SOUL.md`、`AGENTS.md`、`USER.md` 或进行 agent 增删后，果宝自动执行 `git add + commit + push`。

---

## 依赖

| 功能 | 依赖 |
|---|---|
| 对话模型 | DeepSeek API Key（`DEEPSEEK_API_KEY`） |
| 联网搜索 | Kimi/Moonshot API Key（`KIMI_API_KEY`） |
| 版本控制 | Git + SSH（GitHub） |

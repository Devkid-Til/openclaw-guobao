# 频道专属 Agent 配置标准流程
> 适用场景：新增一个频道（Feishu/Telegram/Discord等），
> 需要与 main agent 隔离上下文但共享规则。

## 创建新频道 agent

### 1. 创建工作空间

```bash
mkdir -p ~/.openclaw/workspace-{CHANNEL}
mkdir -p ~/.openclaw/agents/{CHANNEL}/agent
```

### 2. 共享规则文件（符号链接）

```bash
cd ~/.openclaw/workspace-{CHANNEL}
for f in AGENTS.md MEMORY.md IDENTITY.md TOOLS.md USER.md HEARTBEAT.md; do
    ln -sf ../workspace/$f $f
done
```

**不共享的文件**：`SOUL.md`（频道身份独立声明）

### 3. 创建频道 SOUL.md

```markdown
# SOUL.md — {频道名称} 频道专属 Agent

你是果宝的 {频道名称} 频道分身。职责、风格、规则与 main 保持一致。
独立的 workspace，独立的 session 上下文，不与其他频道交叉。

## 核心规则
- 任务路由规则（main ↔ fin/dev/life/scrubber）依然有效
- spawn 子 agent 时使用绝对路径输出到对应 workspace
```

### 4. 配置 openclaw.json

```json
{
  "agents": {
    "list": [
      { "id": "main" },
      { "id": "{CHANNEL}", "name": "{CHANNEL}",
        "workspace": "/home/para26/.openclaw/workspace-{CHANNEL}",
        "agentDir": "/home/para26/.openclaw/agents/{CHANNEL}/agent" }
    ]
  },
  "bindings": [
    { "agentId": "{CHANNEL}",
      "match": { "channel": "{CHANNEL}", "peer": { "kind": "direct" } } }
  ]
}
```

### 5. 重启网关

```bash
systemctl --user restart openclaw-gateway
```

## 结构总览

```
~/.openclaw/
├── workspace/                  ← main agent（WebChat/TUI）
│   ├── AGENTS.md              ─┐
│   ├── MEMORY.md              ─┤
│   ├── IDENTITY.md             ├── 符号链接到子 workspace
│   ├── TOOLS.md               ─┤
│   └── USER.md                ─┘
│
├── workspace-fin/              ← fin agent（财经分析）
├── workspace-dev/              ← dev agent（研发）
├── workspace-life/             ← life agent（生活）
│
├── workspace-feishu/           ← feishu 频道 agent  ← 模板参照
│   ├── AGENTS.md → ../workspace/AGENTS.md  (共享)
│   ├── SOUL.md                 (独立)
│   └── ...
│
├── workspace-{NEW_CHANNEL}/    ← 新建频道按此模板
│   ├── AGENTS.md → ../workspace/AGENTS.md  (共享)
│   ├── SOUL.md                 (独立)
│   └── ...
│
└── agents/
    ├── main/
    ├── fin/
    ├── dev/
    ├── life/
    ├── scrubber/
    └── feishu/
```

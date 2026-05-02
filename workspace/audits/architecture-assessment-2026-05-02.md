# 架构合规评估报告
**时间**：2026-05-02
**评估对象**：飞书/QQ 消息流架构 vs 当前系统实现

## 架构目标

```
飞书/QQ 用户消息
 │
 ▼
 Gateway（唯一持有通道凭证）──── 凭证绝不外泄
 │
 ▼
 main（强制路由，判断意图，生成 spawn 指令）
 │
 ├─ spawn feishu ──→ 注入临时凭证 ← 待 Gateway 实现
 │  接收结果，验证无额外推送
 │
 └─ spawn qqbot ──→ 注入临时凭证  ← 待 Gateway 实现
    接收结果，验证无额外推送
 │
子 agent 工作区：零 channel token
```

## 合规性逐项评估

### 1. Gateway — 唯一持有通道凭证
| 维度 | 状态 | 说明 |
|---|---|---|
| 凭证存储位置 | ✅ 合规 | openclaw.json + .env，不在子 agent workspace |
| 凭证 gitignore | ✅ 合规 | 均已入 .gitignore |
| 凭证日志脱敏 | ✅ 合规 | AGENTS.md 第一章第 2 条规定前 7 位 + `...` |
| 子 agent 工作区审计 | ✅ 合规 | 2 次独立审计确认零残留 |

### 2. 凭证绝不外泄 — 子 agent 工作区零 token
| 维度 | 状态 | 说明 |
|---|---|---|
| feishu workspace | ✅ 合规 | 全文件类型 grep 零匹配 |
| qqbot workspace | ✅ 合规 | 全文件类型 grep 零匹配 |
| 规则禁止 | ✅ 合规 | feishu/qqbot AGENTS.md 均写入"越界禁止"条款 |

### 3. main — 强制路由
| 维度 | 状态 | 说明 |
|---|---|---|
| 全局规则 | ✅ 合规 | AGENTS.md 第五章强制路由规则已写入 |
| feishu AGENTS.md 自检 | ✅ 合规 | SESSION_SPAWN_FROM=main 检查机制 |
| qqbot AGENTS.md 自检 | ✅ 合规 | SESSION_SPAWN_FROM=main 检查机制 |
| **通道消息实际流入 main** | ⚠️ **未实现** | feishu/qqbot 通道当前不经过 main 路由，直连 Gateway 回调处理 |

### 4. 临时凭证注入（箭头「← 待 Gateway 实现」）
| 维度 | 状态 | 说明 |
|---|---|---|
| Gateway 提供临时 token API | ❌ **未实现** | 无 Gateway 端点或 MCP 工具用于生成临时 scoped token |
| main 获取临时凭证机制 | ❌ **未实现** | AGENTS.md 5.5 描述了目标流程，但无实际代码/API |
| main 向 spawn 注入凭证 | ❌ **未实现** | 当前 feishu/qqbot MCP 工具使用 Gateway 环境变量直连认证，不经过 main 注入 |
| 凭证时效性（临时 vs 长期） | ❌ **未实现** | 当前使用长期有效凭证（openclaw.json 中 appSecret） |

### 5. 结果回收与推送验证
| 维度 | 状态 | 说明 |
|---|---|---|
| 子 agent 仅返回结构化结果 | ✅ 合规 | AGENTS.md 5.5 规则 + 子 agent 越界禁止 |
| main 验证无额外推送 | ⚠️ **以规则代替机制** | 无自动化验证手段，依赖 agent 遵守规则 |
| 推送先授权再执行 | ✅ 合规 | push_message 只允许在 action 明确指定时执行 |

## 风险等级评估

| 风险项 | 等级 | 简述 |
|---|---|---|
| 临时凭证注入未实现 | 🔴 **高** | 核心架构缺口——子 agent 仍在用 Gateway 环境变量中的长期凭证认证，而非 main 注入的临时令牌。违反"凭证绝不外泄"原则的最低限 |
| 通道消息未路由到 main | 🟡 **中** | 当前 feishu/qqbot 通道回调直接由 Gateway 插件处理，不经过 main 路由。强制路由规则仅停留在纸面 |
| 推送验证无自动化 | 🟢 **低** | 规则完整，但依赖模型遵守可自行推送的动作边界。日志审计可在事后验证 |
| 子 agent 工作区持有凭证 | ✅ **不存在** | 审计确认 0 残留 |

## 优化建议（按优先级排列）

### P0 — 紧急
**建议 1：实现 Gateway 临时凭证签发 API**
- 在 Gateway 插件层（wecom-openclaw-plugin / feishu / qqbot）增加一个 MCP 工具或 HTTP 端点，用于签发临时、限流的 scoped token
- 作用：main 在 spawn 子 agent 前调用该 API 获取临时凭证
- 参考模型：OAuth 2.0 Token Exchange（RFC 8693）的轻量化实现
- 影响面：直接堵住目前长期凭证被滥用的风险

### P1 — 重要
**建议 2：渠道消息强制路由到 main**
- 配置 Gateway 插件（feishu/qqbot），将所有入站消息先转发到 main 会话
- main 根据内容类型判断意图，再 spawn 对应子 agent
- 当前 feishu/qqbot 的 MCP 工具调用不经过 main，存在旁路风险
- 实现路径：在插件层的消息处理器中增加路由 hook，将原始消息 payload 转交 main session

**建议 3：完善 spawn 时的凭证传递机制**
- 在 sessions_spawn 时支持通过 env 参数传递临时凭证
- 子 agent 启动时通过环境变量而非文件读取凭证
- 子 agent 任务完成后自动清空环境变量

### P2 — 增强
**建议 4：引入自动化审计**
- 每次 spawn 子 agent 后，main 在获取结果时附加验证步骤
- 验证子 agent 是否在 workspace 中写入了任何意外文件
- 验证是否产生了非授权的消息推送记录

**建议 5：凭证到期强制机制**
- 临时凭证设置 TTL（如 5 分钟）
- 超时后被 Gateway 拒绝，子 agent 必须向 main 重新请求
- 避免子 agent 缓存凭证超时使用

## 结论

当前架构总体上**规则完整、审计干净**，但核心自动化的凭证隔离机制（临时凭证注入 + 通道强制路由）尚未实现，处于"纸面合规、运行时旁路"的状态。

- ✅ 完全合规：凭证存储、子 agent 零残留、规则落地
- ⚠️ 纸面合规：强制路由、结果验证
- ❌ 未实现：临时凭证注入

**建议优先实现 P0 + P1**，将当前依赖规则约束的架构升级为运行时程序化隔离。

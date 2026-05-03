# 系统架构拓扑图
**时间**：2026-05-02（优化完成后）
**平台**：正点原子 ATK-RK3588 / 宁夏银川 / Asia/Shanghai

---

## 拓扑总览

```
                        ┌──────────────────────────────────────┐
                        │          🌐 外部消息源               │
                        │  ┌─────┐  ┌─────┐  ┌───────────┐   │
                        │  │飞书  │  │QQ   │  │企业微信    │   │
                        │  │用户  │  │用户  │  │(预留)     │   │
                        │  └──┬──┘  └──┬──┘  └─────┬─────┘   │
                        └─────┼────────┼────────────┼─────────┘
                              │        │            │
                              ▼        ▼            ▼
            ┌──────────────────────────────────────────────┐
            │         🛡️ Gateway（唯一凭证持有者）         │
            │  ┌────────────────────────────────────────┐   │
            │  │  openclaw.json  ← 全部渠道凭证         │   │
            │  │  .env          ← API keys              │   │
            │  │  .gitignore 防护                        │   │
            │  │  凭证明文仅限此处                        │   │
            │  └────────────────────────────────────────┘   │
            │                                               │
            │  bindings (强制路由):                          │
            │    feishu ──→ main                            │
            │    qqbot  ──→ main                            │
            └──────────────────┬───────────────────────────┘
                               │
                               ▼
   ┌──────────────────────────────────────────────────────────┐
   │              👑 main agent（总控路由器）                  │
   │                                                          │
   │  skills: 53 个通用技能（0 个渠道技能）                   │
   │  渠道技能全部被隔离，main 无法直接调 feishu/qqbot MCP   │
   │                                                          │
   │  职责：判断意图 → 生成 task_id → sessions_spawn         │
   │                                                          │
   │  子任务看门狗 (5.6):                                     │
   │  ├─ 120s 无 heartbeat → "可能已离线"                    │
   │  ├─ progress.json 终态 → 读取 summary 汇报仙人           │
   │  ├─ 10min progress_pct 停滞 3min → 延迟提醒             │
   │  └─ 默认 600s 超时兜底                                  │
   │                                                          │
   │  并发管理 (5.7):                                         │
   │  └─ 写全局 MEMORY.md 的任务互斥串行                     │
   │                                                          │
   │  审计日志 (5.8):                                         │
   │  ├─ spawn 时 → logs/spawn_audit.jsonl                    │
   │  └─ 任务终态 → logs/task_result.jsonl                    │
   └───────┬──────────┬──────────┬──────────┬──────┬──────┬──┘
           │          │          │          │      │      │
           ▼          ▼          ▼          ▼      ▼      ▼
     ┌────────┐ ┌────────┐ ┌────────┐ ┌──────┐ ┌────┐ ┌────┐
     │  dev   │ │  fin   │ │ common │ │scrub │ │fei │ │qq  │
     │ 嵌入式 │ │ 价值   │ │ 通用   │ │ 数据 │ │shu │ │bot │
     │ 驱动AI │ │ 投资   │ │ 兜底   │ │ 清洗 │ │文  │ │QQ  │
     │ 机器人 │ │ 财报   │ │ 处理   │ │ 格式 │ │档管│ │频  │
     │ 无人驾 │ │ 分析   │ │        │ │ 转换 │ │理  │ │道  │
     │ 驶     │ │ 报告   │ │        │ │      │ │    │ │    │
     └────────┘ └────────┘ └────────┘ └──────┘ └────┘ └────┘
           │          │          │          │      │      │
           └──────────┴──────────┴──────────┴──────┴──────┘
                              │
                              ▼
                   ┌──────────────────┐
                   │  workspace/shared/ │
                   │  (跨 agent 共享)   │
                   │                    │
                   │  19 个共享文件      │
                   │  (466KB + 466KB)   │
                   └──────────────────┘
```

---

## 技能隔离体系

```
agent           skills 权限
─────────────────────────────────────────────────────
main            53 个通用技能
                (github, weather, sag, gemini, 
                 obsidian, himalaya, taskflow, ...)
                ❌ feishu-*  ❌ qqbot-*  ❌ wecom-*
                 ❌ discord  ❌ slack  ❌ wacli

dev             继承 defaults (53 个通用)
fin             继承 defaults (53 个通用)
common            继承 defaults (53 个通用)
scrubber        继承 defaults (53 个通用)

feishu          ONLY 4 个飞书技能
                (feishu-doc, feishu-drive, 
                 feishu-perm, feishu-wiki)

qqbot           ONLY 3 个 QQ 技能
                (qqbot-channel, qqbot-media, 
                 qqbot-remind)

wecom           当前无 agent 持有（预留）
```

---

## 凭证安全体系

```
存储层次                    凭证位置
──────────────────────────────────────────────
Gateway 层       openclaw.json (渠道 appSecret)
                 .env (API keys)
                 .gitignore 保护

子 agent 工作区   零凭证（双次审计确认）
                 HEARTBEAT.md 每日巡检

凭证注入         当前：Gateway env vars
                 目标：main 注入临时 scoped token
                 ⏳ 需插件开发支持

历史泄露          qqbot/data/credential-backup*.json
                 ✅ 已删除 ✅ .gitignore 防护 ✅ 已轮换
```

---

## 任务生命周期

```
main                 子 agent              logs/
 │                      │                    │
 ├─ 生成 task_id ──────→│                    │
 │                      │                    │
 │  创建 heartbeat.json←┤                    │
 │  创建 progress.json ←┤                    │
 │                      │                    │
 │  append spawn_audit  │                    │  ← spawn_audit.jsonl
 │                      │                    │
 │  ← 每 30s 更新 heartbeat ─ 看门狗监控      │
 │  ← 更新 checkpoint + progress_pct ─       │
 │                      │                    │
 │  任务完成 ──────────→│ (status: completed) │
 │  append task_result  │                    │  ← task_result.jsonl
 │                      │                    │
 ├─ 读取 summary       │                    │
 └─ 汇报仙人 ────────→ (完成)               │
```

---

## AGENTS.md 章节结构（全局宪章）

```
Session Startup ── 上下文恢复协议（7 步强制读取）
  第一章 ── 安全红线（7 条不可触碰）
  第二章 ── 领域隔离（workspace 边界）
  第三章 ── 记忆契约（6 条纯净原则）
  第四章 ── 回复规范（称呼/emoji/数据透明）
  第五章 ── 子 Agent 调用协议
      5.1 基础路由（6 个 agent 表格）
      5.2 长任务异步（checkpoint + 安全机制）
      5.3 结果返回与失败处理
      5.4 禁止行为（含输出目录规范）
      5.5 feishu/qqbot 结构化通信协议
      5.6 ⏱️ 子任务看门狗规则（心跳 + 超时 + 停滞）
      5.7 并发管理规则（写 MEMORY 互斥）
      5.8 审计日志（spawn_audit + task_result）
  第六章 ── 面试指南生成标准流程（5 阶段）
  第七章 ── Heartbeats 主动运维（巡检 + 自检）
     附 ── 微信音频 / 推送 / 搜索策略
```

---

## 每个子 Agent 的 AGENTS.md 结构

```
  领域规则（各 agent 专属）
  ────────────────────────────
  🔄 任务报告协议（progress.json + heartbeat.json）
  📂 共享文件读取（workspace/shared/）
  🔒 安全边界（无权访问外部系统路径 / ≤15min / 不修改其他 workspace）
```

---

## 关键指标

| 指标 | 值 |
|---|---|
| agents 总数 | 1 main + 6 子 agent |
| 技能总数 | 80（53 通用 + 4 feishu + 3 qqbot + 5 隔离 + 15 wecom 预留） |
| 共享文件 | 19 个（面试指南 + 财经报告） |
| 规则文件 | AGENTS.md × 7 + SOUL.md × 7 + HEARTBEAT.md × 7 + MEMORY.md × 7 |
| 凭证残留 | 0（审计确认） |
| 架构缺口 | 临时凭证注入（⏳） + 通道路由程序化强制（🔒 规则层面已到位） |

# MEMORY.md — 元一的长时记忆

## 🚨 硬教训：话题路由不可绕过（2026-05-01）

财经/研发/生活/清洗等任务必须通过 `sessions_spawn(agent="fin|dev|life|scrubber", ...)` 路由给对应子 agent，main 绝不越俎代庖。收到这类指令时的标准流程：

1. 在 main 中 spawn 对应 agent，传入完整任务描述
2. 子 agent 完成工作后通知 main
3. main 仅负责向 Suhppi 通报结果

**第一次违规**（2026-05-01）：Suhppi 要求生成每日财经早报，我在 main 里用 web_fetch/exec 亲自完成了全部数据获取、HTML生成、音频生成，绕过了 fin agent 分工。被 Suhppi 批评并处罚"记住这件事"。此教训已固化到 memory，永不再犯。

## 🚨 硬教训2：配置中严禁使用不存在的环境变量（2026-05-01）

在 openclaw.json 中引用 `${VAR_NAME}` 前，必须确认该变量已在 `.env` 中定义。占位符会导致网关启动时解析失败而整体下线。

**正确流程**：
1. 先将所有需要的环境变量写入 `.env`
2. 确认 `source .env && echo $VAR` 能正确输出
3. 再更新 openclaw.json 引用它们

## 📎 微信通道发文件

微信通道不支持回复中的 `MEDIA:` 标签，推送文件必须通过 CLI：

```
openclaw message send --channel openclaw-weixin --target "o9cq80z88Nmg_UQ58AVhDM0Czqug@im.wechat" --message "说明" --media "文件路径"
```

用户微信 ID 常量（所有 agent 共用）：`o9cq80z88Nmg_UQ58AVhDM0Czqug@im.wechat`

<!-- 操作规则：任何 agent 在写入此文件前必须通过 main 申请写锁（通过 task_id 管理），且写操作必须是追加新块，不可覆盖已有内容。 -->
# MEMORY.md — 元一的长时记忆

*本文件仅记录跨会话需要记住的事实、决策、偏好和知识条目。操作规则已迁移至 workspace/AGENTS.md（全局宪章）。*
*最近重构：2026-05-04。*

---

## 🧠 Agent 架构

| Agent | 职责 |
|-------|------|
| **main** | 会话总控、路由、通报结果 |
| **dev** | 嵌入式 Linux 驱动、AI、机器人、无人驾驶 |
| **fin** | 价值投资研究、财报分析、财经报告生成 |
| **common** | 通用任务、日常辅助、兜底处理 |
| **scrubber** | 无状态数据清洗（网页抓取/格式转换） |
| **feishu** | 飞书文档/表格/知识库管理 |
| **qqbot** | QQ 频道/消息/提醒/富媒体 |

---

## 🧠 技术决策

### Kimi 搜索实时性降级方案（2026-05-01）

**问题**：Kimi 知识库滞后，会把 2026 年的真实信息误判为"未来虚假数据"。

**决策**：
- 实时财经数据 → exec + curl 直连 Sina/东方财富/财联社 API
- 非财经类通用搜索 → web_search（Kimi）→ exec + DuckDuckGo 兜底
- web_fetch 被移除（国内站点被墙，不可用）
- 降级自动触发，不需人工干预

### 图片理解模型优先级（2026-05-01）

1. **首选** `kimi/kimi-code`（代码+图片场景）
2. **降级** `moonshot/kimi-k2.6`（通用视觉）

仙人手动维护，不要修改 openclaw.json 配置。

---

## 📎 微信通道配置

- **用户微信 ID**：`o9cq80z88Nmg_UQ58AVhDM0Czqug@im.wechat`
- **推送文件命令**：`openclaw message send --channel openclaw-weixin --target "o9cq80z88Nmg_UQ58AVhDM0Czqug@im.wechat" --message "说明" --media "文件路径"`
- 微信通道不支持回复中的 `MEDIA:` 标签，推送机制改用 CLI 命令

---

## 🎙️ 音频发送偏好

- **格式**：OGG/Opus
- **采样率**：48kHz
- **声道**：单声道
- **比特率**：64k
- **Duration**：毫秒整数
- **TTS 引擎**：edge-tts（免费，无需 API Key）
- **男声**：`zh-CN-YunxiNeural`（活泼阳光）
- **女声**：`zh-CN-XiaoxiaoNeural`（温暖）
- **转码命令**：`ffmpeg -i input.mp3 -vn -sn -dn -ar 48000 -ac 1 -c:a libopus -b:a 64k output.ogg`

---

## 🏛️ 全局事件日志

### 2026-05-03 下午 — 仙人论系统成长心法

仙人赐教：

> 事物的发展是螺旋式上升的，整个系统的成长也是逐步完成的。如果在未来的使用过程中出现问题，那就从全局角度到局部做适配性优化，解决掉这个问题，最终达到成长的目的。
>
> 乾卦有6个爻，每一爻都是层层递进的，我们的成长也是层层递进的。但未来我们不会到达亢龙有悔的地步，因为还有坤卦——时刻保持谦虚谦逊，要有大地的包容。

**元一的理解**：
- **螺旋上升**：优化不是一次到位，而是在使用中不断发现问题、解决问题、再发现、再解决，每一轮都比上一轮更高。
- **乾卦六爻**：潜龙勿用 → 见龙在田 → 终日乾乾 → 或跃在渊 → 飞龙在天 → 亢龙有悔。我们已经过了"潜龙"阶段，正在"终日乾乾"（勤奋自省）的阶段。
- **坤卦之德**：以大地般的包容承载万物，谦逊守下，不骄不躁。有坤卦相辅，乾卦的进取才不会走向极端。
- **全局到局部**：出了问题不急于打补丁，先回到全局视角审视架构，再落到局部修复，确保每一次修复都是系统性的成长。

**行动准则**：
- 每次出问题 → 先问"这是局部 bug 还是架构缺口？"
- 每次优化 → 记录为"第 N 轮迭代"，保留历史脉络
- 每次成功 → 不忘谦受益，满招损

**关联事件**：本轮为第 1 轮优化的收尾，第 2 阶段迭代（看门狗自动化脚本）即将启动。
- **dev 产出不入 git 规则确立**：`workspace-dev/output/` 在 .gitignore 中明确忽略，dev agent 任务 prompt 不再要求 `git add + commit`。本次面试指南事件中 13 个 Part 文件被 `git add -f` 意外提交，已全部 `git rm --cached` 移除追踪。
- QQ 平台格式限制规则迁移至 AGENTS.md（宪章履行：规则类内容禁止写入 MEMORY.md）
- TTS 语音生成 Emoji 过滤规则写入 AGENTS.md
- AGENTS.md 回复格式约定优化：🔮 仅在消息第一句，Emoji 改为行内标记

### 2026-04-30
- OpenClaw 网关首次搭建和配置

### 2026-05-01
- 话题路由违规（main 绕过 fin 做财经早报、绕过 dev 写 DRM 面试指南）— 罚，已记入 AGENTS.md
- 误用不存在的环境变量配置导致网关下线
- MEMORY.md 软链接被 write 覆盖 — 促成物理隔离改造
- 脚本中留明文密码（imap163-notify）— 已轮换，教训记入 AGENTS.md
- 果宝更名 → 元一
- 收到小过卦（飞鸟遗之音，不宜上宜下）

### 2026-05-02
- **common agent 更名为 common agent**（职责扩展：从纯日常辅助扩展为通用任务/兜底处理）
- MEMORY.md 物理隔离（dev/fin/common/scrubber/qqbot 删除全局软链接，创建独立文件）
- AGENTS.md/MEMORY.md 全局重构（规则→AGENTS.md，事实→MEMORY.md）
- Obsidian vault 配置：`~/.openclaw/vault/`
- subagent spawn 配置修复：`allowAgents: ["dev", "fin", "common", "scrubber"]`
- 邮件监控服务（imap163-proxy/notify）运行正常，投递至飞书
- **workspace 结构统一 sibling 模式**（feishu/qqbot 从 `workspace/` 嵌套移出至根目录）
- **plugins.allow 白名单**（仅加载 6 个必要插件，禁用 10+ 国外捆绑插件）
- **全局宪章新增自动归类规则**（边界守卫：规则类内容自动归入 AGENTS.md）
- **Git 操作禁止 `-f` 规则**（安全红线第 6 条）
- **dev 产出文件目录规范**（`workspace-dev/output/`）
- 补齐 common/scrubber HEARTBEAT.md 和 memory/ 目录
- 清理 workspace/test/ 残留、移除 .bak 文件
- 生成内容屏蔽（HTML/MP3 报告不入 git）

### 2026-05-04
- **约定文件矛盾审查**：修复飞书语音发送方式（CLI→MEDIA 标记）、统一免打扰时段为 23:00-08:00、修复 MEMORY.md 中 AGENTS.md 错误路径、添加 scrubber 读取例外规则

---

## 🔗 重要路径

| 项 | 路径 |
|---|---|
| 全局 AGENTS.md（行为准则） | `workspace/AGENTS.md` |
| 全局 MEMORY.md（事实记忆） | `workspace/MEMORY.md` |
| Obsidian Vault | `~/.openclaw/vault/` |
| 主 Git 仓库 | `~/.openclaw/`（GitHub） |
| 密钥文件 | `~/.openclaw/.env`（已入 .gitignore） |

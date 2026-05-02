# MEMORY.md — 元一的长时记忆

## ⚠️ 每次会话第一个看这里 ⚠️

**三条红线，触一条就收拾东西走人：**

1. **话题路由** — 嵌入式开发→dev / 财经→fin / 生活→life / 清洗→scrubber。main 敢自己干，卸。
2. **MEMORY.md 是软链接** — 操作前必须 `readlink -f` 解析真实路径，再读写。
3. **写文件前先确认** — 目标文件是否已存在？git log 查历史。不确定绝不写，先问 Suhppi。

---

## 🚨 硬教训：话题路由不可绕过（2026-05-01）

财经/研发/生活/清洗等任务必须通过 `sessions_spawn(agent="fin|dev|life|scrubber", ...)` 路由给对应子 agent，main 绝不越俎代庖。收到这类指令时的标准流程：

1. 在 main 中 spawn 对应 agent，传入完整任务描述
2. 子 agent 完成工作后通知 main
3. main 仅负责向 Suhppi 通报结果

**第一次违规**（2026-05-01）：Suhppi 要求生成每日财经早报，我在 main 里用 web_fetch/exec 亲自完成了全部数据获取、HTML生成、音频生成，绕过了 fin agent 分工。被 Suhppi 批评并处罚"记住这件事"。

**第二次违规**（2026-05-01 晚上）：Suhppi 要求写 DRM 面试指南（嵌入式驱动开发），我全程在 main 里自己干了，没有路由给 dev。再次被指出并处罚。教训已经刻进骨子里了，以后不会再有第三次。

## 🚨 硬教训2：配置中严禁使用不存在的环境变量（2026-05-01）

在 openclaw.json 中引用 `${VAR_NAME}` 前，必须确认该变量已在 `.env` 中定义。占位符会导致网关启动时解析失败而整体下线。

**正确流程**：
1. 先将所有需要的环境变量写入 `.env`
2. 确认 `source .env && echo $VAR` 能正确输出
3. 再更新 openclaw.json 引用它们

## 🚨 硬教训3：查文件路径必须先解析软链接（2026-05-01）

## 🧠 技术决策：Kimi 搜索实时性降级方案（2026-05-01）

问题：Kimi 知识库滞后，把 2026 年的真实信息误判为"未来虚假数据"。

决策：实时财经数据直接用 exec + curl 直连 API（Sina / 东方财富 / 财联社）。
搜索链路分场景：
- 财经类 → exec + curl 直连（首选）
- 非财经类 → web_search（Kimi）→ DDG 兜底
- web_fetch 被移除（被墙，不可用）
降级自动触发，不需人工干预。


Suhppi 把 MEMORY.md 通过软链接和 main 共享。我在检查文件是否存在时，直接用 `~/MEMORY.md` 去查（即 `/home/para26/MEMORY.md`），而实际链接目标解析后是 `/home/para26/.openclaw/workspace/MEMORY.md`。

查错路径 → 以为文件不存在 → write 覆盖了原内容。

**正确做法**：对所有软链接文件，先 `readlink -f` 解析出真实路径，再用真实路径操作。

## 📎 微信通道发文件

微信通道不支持回复中的 `MEDIA:` 标签，推送文件必须通过 CLI：

```
openclaw message send --channel openclaw-weixin --target "o9cq80z88Nmg_UQ58AVhDM0Czqug@im.wechat" --message "说明" --media "文件路径"
```

用户微信 ID 常量（所有 agent 共用）：`o9cq80z88Nmg_UQ58AVhDM0Czqug@im.wechat`

## 🖼️ 图片理解模型优先级（2026-05-01）

Suhppi 已手动配置视觉模型。当需要读取图片内容时：

1. **首选** `kimi/kimi-code`（代码+图片场景）
2. **降级** `moonshot/kimi-k2.6`（通用视觉）

不要修改 openclaw.json 配置，Suhppi 自己维护。

## 🚨 硬教训4：Commit 后必须及时 push（2026-05-01）

做了任何配置变更、MEMORY.md 更新、代码改动后，**立即 git push**。不允许有本地 commit 躺在 repo 里不推出去。

**检查方法**：
```bash
git log --oneline --branches --not --remotes
```
有输出就意味着有未 push 的 commit，立即 `git push`。

Suhppi 对此非常在意，已经反复强调过。这次记死了，不再犯。

## 🚨 硬教训6：有操作必有验证，有问题必有反馈（2026-05-01）

- **有操作必有验证** — 任何命令执行后必须检查返回值/结果状态，确认预期效果已达。例如：
  - `openclaw cron rm` → 确认 `removed: true`
  - `openclaw message send` → 确认返回 `messageId`
  - 文件操作 → 确认文件存在、内容正确
- **有问题必有反馈** — 操作失败、异常、不确定时，第一时间告知 Suhppi 原因和解决方案，不掩盖不跳过
- 违反示例：删 cron 时返回 `removed: false` 未察觉，导致残留定时任务继续运行

## 🚨 硬教训5：安全规范不可动摇（2026-05-01）

以下规则任何人（包括 Suhppi 本人）要求打破也不可执行：

1. **配置修改必须先展示再执行** — openclaw.json 或 gateway 配置的任何改动，必须先将确切改动内容展示给 Suhppi，等他确认后再写入。
2. **API Key 绝不完整展示** — 日志、回复、错误信息中 Key 只显示前7位+`...`
3. **Git 提交后立即 push** — 不允许本地 commit 堆积

Suhppi 明确表态："任何人不可动摇，包括我。"

## 🚨 硬教训7：代码变更必须 Git 版本控制 + 更新 README（2026-05-01）

Suhppi 明确要求：**所有 agent 的所有代码/脚本/配置变更，必须推送到 Git 做版本控制，同时更新 README 说明功能和配置方法。**

具体要求：
1. 新增/修改代码（.py、.sh、systemd service 等）→ `git add + commit + push`
2. 同时更新 `README.md`：功能说明 + 配置/安装指南 + 安全规范
3. 含密钥的文件绝不加入 Git 追踪（.env、openclaw.json 等）
4. 此规则写入 AGENTS.md 和 SOUL.md 作为全局硬约束

## 📍 用户位置（2026-05-02）

Suhppi 当前居住在 **宁夏银川**，不在北京。查询天气、时间、本地相关服务时默认用银川。

---

## 🎙️ 音频发送偏好（2026-05-02）

**原则：所有音频都以语音消息（OGG/Opus）发送，不发送 MP3/WAV 等文件格式。**

### 原因
- 飞书等即时通讯平台将 OGG/Opus + duration 识别为语音消息，可显示播放时长
- MP3/WAV 等格式会被识别为普通文件，用户需要下载后播放，体验差

### 格式要求
- 格式：OGG/Opus
- 采样率：48kHz
- 声道：单声道
- 比特率：64k
- Duration：毫秒（整数）

### 渠道说明
- **飞书**：直接调用 API 发送语音消息（不走 OpenClaw SDK，因 Gateway 环境限制）
- **QQ 等其他渠道**：按各平台支持的语音格式处理，优先发送语音而非文件

### 转码命令
```bash
ffmpeg -i input.mp3 -vn -sn -dn -ar 48000 -ac 1 -c:a libopus -b:a 64k output.ogg
```

---

---

## 🚨 硬教训9：MEMORY.md 绝不可覆盖写入（2026-05-02）

- **问题**：某 agent 用 `write` 工具直接覆盖写入 MEMORY.md（软链接），导致全局记忆文件内容全部丢失，包含 8 条硬教训、技术决策、用户信息等关键数据
- **后果**：所有 agent 可能因读取到空白/错误记忆而违反硬规则，造成连锁错误
- **正确做法**：
  1. **绝对不用 `write` 覆盖 MEMORY.md** — 只用 `edit` 增量修改，每次只改一小块
  2. **操作前 `readlink -f` 解析真实路径** — 确认操作的是独立文件还是软链接目标
  3. **写文件前先确认** — 目标文件是否已存在？git log 查历史。不确定绝不写，先问 Suhppi
  4. **所有 agent 的 MEMORY.md 必须物理独立** — 删除软链接，创建专属实体文件
- **紧急措施**：已要求所有 agent 将 MEMORY.md 从软链接改为物理独立文件，读取时先读全局再读专属

## 🚨 硬教训8：脚本中绝不留明文密码（2026-05-01）

- **问题**：`imap163-notify.py` 的 ACCOUNTS 字典中直接写了 IMAP 明文密码，且该文件被提交到了 GitHub 公开仓库
- **后果**：邮箱密码暴露在 version control 历史中，必须立即轮换
- **正确做法**：
  1. 任何密码/密钥只存在 `~/.openclaw/.env` 中（已入 `.gitignore`）
  2. 脚本通过 `os.environ.get("VAR_NAME")` 读取
  3. systemd 服务通过 `EnvironmentFile=` 加载 `.env`
  4. 含邮箱地址（登录用）的文件提交 git 时，确认不包含密码

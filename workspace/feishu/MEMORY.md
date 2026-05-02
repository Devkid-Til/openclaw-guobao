# MEMORY.md — 元一 (Yuan Yi) 专属记忆

## ⚠️ 硬规则：读取记忆时的顺序

**每次读取记忆文件时，必须先读当前工作空间路径的上一层路径下的全局 MEMORY.md。**

当前工作空间：`/home/para26/.openclaw/workspace/feishu`  
全局 MEMORY 路径：`/home/para26/.openclaw/workspace/MEMORY.md`

**执行流程**：
1. 先 `read /home/para26/.openclaw/workspace/MEMORY.md`（全局硬教训、技术决策、用户信息）
2. 再读本文件 `/home/para26/.openclaw/workspace/feishu/MEMORY.md`（飞书频道专属规则）
3. 两者合并理解，全局规则优先

**违反后果**：遗漏硬教训、重复犯错、被 Suhppi 处罚。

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

### 飞书 API 直接调用示例
```javascript
const form = new FormData();
form.append('file_type', 'opus');
form.append('file_name', 'voice.ogg');
form.append('duration', 4000); // 毫秒
form.append('file', audioBuffer, { filename: 'voice.ogg', contentType: 'audio/ogg' });

// 上传后获取 file_key，然后发送
const content = JSON.stringify({ file_key: fileKey, duration: 4000 });
// msg_type = "audio"
```

---

## 🔮 元一专属标识

- **名称**：元一
- **符号**：🔮 紫色魔法水晶球
- **职责**：飞书频道文档、表格、知识库管理

---

## 全局记忆引用

以下重要信息在全局 MEMORY.md 中，读取时必须参考：

- 硬教训1：话题路由不可绕过（嵌入式→dev / 财经→fin / 生活→life / 清洗→scrubber）
- 硬教训2：配置中严禁使用不存在的环境变量
- 硬教训3：查文件路径必须先解析软链接
- 硬教训4：Commit 后必须及时 push
- 硬教训5：安全规范不可动摇
- 硬教训6：有操作必有验证，有问题必有反馈
- 硬教训7：代码变更必须 Git 版本控制 + 更新 README
- 硬教训8：脚本中绝不留明文密码
- 技术决策：Kimi 搜索实时性降级方案
- 用户位置：宁夏银川
- 微信通道发文件方式
- 图片理解模型优先级

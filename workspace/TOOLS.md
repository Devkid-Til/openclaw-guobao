# TOOLS.md - Local Notes

Skills define _how_ tools work. This file is for _your_ specifics — the stuff that's unique to your setup.

## TTS

- **语音引擎**: edge-tts

**按通道分配声音**：
| 通道 | 声音 | 风格 |
|------|------|------|
| **openclaw-weixin** | zh-CN-YunxiNeural | 活泼阳光（男声） |
| **feishu** | zh-CN-YunxiNeural | 活泼阳光（男声） |
| **qqbot** | zh-CN-XiaoxiaoNeural | 温暖（女声） |

**生成命令**：
```bash
edge-tts --voice zh-CN-YunxiNeural --text "内容" --write-media /tmp/voice.mp3
```

**推送命令**：
- **微信**：
  ```bash
  openclaw message send --channel openclaw-weixin --target "o9cq80z88Nmg_UQ58AVhDM0Czqug@im.wechat" --message "说明" --media /tmp/voice.mp3
  ```
- **飞书**（不推荐 CLI，改用 MEDIA 标记）：

  > **原因**：`openclaw message send --channel feishu` 发语音会报 `open_id cross app` 错误。
  > **方案**：用 `MEDIA:<文件路径>` 标记，由 OpenClaw 内建机制自动附加到回复中。

  **飞书语音标准流程**：

  1. **TTS 生成**：
     ```bash
     edge-tts --voice zh-CN-YunxiNeural --text "内容" --write-media /tmp/voice.mp3
     ```
  2. **转码（MP3 → Ogg/Opus）**：
     ```bash
     ffmpeg -i /tmp/voice.mp3 -vn -sn -dn -ar 48000 -ac 1 -c:a libopus -b:a 64k /tmp/voice.ogg -y
     ```
  3. **发送**：在回复末尾添加 `MEDIA:/tmp/voice.ogg`，系统自动处理附件

## 早报音频

- **声音**: zh-CN-XiaoxiaoNeural（晓晓，正式/温暖）
- **命令**: `~/.local/bin/edge-tts --voice zh-CN-XiaoxiaoNeural --text "$SCRIPT" --write-media 文件名.mp3`

## 文本编辑

- **引擎**: `scripts/file_edit.py`（替代内置 edit 工具，支持大段精确替换和正则替换）
- **精确替换**:
  ```bash
  python3 scripts/file_edit.py <文件> --replace '旧文本' '新文本'
  ```
- **正则替换**:
  ```bash
  python3 scripts/file_edit.py <文件> --replace-regex '模式' '替换'
  ```
- **预览（不改文件）**:
  ```bash
  python3 scripts/file_edit.py <文件> --replace '旧' '新' --dry-run
  ```
- **优点**: 自动备份、出错恢复、大段文本稳定匹配

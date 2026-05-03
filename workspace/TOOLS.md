# TOOLS.md - Local Notes

Skills define _how_ tools work. This file is for _your_ specifics — the stuff that's unique to your setup.

## TTS

- **语音引擎**: edge-tts
- **日常聊天**: zh-CN-XiaoyiNeural（晓伊，活泼）
- **备用**: zh-CN-XiaoxiaoNeural（晓晓，温暖）

## 早报音频

- **引擎**: edge-tts
- **声音**: zh-CN-XiaoxiaoNeural（晓晓，正式/温暖）
- **命令**: `~/.local/bin/edge-tts --voice zh-CN-XiaoxiaoNeural --text "$SCRIPT" --write-media 文件名.mp3`

## Why Separate?

Skills are shared. Your setup is yours. Keeping them apart means you can update skills without losing your notes, and share skills without leaking your infrastructure.

---

Add whatever helps you do your job. This is your cheat sheet.

## Related

- [Agent workspace](/concepts/agent-workspace)

### TTS 语音

- **引擎**: `edge-tts`（免费，无需 API Key）
- **默认男声**: `zh-CN-YunxiNeural`（活泼阳光）
- **其他选项**: `zh-CN-YunyangNeural`（专业可靠）
- **生成命令**:
  ```bash
  edge-tts --voice zh-CN-YunxiNeural --text "内容" --write-media /tmp/voice.mp3
  ```
- **推送微信**:
  ```bash
  openclaw message send --channel openclaw-weixin --target "o9cq80z88Nmg_UQ58AVhDM0Czqug@im.wechat" --message "说明" --media /tmp/voice.mp3
  ```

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

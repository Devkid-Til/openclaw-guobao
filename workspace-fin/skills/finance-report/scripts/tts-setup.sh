#!/bin/bash
# Edge-TTS 安装脚本
set -e

echo "=== 安装 Edge-TTS ==="
# 1. 安装 pip
curl -sS https://bootstrap.pypa.io/get-pip.py -o /tmp/get-pip.py
python3 /tmp/get-pip.py --user --break-system-packages

# 2. 安装 edge-tts
python3 -m pip install --user --break-system-packages edge-tts

# 3. 验证
~/.local/bin/edge-tts --list-voices 2>&1 | grep zh-CN

echo ""
echo "=== 可用中文声音 ==="
~/.local/bin/edge-tts --list-voices 2>&1 | grep zh

echo ""
echo "=== 使用示例 ==="
echo '~/.local/bin/edge-tts --voice zh-CN-XiaoxiaoNeural --text "测试" --write-media /tmp/test.mp3'

# 📊 财经报告自动化链路

## 架构总览

```
cron 定时触发 → isolated subagent 执行 → HTML + MP3 输出至 workspace-fin/reports/
```

不含外部 API Key，纯公开数据 + 离线工具。

## 单一事实来源模式

所有任务逻辑以 `pipeline/` 中的 `.md` 文件为准：

| 文件 | 用途 |
|------|------|
| `daily-morning-task.md` | 每日早报完整 task 描述 |
| `weekly-report-task.md` | 每周周报完整 task 描述 |

**修改流程**：
1. 编辑对应的 `.md` 文件
2. 用 `restore-cron.sh` 将内容同步到 cron job

这样即使 cron 被删除，任务逻辑不会丢失。

## 文件清单

```
pipeline/
├── README.md              ← 本文件：链路说明
├── cron-jobs.json         ← 定时任务配置（可导入）
├── daily-morning-task.md  ← 每日早报完整 task（单一事实来源）
├── weekly-report-task.md  ← 每周周报完整 task（单一事实来源）
├── data-sources.md        ← 数据源清单 + 使用示例
├── tts-setup.sh           ← TTS 环境安装脚本
├── verify.sh              ← 链路完整性验证
└── restore-cron.sh        ← 从模板重建 cron 任务
```

## 依赖

| 工具 | 用途 | 安装方式 |
|------|------|----------|
| curl | 数据获取 | 系统自带 |
| python3 | 解析/HTML生成 | 系统自带 |
| edge-tts | 音频生成 | pip install edge-tts |
| ffmpeg | 音频格式转换 | 下载静态二进制 |

## 数据源（公开API）

- Sina JS API: `hq.sinajs.cn` — 实时行情
- 东财 API: `push2.eastmoney.com` — 板块/资金/新闻
- 腾讯财经: `web.ifzq.gtimg.cn` — 日K线
- 财联社: `www.cls.cn` — 实时电讯
- Yahoo Finance: `query1.finance.yahoo.com` — 海外指数

## 移植到新环境

```bash
# 1. 复制 pipeline 目录
cp -r pipeline/ /新环境的/workspace-fin/

# 2. 安装 TTS
bash pipeline/tts-setup.sh

# 3. 验证
bash pipeline/verify.sh

# 4. 重建 cron 任务
bash pipeline/restore-cron.sh
```

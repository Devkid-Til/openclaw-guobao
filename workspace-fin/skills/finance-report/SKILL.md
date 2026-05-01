---
name: finance-report
description: >
  生成每日财经早报、每周财经周报、行业分析报告、个股分析报告。
  覆盖数据获取（行情/板块/新闻/资金流向/财报）、HTML报告生成（Chart.js可视化）、
  Edge-TTS音频播报。支持定时自动执行和手动触发。
homepage: ""
metadata:
  {
    "openclaw":
      {
        "emoji": "📊",
        "requires": { "bins": ["curl", "python3", "ffmpeg"], "anyBins": ["edge-tts"] },
        "install":
          [
            {
              "id": "edge-tts",
              "kind": "pip",
              "package": "edge-tts",
              "label": "Install Edge-TTS for audio",
            },
            {
              "id": "ffmpeg",
              "kind": "download",
              "url": "https://github.com/eugeneware/ffmpeg-static/releases/download/b6.0/ffmpeg-linux-x64",
              "label": "Download ffmpeg static binary",
            },
          ],
      },
  }
---

# 📊 Finance Report Skill

Four report types: daily morning report, weekly wrap-up, industry analysis, stock analysis.
Each has a complete pipeline: data fetching → template filling → HTML (Chart.js) → audio (Edge-TTS).

## Trigger Commands

| Command | Report Type | Reference File |
|---------|-------------|----------------|
| `生成早报` / `每日财经早报` | Daily Morning Report | `references/daily-morning-task.md` |
| `生成周报` / `财经周报` | Weekly Report | `references/weekly-report-task.md` |
| `分析 [行业名称]` / `行业分析报告 [行业名称]` | Industry Analysis | `references/industry-report-task.md` |
| `分析 [股票代码]` / `个股分析报告 [股票代码]` | Stock Analysis | `references/stock-report-task.md` |

## Cron Schedule

- Daily: `0 8 * * 1-5` (Asia/Shanghai) → `morning_report_YYYYMMDD.html`
- Weekly: `0 7 * * 1` (Asia/Shanghai) → `weekly_report_YYYYMMDD.html`

## Data Flow

```
curl (API直连) → 原始数据 → 解析 → 模板填充 → HTML + MP3
                      ↓
                 数据暂缺标注
```

## Audio Generation

All four report types generate audio via Edge-TTS:

| Report | Voice | Duration | File Pattern |
|--------|-------|----------|-------------|
| Daily Morning | XiaoxiaoNeural (Female, Warm) | ≤60s | `audio_早报_YYYYMMDD.mp3` |
| Weekly | YunyangNeural (Male, Professional) | ≤90s | `audio_周报_YYYYMMDD.mp3` |
| Industry | YunyangNeural (Male, Professional) | ≤90s | `audio_行业_[行业名]_YYYYMMDD.mp3` |
| Stock | XiaoxiaoNeural (Female, Warm) | ≤90s | `audio_个股_[股票代码]_YYYYMMDD.mp3` |

**Audio script must be concise**: write the script first, then feed to edge-tts. If the generated audio sounds incomplete (cut off), shorten the script and regenerate.

Command: `~/.local/bin/edge-tts --voice zh-CN-{Voice} --text "$SCRIPT" --write-media reports/{file}`

## Data Sources (priority order)

1. **Global indices**: Sina JS API `hq.sinajs.cn` (Referer required)
2. **Sector/industry**: East Money API `push2.eastmoney.com`
3. **News**: East Money homepage `finance.eastmoney.com/a/czqyw.html`
4. **Overseas**: Yahoo Finance `query1.finance.yahoo.com`
5. **Real-time**: CLS Telegraph `www.cls.cn`
6. **K-line**: Tencent Finance `web.ifzq.gtimg.cn`

Note: DNS may be hijacked to 198.18.x.x in some networks. Use `curl -k` as fallback.

## Report Type Summary

### Daily Morning Report
- **File**: `morning_report_YYYYMMDD.html` + `audio_早报_YYYYMMDD.mp3`
- **Sections**: 一句话总结 → 全球市场速览 → A股板块热点 → 资金风向 → 宏观要闻 → 今日关注 → 免责
- **Audio**: Edge-TTS XiaoxiaoNeural, ≤60s

### Weekly Report
- **File**: `weekly_report_YYYYMMDD.html` (no audio)
- **Sections**: 十大财经热点 → 研报核查汇总表 → 4-5个投资机会板块(催化剂^+/个股|) → 下周关注 → 风险提示
- **Focus**: 券商研报引用，行业分类

### Industry Analysis
- **File**: `industry_report_[行业名]_YYYYMMDD.html`
- **Sections**: 核心观点(周期位置) → 产业链全景 → 核心驱动因子(政策/供需/资金) → 数据验证(Chart.js) → 重点公司扫描 → 机会与风险 → 操作策略
- **Focus**: 产业链逻辑、供需拐点、景气判断

### Stock Analysis
- **File**: `stock_report_[股票代码]_YYYYMMDD.html`
- **Sections**: 投资摘要(评级+分歧) → 公司概览(商业模式+护城河) → 财务全景分析(Chart.js) → 估值分析 → 催化剂与风险 → 操作建议
- **Focus**: 盈利质量、估值分位、竞争壁垒

## Data Failure Handling

If a data source fails: mark as "数据暂缺", do not fabricate numbers.

## ⚠️ Quality Checklist (ALL report types)

Before finalizing any report, verify:
1. ✅ Disclaimer: 「以上分析仅供参考，不构成投资建议」
2. ✅ Every data point has a source attribution (institution name or data source)
3. ✅ Internal consistency: same number appears identically across all sections
4. ✅ No fabricated numbers or vague claims without citation
5. ✅ `<audio>` tag embedded in HTML (morning/weekly/industry reports)
6. ✅ Chart.js CDN: `cdn.jsdelivr.net/npm/chart.js`
7. ✅ File saved to correct path: `reports/{filename}`

**Cross-report consistency**: When data like PMI, index levels, or major economic indicators appear, verify they match across any reports generated on the same day.

## Scripts

- `scripts/tts-setup.sh` — Install Edge-TTS
- `scripts/verify.sh` — Verify pipeline integrity
- `scripts/restore-cron.sh` — Rebuild cron jobs from templates

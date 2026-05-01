---
name: finance-report
description: >
  生成每日财经早报和每周财经周报。覆盖数据获取（行情/板块/新闻/资金流向）、
  HTML报告生成（Chart.js可视化）、Edge-TTS音频播报。支持定时自动执行和手动触发。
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

Generates daily morning reports and weekly financial reports with full pipeline:
data fetching → text generation → HTML (Chart.js) → audio (Edge-TTS).

## Trigger Commands

| Command | Action |
|---------|--------|
| `生成早报` / `每日财经早报` | Generate daily morning report |
| `生成周报` / `财经周报` | Generate weekly report |

## Cron Schedule (hard-coded in system)

- Daily: `0 8 * * 1-5` (Asia/Shanghai), file: `morning_report_YYYYMMDD.html`
- Weekly: `0 7 * * 1` (Asia/Shanghai), file: `weekly_report_YYYYMMDD.html`

## Data Flow

```
curl (API直连) → 原始数据 → 解析 → 模板填充 → HTML + MP3
                      ↓
                 数据暂缺标注
```

## Data Sources (priority order)

1. **Global indices**: Sina JS API `hq.sinajs.cn` (Referer required)
2. **Sector/industry**: East Money API `push2.eastmoney.com`
3. **News**: East Money homepage `finance.eastmoney.com/a/czqyw.html`
4. **Overseas**: Yahoo Finance `query1.finance.yahoo.com`
5. **Real-time**: CLS Telegraph `www.cls.cn`
6. **K-line**: Tencent Finance `web.ifzq.gtimg.cn`

Note: DNS may be hijacked to 198.18.x.x in some networks. Use `curl -k` as fallback.

## Daily Morning Report — Full Template

See `references/daily-morning-task.md` for the exact cron payload.

### Structure
1. **一句话总结** — 1-2句+关键数据
2. **全球市场速览** — 表格：10个指数
3. **A股板块热点** — 领涨/领跌+驱动因素+产业链分析
4. **资金风向** — 成交额、北向资金、主力行业
5. **宏观要闻与解读** — 3-5条，引用机构观点
6. **今日关注** — 表格（时间/事件/方向）
7. **免责说明**

### HTML
- Chart.js CDN: 指数柱状图、板块排名图
- 涨红色(`#e53935`)/跌绿色(`#43a047`)标注
- `<audio>` 标签嵌入 MP3

### Audio
- Edge-TTS: `~/.local/bin/edge-tts --voice zh-CN-XiaoxiaoNeural`
- Content: 开场语 + 核心数据, ≤60s

## Weekly Report — Full Template

See `references/weekly-report-task.md` for the exact cron payload.

### Structure
1. **本周十大财经热点** — 标签+序号+标题+数据+市场反应
2. **研报核查汇总** — 表格（标题/机构/日期/状态/观点）
3. **4-5个投资机会板块** — 催化剂链(^+)/逻辑/个股(|)/操作建议
4. **下周重点关注事件** — 表格
5. **风险提示** — 风险因子→传导路径

### Symbol conventions
- Catalyst chain: `催化剂A` ^+ `催化剂B` ^+ `催化剂C`
- Stock list: `个股A(代码) | 个股B(代码)`

## Data Failure Handling

If a data source fails (API blocked, empty response):
- Mark as "数据暂缺" in the report
- Do not fabricate numbers
- Continue with available data

## Scripts

- `scripts/tts-setup.sh` — Install Edge-TTS
- `scripts/verify.sh` — Verify pipeline integrity

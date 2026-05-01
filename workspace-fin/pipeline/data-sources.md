# 数据源使用指南

## 1. 全球指数行情 — Sina JS API

```
curl -sL "https://hq.sinajs.cn/list=sh000001,sz399001,sz399300,sh000688,hkHSI,gb_dji,gb_ixic,b_SPX,b_FTSE,s_N225"
```
格式：`var hq_str_CODE="字段1,字段2,..."`
A股格式：`名称,开盘,昨收,现价,最高,最低`
港股格式：`代码,名称,开盘,昨收,现价,...`
美股格式：`名称,现价,涨跌幅,时间,涨跌额,...`

## 2. 东方财富板块 API

```
curl -sL "http://push2.eastmoney.com/api/qt/clist/get?pn=1&pz=60&po=1&np=1&ut=bd1d9ddb04089700cf9c27f6f7426281&fltt=2&invt=2&fid=f3&fs=m:90+t:2&fields=f2,f3,f4,f12,f14"
```
字段：f2=最新价, f3=涨跌幅%, f4=涨跌额, f12=代码, f14=名称
fs: m:90+t:2=概念板块, m:90+t:1=申万行业

## 3. 东方财富新闻

```
curl -sL "https://finance.eastmoney.com/a/czqyw.html"
```
首页证券聚焦页面，解析 <a> 标签提取标题。

## 4. 腾讯财经日K线

```
curl -sL "https://web.ifzq.gtimg.cn/appstock/app/fqkline/get?param=sh000001,day,2026-04-01,2026-04-30"
```

## 5. 财联社电报

```
curl -sL "https://www.cls.cn/telegraph"
```

## 6. Yahoo Finance 海外指数

```
curl -sL "https://query1.finance.yahoo.com/v8/finance/chart/%5EN225?range=1d"
```
返回 JSON，提取 regularMarketPrice 和 chartPreviousClose。

## 注意
- 东财 API 有频率限制，首次访问通常成功，高频会被限
- Sina API 需要 Referer: https://finance.sina.com.cn
- 所有 URL 在当前网络环境可能被 DNS 劫持到 198.18.x.x，此时用 curl -k 直连

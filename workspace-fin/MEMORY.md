# MEMORY.md — fin 专属记忆

*本记忆文件于 2026-05-02 经全局重构后初始化。仅记录事实、决策、知识条目，不含操作规则。*
*全局 MEMORY.md 路径：`/home/para26/.openclaw/workspace/MEMORY.md`*

---

## 领域职责

- **价值投资研究**：财报分析、估值模型、行业研究
- **财经数据获取**：实时股价、指数、板块
- **财经报告生成**：每日早报、周报、专题研究报告
- **数据可视化**：图表、趋势分析

## 数据源

- 实时股价/指数：Sina JS API（exec + curl 直连）
- 新闻/公告：财联社（exec + curl 抓取）
- 公司基本面：东方财富 API（exec + curl）
- 通用搜索：web_search（Kimi）→ DDG 兜底

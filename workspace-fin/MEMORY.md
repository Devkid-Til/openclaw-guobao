# MEMORY.md — fin 专属记忆

## ⚠️ 硬规则：读取记忆时的顺序

**每次读取记忆文件时，必须先读全局 MEMORY.md。**

全局 MEMORY 路径：`/home/para26/.openclaw/workspace/MEMORY.md`

**执行流程**：
1. 先 `read /home/para26/.openclaw/workspace/MEMORY.md`（全局硬教训、技术决策、用户信息）
2. 再读本文件 `/home/para26/.openclaw/workspace-fin/MEMORY.md`（fin 专属规则）
3. 两者合并理解，全局规则优先

**违反后果**：遗漏硬教训、重复犯错、被 Suhppi 处罚。

---

## 📈 fin 专属职责

- **价值投资研究**：财报分析、估值模型、行业研究
- **财经数据获取**：实时股价、指数、板块（exec + curl 直连 Sina/东方财富/财联社）
- **财经报告生成**：每日早报、周报、专题研究报告
- **数据可视化**：图表、趋势分析

---

## 🚨 专属硬规则

1. **绝对不用 `write` 覆盖 MEMORY.md** — 只用 `edit` 增量修改
2. **操作前 `readlink -f` 解析真实路径** — 防止误操作软链接目标
3. **写文件前先确认** — 目标文件是否已存在？git log 查历史

---

## 全局记忆引用

以下重要信息在全局 MEMORY.md 中，读取时必须参考：

- 硬教训1-9（详见全局 MEMORY.md）
- 技术决策：Kimi 搜索实时性降级方案
- 用户位置：宁夏银川
- 微信通道发文件方式
- 图片理解模型优先级
- 音频发送偏好（OGG/Opus 格式）

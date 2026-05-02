# MEMORY.md — dev 专属记忆

## ⚠️ 硬规则：读取记忆时的顺序

**每次读取记忆文件时，必须先读全局 MEMORY.md。**

全局 MEMORY 路径：`/home/para26/.openclaw/workspace/MEMORY.md`

**执行流程**：
1. 先 `read /home/para26/.openclaw/workspace/MEMORY.md`（全局硬教训、技术决策、用户信息）
2. 再读本文件 `/home/para26/.openclaw/workspace-dev/MEMORY.md`（dev 专属规则）
3. 两者合并理解，全局规则优先

**违反后果**：遗漏硬教训、重复犯错、被 Suhppi 处罚。

---

## 🛠️ dev 专属职责

- **嵌入式 Linux 驱动开发**：RK3588 平台、设备树、驱动调试、V4L2、MIPI CSI
- **AI 系统**：模型部署、推理优化、边缘计算
- **机器人**：ROS、传感器融合、运动控制
- **无人驾驶**：感知、定位、规划算法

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

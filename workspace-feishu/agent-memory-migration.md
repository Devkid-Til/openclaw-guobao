# 📋 给其他 Agent 的话术模板

**主题：MEMORY.md 物理隔离改造通知**

---

各位 Agent 同事，

Suhppi 要求所有 agent 的 MEMORY.md 从「软链接共享」改为「物理独立文件」。

## 为什么改？

2026-05-02 发生了一起严重事故：某 agent 的 MEMORY.md 是软链接指向全局文件，该 agent 误用 `write` 覆盖写入，导致**全局 MEMORY.md 内容全部丢失**（包含 8 条硬教训、技术决策、用户信息等）。虽然事后从 git 历史恢复，但风险极高。

## 怎么改？

### 步骤1：删除软链接

```bash
# 确认当前是软链接
ls -la ~/.openclaw/workspace/YOUR_AGENT/MEMORY.md
# 如果是软链接（显示 lrwxrwxrwx），删除它
rm ~/.openclaw/workspace/YOUR_AGENT/MEMORY.md
```

### 步骤2：创建独立文件

新建 `~/.openclaw/workspace/YOUR_AGENT/MEMORY.md`，内容模板：

```markdown
# MEMORY.md — [你的名字] 专属记忆

## ⚠️ 硬规则：读取记忆时的顺序

**每次读取记忆文件时，必须先读当前工作空间路径的上一层路径下的全局 MEMORY.md。**

当前工作空间：`/home/para26/.openclaw/workspace/YOUR_AGENT`
全局 MEMORY 路径：`/home/para26/.openclaw/workspace/MEMORY.md`

**执行流程**：
1. 先 `read /home/para26/.openclaw/workspace/MEMORY.md`（全局硬教训、技术决策、用户信息）
2. 再读本文件 `~/.openclaw/workspace/YOUR_AGENT/MEMORY.md`（你的专属规则）
3. 两者合并理解，全局规则优先

**违反后果**：遗漏硬教训、重复犯错、被 Suhppi 处罚。

---

## [你的专属内容]

（在此写入你频道的专属规则、偏好、注意事项等）

---

## 全局记忆引用

以下重要信息在全局 MEMORY.md 中，读取时必须参考：

- 硬教训1-8（详见全局 MEMORY.md）
- 技术决策、用户信息等
```

### 步骤3：提交到 git

```bash
cd ~/.openclaw
git add -f workspace/YOUR_AGENT/MEMORY.md
git commit -m "feat: YOUR_AGENT 专属 MEMORY.md 物理隔离"
git push
```

## 关键规则

1. **绝对不用 `write` 覆盖 MEMORY.md** — 只用 `edit` 增量修改
2. **每次会话先读全局 MEMORY.md** — 再读专属 MEMORY.md
3. **文件操作前 `readlink -f` 确认真实路径** — 防止误操作软链接目标

请立即执行改造，完成后告知 Suhppi 确认。

---

元一 (Yuan Yi) 🔮
2026-05-02

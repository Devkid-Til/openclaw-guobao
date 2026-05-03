# 嵌入式调试面试指南 — 生成计划

## 需求确认

| 项 | 内容 |
|---|---|
| **主题** | Linux 嵌入式调试与排错 |
| **平台** | RK3588 / 通用 Linux |
| **深度** | 理论 + 工具 + 实战排错 + 面试题 |
| **预估总题量** | 复杂 25~30 题 |

## Part 拆分

| Part | 内容 | 预估行数 | 备注 |
|------|------|---------|------|
| Part 1 | 调试基础理论（printk/动态调试/日志系统） | ~1000 | 必选 |
| Part 2 | 内核调试工具（kgdb/kdump/ftrace/perf/tracepoints） | ~1200 | 必选 |
| Part 3 | 硬件调试（JTAG/SWD/逻辑分析仪/dmesg/GPIO mania） | ~1000 | 必选 |
| Part 4 | 内存调试（kmemleak/slabtrace/KASAN/oom/指针越界） | ~1000 | 必选 |
| Part 5 | 驱动调试（probe 失败/IRQ 丢失/DMA 失败/ioctl 异常） | ~1200 | 必选 |
| Part 6 | Crash 分析与 oops 解读（panic/oops/call trace/objdump） | ~1000 | 必选 |
| Part 7 | 面试题 1~5（调试理论/工具/实战场景） | ~800 | 弹性 |
| Part 8 | 面试题 6~10（源码级/寄存器级追问） | ~800 | 弹性 |

## 题量评估

复杂度：复杂（跨子系统/协议栈深）→ 建议 25~30 题

分组策略：面试题分 2 个 chunk，每 chunk 4~6 题

## 执行约束

- **产出目录**: `workspace-dev/output/`
- **产出文件**: `embedded-debug-part<N>-<description>.md`
- **长任务机制**: spawn dev agent，看门狗自动巡检，不维护监控文件
- **用户中断**: 仙人随时说"停止"→ main kill → 汇报残余产出
- **Git 纪律**: dev 产出不入 git

---

*计划文件位置: `workspace-dev/templates/interview-guide-embedded-debug-plan.md`*

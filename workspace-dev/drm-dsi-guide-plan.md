# Linux 嵌入式 DRM + MIPI DSI 面试指南 — 计划书

## 整体架构（与 Camera 指南对齐）

| Part | 内容 | 预估规模 | 对标 Camera 指南 |
|---|---|---|---|
| **Part 1** | 基础理论 | ~1200 行 | 对应 camera-part1 |
| **Part 2a** | DRM 核心源码走读 | ~1300 行 | 对应 camera-part2a |
| **Part 2b** | RK3588 VOP + MIPI DSI 驱动源码 | ~1600 行 | 对应 camera-part2b |
| **Part 3a** | 面试题库 Q1~Q5（DRM 核心） | ~1200 行 | 对应 camera-part3a |
| **Part 3b** | 面试题库 Q6~Q10（KMS/GEM/VOP） | ~1000 行 | 对应 camera-part3b |
| **Part 3c** | 面试题库 Q11~Q15（MIPI DSI / Panel） | ~1000 行 | 对应 camera-part3c |
| **Part 3d** | 面试题库 Q16~Q20（调试实战） | ~1000 行 | 对应 camera-part3d |
| **Part 4** | RK3588 实战链路（从硬件到应用） | ~1000 行 | 对应 camera-part4 |

**预计总计：~8300 行，8 个 Part**

---

## 详细内容规划

### Part 1：基础理论 — DRM 子系统与 MIPI DSI 概述

**1.1 DRM/KMS 子系统架构**
- DRM 的诞生背景（从 fbdev 到 DRM）
- 核心组件：drm_device / drm_driver / drm_file / drm_mode_config
- KMS 四大对象：CRTC / Encoder / Connector / Plane
- 关系图：`struct drm_crtc` → `struct drm_encoder` → `struct drm_connector`
- GEM：Graphics Execution Manager（显存管理）

**1.2 MIPI DSI 协议**
- DSI vs CSI-2 的差异
- DSI 数据包格式：DCS 命令 vs Generic 命令
- 短包（8-bit）vs 长包（16-bit payload + ECC）
- DSI 工作模式：HS（高速）/ LP（低功耗）
- DSI 物理层：1/2/4 lane，Data Lane 和 Clock Lane
- DSI 时序：HSA / HBP / HACT / HFP（与 MIPI CSI-2 的类比）

**1.3 RK3588 显示架构**
- VOP2 / VOP3 架构（Video Output Processor）
- 显示输出链路：VOP → MIPI DSI / HDMI / eDP / DP
- 显示内存：Frame Buffer → VOP → GEM BO
- RK3588 显示资源：4 个 VOP，多显示输出

**1.4 Display Pipeline 基础**
- DRM Plane：Primary / Overlay / Cursor
- CRTC：扫描输出到哪个 connector
- Encoder：信号转换（RGB→MIPI/HDMI/eDP）
- Connector：物理输出接口
- Bridge：外部转接芯片（如 IT6505、ANX7625）

---

### Part 2a：DRM 核心源码走读

**2.1 drm_drv.c / drm_device**
- `drm_dev_init()` / `drm_dev_register()` — 初始化流程
- `drm_driver` 结构体：.load / .unload / .open / .release
- `drm_file`：用户态每个 fd 对应一个 drm_file

**2.2 drm_mode_config.c**
- `drm_mode_config_init()` — 初始化 KMS 四大对象链表
- `drm_mode_config_cleanup()` — 清理
- 四大对象注册：drm_crtc_init() / drm_encoder_init() / drm_connector_init() / drm_plane_init()

**2.3 drm_atomic.c — Atomic Commit**
- `drm_atomic_state`：原子状态对象
- `drm_atomic_commit()`：完整提交流程
- `drm_atomic_helper_commit()`：辅助提交函数
- CRTC commit：.atomic_check → .atomic_flush → .atomic_enable

**2.4 drm_gem.c — GEM 显存管理**
- `drm_gem_object_init()` — 初始化 GEM BO
- `drm_gem_dumb_create()` — 创建 dumb buffer
- `drm_gem_object_free()` — 释放
- mmap 到用户态：`drm_gem_mmap()`

**2.5 drm_ioctl.c — IOCTL 分发**
- `DRM_IOCTL_MODE_GETRESOURCES` / `DRM_IOCTL_MODE_GETCRTC`
- `DRM_IOCTL_MODE_SETCRTC` / `DRM_IOCTL_MODE_ATOMIC`
- `DRM_IOCTL_GEM_OPEN` / `DRM_IOCTL_GEM_CLOSE`

---

### Part 2b：RK3588 VOP + MIPI DSI 驱动源码

**2b.1 Rockchip VOP 驱动**
- `drivers/gpu/drm/rockchip/rockchip_drm_vop.c`
- `vop_probe()`：设备树解析 → VOP 资源初始化
- `vop_crtc_atomic_check()`：检查显示参数
- `vop_crtc_atomic_flush()`：配置寄存器
- `vop_plane_atomic_update()`：更新 plane 地址

**2b.2 Rockchip DRM 主驱动**
- `drivers/gpu/drm/rockchip/rockchip_drm_drv.c`
- `rockchip_drm_bind()`：绑定 VOP + DSI + HDMI
- `rockchip_drm_register_crtc()`：注册 CRTC
- `rockchip_drm_fbdev_init()`：fbdev 兼容层

**2b.3 DW MIPI DSI Host 驱动**
- `drivers/gpu/drm/rockchip/dw-mipi-dsi.c` / `dw-mipi-dsi-rockchip.c`
- DW MIPI DSI Host Controller 初始化
- `dw_mipi_dsi_probe()`：设备树 → lane 数 → 时钟
- DSI 命令发送：`dw_mipi_dsi_dcs_write_buffer()`
- DSI 视频模式配置：burst mode / non-burst mode

**2b.4 DSI Panel 驱动**
- `drivers/gpu/drm/panel/panel-xxx.c`
- `panel_probe()`：读取设备树 → 初始化序列
- `panel_prepare()`：上电时序（reset → power → init_cmds）
- `panel_enable()`：背光开启
- 初始化命令序列：DCS_SoftReset / DCS_SET_ADDRESS_MODE

**2b.5 Bridge 驱动（可选）**
- `drivers/gpu/drm/bridge/`
- IT6505（MIPI DSI → HDMI）
- ANX7625（MIPI DSI → DP/eDP）
- Bridge 注册：`drm_bridge_add()` → `drm_bridge_attach()`

**2b.6 设备树绑定**
- `vop` 节点：`compatible = "rockchip,rk3588-vop"`
- `dsi` 节点：`compatible = "rockchip,rk3588-dsi"`
- `panel` 节点：`compatible = "xxx,xxx"`
- `ports` / `remote-endpoint`：连接 VOP → DSI → Panel

---

### Part 3a：面试题库 Q1~Q5（DRM 核心）

**Q1. DRM 子系统与 fbdev 的区别是什么？**
- fbdev 的局限性（单缓冲、无原子更新、无显存管理）
- DRM/KMS 的优势（多 plane、atomic commit、GEM 显存管理）

**Q2. KMS 四大对象（CRTC/Encoder/Connector/Plane）的关系是什么？**
- 调用链：`drm_plane` → `drm_crtc` → `drm_encoder` → `drm_connector`
- 每个对象的职责和注册方式

**Q3. DRM Atomic Commit 是什么？**
- 传统 legacy commit vs atomic commit
- `drm_atomic_state` 状态机
- `drm_atomic_helper_commit()` 调用链
- 为什么需要 atomic？（避免画面撕裂）

**Q4. GEM 显存管理机制**
- GEM BO（Buffer Object）
- `drm_gem_dumb_create()` vs `drm_gem_object_create()`
- 用户态如何通过 mmap 访问显存

**Q5. DRM driver 的 probe 流程**
- `drm_dev_init()` → `drm_dev_register()`
- 注册 KMS 组件的顺序
- 如何创建 `/dev/dri/cardX`

---

### Part 3b：面试题库 Q6~Q10（KMS/GEM/VOP）

**Q6. CRTC 的 `.mode_set` vs `.atomic_check/.atomic_flush` 有什么区别？**
- Legacy mode_set 的缺陷
- Atomic 的优势：状态校验 + 事务性提交

**Q7. DRM Plane 的三种类型（Primary/Overlay/Cursor）**
- 各自的作用和限制
- RK3588 VOP 支持多少 plane？
- 如何配置 plane 的 z-order

**Q8. RK3588 VOP 的显示流水线**
- VOP → MIPI DSI / HDMI / eDP / DP
- 多显示输出如何配置
- VOP2 vs VOP3 的差异

**Q9. GEM 显存与 dma-buf 的关系**
- `drm_gem_prime_export()` / `drm_gem_prime_import()`
- dma-buf 跨设备共享机制
- 在 RK3588 中 VOP 如何读取 GEM BO

**Q10. DRM 调试命令速查**
- `modetest`：查询和设置显示参数
- `drm_info` / `libdrm` 工具
- `dmesg | grep drm` 查看驱动日志

---

### Part 3c：面试题库 Q11~Q15（MIPI DSI / Panel）

**Q11. MIPI DSI 与 MIPI CSI-2 的区别**
- 协议层面：DCS 命令 vs CSI-2 短包/长包
- 物理层：DSI 有专用的 Clock Lane
- 应用场景：DSI 用于显示输出，CSI-2 用于摄像头输入

**Q12. DW MIPI DSI Host Controller 的工作原理**
- 初始化流程：`dw_mipi_dsi_probe()`
- DSI 视频模式：Burst / Non-Burst / Non-Burst with sync events
- 如何选择模式？（取决于 panel 支持）

**Q13. DSI Panel 初始化序列**
- 上电时序：reset → power-on → LP 模式发送 init_cmds → HS 视频流
- DCS 命令：`DCS_SOFT_RESET` / `DCS_SET_ADDRESS_MODE` / `DCS_SET_PIXEL_FORMAT`
- 命令发送方式：LP 模式发送 vs 视频流中嵌入

**Q14. DSI Panel 的亮度/背光控制**
- PWM 背光：`pwm_backlight` 驱动
- DCS 命令控制亮度：`DCS_WRITE_DISPLAY_BRIGHTNESS`
- 设备树：`backlight = <&backlight>`

**Q15. MIPI DSI 的 lane 数和带宽计算**
- 公式：lane数 × 数据率 = 带宽需求
- 1080p@60fps RGB888 需要多少 lane？
- DSI 和 D-PHY 的关系

---

### Part 3d：面试题库 Q16~Q20（调试实战）

**Q16. 无 /dev/dri/card0 节点怎么排查？**
- dmesg 看 DRM probe 日志
- 检查设备树：`vop` / `dsi` / `panel` 节点是否存在
- 驱动模块是否编译进内核

**Q17. 有节点但屏幕无显示怎么排查？**
- 检查 DSI lane 数配置
- 检查 panel 初始化序列是否正确
- 检查背光是否开启
- `modetest` 查询 CRTC / connector 状态

**Q18. 画面花屏/撕裂/颜色异常怎么排查？**
- 检查 CRTC 时序：HSA / HBP / HACT / HFP
- 检查 DSI 时钟频率
- 检查 pixel format 是否匹配
- 检查 GEM BO 的 stride 和 format

**Q19. 多显示输出（HDMI + DSI 同时工作）如何配置？**
- RK3588 VOP 资源分配
- `drm_crtc` 与 `drm_connector` 的绑定关系
- 设备树中多 `remote-endpoint` 配置

**Q20. DSI Panel 的休眠/唤醒流程**
- `panel_prepare()` / `panel_unprepare()`
- `panel_enable()` / `panel_disable()`
- 系统休眠时 VOP 和 DSI 的 suspend/resume

---

### Part 4：RK3588 实战链路 — 从硬件到应用

**4.1 硬件确认**
- RK3588 开发板显示接口：MIPI DSI 连接器引脚定义
- DSI Panel 选型（常见型号）
- 硬件接线：DSI 差分对、I2C（触摸）、背光 PWM、Reset GPIO

**4.2 设备树配置**
- 完整 DTS 节点示例
- `&vop` 节点配置
- `&dsi` 节点：lane 数、时钟、video-mode
- `&dsi_panel` 节点：初始化命令序列
- `ports` / `remote-endpoint` 连接关系

**4.3 驱动编译与加载**
- 内核配置：CONFIG_DRM_ROCKCHIP、CONFIG_DRM_PANEL_xxx
- 编译命令
- 模块加载顺序：`rockchipdrm.ko` → `rockchip_vop.ko` → `dw_mipi_dsi.ko` → `panel_xxx.ko`
- dmesg 验证

**4.4 应用层验证**
- `modetest` 工具：查询 CRTC / connector / plane / mode
- `modetest -M rockchip -s 35:1920x1080` 设置输出
- `kmscube`：OpenGL ES 旋转立方体测试
- `weston`：Wayland  compositor 启动测试

**4.5 调试命令速查表**
- `dmesg | grep -i "rockchip\|drm\|dsi\|vop"`
- `cat /sys/kernel/debug/dri/0/state`
- `modetest -M rockchip` 查看所有资源
- 性能监控

**4.6 常见问题与解决**
- 黑屏：probe 失败 / panel 初始化失败 / 背光未开
- 花屏：时钟不匹配 / lane 数错误 / 时序错误
- 分辨率异常：未正确设置 mode / timing 不匹配
- 多屏异常：VOP 资源冲突

---

## 交付方式

与 Camera 指南一致：
- 8 个 Part，每个 ≤1300 行
- 拆分为 dev agent 后台任务，每组 5 题/每 chunk ~8 分钟
- 全部完成后可选择合并为单文件或保持分卷
- 产出放入 `workspace-dev/output/`

仙人评估后确认，我立即开始执行。
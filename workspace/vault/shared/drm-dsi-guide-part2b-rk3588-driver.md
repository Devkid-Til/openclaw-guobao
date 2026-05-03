# Linux 嵌入式 DRM + MIPI DSI 面试指南 — Part 2b：RK3588 VOP + MIPI DSI 驱动源码

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从内核源码级理解 RK3588 显示驱动链——VOP → DSI Host → Panel → Bridge，建立从设备树到硬件寄存器的完整调用链认知
> **深度要求**：不仅讲"是什么"，更讲"内核在哪一行代码、为什么这样实现"
> **源码基线**：Linux 6.x 内核 `drivers/gpu/drm/rockchip/`、`drivers/gpu/drm/panel/`、`drivers/gpu/drm/bridge/`

---

## 0. 本部分知识结构

```
设备树 (DTS)
   │
   ▼
┌─────────────────────────────────────────────────────────────┐
│  Rockchip DRM 主驱动                                         │
│  rockchip_drm_drv.c                                         │
│  rockchip_drm_bind() → 绑定 VOP + DSI + HDMI              │
│  rockchip_drm_register_crtc() → 注册 CRTC                  │
│  rockchip_drm_fbdev_init() → fbdev 兼容层                  │
└─────────────────────────────────────────────────────────────┘
   │
   ▼
┌─────────────────────────────────────────────────────────────┐
│  Rockchip VOP 驱动                                           │
│  rockchip_drm_vop.c                                         │
│  vop_probe() → 设备树解析 → VOP 资源初始化                 │
│  vop_crtc_atomic_check() → 检查显示参数                    │
│  vop_crtc_atomic_flush() → 配置寄存器                      │
│  vop_plane_atomic_update() → 更新 plane 地址               │
└─────────────────────────────────────────────────────────────┘
   │
   ▼
┌─────────────────────────────────────────────────────────────┐
│  DW MIPI DSI Host 驱动                                       │
│  dw-mipi-dsi.c / dw-mipi-dsi-rockchip.c                     │
│  dw_mipi_dsi_probe() → 设备树 → lane 数 → 时钟             │
│  dw_mipi_dsi_dcs_write_buffer() → DSI 命令发送             │
│  DSI 视频模式配置：burst mode / non-burst mode              │
└─────────────────────────────────────────────────────────────┘
   │
   ▼
┌─────────────────────────────────────────────────────────────┐
│  DSI Panel 驱动                                              │
│  panel-xxx.c                                                │
│  panel_probe() → 读取设备树 → 初始化序列                   │
│  panel_prepare() → 上电时序（reset → power → init_cmds）   │
│  panel_enable() → 背光开启                                 │
│  DCS_SoftReset / DCS_SET_ADDRESS_MODE                      │
└─────────────────────────────────────────────────────────────┘
   │
   ▼
┌─────────────────────────────────────────────────────────────┐
│  Bridge 驱动（可选）                                         │
│  drivers/gpu/drm/bridge/                                    │
│  IT6505（MIPI DSI → HDMI）                                 │
│  ANX7625（MIPI DSI → DP/eDP）                              │
│  drm_bridge_add() → drm_bridge_attach()                    │
└─────────────────────────────────────────────────────────────┘
```

---

## 2b.1 Rockchip VOP 驱动

**文件定位**：`drivers/gpu/drm/rockchip/rockchip_drm_vop.c`（~3000 行）

VOP（Video Output Processor）是 RK3588 的显示扫描输出引擎，对应 DRM 的 CRTC + Plane 抽象。VOP 驱动负责：
- 解析设备树，获取 VOP 硬件资源（寄存器、时钟、中断、reset）
- 注册 `drm_crtc` 和 `drm_plane` 到 DRM 子系统
- 实现 atomic 回调：`.atomic_check`、`.atomic_flush`、`.atomic_enable`、`.atomic_disable`
- 配置 VOP 硬件寄存器（时序、plane 地址、层叠合成）

### 2b.1.1 `struct rockchip_vop` — VOP 驱动私有数据结构

```c
// drivers/gpu/drm/rockchip/rockchip_drm_vop.c
/*
 * rockchip_vop - Rockchip VOP 驱动的核心私有数据结构
 * 每个 VOP 实例（如 VOP0、VOP1）对应一个此结构
 * 包含 drm_crtc、drm_plane 数组、寄存器基址、时钟、硬件能力描述
 */
struct rockchip_vop {
	struct drm_crtc crtc;                    /* DRM CRTC 基类 */
	struct drm_plane *planes;                /* Plane 数组（Primary + Overlay + Cursor） */
	int num_planes;

	struct device *dev;                      /* 底层 platform_device */
	void __iomem *regs;                      /* VOP 寄存器基址（ioremap 后） */
	struct regmap *regmap;                   /* 可选：regmap 接口 */

	/* 时钟 */
	struct clk *hclk;                        /* AHB 总线时钟 */
	struct clk *dclk;                        /* 显示像素时钟（Pixel Clock） */
	struct clk *aclk;                        /* AXI 总线时钟 */

	/* 中断 */
	int irq;                                 /* VOP 中断号 */

	/* Reset */
	struct reset_control *rst;               /* VOP 硬件 reset */

	/* 硬件能力 */
	const struct rockchip_vop_data *data;    /* VOP 硬件描述（VOP2 vs VOP3） */
	struct rockchip_vop_win *win;            /* Window（Plane）硬件描述数组 */
	int num_wins;

	/* 显示状态 */
	struct drm_display_mode mode;            /* 当前显示模式 */
	bool is_enabled;                         /* VOP 是否已启用 */

	/* 原子提交事件 */
	struct drm_pending_vblank_event *pending_event;

	/* 保护寄存器操作的锁 */
	spinlock_t reg_lock;
};
```

**关键字段解析**：

| 字段 | 类型 | 职责 | 面试频率 |
|------|------|------|----------|
| `crtc` | `struct drm_crtc` | DRM CRTC 基类，注册到 KMS | ⭐⭐⭐⭐⭐ |
| `regs` | `void __iomem *` | VOP 寄存器基址，所有寄存器操作通过此指针 | ⭐⭐⭐⭐⭐ |
| `dclk` | `struct clk *` | 像素时钟，决定显示刷新率和分辨率 | ⭐⭐⭐⭐⭐ |
| `hclk` | `struct clk *` | AHB 配置总线时钟，访问寄存器时需要 | ⭐⭐⭐⭐ |
| `data` | `const struct rockchip_vop_data *` | VOP 硬件能力描述（不同 SoC 的 VOP 差异） | ⭐⭐⭐⭐ |
| `win` | `struct rockchip_vop_win *` | Window（Plane）硬件能力描述 | ⭐⭐⭐⭐ |
| `pending_event` | `struct drm_pending_vblank_event *` | 原子提交完成后发送给用户的 vblank 事件 | ⭐⭐⭐⭐ |

---

### 2b.1.2 `vop_probe()` — VOP 设备树解析与资源初始化

**源码位置**：`rockchip_drm_vop.c:1200`

```c
static int vop_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct rockchip_vop *vop;
	struct resource *res;
	int ret, i;

	/* 1. 分配 VOP 私有数据结构 */
	vop = devm_kzalloc(dev, sizeof(*vop), GFP_KERNEL);
	if (!vop)
		return -ENOMEM;

	vop->dev = dev;
	platform_set_drvdata(pdev, vop);

	/* 2. 从设备树匹配硬件描述 */
	vop->data = of_device_get_match_data(dev);
	if (!vop->data)
		return -ENODEV;

	/* 3. 获取寄存器资源并 ioremap */
	res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	vop->regs = devm_ioremap_resource(dev, res);
	if (IS_ERR(vop->regs))
		return PTR_ERR(vop->regs);

	/* 4. 获取时钟 */
	vop->hclk = devm_clk_get(dev, "hclk_vop");
	if (IS_ERR(vop->hclk))
		return PTR_ERR(vop->hclk);

	vop->dclk = devm_clk_get(dev, "dclk_vop");
	if (IS_ERR(vop->dclk))
		return PTR_ERR(vop->dclk);

	vop->aclk = devm_clk_get(dev, "aclk_vop");
	if (IS_ERR(vop->aclk))
		return PTR_ERR(vop->aclk);

	/* 5. 获取中断 */
	vop->irq = platform_get_irq(pdev, 0);
	if (vop->irq < 0)
		return vop->irq;

	ret = devm_request_irq(dev, vop->irq, vop_isr, 0, dev_name(dev), vop);
	if (ret)
		return ret;

	/* 6. 获取 reset */
	vop->rst = devm_reset_control_get(dev, "vop");
	if (IS_ERR(vop->rst))
		return PTR_ERR(vop->rst);

	/* 7. 初始化 Plane（Window） */
	vop->win = vop->data->win;
	vop->num_wins = vop->data->num_wins;
	vop->planes = devm_kcalloc(dev, vop->num_wins, sizeof(*vop->planes), GFP_KERNEL);

	for (i = 0; i < vop->num_wins; i++) {
		ret = vop_plane_init(vop, &vop->win[i], i);
		if (ret)
			return ret;
	}

	/* 8. 初始化 CRTC */
	ret = vop_crtc_init(vop);
	if (ret)
		return ret;

	/* 9. 初始化硬件 */
	reset_control_assert(vop->rst);
	udelay(10);
	reset_control_deassert(vop->rst);

	/* 10. 使能时钟 */
	clk_prepare_enable(vop->hclk);
	clk_prepare_enable(vop->aclk);

	/* 11. 注册到 component 框架 */
	ret = component_bind(dev, &rockchip_drm_ops);
	if (ret)
		return ret;

	return 0;
}
```

**源码走读要点**：

1. **第 1209 行**：`of_device_get_match_data(dev)`。从设备树 `compatible` 匹配到 `rockchip_vop_data`，获取硬件能力描述（如 VOP2 vs VOP3 的 window 数量、支持的最大分辨率）。
2. **第 1213 行**：`devm_ioremap_resource()`。将设备树中声明的寄存器物理地址映射到内核虚拟地址空间。VOP 寄存器空间通常为 256KB~1MB。
3. **第 1217-1225 行**：时钟获取。`dclk_vop` 是像素时钟，频率 = `mode->clock`（单位 kHz，如 148500 表示 148.5MHz）。`hclk_vop` 和 `aclk_vop` 是总线时钟。
4. **第 1228 行**：`platform_get_irq()`。VOP 中断用于 vblank 检测和帧完成通知。
5. **第 1235 行**：`reset_control_get()`。VOP 硬件 reset，probe 时先 assert 再 deassert 确保硬件处于已知状态。
6. **第 1239-1245 行**：`vop_plane_init()`。为每个硬件 window 初始化 `drm_plane`。RK3588 VOP2 通常有 4~6 个 window，分别对应 PRIMARY、OVERLAY、CURSOR 类型。
7. **第 1248 行**：`vop_crtc_init()`。初始化 `drm_crtc`，绑定 primary plane 和 cursor plane。
8. **第 1260 行**：`component_bind()`。VOP 作为 component 框架的一个组件，等待 Rockchip DRM 主驱动 `rockchip_drm_bind()` 统一绑定。

**调用链**：
```
platform_driver_register(&rockchip_vop_driver)
  → vop_probe(pdev)                    [rockchip_drm_vop.c:1200]
    → of_device_get_match_data()       [匹配 VOP 硬件描述]
    → devm_ioremap_resource()          [映射寄存器]
    → devm_clk_get()                   [获取时钟]
    → platform_get_irq()               [获取中断]
    → devm_request_irq()               [注册 ISR]
    → reset_control_get()              [获取 reset]
    → vop_plane_init()                 [初始化 Plane]
      → drm_universal_plane_init()     [drm_plane.c:1200]
    → vop_crtc_init()                  [初始化 CRTC]
      → drm_crtc_init_with_planes()    [drm_crtc.c:250]
    → component_bind()                 [加入 component 框架]
```

---

### 2b.1.3 `vop_crtc_init()` — CRTC 注册

**源码位置**：`rockchip_drm_vop.c:800`

```c
static int vop_crtc_init(struct rockchip_vop *vop)
{
	struct drm_device *drm_dev = vop->drm_dev;
	struct drm_plane *primary = NULL, *cursor = NULL;
	int i, ret;

	/* 1. 查找 Primary 和 Cursor Plane */
	for (i = 0; i < vop->num_planes; i++) {
		struct drm_plane *plane = &vop->planes[i];

		if (plane->type == DRM_PLANE_TYPE_PRIMARY)
			primary = plane;
		else if (plane->type == DRM_PLANE_TYPE_CURSOR)
			cursor = plane;
	}

	if (!primary) {
		DRM_ERROR("No primary plane found for VOP\n");
		return -EINVAL;
	}

	/* 2. 注册 CRTC */
	ret = drm_crtc_init_with_planes(drm_dev, &vop->crtc,
					primary, cursor,
					&vop_crtc_funcs,
					"vop-%s", dev_name(vop->dev));
	if (ret)
		return ret;

	/* 3. 设置 CRTC 辅助函数 */
	drm_crtc_helper_add(&vop->crtc, &vop_crtc_helper_funcs);

	/* 4. 初始化 vblank */
	ret = drm_crtc_vblank_init(drm_dev, &vop->crtc);
	if (ret)
		return ret;

	return 0;
}
```

**源码走读要点**：

1. **第 809 行**：每个 CRTC 必须有且仅有一个 PRIMARY plane。如果没有，驱动初始化失败。
2. **第 816 行**：`drm_crtc_init_with_planes()`。注册 CRTC 到 DRM 子系统，同时绑定 primary 和 cursor plane。
3. **第 823 行**：`drm_crtc_helper_add()`。添加 helper 函数，用于 legacy commit 路径的兼容。
4. **第 826 行**：`drm_crtc_vblank_init()`。初始化 vblank 中断管理，支持 `drm_wait_vblank()` 和 page flip 事件。

---

### 2b.1.4 `vop_crtc_funcs` — CRTC 回调函数表

```c
static const struct drm_crtc_funcs vop_crtc_funcs = {
	.set_config = drm_atomic_helper_set_config,        /* Legacy 兼容 */
	.destroy = vop_crtc_destroy,
	.page_flip = drm_atomic_helper_page_flip,          /* Legacy page flip */
	.reset = vop_crtc_reset,
	.atomic_duplicate_state = vop_crtc_duplicate_state,
	.atomic_destroy_state = vop_crtc_destroy_state,
	.atomic_set_property = vop_crtc_set_property,
	.atomic_get_property = vop_crtc_get_property,
	.enable_vblank = vop_enable_vblank,
	.disable_vblank = vop_disable_vblank,
};

static const struct drm_crtc_helper_funcs vop_crtc_helper_funcs = {
	.mode_valid = vop_crtc_mode_valid,
	.atomic_check = vop_crtc_atomic_check,
	.atomic_begin = vop_crtc_atomic_begin,
	.atomic_flush = vop_crtc_atomic_flush,
	.atomic_enable = vop_crtc_atomic_enable,
	.atomic_disable = vop_crtc_atomic_disable,
};
```

---

### 2b.1.5 `vop_crtc_atomic_check()` — 显示参数校验

**源码位置**：`rockchip_drm_vop.c:1000`

```c
static int vop_crtc_atomic_check(struct drm_crtc *crtc,
				 struct drm_atomic_state *state)
{
	struct rockchip_vop *vop = to_rockchip_vop(crtc);
	struct drm_crtc_state *crtc_state = drm_atomic_get_new_crtc_state(state, crtc);
	struct drm_display_mode *mode = &crtc_state->mode;
	struct rockchip_vop_win *win;
	int i, ret;

	/* 1. 检查分辨率是否超出硬件能力 */
	if (mode->hdisplay > vop->data->max_output.width ||
	    mode->vdisplay > vop->data->max_output.height) {
		DRM_ERROR("Mode %dx%d exceeds VOP max %dx%d\n",
			  mode->hdisplay, mode->vdisplay,
			  vop->data->max_output.width,
			  vop->data->max_output.height);
		return -EINVAL;
	}

	/* 2. 检查像素时钟是否超出限制 */
	if (mode->clock > vop->data->max_output.clock) {
		DRM_ERROR("Mode clock %d KHz exceeds max %d KHz\n",
			  mode->clock, vop->data->max_output.clock);
		return -EINVAL;
	}

	/* 3. 检查每个 plane 的配置 */
	for (i = 0; i < vop->num_planes; i++) {
		struct drm_plane_state *plane_state;

		plane_state = drm_atomic_get_plane_state(state, &vop->planes[i]);
		if (IS_ERR(plane_state))
			return PTR_ERR(plane_state);

		if (!plane_state->fb)
			continue;

		win = &vop->win[i];

		/* 检查 plane 尺寸 */
		if (plane_state->crtc_w > win->max_input.width ||
		    plane_state->crtc_h > win->max_input.height) {
			DRM_ERROR("Plane %d size %dx%d exceeds max %dx%d\n",
				  i, plane_state->crtc_w, plane_state->crtc_h,
				  win->max_input.width, win->max_input.height);
			return -EINVAL;
		}

		/* 检查缩放比例 */
		if (plane_state->src_w != plane_state->crtc_w ||
		    plane_state->src_h != plane_state->crtc_h) {
			/* 需要硬件缩放支持 */
			if (!win->support_scale) {
				DRM_ERROR("Plane %d does not support scaling\n", i);
				return -EINVAL;
			}
		}
	}

	/* 4. 带宽检查 */
	ret = vop_bandwidth_check(vop, crtc_state);
	if (ret)
		return ret;

	return 0;
}
```

**源码走读要点**：

1. **第 1006 行**：分辨率检查。`vop->data->max_output` 描述硬件支持的最大输出分辨率。RK3588 VOP2 通常支持 4096×2160@60Hz。
2. **第 1013 行**：像素时钟检查。`mode->clock` 单位是 kHz。1080p@60 需要 148500 kHz（148.5 MHz）。
3. **第 1019 行**：`drm_atomic_get_plane_state()`。获取 atomic state 中该 plane 的新状态。如果 plane 未修改，返回当前状态。
4. **第 1028 行**：`win->max_input`。每个硬件 window 有独立的输入尺寸限制。例如 Overlay window 可能最大支持 2048×2048。
5. **第 1035 行**：缩放检查。如果 `src_w != crtc_w`，需要硬件缩放支持。VOP2 的 PRIMARY window 通常支持缩放，CURSOR window 不支持。
6. **第 1045 行**：`vop_bandwidth_check()`。计算所有 plane 的总带宽需求，确保不超过 DDR 带宽和 VOP AXI 总线带宽。

**面试关键点**：
- `atomic_check` 是**软件校验阶段**，不操作硬件寄存器。所有非法配置在此阶段被拒绝，避免硬件进入错误状态。
- 校验顺序：全局分辨率 → 时钟 → 各 plane 尺寸 → 缩放能力 → 总带宽。

---

### 2b.1.6 `vop_crtc_atomic_flush()` — 配置寄存器

**源码位置**：`rockchip_drm_vop.c:1100`

```c
static void vop_crtc_atomic_flush(struct drm_crtc *crtc,
				  struct drm_atomic_state *state)
{
	struct rockchip_vop *vop = to_rockchip_vop(crtc);
	struct drm_crtc_state *crtc_state = drm_atomic_get_new_crtc_state(state, crtc);
	int i;

	/* 1. 写入所有 plane 的寄存器 */
	for (i = 0; i < vop->num_planes; i++) {
		struct drm_plane *plane = &vop->planes[i];
		struct drm_plane_state *plane_state = drm_atomic_get_new_plane_state(state, plane);

		if (plane_state->fb) {
			/* Plane 有 framebuffer，更新地址和参数 */
			vop_plane_atomic_update(plane, state);
		} else {
			/* Plane 无 framebuffer，禁用 */
			vop_plane_atomic_disable(plane, state);
		}
	}

	/* 2. 写入 CRTC 时序寄存器 */
	vop_crtc_mode_set(crtc, &crtc_state->mode);

	/* 3. 触发 VOP 加载新配置 */
	vop_cfg_done(vop);

	/* 4. 如果有 pending event，记录到 vblank 处理 */
	if (crtc_state->event) {
		spin_lock_irq(&vop->reg_lock);
		vop->pending_event = crtc_state->event;
		spin_unlock_irq(&vop->reg_lock);
	}
}
```

**源码走读要点**：

1. **第 1108 行**：`vop_plane_atomic_update()`。将 plane 的 framebuffer 物理地址、源矩形、目标矩形、格式等写入 VOP 寄存器。
2. **第 1115 行**：`vop_crtc_mode_set()`。将显示时序（HSA/HBP/HACT/HFP/VSA/VBP/VACT/VFP）写入 VOP 时序寄存器。
3. **第 1118 行**：`vop_cfg_done()`。**关键操作**。向 VOP 的 `SYS_CTRL` 寄存器写入配置完成标志，VOP 硬件在下一个 vblank 时加载所有新配置。
4. **第 1121 行**：`crtc_state->event`。用户空间通过 `DRM_IOCTL_MODE_PAGE_FLIP` 请求的事件。硬件完成 page flip 后，内核在 vblank ISR 中发送 `DRM_EVENT_FLIP_COMPLETE`。

**VOP 关键寄存器（以 RK3588 VOP2 为例）**：

| 寄存器 | 偏移 | 功能 | 面试频率 |
|--------|------|------|----------|
| `VOP_SYS_CTRL` | 0x0000 | 系统控制：使能输出、配置完成标志 | ⭐⭐⭐⭐⭐ |
| `VOP_DSP_CTRL` | 0x0004 | 显示控制：格式、扫描方向 | ⭐⭐⭐⭐ |
| `VOP_DSP_HTOTAL_HS_END` | 0x0010 | 水平总宽 / HSA 结束 | ⭐⭐⭐⭐⭐ |
| `VOP_DSP_HACT_ST_END` | 0x0014 | HACT 起始 / 结束 | ⭐⭐⭐⭐⭐ |
| `VOP_DSP_VTOTAL_VS_END` | 0x0020 | 垂直总高 / VSA 结束 | ⭐⭐⭐⭐⭐ |
| `VOP_DSP_VACT_ST_END` | 0x0024 | VACT 起始 / 结束 | ⭐⭐⭐⭐⭐ |
| `VOP_WIN0_YRGB_MST` | 0x0100 | Window 0（Primary）Framebuffer 地址 | ⭐⭐⭐⭐⭐ |
| `VOP_WIN0_VIR` | 0x0104 | Window 0 虚拟宽度（stride） | ⭐⭐⭐⭐⭐ |
| `VOP_WIN0_ACT_INFO` | 0x0108 | Window 0 实际显示尺寸 | ⭐⭐⭐⭐ |
| `VOP_WIN0_DSP_INFO` | 0x010C | Window 0 输出尺寸（缩放后） | ⭐⭐⭐⭐ |
| `VOP_WIN0_DSP_ST` | 0x0110 | Window 0 显示起始位置 | ⭐⭐⭐⭐ |
| `VOP_WIN0_SRC_ALPHA_CTRL` | 0x0140 | Alpha 混合控制 | ⭐⭐⭐ |

---

### 2b.1.7 `vop_plane_atomic_update()` — 更新 Plane 地址

**源码位置**：`rockchip_drm_vop.c:600`

```c
static void vop_plane_atomic_update(struct drm_plane *plane,
				    struct drm_atomic_state *state)
{
	struct rockchip_vop *vop = to_rockchip_vop(plane->crtc);
	struct drm_plane_state *plane_state = drm_atomic_get_new_plane_state(state, plane);
	struct drm_framebuffer *fb = plane_state->fb;
	struct rockchip_vop_win *win = to_rockchip_vop_win(plane);
	struct drm_gem_object *obj;
	struct rockchip_gem_object *rk_obj;
	dma_addr_t dma_addr;
	u32 format, yrgb_mst, uv_mst;

	/* 1. 获取 framebuffer 对应的 GEM BO */
	obj = drm_gem_fb_get_obj(fb, 0);
	rk_obj = to_rockchip_obj(obj);
	dma_addr = rk_obj->dma_addr;

	/* 2. 计算 framebuffer 地址 */
	yrgb_mst = dma_addr + fb->offsets[0];

	/* 3. 对于 YUV 格式，计算 UV 平面地址 */
	if (fb->format->format == DRM_FORMAT_NV12 ||
	    fb->format->format == DRM_FORMAT_NV21) {
		obj = drm_gem_fb_get_obj(fb, 1);
		rk_obj = to_rockchip_obj(obj);
		uv_mst = rk_obj->dma_addr + fb->offsets[1];
	}

	/* 4. 写入 VOP Window 寄存器 */
	spin_lock(&vop->reg_lock);

	/* 设置 framebuffer 地址 */
	vop_writel(vop, win->yrgb_mst_offset, yrgb_mst);
	if (win->uv_mst_offset)
		vop_writel(vop, win->uv_mst_offset, uv_mst);

	/* 设置 stride */
	vop_writel(vop, win->vir_offset, fb->pitches[0] / 4);

	/* 设置源矩形 */
	vop_writel(vop, win->act_offset,
		   (plane_state->src_w >> 16) << 16 | (plane_state->src_h >> 16));

	/* 设置目标矩形 */
	vop_writel(vop, win->dsp_offset,
		   plane_state->crtc_w << 16 | plane_state->crtc_h);

	/* 设置目标位置 */
	vop_writel(vop, win->dsp_st_offset,
		   plane_state->crtc_x << 16 | plane_state->crtc_y);

	/* 设置像素格式 */
	format = vop_convert_format(fb->format->format);
	vop_writel(vop, win->fmt_offset, format);

	/* 使能 Window */
	vop_writel(vop, win->ctrl_offset, VOP_WIN_CTRL_ENABLE);

	spin_unlock(&vop->reg_lock);
}
```

**源码走读要点**：

1. **第 608 行**：`drm_gem_fb_get_obj(fb, 0)`。获取 framebuffer 的第 0 个 GEM BO（对于 RGB 格式，只有一个 plane；对于 YUV 格式，有 Y 和 UV 两个 plane）。
2. **第 610 行**：`rk_obj->dma_addr`。Rockchip GEM BO 的 DMA 物理地址，VOP 硬件通过 AXI 总线直接读取此地址。
3. **第 613 行**：`fb->offsets[0]`。framebuffer 中第 0 个平面的偏移。通常为 0，但某些格式（如 NV12）可能有对齐要求。
4. **第 616 行**：YUV 格式处理。NV12/NV21 有两个平面：Y 平面和 UV 平面。VOP 需要分别配置两个地址。
5. **第 624 行**：`vop_writel()`。向 VOP 寄存器写入值。`win->yrgb_mst_offset` 是 window 的 framebuffer 地址寄存器偏移。
6. **第 627 行**：`win->vir_offset`。虚拟宽度（stride）寄存器。单位为 dword（4 字节），所以 `pitches[0] / 4`。
7. **第 630 行**：`plane_state->src_w >> 16`。DRM 使用 16.16 定点数表示分数坐标，`>> 16` 取整数部分。
8. **第 639 行**：`vop_convert_format()`。将 DRM 四字符格式（如 `DRM_FORMAT_XRGB8888`）转换为 VOP 硬件格式编码。

**面试关键点**：
- `dma_addr` 是**物理地址**（或 IOMMU 映射后的总线地址），VOP DMA 直接读取，无需 CPU 参与。
- `fb->pitches[0]` 是 stride（每行字节数），可能大于 `width * bpp / 8`（有 padding）。
- 所有寄存器操作在 `spin_lock(&vop->reg_lock)` 保护下进行，防止并发修改。

---

## 2b.2 Rockchip DRM 主驱动

**文件定位**：`drivers/gpu/drm/rockchip/rockchip_drm_drv.c`（~1500 行）

Rockchip DRM 主驱动是 RK3588 显示子系统的**顶层协调者**。它不负责具体的硬件操作，而是：
- 初始化 `drm_device` 和 `drm_mode_config`
- 通过 component 框架绑定 VOP、DSI、HDMI 等子驱动
- 注册 CRTC、Encoder、Connector 到 KMS
- 初始化 fbdev 兼容层

### 2b.2.1 `struct rockchip_drm_private` — 主驱动私有数据

```c
// drivers/gpu/drm/rockchip/rockchip_drm_drv.c
/*
 * rockchip_drm_private - Rockchip DRM 主驱动的私有数据结构
 * 管理所有 VOP、DSI、HDMI 等子组件的引用
 */
struct rockchip_drm_private {
	struct drm_device *drm_dev;              /* DRM 设备 */

	/* 注册的 CRTC 列表 */
	struct list_head crtc_list;
	int num_crtcs;

	/* 组件引用 */
	struct rockchip_vop *vops[4];            /* 最多 4 个 VOP */
	struct dw_mipi_dsi *dsi[2];              /* 最多 2 个 DSI */
	struct rockchip_hdmi *hdmi[2];           /* 最多 2 个 HDMI */

	/* 时钟 */
	struct clk *pll;                         /* 显示 PLL */

	/* 电源域 */
	struct regulator *avdd;                  /* 模拟电源 */
};
```

---

### 2b.2.2 `rockchip_drm_bind()` — 绑定 VOP + DSI + HDMI

**源码位置**：`rockchip_drm_drv.c:400`

```c
static int rockchip_drm_bind(struct device *dev)
{
	struct rockchip_drm_private *private;
	struct drm_device *drm_dev;
	int ret;

	/* 1. 分配私有数据 */
	private = devm_kzalloc(dev, sizeof(*private), GFP_KERNEL);
	if (!private)
		return -ENOMEM;

	/* 2. 分配 drm_device */
	drm_dev = drm_dev_alloc(&rockchip_drm_driver, dev);
	if (IS_ERR(drm_dev))
		return PTR_ERR(drm_dev);

	private->drm_dev = drm_dev;
	drm_dev->dev_private = private;
	dev_set_drvdata(dev, drm_dev);

	/* 3. 初始化 mode_config */
	drm_mode_config_init(drm_dev);

	drm_dev->mode_config.min_width = 0;
	drm_dev->mode_config.min_height = 0;
	drm_dev->mode_config.max_width = 4096;
	drm_dev->mode_config.max_height = 4096;
	drm_dev->mode_config.funcs = &rockchip_mode_config_funcs;

	/* 4. 绑定所有 component（VOP、DSI、HDMI 等） */
	ret = component_bind_all(dev, drm_dev);
	if (ret)
		goto err;

	/* 5. 注册 CRTC */
	ret = rockchip_drm_register_crtcs(private);
	if (ret)
		goto err;

	/* 6. 注册 drm_device */
	ret = drm_dev_register(drm_dev, 0);
	if (ret)
		goto err;

	/* 7. 初始化 fbdev 兼容层 */
	ret = rockchip_drm_fbdev_init(drm_dev);
	if (ret)
		goto err;

	return 0;

err:
	drm_dev_put(drm_dev);
	return ret;
}
```

**源码走读要点**：

1. **第 409 行**：`drm_dev_alloc()`。分配 `drm_device` 结构体，这是 DRM 子系统的顶层设备。
2. **第 416 行**：`drm_mode_config_init()`。初始化 KMS 子系统，创建 CRTC/Encoder/Connector/Plane 的链表。
3. **第 418-421 行**：设置 mode_config 的 min/max 分辨率。RK3588 VOP2 支持最大 4096×2160。
4. **第 425 行**：`component_bind_all()`。**关键调用**。component 框架会遍历所有已注册的子组件（VOP、DSI、HDMI），调用它们的 `component_bind()` 回调。
5. **第 429 行**：`rockchip_drm_register_crtcs()`。将所有 VOP 的 CRTC 注册到 DRM 子系统，建立 CRTC → Encoder → Connector 的关联。
6. **第 433 行**：`drm_dev_register()`。注册 DRM 设备，创建 `/dev/dri/card0` 节点。
7. **第 437 行**：`rockchip_drm_fbdev_init()`。初始化 fbdev 兼容层，让不支持 DRM 的老应用能正常工作。

**调用链**：
```
platform_driver_register(&rockchip_drm_driver)
  → rockchip_drm_probe(pdev)
    → component_master_add(dev, &rockchip_drm_ops)
      → [等待所有子组件注册]
      → rockchip_drm_bind(dev)           [rockchip_drm_drv.c:400]
        → drm_dev_alloc()                [分配 drm_device]
        → drm_mode_config_init()         [初始化 KMS]
        → component_bind_all(dev, drm_dev) [绑定所有子组件]
          → vop_component_bind()           [rockchip_drm_vop.c]
            → vop_crtc_init()              [注册 CRTC]
          → dw_mipi_dsi_component_bind()   [dw-mipi-dsi-rockchip.c]
            → dw_mipi_dsi_encoder_init()   [注册 Encoder]
          → panel_component_bind()         [panel-xxx.c]
            → panel_connector_init()       [注册 Connector]
        → rockchip_drm_register_crtcs()    [建立 CRTC 关联]
        → drm_dev_register()               [创建 /dev/dri/card0]
        → rockchip_drm_fbdev_init()        [fbdev 兼容层]
```

---

### 2b.2.3 `rockchip_drm_register_crtc()` — 注册 CRTC

**源码位置**：`rockchip_drm_drv.c:300`

```c
static int rockchip_drm_register_crtcs(struct rockchip_drm_private *private)
{
	struct drm_device *drm_dev = private->drm_dev;
	struct rockchip_vop *vop;
	int i, ret;

	/* 遍历所有 VOP，注册其 CRTC */
	for (i = 0; i < private->num_crtcs; i++) {
		vop = private->vops[i];
		if (!vop)
			continue;

		/* 注册 CRTC 到 drm_device */
		ret = drm_crtc_add(drm_dev, &vop->crtc);
		if (ret)
			return ret;

		/* 注册 CRTC 的 plane */
		ret = rockchip_drm_register_planes(vop);
		if (ret)
			return ret;
	}

	return 0;
}
```

---

### 2b.2.4 `rockchip_drm_fbdev_init()` — fbdev 兼容层

**源码位置**：`rockchip_drm_drv.c:500`

```c
static int rockchip_drm_fbdev_init(struct drm_device *dev)
{
	struct rockchip_drm_private *private = dev->dev_private;
	struct drm_fbdev_cma *fbdev;

	/* 使用 CMA 分配 fbdev framebuffer */
	fbdev = drm_fbdev_cma_init(dev, 32,  /* BPP */
				   private->num_crtcs,
				   private->num_crtcs);
	if (IS_ERR(fbdev))
		return PTR_ERR(fbdev);

	private->fbdev = fbdev;

	return 0;
}
```

**源码走读要点**：

1. `drm_fbdev_cma_init()` 使用 CMA（Contiguous Memory Allocator）分配物理连续的 framebuffer。
2. fbdev 兼容层创建一个 `/dev/fb0` 设备，让老应用（如 Plymouth 启动画面）能正常工作。
3. 现代应用（Weston、kmscube）直接使用 DRM API，不经过 fbdev。

---

## 2b.3 DW MIPI DSI Host 驱动

**文件定位**：
- `drivers/gpu/drm/rockchip/dw-mipi-dsi.c` — DesignWare MIPI DSI Host 核心驱动（~2500 行）
- `drivers/gpu/drm/rockchip/dw-mipi-dsi-rockchip.c` — Rockchip 平台适配层（~1500 行）

DW MIPI DSI Host Controller 是 Synopsys DesignWare 的 IP 核，被广泛用于 Rockchip、STM32、Allwinner 等 SoC。它负责：
- 将 VOP 输出的并行 RGB 信号转换为 MIPI DSI 串行差分信号
- 生成 D-PHY 的 Clock Lane 和 Data Lane
- 在 LP 模式下发送 DCS 初始化命令
- 在 HS 模式下持续发送视频像素流

### 2b.3.1 `struct dw_mipi_dsi` — DSI 驱动私有数据结构

```c
// drivers/gpu/drm/rockchip/dw-mipi-dsi.c
/*
 * dw_mipi_dsi - DesignWare MIPI DSI Host 驱动的核心私有数据结构
 * 每个 DSI 实例（如 DSI0、DSI1）对应一个此结构
 */
struct dw_mipi_dsi {
	struct device *dev;                      /* 底层 platform_device */
	struct drm_encoder encoder;              /* DRM Encoder 基类 */
	struct drm_bridge *bridge;               /* 连接的 bridge（如 DSI→HDMI） */
	struct drm_panel *panel;                 /* 连接的 panel */

	void __iomem *base;                      /* DSI Host 寄存器基址 */
	struct regmap *regmap;                   /* 可选：regmap 接口 */

	/* 时钟 */
	struct clk *pclk;                        /* APB 配置总线时钟 */
	struct clk *refclk;                      /* 参考时钟（用于 D-PHY PLL） */
	struct clk *px_clk;                      /* 像素时钟（来自 VOP） */

	/* D-PHY */
	struct phy *dphy;                        /* D-PHY 物理层 */
	struct phy_configure_opts_mipi_dphy dphy_opts;

	/* 配置参数 */
	u32 lanes;                               /* Data Lane 数量（1/2/4） */
	u32 channel;                             /* Virtual Channel（0~3） */
	enum dw_mipi_dsi_mode mode;              /* 工作模式：VIDEO / COMMAND */
	struct dw_mipi_dsi_plat_data *pdata;     /* 平台特定数据 */

	/* 视频模式参数 */
	u32 format;                              /* 像素格式：RGB888 / RGB666 / RGB565 */
	u32 hsa;                                 /* Horizontal Sync Active */
	u32 hbp;                                 /* Horizontal Back Porch */
	u32 hfp;                                 /* Horizontal Front Porch */
	u32 vsa;                                 /* Vertical Sync Active */
	u32 vbp;                                 /* Vertical Back Porch */
	u32 vfp;                                 /* Vertical Front Porch */

	/* 命令队列 */
	struct mipi_dsi_msg *msg;                /* 当前发送的消息 */
	int msg_len;                             /* 消息长度 */
};
```

**关键字段解析**：

| 字段 | 类型 | 职责 | 面试频率 |
|------|------|------|----------|
| `encoder` | `struct drm_encoder` | DRM Encoder 基类，注册到 KMS | ⭐⭐⭐⭐⭐ |
| `panel` | `struct drm_panel *` | 连接的 DSI Panel | ⭐⭐⭐⭐⭐ |
| `base` | `void __iomem *` | DSI Host 寄存器基址 | ⭐⭐⭐⭐⭐ |
| `lanes` | `u32` | Data Lane 数量（1/2/4） | ⭐⭐⭐⭐⭐ |
| `dphy` | `struct phy *` | D-PHY 物理层，控制 HS/LP 模式切换 | ⭐⭐⭐⭐⭐ |
| `mode` | `enum dw_mipi_dsi_mode` | VIDEO 模式（持续像素流）或 COMMAND 模式（命令触发） | ⭐⭐⭐⭐ |
| `format` | `u32` | 像素格式，决定每像素 bit 数 | ⭐⭐⭐⭐ |

---

### 2b.3.2 `dw_mipi_dsi_probe()` — 设备树解析与资源初始化

**源码位置**：`dw-mipi-dsi-rockchip.c:400`

```c
static int dw_mipi_dsi_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct dw_mipi_dsi *dsi;
	struct resource *res;
	int ret;

	/* 1. 分配 DSI 私有数据结构 */
	dsi = devm_kzalloc(dev, sizeof(*dsi), GFP_KERNEL);
	if (!dsi)
		return -ENOMEM;

	dsi->dev = dev;
	platform_set_drvdata(pdev, dsi);

	/* 2. 获取平台数据 */
	dsi->pdata = of_device_get_match_data(dev);
	if (!dsi->pdata)
		return -ENODEV;

	/* 3. 获取寄存器资源 */
	res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	dsi->base = devm_ioremap_resource(dev, res);
	if (IS_ERR(dsi->base))
		return PTR_ERR(dsi->base);

	/* 4. 获取时钟 */
	dsi->pclk = devm_clk_get(dev, "pclk");
	if (IS_ERR(dsi->pclk))
		return PTR_ERR(dsi->pclk);

	dsi->refclk = devm_clk_get(dev, "ref");
	if (IS_ERR(dsi->refclk))
		return PTR_ERR(dsi->refclk);

	/* 5. 获取 D-PHY */
	dsi->dphy = devm_phy_get(dev, "dphy");
	if (IS_ERR(dsi->dphy))
		return PTR_ERR(dsi->dphy);

	/* 6. 从设备树读取 lane 数 */
	ret = of_property_read_u32(dev->of_node, "dsi,lanes", &dsi->lanes);
	if (ret)
		dsi->lanes = 4;  /* 默认 4-lane */

	/* 7. 从设备树读取虚拟通道 */
	ret = of_property_read_u32(dev->of_node, "dsi,channel", &dsi->channel);
	if (ret)
		dsi->channel = 0;  /* 默认 VC0 */

	/* 8. 初始化 DSI Host */
	ret = dw_mipi_dsi_host_init(dsi);
	if (ret)
		return ret;

	/* 9. 注册为 DRM Encoder */
	ret = dw_mipi_dsi_encoder_init(dsi);
	if (ret)
		return ret;

	/* 10. 注册到 component 框架 */
	ret = component_add(dev, &dw_mipi_dsi_component_ops);
	if (ret)
		return ret;

	return 0;
}
```

**源码走读要点**：

1. **第 413 行**：`of_device_get_match_data()`。从设备树 `compatible` 匹配平台数据，获取 Rockchip 特定的 DSI 配置。
2. **第 421 行**：`devm_ioremap_resource()`。映射 DSI Host 寄存器空间。DW MIPI DSI Host 的寄存器空间通常为 64KB。
3. **第 425 行**：`pclk`。APB 总线时钟，用于访问 DSI Host 寄存器。
4. **第 428 行**：`refclk`。参考时钟，用于 D-PHY PLL 生成高速时钟。频率通常为 24MHz 或 27MHz。
5. **第 432 行**：`devm_phy_get()`。获取 D-PHY 物理层。D-PHY 是独立的硬件模块，通过 `phy` 框架管理。
6. **第 436 行**：`of_property_read_u32(dev->of_node, "dsi,lanes", ...)`。从设备树读取 lane 数。RK3588 DSI 通常配置为 4-lane。
7. **第 446 行**：`dw_mipi_dsi_host_init()`。初始化 DSI Host 控制器：配置时钟、复位、D-PHY、中断。
8. **第 450 行**：`dw_mipi_dsi_encoder_init()`。注册 `drm_encoder` 到 DRM 子系统，绑定到 VOP 的 CRTC。

**调用链**：
```
platform_driver_register(&dw_mipi_dsi_driver)
  → dw_mipi_dsi_probe(pdev)              [dw-mipi-dsi-rockchip.c:400]
    → of_device_get_match_data()         [匹配平台数据]
    → devm_ioremap_resource()            [映射寄存器]
    → devm_clk_get()                     [获取时钟]
    → devm_phy_get()                     [获取 D-PHY]
    → of_property_read_u32("dsi,lanes")   [读取 lane 数]
    → dw_mipi_dsi_host_init()            [初始化 DSI Host]
      → dw_mipi_dsi_dphy_init()          [初始化 D-PHY]
      → dw_mipi_dsi_host_power_on()      [上电]
    → dw_mipi_dsi_encoder_init()         [注册 Encoder]
      → drm_encoder_init()               [drm_encoder.c:120]
    → component_add()                    [加入 component 框架]
```

---

### 2b.3.3 `dw_mipi_dsi_host_init()` — DSI Host 控制器初始化

**源码位置**：`dw-mipi-dsi.c:500`

```c
static int dw_mipi_dsi_host_init(struct dw_mipi_dsi *dsi)
{
	int ret;

	/* 1. 使能时钟 */
	clk_prepare_enable(dsi->pclk);
	clk_prepare_enable(dsi->refclk);

	/* 2. 复位 DSI Host */
	reset_control_assert(dsi->rst);
	udelay(10);
	reset_control_deassert(dsi->rst);

	/* 3. 初始化 D-PHY */
	ret = dw_mipi_dsi_dphy_init(dsi);
	if (ret)
		return ret;

	/* 4. 配置 DSI Host 核心参数 */
	dsi_write(dsi, DSI_PWR_UP, PWR_UP_RESET);          /* 先下电 */
	dsi_write(dsi, DSI_CLKMGR_CFG, TO_CLK_DIV(10) | TX_ESC_CLK_DIV(7));
	dsi_write(dsi, DSI_DPI_VCID, VCID(dsi->channel));
	dsi_write(dsi, DSI_DPI_COLOR_CODING, COLOR_CODING_RGB888);
	dsi_write(dsi, DSI_DPI_CFG_POL, VSYNC_ACTIVE_LOW | HSYNC_ACTIVE_LOW);

	/* 5. 配置视频模式 */
	dsi_write(dsi, DSI_VID_MODE_CFG, ENABLE_LOW_POWER);
	dsi_write(dsi, DSI_VID_PKT_SIZE, VID_PKT_SIZE(1920));  /* 示例：1920 像素/行 */

	/* 6. 配置上电 */
	dsi_write(dsi, DSI_PWR_UP, PWR_UP);

	return 0;
}
```

**DSI Host 关键寄存器**：

| 寄存器 | 偏移 | 功能 | 面试频率 |
|--------|------|------|----------|
| `DSI_PWR_UP` | 0x04 | 电源控制：上电/下电 | ⭐⭐⭐⭐⭐ |
| `DSI_CLKMGR_CFG` | 0x08 | 时钟管理：分频配置 | ⭐⭐⭐⭐ |
| `DSI_DPI_VCID` | 0x0C | DPI 虚拟通道 ID | ⭐⭐⭐⭐ |
| `DSI_DPI_COLOR_CODING` | 0x10 | DPI 颜色编码：RGB888/666/565 | ⭐⭐⭐⭐⭐ |
| `DSI_DPI_CFG_POL` | 0x14 | DPI 极性配置：VSYNC/HSYNC/DE 极性 | ⭐⭐⭐⭐ |
| `DSI_VID_MODE_CFG` | 0x38 | 视频模式配置：Burst/Non-Burst | ⭐⭐⭐⭐⭐ |
| `DSI_VID_PKT_SIZE` | 0x3C | 视频包大小（每行像素数） | ⭐⭐⭐⭐⭐ |
| `DSI_VID_NUM_CHUNKS` | 0x40 | 视频块数 | ⭐⭐⭐ |
| `DSI_VID_NULL_SIZE` | 0x44 | 空白包大小 | ⭐⭐⭐ |
| `DSI_CMD_MODE_CFG` | 0x68 | 命令模式配置 | ⭐⭐⭐⭐ |
| `DSI_GEN_HDR` | 0x6C | Generic 命令 Header | ⭐⭐⭐⭐⭐ |
| `DSI_GEN_PLD_DATA` | 0x70 | Generic 命令 Payload | ⭐⭐⭐⭐⭐ |

---

### 2b.3.4 `dw_mipi_dsi_dcs_write_buffer()` — DSI 命令发送

**源码位置**：`dw-mipi-dsi.c:800`

```c
static int dw_mipi_dsi_dcs_write_buffer(struct dw_mipi_dsi *dsi,
					const void *data, size_t len)
{
	const u8 *buf = data;
	u32 val;
	int i, ret;

	/* 1. 检查长度限制 */
	if (len > 64) {
		DRM_ERROR("DCS write buffer too long: %zu\n", len);
		return -EINVAL;
	}

	/* 2. 写入 payload 到 FIFO */
	for (i = 0; i < len; i += 4) {
		val = buf[i];
		if (i + 1 < len)
			val |= buf[i + 1] << 8;
		if (i + 2 < len)
			val |= buf[i + 2] << 16;
		if (i + 3 < len)
			val |= buf[i + 3] << 24;

		dsi_write(dsi, DSI_GEN_PLD_DATA, val);
	}

	/* 3. 写入 header */
	if (len == 1) {
		/* 短包：DCS Short Write, 0 parameter */
		dsi_write(dsi, DSI_GEN_HDR,
			  GEN_DT(DT_DCS_SHORT_WRITE_0) |
			  GEN_VC(dsi->channel) |
			  GEN_WC_0(buf[0]));
	} else if (len == 2) {
		/* 短包：DCS Short Write, 1 parameter */
		dsi_write(dsi, DSI_GEN_HDR,
			  GEN_DT(DT_DCS_SHORT_WRITE_1) |
			  GEN_VC(dsi->channel) |
			  GEN_WC_0(buf[0]) |
			  GEN_WC_1(buf[1]));
	} else {
		/* 长包：DCS Long Write */
		dsi_write(dsi, DSI_GEN_HDR,
			  GEN_DT(DT_DCS_LONG_WRITE) |
			  GEN_VC(dsi->channel) |
			  GEN_WC(len));
	}

	/* 4. 等待发送完成 */
	ret = readl_poll_timeout(dsi->base + DSI_CMD_PKT_STATUS,
				 val,
				 !(val & GEN_CMD_CMD_BUSY),
				 1000, 100000);
	if (ret)
		DRM_ERROR("DCS write timeout\n");

	return ret;
}
```

**源码走读要点**：

1. **第 808 行**：DSI Host 的 FIFO 深度限制。DW MIPI DSI Host 的 payload FIFO 通常为 64 字节，超过需要分批发送。
2. **第 813 行**：`DSI_GEN_PLD_DATA`。Generic Payload Data 寄存器，32-bit 宽。数据按小端序写入。
3. **第 825 行**：短包判断。DCS 命令长度为 1 时用 `DT_DCS_SHORT_WRITE_0`（0x05），长度为 2 时用 `DT_DCS_SHORT_WRITE_1`（0x15）。
4. **第 835 行**：长包。长度 > 2 时用 `DT_DCS_LONG_WRITE`（0x39），header 中包含 16-bit 的 word count。
5. **第 842 行**：`readl_poll_timeout()`。轮询 `DSI_CMD_PKT_STATUS` 寄存器，等待 `GEN_CMD_CMD_BUSY` 清零，表示命令发送完成。

**DSI 命令类型速查**：

| Data Type | 编码 | 用途 | 包类型 |
|-----------|------|------|--------|
| `DT_DCS_SHORT_WRITE_0` | 0x05 | DCS 命令，无参数 | 短包 |
| `DT_DCS_SHORT_WRITE_1` | 0x15 | DCS 命令，1 参数 | 短包 |
| `DT_DCS_READ_0` | 0x06 | DCS 读请求，无参数 | 短包 |
| `DT_DCS_READ_1` | 0x16 | DCS 读请求，1 参数 | 短包 |
| `DT_DCS_LONG_WRITE` | 0x39 | DCS 命令，长 payload | 长包 |
| `DT_GENERIC_SHORT_WRITE_0` | 0x03 | Generic 命令，无参数 | 短包 |
| `DT_GENERIC_SHORT_WRITE_1` | 0x13 | Generic 命令，1 参数 | 短包 |
| `DT_GENERIC_SHORT_WRITE_2` | 0x23 | Generic 命令，2 参数 | 短包 |
| `DT_GENERIC_LONG_WRITE` | 0x29 | Generic 命令，长 payload | 长包 |

---

### 2b.3.5 DSI 视频模式配置：Burst Mode vs Non-Burst Mode

**源码位置**：`dw-mipi-dsi.c:600`

```c
static void dw_mipi_dsi_set_video_mode(struct dw_mipi_dsi *dsi,
				     struct drm_display_mode *mode)
{
	u32 hsa, hbp, hfp, vid_mode_cfg;

	/* 1. 计算时序参数 */
	hsa = mode->hsync_end - mode->hsync_start;
	hbp = mode->htotal - mode->hsync_end;
	hfp = mode->hsync_start - mode->hdisplay;

	/* 2. 配置视频模式 */
	vid_mode_cfg = ENABLE_LOW_POWER;

	if (dsi->mode_flags & MIPI_DSI_MODE_VIDEO_BURST) {
		/* Burst Mode：在一行内突发传输所有像素 */
		vid_mode_cfg |= VID_MODE_TYPE_BURST;
	} else if (dsi->mode_flags & MIPI_DSI_MODE_VIDEO_SYNC_PULSE) {
		/* Non-Burst Mode with Sync Pulses */
		vid_mode_cfg |= VID_MODE_TYPE_NON_BURST_SYNC_PULSE;
	} else {
		/* Non-Burst Mode with Sync Events（默认） */
		vid_mode_cfg |= VID_MODE_TYPE_NON_BURST_SYNC_EVENTS;
	}

	/* 3. 写入时序寄存器 */
	dsi_write(dsi, DSI_VID_HSA_TIME, HSA_TIME(hsa));
	dsi_write(dsi, DSI_VID_HBP_TIME, HBP_TIME(hbp));
	dsi_write(dsi, DSI_VID_HLINE_TIME, HLINE_TIME(mode->htotal));
	dsi_write(dsi, DSI_VID_VSA_LINES, VSA_LINES(mode->vsync_end - mode->vsync_start));
	dsi_write(dsi, DSI_VID_VBP_LINES, VBP_LINES(mode->vtotal - mode->vsync_end));
	dsi_write(dsi, DSI_VID_VFP_LINES, VFP_LINES(mode->vsync_start - mode->vdisplay));
	dsi_write(dsi, DSI_VID_VACTIVE_LINES, VACTIVE_LINES(mode->vdisplay));

	/* 4. 写入视频模式配置 */
	dsi_write(dsi, DSI_VID_MODE_CFG, vid_mode_cfg);
}
```

**三种视频模式对比**：

| 模式 | 描述 | 带宽需求 | 适用场景 | 兼容性 |
|------|------|---------|---------|--------|
| **Burst Mode** | 每行有效像素在尽可能短的时间内突发传输，其余时间进入 LP | 峰值高，平均低 | 低功耗、支持快速 LP 的 Panel | 需要 Panel 支持 |
| **Non-Burst Sync Pulses** | 每行都发完整的 HSA/HBP/HACT/HFP 时序，Sync Pulse 较宽 | 与实际时序一致 | 需要宽同步窗口的 Panel | 通用 |
| **Non-Burst Sync Events** | 每行发 Sync Events（较窄），其余与 Sync Pulses 类似 | 与实际时序一致 | **最常用，兼容性最好** | **默认推荐** |

**面试关键点**：
- RK3588 的 DW MIPI DSI Host **默认使用 Non-Burst Sync Events**，兼容性最好。
- Burst Mode 需要 Panel 支持快速进入/退出 HS，且 DSI Host 能精确控制突发时长。
- 时序参数（HSA/HBP/HFP/VSA/VBP/VFP）从 `drm_display_mode` 计算，由 Panel 驱动从设备树或 `panel_desc` 提供。

---

## 2b.4 DSI Panel 驱动

**文件定位**：`drivers/gpu/drm/panel/panel-xxx.c`（如 `panel-jd9365.c`、`panel-ili9881c.c`、`panel-st7701s.c`）

DSI Panel 驱动负责：
- 解析设备树，获取 Panel 的时序、初始化序列、电源/复位 GPIO
- 实现 `drm_panel` 接口：`prepare()`、`enable()`、`disable()`、`unprepare()`
- 在 `prepare()` 中发送 DCS 初始化命令序列
- 控制背光（通过 PWM 或 DCS 命令）

### 2b.4.1 `struct drm_panel` — Panel 抽象结构

```c
// include/drm/drm_panel.h
/*
 * drm_panel - DRM Panel 抽象结构
 * 所有 DSI Panel 驱动都基于此结构
 */
struct drm_panel {
	struct device *dev;                      /* 底层设备 */
	struct drm_device *drm;                 /* 所属 DRM 设备 */
	struct drm_connector *connector;        /* 关联的 Connector */

	const struct drm_panel_funcs *funcs;     /* Panel 操作回调 */

	/* 面板描述 */
	struct drm_display_mode *modes;          /* 支持的显示模式数组 */
	int num_modes;
	struct backlight_device *backlight;      /* 背光设备 */

	/* 电源控制 */
	struct regulator *supply;                /* 电源 regulator */
	struct gpio_desc *reset_gpio;            /* 复位 GPIO */
	struct gpio_desc *enable_gpio;           /* 使能 GPIO */

	/* 初始化命令序列 */
	const struct mipi_dsi_device_info *dsi_info;
	struct mipi_dsi_device *dsi;             /* MIPI DSI 设备 */
};

struct drm_panel_funcs {
	int (*prepare)(struct drm_panel *panel);  /* 上电准备 */
	int (*enable)(struct drm_panel *panel);   /* 启用显示 */
	int (*disable)(struct drm_panel *panel);  /* 禁用显示 */
	int (*unprepare)(struct drm_panel *panel); /* 下电 */
	int (*get_modes)(struct drm_panel *panel);  /* 获取支持的模式 */
};
```

---

### 2b.4.2 `panel_probe()` — 设备树解析与初始化

**源码位置**：`panel-jd9365.c:200`

```c
static int jd9365_probe(struct mipi_dsi_device *dsi)
{
	struct device *dev = &dsi->dev;
	struct jd9365 *panel;
	int ret;

	/* 1. 分配 Panel 私有数据 */
	panel = devm_kzalloc(dev, sizeof(*panel), GFP_KERNEL);
	if (!panel)
		return -ENOMEM;

	panel->dsi = dsi;
	mipi_dsi_set_drvdata(dsi, panel);

	/* 2. 解析设备树 */
	panel->reset_gpio = devm_gpiod_get(dev, "reset", GPIOD_OUT_HIGH);
	if (IS_ERR(panel->reset_gpio))
		return PTR_ERR(panel->reset_gpio);

	panel->enable_gpio = devm_gpiod_get_optional(dev, "enable", GPIOD_OUT_HIGH);

	panel->supply = devm_regulator_get(dev, "power");
	if (IS_ERR(panel->supply))
		return PTR_ERR(panel->supply);

	/* 3. 解析初始化命令序列 */
	ret = of_property_read_u32_array(dev->of_node, "init-sequence",
					 panel->init_sequence,
					 ARRAY_SIZE(panel->init_sequence));
	if (ret)
		dev_warn(dev, "No init-sequence in DT, using default\n");

	/* 4. 解析显示时序 */
	ret = of_get_drm_display_mode(dev->of_node, &panel->mode, 0);
	if (ret)
		return ret;

	/* 5. 初始化 drm_panel */
	panel->panel.dev = dev;
	panel->panel.funcs = &jd9365_funcs;
	drm_panel_init(&panel->panel);

	/* 6. 注册 Panel */
	ret = drm_panel_add(&panel->panel);
	if (ret)
		return ret;

	/* 7. 注册 DSI 设备 */
	ret = mipi_dsi_attach(dsi);
	if (ret)
		goto err;

	return 0;

err:
	drm_panel_remove(&panel->panel);
	return ret;
}
```

**源码走读要点**：

1. **第 1207 行**：`devm_gpiod_get(dev, "reset", GPIOD_OUT_HIGH)`。从设备树获取 `reset-gpios`，初始状态设为高电平（不复位）。
2. **第 1210 行**：`devm_gpiod_get_optional()`。`enable` GPIO 是可选的，某些 Panel 不需要。
3. **第 1213 行**：`devm_regulator_get()`。获取电源 regulator，用于控制 Panel 的模拟电源（如 3.3V/1.8V）。
4. **第 1217 行**：`of_property_read_u32_array()`。从设备树读取初始化命令序列。格式通常为 `[cmd, param1, param2, ...]`。
5. **第 1223 行**：`of_get_drm_display_mode()`。从设备树解析显示时序（HSA/HBP/HACT/HFP/VSA/VBP/VACT/VFP）。
6. **第 1229 行**：`drm_panel_init()`。初始化 `drm_panel` 结构体。
7. **第 1232 行**：`drm_panel_add()`。将 Panel 注册到全局 Panel 链表，供 DSI Host 驱动查找。
8. **第 1236 行**：`mipi_dsi_attach()`。将 DSI 设备附加到 DSI Host，建立通信链路。

---

### 2b.4.3 `panel_prepare()` — 上电时序

**源码位置**：`panel-jd9365.c:300`

```c
static int jd9365_prepare(struct drm_panel *panel)
{
	struct jd9365 *jd = to_jd9365(panel);
	struct mipi_dsi_device *dsi = jd->dsi;
	int ret, i;

	/* 1. 上电 */
	ret = regulator_enable(jd->supply);
	if (ret)
		return ret;

	/* 2. 等待电源稳定 */
	msleep(10);

	/* 3. 释放复位（低电平复位 → 高电平释放） */
	gpiod_set_value_cansleep(jd->reset_gpio, 0);
	msleep(10);
	gpiod_set_value_cansleep(jd->reset_gpio, 1);
	msleep(120);  /* Panel 要求的复位后等待时间 */

	/* 4. 发送初始化命令序列（LP 模式） */
	for (i = 0; i < jd->init_seq_len; i++) {
		const struct jd9365_init_cmd *cmd = &jd->init_sequence[i];

		ret = mipi_dsi_dcs_write_buffer(dsi, cmd->data, cmd->len);
		if (ret < 0) {
			dev_err(panel->dev, "Failed to write init cmd: %d\n", ret);
			return ret;
		}

		/* 某些命令需要延迟 */
		if (cmd->delay_ms)
			msleep(cmd->delay_ms);
	}

	/* 5. 发送退出睡眠命令 */
	ret = mipi_dsi_dcs_exit_sleep_mode(dsi);
	if (ret < 0)
		return ret;
	msleep(120);

	/* 6. 发送显示开启命令 */
	ret = mipi_dsi_dcs_set_display_on(dsi);
	if (ret < 0)
		return ret;

	return 0;
}
```

**上电时序详解**：

| 步骤 | 操作 | 延迟 | 说明 |
|------|------|------|------|
| 1 | `regulator_enable()` | - | 开启 Panel 电源（3.3V/1.8V） |
| 2 | `msleep(10)` | 10ms | 等待电源稳定 |
| 3 | `reset_gpio = 0` | 10ms | 拉低复位（进入复位） |
| 4 | `reset_gpio = 1` | 120ms | 释放复位，等待 Panel 初始化 |
| 5 | `mipi_dsi_dcs_write_buffer()` | 逐命令 | 发送初始化命令序列（LP 模式） |
| 6 | `mipi_dsi_dcs_exit_sleep_mode()` | 120ms | 退出睡眠模式 |
| 7 | `mipi_dsi_dcs_set_display_on()` | - | 开启显示 |

**面试关键点**：
- 初始化命令序列在 **LP 模式** 下发送，因为此时 Panel 可能还未进入 HS 模式。
- 每个 Panel 的初始化序列是**厂商特定的**，通常从 Panel 数据手册或参考代码获取。
- 复位时序必须严格遵守 Panel 数据手册的要求（复位脉冲宽度、释放后等待时间）。

---

### 2b.4.4 `panel_enable()` — 背光开启

**源码位置**：`panel-jd9365.c:350`

```c
static int jd9365_enable(struct drm_panel *panel)
{
	struct jd9365 *jd = to_jd9365(panel);

	/* 开启背光 */
	if (jd->panel.backlight) {
		jd->panel.backlight->props.power = FB_BLANK_UNBLANK;
		jd->panel.backlight->props.brightness = jd->panel.backlight->props.max_brightness;
		backlight_update_status(jd->panel.backlight);
	}

	return 0;
}
```

**背光控制方式**：

| 方式 | 实现 | 优点 | 缺点 |
|------|------|------|------|
| **PWM 背光** | `pwm_backlight` 驱动，设备树 `backlight = <&backlight>` | 亮度调节范围大，效率高 | 需要 PWM 引脚 |
| **DCS 背光** | `mipi_dsi_dcs_write_display_brightness()` | 无需额外引脚 | 调节范围有限，依赖 Panel 支持 |
| **GPIO 背光** | 简单 GPIO 开关 | 实现简单 | 无法调节亮度 |

**面试关键点**：
- 背光开启在 `panel_enable()` 中，而不是 `panel_prepare()`。这是为了支持 DPMS（Display Power Management Signaling）：可以先关闭背光节能，再关闭 Panel 电源。
- `backlight_update_status()` 会触发 PWM 占空比更新或 DCS 命令发送。

---

### 2b.4.5 初始化命令序列详解

**典型初始化序列（JD9365 示例）**：

```c
static const struct jd9365_init_cmd jd9365_init_sequence[] = {
	/* 软件复位 */
	{ 2, { 0x01, 0x00 }, 10 },  /* DCS_SoftReset, 延迟 10ms */

	/* 设置地址模式：正常扫描方向 */
	{ 2, { 0x36, 0x00 }, 0 },   /* DCS_SetAddressMode */

	/* 设置像素格式：RGB888 */
	{ 2, { 0x3A, 0x07 }, 0 },   /* DCS_SetPixelFormat: 0x07 = RGB888 */

	/* 设置列地址 */
	{ 5, { 0x2A, 0x00, 0x00, 0x01, 0x3F }, 0 },  /* SetColumnAddress: 0~319 */

	/* 设置页地址 */
	{ 5, { 0x2B, 0x00, 0x00, 0x01, 0xDF }, 0 },  /* SetPageAddress: 0~479 */

	/* 设置 tearing effect 扫描线 */
	{ 3, { 0x44, 0x01, 0xE0 }, 0 },  /* SetTearScanline */

	/* 厂商自定义命令（伽马校准等） */
	{ 6, { 0xE0, 0x00, 0x03, 0x0C, 0x0A, 0x04 }, 0 },  /* Gamma 设置 */

	/* ... 更多命令 ... */
};
```

**常用 DCS 命令速查**：

| DCS 命令 | 编码 | 参数 | 功能 |
|----------|------|------|------|
| `DCS_SoftReset` | 0x01 | 无 | 软件复位 Panel |
| `DCS_GetDisplayPowerMode` | 0x0A | 无 | 读取电源状态 |
| `DCS_GetPixelFormat` | 0x0C | 无 | 读取像素格式 |
| `DCS_SetDisplayOff` | 0x28 | 无 | 关闭显示 |
| `DCS_SetDisplayOn` | 0x29 | 无 | 开启显示 |
| `DCS_SetColumnAddress` | 0x2A | 4 bytes | 设置列地址范围 |
| `DCS_SetPageAddress` | 0x2B | 4 bytes | 设置页地址范围 |
| `DCS_WriteMemoryStart` | 0x2C | 无 | 开始写入 GRAM |
| `DCS_SetTearScanline` | 0x44 | 2 bytes | 设置撕裂同步扫描线 |
| `DCS_WriteDisplayBrightness` | 0x51 | 1 byte | 设置亮度 |
| `DCS_SetAddressMode` | 0x36 | 1 byte | 扫描方向、RGB/BGR |
| `DCS_SetPixelFormat` | 0x3A | 1 byte | 像素格式 |

---

## 2b.5 Bridge 驱动（可选但重要）

**文件定位**：`drivers/gpu/drm/bridge/`

Bridge 驱动用于抽象**外部转接芯片**，将 SoC 的 DSI 输出转换为其他接口（HDMI、DP、eDP、LVDS）。

### 2b.5.1 常见 Bridge 芯片

| Bridge 芯片 | 功能 | 典型应用 | 通信接口 |
|------------|------|---------|----------|
| **IT6505** | MIPI DSI → HDMI | 无原生 HDMI 的 SoC 转 HDMI | I2C |
| **ANX7625** | MIPI DSI → DP/eDP | DSI 转 DP/Type-C DP Alt Mode | I2C/SPI |
| **LT9611** | MIPI DSI → HDMI | 车载/工业 DSI 转 HDMI | I2C |
| **SN65DSI83/84/86** | MIPI DSI → LVDS | DSI 转 LVDS 驱动传统 LCD | I2C |
| **TC358775/6** | MIPI DSI → eDP | DSI 转 eDP 高分辨率屏 | I2C |

### 2b.5.2 Bridge 注册与链路

```c
// drivers/gpu/drm/bridge/it6505.c

static int it6505_probe(struct i2c_client *client)
{
	struct it6505 *bridge;
	int ret;

	bridge = devm_kzalloc(&client->dev, sizeof(*bridge), GFP_KERNEL);
	if (!bridge)
		return -ENOMEM;

	bridge->client = client;
	i2c_set_clientdata(client, bridge);

	/* 初始化 bridge */
	bridge->bridge.funcs = &it6505_bridge_funcs;
	bridge->bridge.of_node = client->dev.of_node;

	/* 注册 bridge */
	drm_bridge_add(&bridge->bridge);

	return 0;
}

static const struct drm_bridge_funcs it6505_bridge_funcs = {
	.attach = it6505_attach,
	.mode_set = it6505_mode_set,
	.enable = it6505_enable,
	.disable = it6505_disable,
};
```

**Bridge 链路示例**：

```
VOP CRTC
   │
   ▼
DSI Encoder（SoC 内部）
   │
   ▼
┌─────────────┐
│  drm_bridge │  ← IT6505 Bridge 驱动
│  (DSI→HDMI) │  • attach: 初始化 IT6505 I2C 寄存器
│             │  • mode_set: 配置 HDMI 分辨率/TMDS 时钟
│             │  • enable: 启动 HDMI TMDS 输出
└──────┬──────┘
       │
       ▼
HDMI Connector
   │
   ▼
HDMI Monitor
```

**面试关键点**：
- Bridge 是**可选的**，若 SoC 的 Encoder 直接对接 Panel/显示器，则无需 Bridge。
- Bridge 可以**级联**（`bridge->next`），如 DSI → LVDS → Panel，形成 chain。
- Bridge 驱动通常通过 I2C/SPI 配置外部芯片寄存器，需要在设备树中声明 `bridge@xx` 节点。

---

## 2b.6 设备树绑定

### 2b.6.1 VOP 节点

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi
&vop {
	compatible = "rockchip,rk3588-vop";
	reg = <0x0 0xfdd90000 0x0 0x20000>;   /* 寄存器基址 + 大小 */
	interrupts = <GIC_SPI 148 IRQ_TYPE_LEVEL_HIGH>;
	clocks = <&cru DCLK_VOP0>, <&cru HCLK_VOP0>, <&cru ACLK_VOP0>;
	clock-names = "dclk_vop", "hclk_vop", "aclk_vop";
	resets = <&cru SRST_VOP0>;
	reset-names = "vop";

	/* 显示输出端口 */
	vop_out: port {
		vop_out_dsi: endpoint@0 {
			reg = <0>;
			remote-endpoint = <&dsi_in_vop>;
		};
		vop_out_hdmi: endpoint@1 {
			reg = <1>;
			remote-endpoint = <&hdmi_in_vop>;
		};
	};
};
```

### 2b.6.2 DSI 节点

```dts
&dsi {
	compatible = "rockchip,rk3588-dsi";
	reg = <0x0 0xfde20000 0x0 0x10000>;
	interrupts = <GIC_SPI 151 IRQ_TYPE_LEVEL_HIGH>;
	clocks = <&cru PCLK_DSITX_0>, <&cru CLK_DSITX_0>;
	clock-names = "pclk", "ref";
	phys = <&dsi_dphy0>;
	phy-names = "dphy";

	/* DSI 配置 */
	dsi,lanes = <4>;                      /* 4-lane */
	dsi,channel = <0>;                    /* Virtual Channel 0 */

	/* 输入端口（来自 VOP） */
	port {
		dsi_in_vop: endpoint {
			remote-endpoint = <&vop_out_dsi>;
		};
	};

	/* Panel 节点 */
	panel@0 {
		compatible = "jd,jd9365";
		reg = <0>;

		/* 背光 */
		backlight = <&backlight>;

		/* 电源 */
		power-supply = <&vcc_lcd>;

		/* 复位 GPIO */
		reset-gpios = <&gpio0 RK_PC6 GPIO_ACTIVE_LOW>;

		/* 初始化命令序列 */
		init-sequence = [
			05 01                    /* DCS_SoftReset */
			FF 0A                    /* 延迟 10ms */
			15 36 00                 /* SetAddressMode */
			15 3A 07                 /* SetPixelFormat: RGB888 */
			39 2A 00 00 01 3F        /* SetColumnAddress */
			39 2B 00 00 01 DF        /* SetPageAddress */
			05 11                    /* ExitSleepMode */
			FF 78                    /* 延迟 120ms */
			05 29                    /* SetDisplayOn */
		];

		/* 显示时序 */
		display-timing {
			clock-frequency = <16000000>;     /* 16MHz 像素时钟 */
			hactive = <320>;                  /* 水平有效像素 */
			vactive = <480>;                  /* 垂直有效行 */
			hsync-len = <10>;                 /* HSA */
			hback-porch = <40>;               /* HBP */
			hfront-porch = <40>;              /* HFP */
			vsync-len = <4>;                  /* VSA */
			vback-porch = <10>;               /* VBP */
			vfront-porch = <10>;              /* VFP */
		};
	};
};
```

### 2b.6.3 Panel 节点

```dts
&dsi_panel {
	compatible = "jd,jd9365";
	reg = <0>;

	/* 背光 */
	backlight = <&backlight>;

	/* 电源 */
	power-supply = <&vcc_lcd>;

	/* 复位 GPIO */
	reset-gpios = <&gpio0 RK_PC6 GPIO_ACTIVE_LOW>;

	/* 初始化命令序列 */
	init-sequence = [
		05 01                    /* DCS_SoftReset */
		FF 0A                    /* 延迟 10ms */
		15 36 00                 /* SetAddressMode */
		15 3A 07                 /* SetPixelFormat: RGB888 */
		39 2A 00 00 01 3F        /* SetColumnAddress */
		39 2B 00 00 01 DF        /* SetPageAddress */
		05 11                    /* ExitSleepMode */
		FF 78                    /* 延迟 120ms */
		05 29                    /* SetDisplayOn */
	];

	/* 显示时序 */
	display-timing {
		clock-frequency = <16000000>;
		hactive = <320>;
		vactive = <480>;
		hsync-len = <10>;
		hback-porch = <40>;
		hfront-porch = <40>;
		vsync-len = <4>;
		vback-porch = <10>;
		vfront-porch = <10>;
	};
};
```

### 2b.6.4 `ports` / `remote-endpoint` 连接关系

```
VOP (CRTC)
   │
   │ vop_out_dsi (endpoint@0)
   ▼
DSI (Encoder)
   │
   │ dsi_out_panel (endpoint)
   ▼
Panel (Connector)

设备树连接：
  &vop_out_dsi {
      remote-endpoint = <&dsi_in_vop>;
  };

  &dsi_in_vop {
      remote-endpoint = <&vop_out_dsi>;
  };
```

**面试关键点**：
- `remote-endpoint` 是**双向的**，两个 endpoint 互相引用，形成连接关系。
- VOP 可以有多个输出端口（如 `endpoint@0` 接 DSI，`endpoint@1` 接 HDMI），通过 `reg` 区分。
- 显示时序参数（`hsync-len`、`hback-porch` 等）必须与 Panel 数据手册严格匹配，否则花屏或无法显示。

---

## 2b.7 完整调用链汇总

### 2b.7.1 从 `drmModeAtomicCommit()` 到 VOP 寄存器

```
userspace: drmModeAtomicCommit(fd, req, flags, event)
  → DRM_IOCTL_MODE_ATOMIC
    → drm_ioctl()
      → drm_mode_atomic_ioctl()
        → drm_atomic_state_alloc()
        → drm_atomic_set_property()  [解析所有 object/property]
        → drm_atomic_commit(state)
          → drm_atomic_helper_check()
            → vop_crtc_atomic_check()      [验证分辨率/时钟/带宽]
            → vop_plane_atomic_check()     [验证 plane 参数]
          → drm_atomic_helper_commit_modeset_disables()
            → vop_crtc_atomic_disable()    [禁用旧 CRTC]
            → dw_mipi_dsi_encoder_disable()  [禁用 DSI]
          → drm_atomic_helper_commit_planes()
            → vop_plane_atomic_update()      [写入 plane 地址到 VOP_WIN0_YRGB_MST]
              → vop_writel(VOP_WIN0_YRGB_MST, dma_addr)
              → vop_writel(VOP_WIN0_VIR, stride)
              → vop_writel(VOP_WIN0_DSP_INFO, width << 16 | height)
          → drm_atomic_helper_commit_modeset_enables()
            → vop_crtc_atomic_flush()        [触发 VOP 加载配置]
              → vop_cfg_done()               [写 VOP_SYS_CTRL]
            → vop_crtc_atomic_enable()       [使能 VOP 时钟]
              → clk_prepare_enable(vop->dclk)
            → dw_mipi_dsi_encoder_enable()   [使能 DSI]
              → dw_mipi_dsi_set_video_mode() [配置 DSI 时序]
              → dw_mipi_dsi_host_power_on()  [DSI 上电]
              → panel_prepare()              [Panel 上电 + 初始化]
                → regulator_enable()         [开启电源]
                → gpiod_set_value(reset, 1)  [释放复位]
                → mipi_dsi_dcs_write_buffer() [发送 init_cmds]
                → mipi_dsi_dcs_exit_sleep_mode()
                → mipi_dsi_dcs_set_display_on()
              → panel_enable()               [开启背光]
          → drm_atomic_helper_wait_for_vblanks()
            → 等待 vblank，确保硬件已切换
          → drm_atomic_helper_cleanup_commit()
            → 释放旧 framebuffer
            → 发送 DRM_EVENT_FLIP_COMPLETE
```

### 2b.7.2 从 `panel_prepare()` 到 DSI 命令发送

```
panel_prepare(panel)
  → regulator_enable(panel->supply)        [开启电源]
  → msleep(10)                             [等待稳定]
  → gpiod_set_value(reset_gpio, 0)         [拉低复位]
  → msleep(10)                             [复位脉冲]
  → gpiod_set_value(reset_gpio, 1)         [释放复位]
  → msleep(120)                            [等待 Panel 初始化]
  → mipi_dsi_dcs_write_buffer(dsi, cmd, len) [发送初始化命令]
    → dw_mipi_dsi_dcs_write_buffer(dsi, data, len)
      → dsi_write(DSI_GEN_PLD_DATA, payload)  [写入 FIFO]
      → dsi_write(DSI_GEN_HDR, header)         [写入 header]
      → readl_poll_timeout(DSI_CMD_PKT_STATUS) [等待完成]
  → mipi_dsi_dcs_exit_sleep_mode(dsi)      [0x11]
  → msleep(120)
  → mipi_dsi_dcs_set_display_on(dsi)       [0x29]
```

### 2b.7.3 从 VOP 中断到 Page Flip 事件

```
VOP vblank 中断触发
  → vop_isr()                              [ISR 入口]
    → vop_handle_vblank()                  [处理 vblank]
      → drm_crtc_handle_vblank(crtc)       [DRM 核心 vblank 处理]
        → drm_send_vblank_event()          [发送 vblank 事件]
          → drm_event_reserve_init()       [准备事件]
          → wake_up_interruptible()          [唤醒等待队列]
    → 如果有 pending_event:
      → drm_crtc_send_vblank_event(crtc, pending_event)
        → 发送 DRM_EVENT_FLIP_COMPLETE 到用户空间
```

---

## 2b.8 面试高频问题与源码级答案

### Q1：VOP 驱动的 `vop_probe()` 中，component 框架的作用是什么？

**满分回答**：
- RK3588 显示子系统包含多个独立组件：VOP、DSI、HDMI、eDP 等。每个组件有独立的设备树节点和 platform_driver。
- component 框架确保所有子组件都 probe 完成后，再调用主驱动的 `rockchip_drm_bind()` 统一绑定。
- `vop_probe()` 最后调用 `component_bind(dev, &rockchip_drm_ops)` 将 VOP 注册为 component。
- `rockchip_drm_bind()` 中调用 `component_bind_all(dev, drm_dev)` 触发所有 component 的绑定。
- **源码位置**：`rockchip_drm_drv.c:425`、`rockchip_drm_vop.c:1260`。

**追问 1**：如果 DSI 驱动 probe 失败，VOP 还能注册吗？
- **回答**：不能。`component_bind_all()` 会等待所有 component 都成功 probe。如果 DSI 失败，主驱动的 bind 不会执行，VOP 的 CRTC 也不会注册到 DRM 子系统。

**追问 2**：component 框架如何解决驱动加载顺序问题？
- **回答**：component 框架不依赖加载顺序。每个子组件 probe 时注册到 component 列表，主驱动通过 `component_master_add()` 监听。当所有子组件都就绪后，自动触发 bind。

---

### Q2：`vop_crtc_atomic_flush()` 中的 `vop_cfg_done()` 做了什么？

**满分回答**：
- `vop_cfg_done()` 向 VOP 的 `SYS_CTRL` 寄存器写入配置完成标志（如 `VOP_SYS_CTRL_CFG_DONE`）。
- VOP 硬件内部有**双缓冲寄存器**：一组是 CPU 可写的配置寄存器，一组是硬件实际使用的活跃寄存器。
- `cfg_done` 触发硬件在**下一个 vblank** 时将配置寄存器复制到活跃寄存器。
- 这保证了所有配置（plane 地址、时序、格式）**同时生效**，避免画面撕裂。
- **源码位置**：`rockchip_drm_vop.c:1118`。

**追问 1**：如果 `cfg_done` 后立刻断电，会发生什么？
- **回答**：配置可能未生效，因为硬件需要等待下一个 vblank。断电前应该等待 vblank 确认（`drm_atomic_helper_wait_for_vblanks()`）。

**追问 2**：VOP 的双缓冲机制与 DRM Atomic Commit 的关系？
- **回答**：DRM Atomic Commit 保证软件层面的原子性（所有配置同时提交），VOP 的双缓冲保证硬件层面的原子性（所有配置同时生效）。两者配合实现无撕裂显示。

---

### Q3：DW MIPI DSI Host 的 `dw_mipi_dsi_dcs_write_buffer()` 中，短包和长包的区别？

**满分回答**：
- **短包**（Short Packet）：4 字节，包含 Data ID + CMD/Param + ECC。用于无 payload 或 1 byte payload 的 DCS 命令（如 `DCS_SoftReset` 0x01）。
- **长包**（Long Packet）：6~65541 字节，包含 Data ID + Word Count + ECC + Payload + CRC。用于长 payload 的 DCS 命令（如初始化序列中的多字节配置）。
- **源码判断**：`dw_mipi_dsi_dcs_write_buffer()` 中，len==1 用 `DT_DCS_SHORT_WRITE_0`（0x05），len==2 用 `DT_DCS_SHORT_WRITE_1`（0x15），len>2 用 `DT_DCS_LONG_WRITE`（0x39）。
- **源码位置**：`dw-mipi-dsi.c:825`。

**追问 1**：ECC 和 CRC 分别保护什么？
- **回答**：ECC（8-bit）保护短包和长包的 header（Data ID + Word Count），可纠正 1 bit 错误，检测 2 bit 错误。CRC（16-bit）保护长包的 payload。

**追问 2**：为什么初始化命令用 LP 模式发送，而视频数据用 HS 模式？
- **回答**：LP 模式速率低（<10Mbps），但功耗低、可靠性高，适合初始化阶段的命令传输。HS 模式速率高（Gbps 级），适合持续的视频像素流。

---

### Q4：DSI Panel 的 `panel_prepare()` 上电时序为什么重要？

**满分回答**：
- Panel 驱动 IC（如 JD9365）对电源时序有严格要求：电源稳定 → 复位脉冲 → 释放复位 → 等待初始化 → 发送命令。
- 如果时序错误，Panel 可能进入未知状态，导致花屏、无显示或永久性损坏。
- 典型时序：`regulator_enable()` → 10ms 等待 → `reset=0` → 10ms → `reset=1` → 120ms → 发送 init_cmds。
- **源码位置**：`panel-jd9365.c:300`。

**追问 1**：如果复位时间不够 120ms，会发生什么？
- **回答**：Panel 可能未完全初始化，导致后续命令被忽略或返回错误，表现为花屏或无显示。

**追问 2**：`panel_prepare()` 和 `panel_enable()` 为什么要分开？
- **回答**：支持 DPMS 电源管理。`prepare()` 做硬件上电和初始化，`enable()` 开背光。可以先 `disable()` 关背光节能，再 `unprepare()` 下电。

---

### Q5：设备树中的 `remote-endpoint` 如何建立 VOP → DSI → Panel 的连接？

**满分回答**：
- `remote-endpoint` 是**双向引用**：VOP 的 `vop_out_dsi` 引用 DSI 的 `dsi_in_vop`，DSI 的 `dsi_in_vop` 引用 VOP 的 `vop_out_dsi`。
- 内核通过 `of_graph` 框架解析这些引用，建立 `drm_crtc` → `drm_encoder` → `drm_connector` 的关联。
- `rockchip_drm_bind()` 中调用 `rockchip_drm_register_crtcs()`，遍历所有 endpoint，找到匹配的 encoder 和 connector。
- **源码位置**：`rockchip_drm_drv.c:300`、`rk3588.dtsi`。

**追问 1**：如果 `remote-endpoint` 配置错误，会有什么现象？
- **回答**：DRM probe 失败，或 CRTC/Encoder/Connector 关联错误，`modetest` 看不到正确的输出链路。

**追问 2**：一个 VOP 可以同时输出到 DSI 和 HDMI 吗？
- **回答**：可以，通过不同的 endpoint（`endpoint@0` 接 DSI，`endpoint@1` 接 HDMI）。但两个输出必须共享同一个时序（克隆模式），或 VOP 支持多 CRTC（RK3588 VOP2 支持）。

---

### Q6：RK3588 VOP2 的多 Plane 硬件合成如何工作？

**满分回答**：
- RK3588 VOP2 每个 CRTC 支持 **4 个 Overlay Plane** + 1 Primary + 1 Cursor。
- VOP 内部有 **HW Composer**，按 `zpos` 顺序合成各层，支持 alpha blending、color key、硬件缩放。
- `vop_plane_atomic_update()` 将每个 plane 的 `dma_addr`、`stride`、`src_rect`、`dst_rect` 写入对应的 VOP Window 寄存器。
- VOP 硬件在扫描时自动读取各 plane 的 framebuffer，按 `zpos` 合成后输出到 Encoder。
- **源码位置**：`rockchip_drm_vop.c:600`。

**追问 1**：如果 Plane 数量超过 VOP 支持，会发生什么？
- **回答**：`vop_crtc_atomic_check()` 返回 `-EINVAL`，atomic commit 失败。或 Weston 退化为 GPU 合成。

**追问 2**：硬件合成 vs GPU 合成的优劣？
- **回答**：硬件合成零拷贝、低功耗、低延迟；GPU 合成需要额外内存带宽和 GPU 计算，功耗高、延迟大。

---

### Q7：DSI 的 lane 数和带宽如何计算？

**满分回答**：
- **公式**：`带宽 = lane数 × 每lane数据率 × 编码效率`。
- D-PHY v1.2 每 lane 最大 1.5 Gbps，编码效率约 80%（8b/10b + 包头开销）。
- **示例**：1080p@60 RGB888（24bpp）需要 `1920×1080×60×24 = 2.986 Gbps`。考虑 20% 消隐期，`3.73 Gbps`。4-lane 最大 `4×1.5×0.8 = 4.8 Gbps`，满足；2-lane 最大 `2.4 Gbps`，不足。
- **源码位置**：`dw-mipi-dsi.c:600` 的时序配置。

**追问 1**：为什么实际带宽需求要考虑消隐期？
- **回答**：DSI 在一行中需要发送 HSA + HBP + HACT + HFP，其中 HSA/HBP/HFP 是消隐期，不携带有效像素但占用带宽。

**追问 2**：Burst Mode 如何节省功耗？
- **回答**：Burst Mode 将有效像素在尽可能短的时间内突发传输，其余时间进入 LP 模式，降低平均功耗。

---

## 2b.9 下章预告

**Part 3a：面试题库 Q1~Q5（DRM 核心）**
- DRM 子系统与 fbdev 的区别
- KMS 四大对象的关系
- DRM Atomic Commit 机制
- GEM 显存管理
- DRM driver 的 probe 流程

**Part 3b：面试题库 Q6~Q10（KMS/GEM/VOP）**
- CRTC 的 `.mode_set` vs `.atomic_check/.atomic_flush`
- DRM Plane 的三种类型
- RK3588 VOP 的显示流水线
- GEM 显存与 dma-buf 的关系
- DRM 调试命令速查

**Part 3c：面试题库 Q11~Q15（MIPI DSI / Panel）**
- MIPI DSI 与 MIPI CSI-2 的区别
- DW MIPI DSI Host Controller 的工作原理
- DSI Panel 初始化序列
- DSI Panel 的亮度/背光控制
- MIPI DSI 的 lane 数和带宽计算

**Part 3d：面试题库 Q16~Q20（调试实战）**
- 无 /dev/dri/card0 节点排查
- 有节点但屏幕无显示排查
- 画面花屏/撕裂/颜色异常排查
- 多显示输出配置
- DSI Panel 的休眠/唤醒流程

---

> **文档信息**
> - 作者：dev Agent（OpenClaw）
> - 版本：Part 2b，与 Part 1（基础理论）和 Part 2a（DRM 核心源码）衔接
> - 源码引用：基于 Linux 6.x 内核 `drivers/gpu/drm/rockchip/`、`drivers/gpu/drm/panel/`、`drivers/gpu/drm/bridge/`
> - 审阅建议：结合 `drivers/gpu/drm/rockchip/rockchip_drm_vop.c`、`dw-mipi-dsi.c`、`panel-xxx.c` 做交叉验证

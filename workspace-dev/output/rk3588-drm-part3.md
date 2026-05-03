# Part 3: RK3588 平台驱动层（Rockchip VOP + 设备树绑定）

> 源码范围: `drivers/gpu/drm/rockchip/rockchip_drm_drv.c`, `rockchip_drm_vop.c`  
> 头文件: `rockchip_drm_drv.h`, `rockchip_drm_vop.h`  
> 分析平台: RK3588 (Linux 内核源码)

---

## 1. Rockchip DRM 顶层架构

### 1.1 模块初始化流程

```
rockchip_drm_init()                              // rockchip_drm_drv.c
  ├── 注册所有子驱动 platform_driver:
  │   ├── vop_platform_driver      (CONFIG_ROCKCHIP_VOP)
  │   ├── vop2_platform_driver     (CONFIG_ROCKCHIP_VOP2)   ← RK3588 使用
  │   ├── rockchip_lvds_driver
  │   ├── rockchip_dp_driver
  │   ├── cdn_dp_driver
  │   ├── dw_hdmi_rockchip_pltfm_driver
  │   └── dw_mipi_dsi_rockchip_driver
  │
  └── 注册主驱动 platform_driver:
      └── rockchip_drm_platform_driver
          └── .probe = rockchip_drm_platform_probe()
```

**关键设计：** RK3588 使用 `vop2_platform_driver`（VOP2 架构），而非老一代 `vop_platform_driver`。但两者继承同一套设计模式。

### 1.2 Component Helper 模式

Rockchip DRM 使用 Linux kernel 的 **component helper** 来管理多组件显示管线。这是因为在复杂的 SoC 上，一个 "显示子系统" 由多个独立的硬件模块组成（VOP、HDMI、DSI、DP 等），它们各自有独立的设备树节点和 platform_driver。

```
rockchip_drm_platform_probe()
  └── rockchip_drm_platform_of_probe()     // 检查 "ports" 属性
  └── rockchip_drm_match_add()             // 扫描并匹配所有子组件
      ├── 遍历所有 rockchip_sub_drivers
      └── component_match_add()            // 将找到的 device 加入 match 列表
  └── component_master_add_with_match()    // 注册 component master
      └── master_ops.bind = rockchip_drm_bind   // 所有组件就绪后调用
```

### 1.3 Master Bind 流程

```
rockchip_drm_bind(struct device *dev)
  ├── drm_aperture_remove_framebuffers()   // 移除已有 framebuffer
  ├── drm_dev_alloc(&rockchip_drm_driver, dev)
  ├── devm_kzalloc(rockchip_drm_private)
  ├── drmm_mode_config_init(drm_dev)
  ├── rockchip_drm_mode_config_init()       // 设置 mode_config 参数
  ├── component_bind_all(dev, drm_dev)      // 绑定所有子组件
  │   ├── vop_bind() / vop2_bind()         // VOP 初始化
  │   ├── dw_hdmi_rockchip_bind()          // HDMI
  │   ├── dw_mipi_dsi_rockchip_bind()      // MIPI-DSI
  │   └── ...
  ├── rockchip_drm_init_iommu(drm_dev)     // IOMMU 初始化
  ├── drm_vblank_init(drm_dev, num_crtc)   // Vblank 初始化
  ├── drm_mode_config_reset(drm_dev)
  ├── drm_kms_helper_poll_init(drm_dev)    // HPD 轮询
  ├── drm_dev_register(drm_dev)            // 向 userspace 注册
  └── drm_fbdev_generic_setup(drm_dev, 0)   // fbdev 模拟
```

### 1.4 `struct rockchip_drm_private` — 驱动私有数据

```c
// drivers/gpu/drm/rockchip/rockchip_drm_drv.h
struct rockchip_drm_private {
    struct iommu_domain *domain;     /* IOMMU 域 */
    struct device *iommu_dev;        /* IOMMU 设备 */
    struct mutex mm_lock;            /* 保护 drm_mm */
    struct drm_mm mm;                /* IOMMU 地址空间管理 */
};
```

Rockchip DRM 集成了一个 **软件 IOMMU 管理器**，用于 GEM buffer 的 DMA 映射：

```c
// rockchip_drm_drv.c
static int rockchip_drm_init_iommu(struct drm_device *drm_dev)
{
    struct rockchip_drm_private *private = drm_dev->dev_private;
    struct iommu_domain_geometry *geometry;
    u64 start, end;

    private->domain = iommu_domain_alloc(private->iommu_dev->bus);
    geometry = &private->domain->geometry;
    start = geometry->aperture_start;
    end = geometry->aperture_end;

    drm_mm_init(&private->mm, start, end - start + 1);
    mutex_init(&private->mm_lock);
    return 0;
}
```

**意义：** 所有 VOP 子设备共享同一个 DRM 设备的 IOMMU 映射，确保不同硬件模块（VOP、RGA、GPU）可以访问同一物理 buffer。

### 1.5 `rockchip_drm_driver` — DRM 驱动声明

```c
static const struct drm_driver rockchip_drm_driver = {
    .driver_features = DRIVER_MODESET | DRIVER_GEM | DRIVER_ATOMIC,
    .dumb_create   = rockchip_gem_dumb_create,
    .prime_handle_to_fd = drm_gem_prime_handle_to_fd,
    .prime_fd_to_handle = drm_gem_prime_fd_to_handle,
    .gem_prime_import_sg_table = rockchip_gem_prime_import_sg_table,
    .gem_prime_mmap = drm_gem_prime_mmap,
    .fops = &rockchip_drm_driver_fops,
    .name  = "rockchip",
    .desc  = "RockChip Soc DRM",
    .date  = "20140818",
    .major = 1, .minor = 0,
};
```

**特性标志：** `DRIVER_MODESET | DRIVER_GEM | DRIVER_ATOMIC`
- 注意：**没有 `DRIVER_RENDER`** — Rockchip VOP 是纯显示控制器，不含 GPU 渲染能力
- Atomic 模式设置必需

---

## 2. VOP (Video Output Processor) 核心

### 2.1 `struct vop` — VOP 硬件抽象

```c
// drivers/gpu/drm/rockchip/rockchip_drm_vop.c
struct vop {
    struct drm_crtc crtc;            /* 嵌入的 CRTC (必须放第一个) */
    struct device *dev;              /* platform device */
    struct drm_device *drm_dev;      /* DRM 设备 */
    bool is_enabled;                 /* VOP 是否已启用 */

    struct completion dsp_hold_completion;    /* DSP hold 完成信号 */
    unsigned int win_enabled;        /* 启用窗口的位掩码 */

    /* 受 dev->event_lock 保护 */
    struct drm_pending_vblank_event *event;   /* 待发送的 vblank 事件 */

    struct drm_flip_work fb_unref_work;     /* framebuffer 释放工作队列 */
    unsigned long pending;           /* 待处理标志 */

    struct completion line_flag_completion;   /* 行标志完成信号 */

    const struct vop_data *data;     /* VOP 硬件描述数据 */

    uint32_t *regsbak;               /* 寄存器镜像 (用于读写掩码操作) */
    void __iomem *regs;              /* VOP 寄存器映射基址 */
    void __iomem *lut_regs;          /* Gamma LUT 寄存器映射 */
    uint32_t len;                    /* 寄存器映射长度 */

    spinlock_t reg_lock;             /* 寄存器配置锁 */
    spinlock_t irq_lock;             /* IRQ 寄存器锁 */
    struct mutex vop_lock;           /* CRTC 启用/禁用锁 */

    unsigned int irq;                /* VOP IRQ 号 */

    struct clk *hclk;                /* VOP AHB 时钟 */
    struct clk *dclk;                /* VOP 显示时钟 (像素时钟) */
    struct clk *aclk;                /* VOP 共享内存时钟 */

    struct reset_control *dclk_rst;  /* dclk 复位控制 */

    struct rockchip_rgb *rgb;        /* 可选内部 RGB encoder */

    struct vop_win win[];            /* 柔性数组: 所有窗口 */
};
```

### 2.2 `struct vop_win` — VOP 窗口 (= DRM Plane)

```c
struct vop_win {
    struct drm_plane base;           /* 嵌入的 drm_plane */
    const struct vop_win_data *data; /* 窗口硬件描述 */
    const struct vop_win_yuv2yuv_data *yuv2yuv_data; /* YUV 转换 */
    struct vop *vop;                 /* 回指父 VOP */
};
```

**`container_of` 转换宏：**
```c
#define to_vop(x)     container_of(x, struct vop, crtc)
#define to_vop_win(x) container_of(x, struct vop_win, base)
```

### 2.3 `struct vop_data` — VOP 硬件描述 (常量表)

```c
// rockchip_drm_vop.h
struct vop_data {
    uint32_t version;                /* VOP_VERSION(major, minor) */
    const struct vop_intr *intr;   /* 中断配置 */
    const struct vop_common *common;   /* 通用寄存器 */
    const struct vop_misc *misc;
    const struct vop_modeset *modeset;   /* 模式设置寄存器 */
    const struct vop_output *output;     /* 输出接口寄存器 */
    const struct vop_afbc *afbc;         /* AFBC 压缩 */
    const struct vop_win_yuv2yuv_data *win_yuv2yuv;
    const struct vop_win_data *win;    /* 窗口数组 */
    unsigned int win_size;           /* 窗口数量 */
    unsigned int lut_size;           /* Gamma LUT 大小 (256/1024) */

    u64 feature;                     /* VOP_FEATURE_* */
};
```

**Feature 标志：**
```c
#define VOP_FEATURE_OUTPUT_RGB10    BIT(0)   /* 支持 10bit RGB 输出 */
#define VOP_FEATURE_INTERNAL_RGB    BIT(1)   /* 内置 RGB 接口 */
```

### 2.4 寄存器抽象 — `struct vop_reg`

```c
struct vop_reg {
    uint32_t mask;       /* 字段掩码 */
    uint16_t offset;     /* 寄存器偏移 */
    uint8_t shift;       /* 字段位移 */
    bool write_mask;     /* 是否使用写掩码模式 */
    bool relaxed;        /* 是否使用 relaxed IO */
};
```

**寄存器写函数：**
```c
static void vop_reg_set(struct vop *vop, const struct vop_reg *reg,
                        uint32_t _offset, uint32_t _mask, uint32_t v,
                        const char *reg_name)
{
    int offset, mask, shift;

    offset = reg->offset + _offset;
    mask = reg->mask & _mask;
    shift = reg->shift;

    if (reg->write_mask) {
        /* RK 写掩码模式: 高 16bit 为掩码，低 16bit 为值 */
        v = ((v << shift) & 0xffff) | (mask << (shift + 16));
    } else {
        /* 常规读-改-写，使用 regsbak 缓存 */
        uint32_t cached_val = vop->regsbak[offset >> 2];
        v = (cached_val & ~(mask << shift)) | ((v & mask) << shift);
        vop->regsbak[offset >> 2] = v;
    }

    if (reg->relaxed)
        writel_relaxed(v, vop->regs + offset);
    else
        writel(v, vop->regs + offset);
}
```

**设计要点：**
- `regsbak` 数组缓存寄存器值，支持无读-改-写的快速更新
- 写掩码模式 (`write_mask`) 是 Rockchip IP 的特有机制：高 16bit 表示要修改的位
- `_offset` 参数用于 per-window 寄存器（每个窗口有独立的基址偏移）

---

## 3. VOP CRTC 回调实现

### 3.1 CRTC 回调函数表

```c
static const struct drm_crtc_funcs vop_crtc_funcs = {
    .set_config     = drm_atomic_helper_set_config,    /* Legacy 转 Atomic */
    .page_flip      = drm_atomic_helper_page_flip,
    .destroy        = vop_crtc_destroy,
    .reset          = vop_crtc_reset,
    .atomic_duplicate_state = vop_crtc_duplicate_state,
    .atomic_destroy_state   = vop_crtc_destroy_state,
    .enable_vblank  = vop_crtc_enable_vblank,
    .disable_vblank = vop_crtc_disable_vblank,
    .set_crc_source = vop_crtc_set_crc_source,
};

static const struct drm_crtc_helper_funcs vop_crtc_helper_funcs = {
    .mode_fixup     = vop_crtc_mode_fixup,
    .atomic_check   = vop_crtc_atomic_check,
    .atomic_begin   = vop_crtc_atomic_begin,
    .atomic_flush   = vop_crtc_atomic_flush,
    .atomic_enable  = vop_crtc_atomic_enable,
    .atomic_disable = vop_crtc_atomic_disable,
};
```

### 3.2 `vop_crtc_atomic_enable()` — 启用 VOP

```c
static void vop_crtc_atomic_enable(struct drm_crtc *crtc,
                                   struct drm_atomic_state *state)
{
    struct drm_crtc_state *old_state = drm_atomic_get_old_crtc_state(state, crtc);
    struct vop *vop = to_vop(crtc);
    struct rockchip_crtc_state *s = to_rockchip_crtc_state(crtc->state);
    struct drm_display_mode *adjusted_mode = &crtc->state->adjusted_mode;
    
    /* 计算显示时序参数 */
    u16 hsync_len = adjusted_mode->hsync_end - adjusted_mode->hsync_start;
    u16 hdisplay  = adjusted_mode->hdisplay;
    u16 htotal    = adjusted_mode->htotal;
    u16 hact_st   = adjusted_mode->htotal - adjusted_mode->hsync_start;
    u16 hact_end  = hact_st + hdisplay;
    u16 vdisplay  = adjusted_mode->vdisplay;
    u16 vtotal    = adjusted_mode->vtotal;
    u16 vsync_len = adjusted_mode->vsync_end - adjusted_mode->vsync_start;
    u16 vact_st   = adjusted_mode->vtotal - adjusted_mode->vsync_start;
    u16 vact_end  = vact_st + vdisplay;

    /* 1. 使能 VOP 时钟和电源 */
    ret = vop_enable(crtc, old_state);
    /*    → pm_runtime_get_sync()
     *    → vop_core_clks_enable() / clk_enable(dclk)
     *    → rockchip_drm_dma_attach_device()
     *    → 恢复 regsbak 到硬件寄存器
     *    → 禁用所有窗口 (安全初始状态)
     *    → vop_cfg_done() */

    /* 2. 配置输出接口 (根据 connector 类型) */
    pin_pol = (adjusted_mode->flags & DRM_MODE_FLAG_PHSYNC) ? BIT(HSYNC_POSITIVE) : 0;
    pin_pol |= (adjusted_mode->flags & DRM_MODE_FLAG_PVSYNC) ? BIT(VSYNC_POSITIVE) : 0;

    switch (s->output_type) {
    case DRM_MODE_CONNECTOR_LVDS:
        VOP_REG_SET(vop, output, rgb_dclk_pol, 1);
        VOP_REG_SET(vop, output, rgb_pin_pol, pin_pol);
        VOP_REG_SET(vop, output, rgb_en, 1);
        break;
    case DRM_MODE_CONNECTOR_HDMIA:
        VOP_REG_SET(vop, output, hdmi_dclk_pol, 1);
        VOP_REG_SET(vop, output, hdmi_pin_pol, pin_pol);
        VOP_REG_SET(vop, output, hdmi_en, 1);
        break;
    case DRM_MODE_CONNECTOR_DSI:
        VOP_REG_SET(vop, output, mipi_dclk_pol, 1);
        VOP_REG_SET(vop, output, mipi_pin_pol, pin_pol);
        VOP_REG_SET(vop, output, mipi_en, 1);
        VOP_REG_SET(vop, output, mipi_dual_channel_en,
                    !!(s->output_flags & ROCKCHIP_OUTPUT_DSI_DUAL));
        break;
    case DRM_MODE_CONNECTOR_DisplayPort:
        VOP_REG_SET(vop, output, dp_dclk_pol, 0);
        VOP_REG_SET(vop, output, dp_pin_pol, pin_pol);
        VOP_REG_SET(vop, output, dp_en, 1);
        break;
    /* ... eDP 等 ... */
    }

    /* 3. 处理 dithering (10bit → 8bit/6bit) */
    if (s->output_mode == ROCKCHIP_OUT_MODE_AAAA && dither_bpc <= 8)
        VOP_REG_SET(vop, common, pre_dither_down, 1);
    if (dither_bpc == 6) {
        VOP_REG_SET(vop, common, dither_down_sel, DITHER_DOWN_ALLEGRO);
        VOP_REG_SET(vop, common, dither_down_mode, RGB888_TO_RGB666);
        VOP_REG_SET(vop, common, dither_down_en, 1);
    }

    /* 4. 配置时序寄存器 */
    VOP_REG_SET(vop, modeset, htotal_pw, (htotal << 16) | hsync_len);
    VOP_REG_SET(vop, modeset, hact_st_end, (hact_st << 16) | hact_end);
    VOP_REG_SET(vop, modeset, vtotal_pw, (vtotal << 16) | vsync_len);
    VOP_REG_SET(vop, modeset, vact_st_end, (vact_st << 16) | vact_end);

    /* 5. 设置像素时钟 */
    clk_set_rate(vop->dclk, adjusted_mode->clock * 1000);

    /* 6. 退出 standby */
    VOP_REG_SET(vop, common, standby, 0);
}
```

### 3.3 `vop_crtc_atomic_flush()` — 提交配置

```c
static void vop_crtc_atomic_flush(struct drm_crtc *crtc,
                                  struct drm_atomic_state *state)
{
    struct vop *vop = to_vop(crtc);
    struct rockchip_crtc_state *s;
    struct drm_plane *plane;
    struct drm_plane_state *old_plane_state, *new_plane_state;
    int i;

    spin_lock(&vop->reg_lock);

    /* 启用/禁用 AFBC */
    s = to_rockchip_crtc_state(crtc->state);
    VOP_AFBC_SET(vop, enable, s->enable_afbc);

    /* 关键：写 cfg_done 寄存器，硬件在下一帧开始时应用配置 */
    vop_cfg_done(vop);

    spin_unlock(&vop->reg_lock);

    /* 等待 ISR 处理完毕，避免误报 flip 完成 */
    vop_wait_for_irq_handler(vop);

    /* 保存 event，在 vblank ISR 中发送 */
    spin_lock_irq(&crtc->dev->event_lock);
    if (crtc->state->event) {
        drm_crtc_vblank_get(crtc);
        vop->event = crtc->state->event;
        crtc->state->event = NULL;
    }
    spin_unlock_irq(&crtc->dev->event_lock);

    /* 排队释放旧 framebuffer */
    for_each_oldnew_plane_in_state(old_state, plane, old_plane_state,
                                   new_plane_state, i) {
        if (old_plane_state->fb && old_plane_state->fb != new_plane_state->fb) {
            drm_framebuffer_get(old_plane_state->fb);
            drm_crtc_vblank_get(crtc);
            drm_flip_work_queue(&vop->fb_unref_work, old_plane_state->fb);
            set_bit(VOP_PENDING_FB_UNREF, &vop->pending);
        }
    }
}
```

### 3.4 `vop_crtc_atomic_disable()` — 禁用 VOP

```c
static void vop_crtc_atomic_disable(struct drm_crtc *crtc,
                                    struct drm_atomic_state *state)
{
    struct vop *vop = to_vop(crtc);

    /* Self-refresh 模式下仅禁用窗口 */
    if (crtc->state->self_refresh_active)
        rockchip_drm_set_win_enabled(crtc, false);

    mutex_lock(&vop->vop_lock);

    drm_crtc_vblank_off(crtc);

    /* 等待 DSP hold 完成 (当前帧结束) */
    reinit_completion(&vop->dsp_hold_completion);
    vop_dsp_hold_valid_irq_enable(vop);
    VOP_REG_SET(vop, common, standby, 1);   /* 进入 standby */
    wait_for_completion_timeout(&vop->dsp_hold_completion, msecs_to_jiffies(200));
    vop_dsp_hold_valid_irq_disable(vop);

    vop->is_enabled = false;

    /* 安全后分离 IOMMU */
    rockchip_drm_dma_detach_device(vop->drm_dev, vop->dev);
    clk_disable(vop->dclk);
    vop_core_clks_disable(vop);
    pm_runtime_put(vop->dev);

    mutex_unlock(&vop->vop_lock);

    /* 如果有事件待发送，立即发送 */
    if (crtc->state->event && !crtc->state->active) {
        spin_lock_irq(&crtc->dev->event_lock);
        drm_crtc_send_vblank_event(crtc, crtc->state->event);
        spin_unlock_irq(&crtc->dev->event_lock);
        crtc->state->event = NULL;
    }
}
```

---

## 4. VOP Plane 回调实现

### 4.1 Plane 回调函数表

```c
static const struct drm_plane_funcs vop_plane_funcs = {
    .update_plane   = drm_atomic_helper_update_plane,
    .disable_plane  = drm_atomic_helper_disable_plane,
    .destroy        = vop_plane_destroy,
    .reset          = vop_plane_reset,
    .atomic_duplicate_state = vop_plane_duplicate_state,
    .atomic_destroy_state   = vop_plane_destroy_state,
    .atomic_set_property    = vop_plane_set_property,
    .atomic_get_property    = vop_plane_get_property,
    .format_mod_supported   = rockchip_mod_supported,
};

static const struct drm_plane_helper_funcs plane_helper_funcs = {
    .atomic_check  = vop_plane_atomic_check,
    .atomic_update = vop_plane_atomic_update,
    .atomic_disable = vop_plane_atomic_disable,
};
```

### 4.2 `vop_plane_atomic_check()` — Plane 状态验证

```c
static int vop_plane_atomic_check(struct drm_plane *plane,
                                    struct drm_atomic_state *state)
{
    struct drm_plane_state *new_plane_state = drm_atomic_get_new_plane_state(state, plane);
    struct drm_crtc *crtc = new_plane_state->crtc;
    struct drm_crtc_state *crtc_state;
    struct drm_framebuffer *fb = new_plane_state->fb;
    struct vop_win *vop_win = to_vop_win(plane);
    const struct vop_win_data *win = vop_win->data;
    
    /* 缩放范围限制 (1/8x ~ 8x) */
    int min_scale = win->phy->scl ? FRAC_16_16(1, 8) : DRM_PLANE_NO_SCALING;
    int max_scale = win->phy->scl ? FRAC_16_16(8, 1) : DRM_PLANE_NO_SCALING;

    crtc_state = drm_atomic_get_existing_crtc_state(state, crtc);
    
    /* 通用平面状态检查 (裁剪、缩放、可见性) */
    ret = drm_atomic_helper_check_plane_state(new_plane_state, crtc_state,
                                              min_scale, max_scale, true, true);
    if (ret) return ret;
    if (!new_plane_state->visible) return 0;

    /* 格式支持检查 */
    ret = vop_convert_format(fb->format->format);
    if (ret < 0) return ret;

    /* YUV 格式约束 */
    if (fb->format->is_yuv && ((new_plane_state->src.x1 >> 16) % 2))
        return -EINVAL;  /* YUV x 坐标必须为偶数 */
    if (fb->format->is_yuv && new_plane_state->rotation & DRM_MODE_REFLECT_Y)
        return -EINVAL;  /* YUV 不支持 Y 镜像 */

    /* AFBC 约束 */
    if (rockchip_afbc(fb->modifier)) {
        if (!vop->data->afbc) return -EINVAL;
        if (new_plane_state->src.x1 || new_plane_state->src.y1)
            return -EINVAL;  /* AFBC 不支持偏移 */
        if (new_plane_state->rotation && new_plane_state->rotation != DRM_MODE_ROTATE_0)
            return -EINVAL;  /* AFBC 不支持旋转 */
    }
    return 0;
}
```

### 4.3 `vop_plane_atomic_update()` — 更新 Plane 寄存器

```c
static void vop_plane_atomic_update(struct drm_plane *plane,
                                     struct drm_atomic_state *state)
{
    struct drm_plane_state *new_state = drm_atomic_get_new_plane_state(state, plane);
    struct vop_win *vop_win = to_vop_win(plane);
    const struct vop_win_data *win = vop_win->data;
    struct vop *vop = to_vop(new_state->crtc);
    struct drm_framebuffer *fb = new_state->fb;
    struct drm_rect *src = &new_state->src;
    struct drm_rect *dest = &new_state->dst;
    
    int win_index = VOP_WIN_TO_INDEX(vop_win);
    int format = vop_convert_format(fb->format->format);
    int is_yuv = fb->format->is_yuv;

    /* 计算源/目标尺寸 */
    actual_w = drm_rect_width(src) >> 16;
    actual_h = drm_rect_height(src) >> 16;
    act_info = (actual_h - 1) << 16 | ((actual_w - 1) & 0xffff);
    dsp_info = (drm_rect_height(dest) - 1) << 16 | (drm_rect_width(dest) - 1);
    
    /* 计算显示起始位置 (含 blanking 偏移) */
    dsp_stx = dest->x1 + crtc->mode.htotal - crtc->mode.hsync_start;
    dsp_sty = dest->y1 + crtc->mode.vtotal - crtc->mode.vsync_start;
    dsp_st = dsp_sty << 16 | (dsp_stx & 0xffff);

    /* 计算 DMA 地址 (包含 framebuffer 偏移) */
    offset = (src->x1 >> 16) * fb->format->cpp[0];
    offset += (src->y1 >> 16) * fb->pitches[0];
    dma_addr = rk_obj->dma_addr + offset + fb->offsets[0];

    /* Y 镜像时调整起始地址到最后一行 */
    if (new_state->rotation & DRM_MODE_REFLECT_Y)
        dma_addr += (actual_h - 1) * fb->pitches[0];

    spin_lock(&vop->reg_lock);

    /* AFBC 配置 */
    if (rockchip_afbc(fb->modifier)) {
        int afbc_format = vop_convert_afbc_format(fb->format->format);
        VOP_AFBC_SET(vop, format, afbc_format | AFBC_TILE_16x16);
        VOP_AFBC_SET(vop, win_sel, win_index);
        VOP_AFBC_SET(vop, hdr_ptr, dma_addr);
        VOP_AFBC_SET(vop, pic_size, act_info);
    }

    /* 窗口基本配置 */
    VOP_WIN_SET(vop, win, format, format);
    VOP_WIN_SET(vop, win, yrgb_vir, DIV_ROUND_UP(fb->pitches[0], 4));
    VOP_WIN_SET(vop, win, yrgb_mst, dma_addr);
    VOP_WIN_SET(vop, win, y_mir_en,
                (new_state->rotation & DRM_MODE_REFLECT_Y) ? 1 : 0);
    VOP_WIN_SET(vop, win, x_mir_en,
                (new_state->rotation & DRM_MODE_REFLECT_X) ? 1 : 0);

    /* YUV 平面配置 */
    if (is_yuv) {
        uv_obj = fb->obj[1];
        offset = (src->x1 >> 16) * fb->format->cpp[1] / fb->format->hsub;
        offset += (src->y1 >> 16) * fb->pitches[1] / fb->format->vsub;
        dma_addr = rk_uv_obj->dma_addr + offset + fb->offsets[1];
        VOP_WIN_SET(vop, win, uv_vir, DIV_ROUND_UP(fb->pitches[1], 4));
        VOP_WIN_SET(vop, win, uv_mst, dma_addr);

        /* 加载 BT.601 YUV→RGB 系数 */
        for (i = 0; i < NUM_YUV2YUV_COEFFICIENTS; i++)
            VOP_WIN_YUV2YUV_COEFFICIENT_SET(vop, win_yuv2yuv,
                                            y2r_coefficients[i], bt601_yuv2rgb[i]);
        VOP_WIN_SET(vop, win, uv_swap, has_uv_swapped(fb->format->format));
    }

    /* 缩放因子 */
    if (win->phy->scl)
        scl_vop_cal_scl_fac(vop, win, actual_w, actual_h,
                            drm_rect_width(dest), drm_rect_height(dest), fb->format);

    /* 窗口几何 */
    VOP_WIN_SET(vop, win, act_info, act_info);
    VOP_WIN_SET(vop, win, dsp_info, dsp_info);
    VOP_WIN_SET(vop, win, dsp_st, dsp_st);
    VOP_WIN_SET(vop, win, rb_swap, has_rb_swapped(fb->format->format));

    /* Alpha 混合 (仅 overlay 窗口) */
    if (fb->format->has_alpha && win_index > 0) {
        VOP_WIN_SET(vop, win, dst_alpha_ctl, DST_FACTOR_M0(ALPHA_SRC_INVERSE));
        val = SRC_ALPHA_EN(1) | SRC_COLOR_M0(ALPHA_SRC_PRE_MUL) |
              SRC_ALPHA_M0(ALPHA_STRAIGHT) | SRC_BLEND_M0(ALPHA_PER_PIX) |
              SRC_ALPHA_CAL_M0(ALPHA_NO_SATURATION) | SRC_FACTOR_M0(ALPHA_ONE);
        VOP_WIN_SET(vop, win, src_alpha_ctl, val);
        VOP_WIN_SET(vop, win, alpha_en, 1);
    } else {
        VOP_WIN_SET(vop, win, src_alpha_ctl, SRC_ALPHA_EN(0));
        VOP_WIN_SET(vop, win, alpha_en, 0);
    }

    /* 启用窗口 */
    VOP_WIN_SET(vop, win, enable, 1);
    vop->win_enabled |= BIT(win_index);
    
    spin_unlock(&vop->reg_lock);
}
```

---

## 5. VOP 绑定与初始化

### 5.1 `vop_bind()` — Component 绑定入口

```c
static int vop_bind(struct device *dev, struct device *master, void *data)
{
    struct platform_device *pdev = to_platform_device(dev);
    const struct vop_data *vop_data;
    struct drm_device *drm_dev = data;
    struct vop *vop;
    struct resource *res;
    int ret, irq;

    /* 1. 从 device tree 匹配硬件描述数据 */
    vop_data = of_device_get_match_data(dev);

    /* 2. 分配 vop + win 柔性数组 */
    vop = devm_kzalloc(dev, struct_size(vop, win, vop_data->win_size), GFP_KERNEL);
    vop->dev = dev;
    vop->data = vop_data;
    vop->drm_dev = drm_dev;

    /* 3. 初始化窗口描述 */
    vop_win_init(vop);

    /* 4. 映射寄存器 */
    res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
    vop->regs = devm_ioremap_resource(dev, res);
    vop->len = resource_size(res);

    /* 5. 映射 Gamma LUT 寄存器 (可选) */
    res = platform_get_resource(pdev, IORESOURCE_MEM, 1);
    if (res) {
        vop->lut_regs = devm_ioremap_resource(dev, res);
    }

    /* 6. 分配寄存器备份 */
    vop->regsbak = devm_kzalloc(dev, vop->len, GFP_KERNEL);

    /* 7. 获取 IRQ */
    irq = platform_get_irq(pdev, 0);
    vop->irq = irq;

    /* 8. 初始化锁 */
    spin_lock_init(&vop->reg_lock);
    spin_lock_init(&vop->irq_lock);
    mutex_init(&vop->vop_lock);

    /* 9. 创建 CRTC + Planes */
    ret = vop_create_crtc(vop);

    /* 10. 使能 runtime PM */
    pm_runtime_enable(&pdev->dev);

    /* 11. 初始化硬件 */
    ret = vop_initial(vop);

    /* 12. 注册 ISR */
    ret = devm_request_irq(dev, vop->irq, vop_isr, IRQF_SHARED, dev_name(dev), vop);

    /* 13. 可选: 初始化内部 RGB */
    if (vop->data->feature & VOP_FEATURE_INTERNAL_RGB)
        vop->rgb = rockchip_rgb_init(dev, &vop->crtc, vop->drm_dev);

    /* 14. 初始化 DMA 设备 */
    rockchip_drm_dma_init_device(drm_dev, dev);
    return 0;
}
```

### 5.2 `vop_create_crtc()` — 创建 CRTC 和 Planes

```c
static int vop_create_crtc(struct vop *vop)
{
    const struct vop_data *vop_data = vop->data;
    struct drm_device *drm_dev = vop->drm_dev;
    struct drm_plane *primary = NULL, *cursor = NULL, *plane;
    struct drm_crtc *crtc = &vop->crtc;
    int ret, i;

    /* Step 1: 先创建 primary 和 cursor plane */
    for (i = 0; i < vop_data->win_size; i++) {
        struct vop_win *vop_win = &vop->win[i];
        const struct vop_win_data *win_data = vop_win->data;

        if (win_data->type != DRM_PLANE_TYPE_PRIMARY &&
            win_data->type != DRM_PLANE_TYPE_CURSOR)
            continue;

        ret = drm_universal_plane_init(drm_dev, &vop_win->base, 0,
                                       &vop_plane_funcs,
                                       win_data->phy->data_formats,
                                       win_data->phy->nformats,
                                       win_data->phy->format_modifiers,
                                       win_data->type, NULL);
        drm_plane_helper_add(&vop_win->base, &plane_helper_funcs);
        vop_plane_add_properties(&vop_win->base, win_data);
        
        if (plane->type == DRM_PLANE_TYPE_PRIMARY) primary = plane;
        else if (plane->type == DRM_PLANE_TYPE_CURSOR) cursor = plane;
    }

    /* Step 2: 创建 CRTC */
    ret = drm_crtc_init_with_planes(drm_dev, crtc, primary, cursor,
                                    &vop_crtc_funcs, NULL);
    drm_crtc_helper_add(crtc, &vop_crtc_helper_funcs);

    /* 设置 Gamma */
    if (vop->lut_regs) {
        drm_mode_crtc_set_gamma_size(crtc, vop_data->lut_size);
        drm_crtc_enable_color_mgmt(crtc, 0, false, vop_data->lut_size);
    }

    /* Step 3: 创建 overlay planes */
    for (i = 0; i < vop_data->win_size; i++) {
        struct vop_win *vop_win = &vop->win[i];
        const struct vop_win_data *win_data = vop_win->data;
        unsigned long possible_crtcs = drm_crtc_mask(crtc);

        if (win_data->type != DRM_PLANE_TYPE_OVERLAY)
            continue;

        ret = drm_universal_plane_init(drm_dev, &vop_win->base,
                                       possible_crtcs,   /* 只能绑定到此 CRTC */
                                       &vop_plane_funcs,
                                       win_data->phy->data_formats,
                                       win_data->phy->nformats,
                                       win_data->phy->format_modifiers,
                                       win_data->type, NULL);
        drm_plane_helper_add(&vop_win->base, &plane_helper_funcs);
        vop_plane_add_properties(&vop_win->base, win_data);
    }

    /* Step 4: 获取 DT "port" 节点 (用于 of_graph 遍历输出链路) */
    port = of_get_child_by_name(dev->of_node, "port");
    crtc->port = port;

    /* Step 5: 初始化 flip work 和 completion */
    drm_flip_work_init(&vop->fb_unref_work, "fb_unref", vop_fb_unref_worker);
    init_completion(&vop->dsp_hold_completion);
    init_completion(&vop->line_flag_completion);

    /* Step 6: 初始化 self-refresh helper */
    drm_self_refresh_helper_init(crtc);

    return 0;
}
```

**关键设计细节：**
- Primary/Cursor plane 初始化时 `possible_crtcs = 0`，因为 `drm_crtc_init_with_planes()` 会自动设置
- Overlay plane 初始化时 `possible_crtcs = drm_crtc_mask(crtc)`，限制只能绑定到该 CRTC
- `crtc->port` 保存 DT `port` 节点，供 `of_graph` 解析显示输出拓扑

---

## 6. `struct rockchip_crtc_state` — 扩展的 CRTC 状态

```c
// rockchip_drm_drv.h
struct rockchip_crtc_state {
    struct drm_crtc_state base;      /* 必须放第一个，用于 container_of */
    int output_type;                 /* 输出连接器类型 */
    int output_mode;                 /* 输出模式 (P888/P666/P565/AAAA) */
    int output_bpc;                  /* 输出位深 */
    int output_flags;                /* ROCKCHIP_OUTPUT_* 标志 */
    bool enable_afbc;                /* 是否启用 AFBC */
    u32 bus_format;                  /* 总线像素格式 */
    u32 bus_flags;                   /* 总线信号标志 */
    int color_space;                 /* 色彩空间 */
};

#define to_rockchip_crtc_state(s) \
    container_of(s, struct rockchip_crtc_state, base)
```

**扩展状态的使用场景：**
- `output_type` 由 encoder/bridge 在 `atomic_check` 中设置，VOP `atomic_enable` 根据它选择输出接口
- `output_mode` 控制 VOP 输出格式（如 `ROCKCHIP_OUT_MODE_AAAA` 表示 10bit）
- `enable_afbc` 由 `vop_crtc_atomic_check()` 根据 plane 的 AFBC 使用情况设置

---

## 7. 设备树绑定 (RK3588)

### 7.1 典型 RK3588 设备树节点

```dts
/* display-subsystem: DRM master */
display_subsystem: display-subsystem {
    compatible = "rockchip,display-subsystem";
    ports = <&vop_out>, <&vop2_out>;   /* 引用所有 VOP 的 port 节点 */
};

/* VOP2 (RK3588 主显示控制器) */
vop2: vop@2d00000 {
    compatible = "rockchip,rk3588-vop2";
    reg = <0x0 0x02d00000 0x0 0x200000>;
    interrupts = <GIC_SPI 128 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru DCLK_VOP0>, <&cru DCLK_VOP1>, <&cru DCLK_VOP2>,
             <&cru HCLK_VOP>, <&cru ACLK_VOP>, <&cru PCLK_VOP>;
    resets = <&cru SRST_HCLK_VOP>, <&cru SRST_ACLK_VOP>, <&cru SRST_DCLK_VOP0>;

    /* 输出端口 (of_graph) */
    vop2_out: port {
        #address-cells = <1>;
        #size-cells = <0>;

        /* 到 HDMI0 */
        vop2_out_hdmi0: endpoint@0 {
            reg = <0>;
            remote-endpoint = <&hdmi0_in_vop2>;
        };
        /* 到 DP0 */
        vop2_out_dp0: endpoint@1 {
            reg = <1>;
            remote-endpoint = <&dp0_in_vop2>;
        };
        /* 到 MIPI-DSI0 */
        vop2_out_dsi0: endpoint@2 {
            reg = <2>;
            remote-endpoint = <&dsi0_in_vop2>;
        };
    };
};

/* HDMI 控制器 */
hdmi0: hdmi@2d00000 {
    compatible = "rockchip,rk3588-dw-hdmi";
    ...
    ports {
        hdmi0_in: port@0 {
            reg = <0>;
            #address-cells = <1>;
            #size-cells = <0>;
            hdmi0_in_vop2: endpoint@0 {
                reg = <0>;
                remote-endpoint = <&vop2_out_hdmi0>;
            };
        };
        hdmi0_out: port@1 {
            reg = <1>;
            hdmi0_out_tmds: endpoint@0 {
                reg = <0>;
                remote-endpoint = <&hdmi_connector_in>;
            };
        };
    };
};

/* MIPI-DSI 控制器 */
dsi0: mipi_dsi@2d00000 {
    compatible = "rockchip,rk3588-mipi-dsi";
    ...
    ports {
        dsi0_in: port@0 {
            reg = <0>;
            dsi0_in_vop2: endpoint@0 {
                remote-endpoint = <&vop2_out_dsi0>;
            };
        };
        dsi0_out: port@1 {
            reg = <1>;
            dsi0_out_panel: endpoint@0 {
                remote-endpoint = <&panel_in_dsi>;
            };
        };
    };
};
```

### 7.2 of_graph 拓扑解析

```
VOP2 Port ──→ Endpoint@0 ──→ HDMI0 Port@0 ──→ HDMI0 Port@1 ──→ Connector
        │
        ├──→ Endpoint@1 ──→ DP0 Port@0 ──→ DP0 Port@1 ──→ Connector
        │
        └──→ Endpoint@2 ──→ DSI0 Port@0 ──→ DSI0 Port@1 ──→ Panel/Bridge
```

DRM core 使用 `of_graph` 解析此拓扑：
- `drm_of_find_possible_crtcs()` 从 connector/encoder 的 DT 节点反向找到可绑定的 VOP/CRTC
- `rockchip_drm_encoder_set_crtc_endpoint_id()` 解析 encoder 的 endpoint ID

---

## 8. 中断与 Vblank

### 8.1 VOP 中断类型

```c
// rockchip_drm_vop.h
#define DSP_HOLD_VALID_INTR    (1 << 0)   /* DSP hold 有效 (standby 完成) */
#define FS_INTR                (1 << 1)   /* Frame Start (新帧开始) */
#define LINE_FLAG_INTR         (1 << 2)   /* 指定行标志 */
#define BUS_ERROR_INTR         (1 << 3)   /* 总线错误 */
```

### 8.2 ISR 关键流程

```c
static irqreturn_t vop_isr(int irq, void *data)
{
    struct vop *vop = data;
    uint32_t intr, clear_irq = 0;
    int ret = IRQ_NONE;

    intr = VOP_INTR_GET_TYPE(vop, status, INTR_MASK);

    /* Frame Start 中断 → Vblank */
    if (intr & FS_INTR) {
        drm_crtc_handle_vblank(&vop->crtc);   /* 发送 vblank 事件 */
        
        /* 发送 pending page-flip 事件 */
        if (vop->event) {
            drm_crtc_send_vblank_event(&vop->crtc, vop->event);
            vop->event = NULL;
            drm_crtc_vblank_put(&vop->crtc);
        }
        
        /* 清理旧 framebuffer */
        if (test_bit(VOP_PENDING_FB_UNREF, &vop->pending))
            drm_flip_work_commit(&vop->fb_unref_work);
            
        clear_irq |= FS_INTR;
        ret = IRQ_HANDLED;
    }

    /* DSP Hold 中断 */
    if (intr & DSP_HOLD_VALID_INTR) {
        complete(&vop->dsp_hold_completion);
        clear_irq |= DSP_HOLD_VALID_INTR;
        ret = IRQ_HANDLED;
    }

    /* Line Flag 中断 */
    if (intr & LINE_FLAG_INTR) {
        complete(&vop->line_flag_completion);
        clear_irq |= LINE_FLAG_INTR;
        ret = IRQ_HANDLED;
    }

    /* 清除已处理中断 */
    if (clear_irq)
        VOP_INTR_SET_TYPE(vop, clear, clear_irq, 1);

    return ret;
}
```

---

## 9. RK3588 VOP2 与 VOP 的差异

虽然本分析基于 `rockchip_drm_vop.c` (VOP1 代代码)，但 **RK3588 实际使用 VOP2** (`rockchip_drm_vop2.c`)：

| 特性 | VOP (RK3288/RK3399) | VOP2 (RK3588) |
|------|---------------------|---------------|
| CRTC 数量 | 1 | 3 (Cluster0/1/2) |
| 最大分辨率 | 4K@60 | 8K@30 / 4K@120 |
| Plane 数量 | 5 | 6+ |
| AFBC | 支持 | 支持 |
| 10bit 输出 | 部分支持 | 完整支持 |
| HDR | 无 | 支持 |
| DSC | 无 | 支持 (Display Stream Compression) |
| 多屏独立 | 不支持 | 支持 (3 路独立输出) |

**架构演进：** VOP2 本质上是在 VOP1 的设计模式上扩展了多 CRTC 和多集群 (Cluster) 的概念，每个 Cluster 包含独立的合成器、scaler 和输出接口。

---

## 10. 关键调用链速查

| 操作 | 入口函数 | 文件 |
|------|---------|------|
| DRM 模块初始化 | `rockchip_drm_init()` | `rockchip_drm_drv.c` |
| 平台 probe | `rockchip_drm_platform_probe()` | `rockchip_drm_drv.c` |
| Component master bind | `rockchip_drm_bind()` | `rockchip_drm_drv.c` |
| VOP component bind | `vop_bind()` | `rockchip_drm_vop.c` |
| 创建 CRTC/Planes | `vop_create_crtc()` | `rockchip_drm_vop.c` |
| 初始化窗口 | `vop_win_init()` | `rockchip_drm_vop.c` |
| CRTC 使能 | `vop_crtc_atomic_enable()` | `rockchip_drm_vop.c` |
| CRTC 禁用 | `vop_crtc_atomic_disable()` | `rockchip_drm_vop.c` |
| CRTC flush | `vop_crtc_atomic_flush()` | `rockchip_drm_vop.c` |
| CRTC check | `vop_crtc_atomic_check()` | `rockchip_drm_vop.c` |
| Plane check | `vop_plane_atomic_check()` | `rockchip_drm_vop.c` |
| Plane update | `vop_plane_atomic_update()` | `rockchip_drm_vop.c` |
| Plane disable | `vop_plane_atomic_disable()` | `rockchip_drm_vop.c` |
| VOP 中断处理 | `vop_isr()` | `rockchip_drm_vop.c` |
| VOP 时钟使能 | `vop_enable()` | `rockchip_drm_vop.c` |
| IOMMU 初始化 | `rockchip_drm_init_iommu()` | `rockchip_drm_drv.c` |
| DMA 设备附加 | `rockchip_drm_dma_attach_device()` | `rockchip_drm_drv.c` |

---

*Part 3 完成。接下来 Part 4 将分析 Atomic Commit 流程。*

# Part 2: KMS 子系统 — CRTC + Plane + Connector + Encoder

> 源码范围: `drivers/gpu/drm/drm_crtc.c`, `drm_plane.c`, `drm_connector.c`, `drm_encoder.c`  
> 头文件: `include/drm/drm_crtc.h`, `drm_plane.h`, `drm_connector.h`, `drm_encoder.h`  
> 分析平台: RK3588 (Linux 内核源码)

---

## 1. KMS 架构总览

Kernel Mode Setting (KMS) 是 DRM 中负责显示模式设置的核心子系统。它抽象了显示管线的四个关键组件：

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                              KMS Display Pipeline                              │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                              │
│   ┌──────────┐    ┌──────────┐    ┌──────────┐    ┌──────────┐              │
│   │  Plane 0 │    │  Plane 1 │    │  Plane 2 │    │  Plane N │   (Overlay) │
│   │(Primary) │    │(Overlay) │    │ (Cursor) │    │(Overlay) │              │
│   └────┬─────┘    └────┬─────┘    └────┬─────┘    └────┬─────┘              │
│        │               │               │               │                    │
│        └───────────────┴───────┬───────┴───────────────┘                      │
│                                ▼                                             │
│                        ┌───────────────┐                                     │
│                        │     CRTC      │  ← 合成/扫描输出控制器               │
│                        │ (Mode + Blend)│                                     │
│                        └───────┬───────┘                                     │
│                                │                                             │
│                        ┌───────┴───────┐                                     │
│                        │    Encoder    │  ← 信号格式转换器                    │
│                        │ (TMDS/LVDS/   │    (TMDS/LVDS/DSI/DPI)             │
│                        │  DSI/DPI...)  │                                     │
│                        └───────┬───────┘                                     │
│                                │                                             │
│                        ┌───────┴───────┐                                     │
│                        │   Connector   │  ← 物理连接器                        │
│                        │ (HDMI/DP/     │    (HDMI/DP/MIPI-DSI/LVDS)         │
│                        │  MIPI-DSI...) │                                     │
│                        └───────────────┘                                     │
│                                                                              │
└─────────────────────────────────────────────────────────────────────────────┘
```

**数据流向：** `Framebuffer → Plane → CRTC (合成/blend) → Encoder (信号转换) → Connector (物理输出)`

---

## 2. CRTC (CRT Controller)

### 2.1 `struct drm_crtc` — 扫描输出控制器

定义于 `include/drm/drm_crtc.h`

```c
struct drm_crtc {
    struct drm_device *dev;
    struct device_node *port;        /* OF node for drm_of_find_possible_crtcs() */
    struct list_head head;           /* mode_config.crtc_list */
    char *name;
    struct drm_modeset_lock mutex;   /* 保护 CRTC 状态 */
    struct drm_mode_object base;     /* KMS 对象基类 (ID 追踪) */
    
    struct drm_plane *primary;       /* Legacy: primary plane */
    struct drm_plane *cursor;        /* Legacy: cursor plane */
    unsigned index;                  /* 数组索引位置 */
    int cursor_x, cursor_y;          /* Legacy cursor 位置 */
    
    bool enabled;                    /* Legacy: 是否启用 */
    struct drm_display_mode mode;    /* Legacy: 当前模式 */
    struct drm_display_mode hwmode;  /* Legacy: 硬件实际模式 */
    int x, y;                        /* Legacy: 屏幕位置 */
    
    const struct drm_crtc_funcs *funcs;
    uint32_t gamma_size;
    uint16_t *gamma_store;
    const struct drm_crtc_helper_funcs *helper_private;
    struct drm_object_properties properties;
    struct drm_property *scaling_filter_property;
    
    struct drm_crtc_state *state;    /* [ATOMIC] 当前原子状态 */
    struct list_head commit_list;    /* 待处理 commit 队列 */
    spinlock_t commit_lock;
    struct dentry *debugfs_entry;
    struct drm_crtc_crc crc;
    
    /* Fence 相关 (用于同步) */
    unsigned int fence_context;
    spinlock_t fence_lock;
    unsigned long fence_seqno;
    char timeline_name[32];
    struct drm_self_refresh_data *self_refresh_data;
};
```

### 2.2 `struct drm_crtc_state` — 可变 CRTC 状态

```c
struct drm_crtc_state {
    struct drm_crtc *crtc;
    
    bool enable;                     /* 资源预留开关 (gates all other state) */
    bool active;                     /* 实际硬件显示状态 (DPMS) */
    
    /* 变更追踪标志 (用于 atomic commit 流程控制) */
    bool planes_changed : 1;
    bool mode_changed : 1;
    bool active_changed : 1;
    bool connectors_changed : 1;
    bool zpos_changed : 1;
    bool color_mgmt_changed : 1;
    bool no_vblank : 1;              /* 无法产生 vblank 事件 */
    
    /* 关联对象的位掩码 */
    u32 plane_mask;                  /* 绑定到此 CRTC 的 planes */
    u32 connector_mask;              /* 绑定到此 CRTC 的 connectors */
    u32 encoder_mask;                /* 绑定到此 CRTC 的 encoders */
    
    struct drm_display_mode adjusted_mode; /* 内部显示时序 (硬件实际值) */
    struct drm_display_mode mode;    /* userspace 请求的模式 */
    struct drm_property_blob *mode_blob;   /* atomic: MODE_ID blob */
    
    /* 颜色管理 */
    struct drm_property_blob *degamma_lut;
    struct drm_property_blob *ctm;   /* Color Transformation Matrix */
    struct drm_property_blob *gamma_lut;
    
    u32 target_vblank;
    bool async_flip;
    bool vrr_enabled;
    bool self_refresh_active;
    enum drm_scaling_filter scaling_filter;
    
    struct drm_pending_vblank_event *event; /* 完成事件 */
    struct drm_crtc_commit *commit;  /* Commit 追踪 */
    struct drm_atomic_state *state;  /* 全局 atomic state 回指 */
};
```

**`enable` vs `active` 的微妙区别：**
- `enable` 控制共享资源的预留（如内存带宽、时钟）。如果 `enable=false`，所有其他状态无效
- `active` 控制实际硬件扫描输出状态（DPMS）。`active=false` 但 `enable=true` 时，资源仍被预留，userspace 期望 DPMS ON 永远成功
- 驱动在 `atomic_check` 中**不得**用 `active` 拒绝 commit，但可用 `enable`

### 2.3 `struct drm_crtc_funcs` — CRTC 回调

```c
struct drm_crtc_funcs {
    void (*reset)(struct drm_crtc *crtc);
    
    /* Legacy 回调 (atomic 驱动通过 helpers 实现) */
    int (*cursor_set)(struct drm_crtc *, struct drm_file *, uint32_t handle,
                      uint32_t width, uint32_t height);
    int (*cursor_set2)(...);         /* 含 hotspot */
    int (*cursor_move)(struct drm_crtc *, int x, int y);
    int (*gamma_set)(struct drm_crtc *, u16 *r, u16 *g, u16 *b,
                     uint32_t size, struct drm_modeset_acquire_ctx *);
    void (*destroy)(struct drm_crtc *crtc);
    int (*set_config)(struct drm_mode_set *set, struct drm_modeset_acquire_ctx *);
    int (*page_flip)(struct drm_crtc *, struct drm_framebuffer *,
                     struct drm_pending_vblank_event *, uint32_t flags,
                     struct drm_modeset_acquire_ctx *);
    int (*page_flip_target)(...);    /* 带目标 vblank */
    int (*set_property)(...);
    
    /* Atomic 必需回调 */
    struct drm_crtc_state *(*atomic_duplicate_state)(struct drm_crtc *);
    void (*atomic_destroy_state)(struct drm_crtc *, struct drm_crtc_state *);
    int (*atomic_set_property)(struct drm_crtc *, struct drm_crtc_state *,
                              struct drm_property *, uint64_t val);
    int (*atomic_get_property)(...);
    
    int (*late_register)(struct drm_crtc *crtc);
    void (*early_unregister)(struct drm_crtc *crtc);
    
    /* CRC (测试用) */
    int (*set_crc_source)(struct drm_crtc *, const char *source);
    int (*verify_crc_source)(...);
    const char *const *(*get_crc_sources)(...);
    
    void (*atomic_print_state)(...);
    
    /* Vblank */
    u32 (*get_vblank_counter)(struct drm_crtc *crtc);
    int (*enable_vblank)(struct drm_crtc *crtc);
    void (*disable_vblank)(struct drm_crtc *crtc);
    bool (*get_vblank_timestamp)(...);
};
```

### 2.4 CRTC 初始化 — `drm_crtc_init_with_planes()`

```c
// drivers/gpu/drm/drm_crtc.c
static int __drm_crtc_init_with_planes(struct drm_device *dev, struct drm_crtc *crtc,
                                       struct drm_plane *primary,
                                       struct drm_plane *cursor,
                                       const struct drm_crtc_funcs *funcs,
                                       const char *name, va_list ap)
{
    struct drm_mode_config *config = &dev->mode_config;
    int ret;

    WARN_ON(primary && primary->type != DRM_PLANE_TYPE_PRIMARY);
    WARN_ON(cursor && cursor->type != DRM_PLANE_TYPE_CURSOR);

    /* CRTC index 用于 32bit 位掩码，最多 32 个 */
    if (WARN_ON(config->num_crtc >= 32))
        return -EINVAL;

    /* Atomic 驱动必须实现 state duplicate/destroy */
    WARN_ON(drm_drv_uses_atomic_modeset(dev) &&
            (!funcs->atomic_destroy_state || !funcs->atomic_duplicate_state));

    crtc->dev = dev;
    crtc->funcs = funcs;
    INIT_LIST_HEAD(&crtc->commit_list);
    spin_lock_init(&crtc->commit_lock);
    drm_modeset_lock_init(&crtc->mutex);

    /* 注册为 KMS 对象，分配 ID */
    ret = drm_mode_object_add(dev, &crtc->base, DRM_MODE_OBJECT_CRTC);
    if (ret)
        return ret;

    crtc->name = kasprintf(GFP_KERNEL, "crtc-%d", drm_num_crtcs(dev));
    
    /* Fence 上下文分配 (用于同步) */
    crtc->fence_context = dma_fence_context_alloc(1);
    spin_lock_init(&crtc->fence_lock);
    snprintf(crtc->timeline_name, sizeof(crtc->timeline_name),
             "CRTC:%d-%s", crtc->base.id, crtc->name);

    crtc->base.properties = &crtc->properties;
    list_add_tail(&crtc->head, &config->crtc_list);
    crtc->index = config->num_crtc++;

    crtc->primary = primary;
    crtc->cursor = cursor;
    
    /* ... 创建标准属性 (ACTIVE, MODE_ID, SCALING_FILTER) ... */
    
    return 0;
}
```

---

## 3. Plane (图层)

### 3.1 `struct drm_plane` — 图层控制器

定义于 `include/drm/drm_plane.h`

```c
struct drm_plane {
    struct drm_device *dev;
    struct list_head head;           /* mode_config.plane_list */
    char *name;
    struct drm_modeset_lock mutex;   /* 保护 plane state */
    struct drm_mode_object base;
    
    uint32_t possible_crtcs;           /* 可绑定的 CRTC 位掩码 */
    uint32_t *format_types;          /* 支持的像素格式 */
    unsigned int format_count;
    bool format_default;
    uint64_t *modifiers;             /* 支持的 format modifier */
    unsigned int modifier_count;
    
    struct drm_crtc *crtc;           /* [Legacy] 当前绑定 CRTC */
    struct drm_framebuffer *fb;      /* [Legacy] 当前 framebuffer */
    struct drm_framebuffer *old_fb;  /* [Legacy] 旧 framebuffer */
    
    const struct drm_plane_funcs *funcs;
    struct drm_object_properties properties;
    enum drm_plane_type type;        /* PRIMARY / CURSOR / OVERLAY */
    unsigned index;
    const struct drm_plane_helper_funcs *helper_private;
    
    struct drm_plane_state *state;   /* [ATOMIC] 当前原子状态 */
    
    /* 可选属性 */
    struct drm_property *alpha_property;
    struct drm_property *zpos_property;
    struct drm_property *rotation_property;
    struct drm_property *blend_mode_property;
    struct drm_property *color_encoding_property;
    struct drm_property *color_range_property;
    struct drm_property *scaling_filter_property;
};
```

### 3.2 `struct drm_plane_state` — 可变 Plane 状态

```c
struct drm_plane_state {
    struct drm_plane *plane;
    struct drm_crtc *crtc;           /* 目标 CRTC (NULL = disabled) */
    struct drm_framebuffer *fb;      /* 源 framebuffer */
    struct dma_fence *fence;         /* 显式/隐式同步 fence */
    
    /* 目标矩形 (CRTC 坐标系) */
    int32_t crtc_x, crtc_y;
    uint32_t crtc_w, crtc_h;
    
    /* 源矩形 (framebuffer 坐标系, 16.16 定点数) */
    uint32_t src_x, src_y;
    uint32_t src_w, src_h;
    
    u16 alpha;                       /* 透明度 (0=透明, 0xffff=不透明) */
    uint16_t pixel_blend_mode;       /* DRM_MODE_BLEND_* */
    unsigned int rotation;         /* DRM_MODE_ROTATE_* | DRM_MODE_REFLECT_* */
    unsigned int zpos;               /* 层级优先级 */
    unsigned int normalized_zpos;    /* 归一化层级 (0~N-1) */
    
    enum drm_color_encoding color_encoding;
    enum drm_color_range color_range;
    struct drm_property_blob *fb_damage_clips; /* 局部更新区域 */
    
    struct drm_rect src, dst;        /* 裁剪后的源/目标矩形 */
    bool visible;                    /* 是否可见 (经裁剪后) */
    enum drm_scaling_filter scaling_filter;
    
    struct drm_crtc_commit *commit;  /* Commit 追踪 */
    struct drm_atomic_state *state;  /* 全局 atomic state 回指 */
};
```

### 3.3 Plane 类型

```c
enum drm_plane_type {
    DRM_PLANE_TYPE_OVERLAY,          /* 覆盖层 (Sprite) */
    DRM_PLANE_TYPE_PRIMARY,          /* 主图层 (必须，每个 CRTC 一个) */
    DRM_PLANE_TYPE_CURSOR,           /* 光标图层 */
};
```

**约束：**
- 每个 CRTC **必须**有且只有一个独立的 primary plane
- Primary planes 可兼容多个 CRTC，但同一时刻每个 CRTC 只能绑定一个
- Cursor plane 可选，但建议每个 CRTC 有一个
- Overlay planes 数量由硬件决定

### 3.4 Plane 初始化 — `drm_universal_plane_init()`

```c
// drivers/gpu/drm/drm_plane.c
static int __drm_universal_plane_init(struct drm_device *dev,
                                      struct drm_plane *plane,
                                      uint32_t possible_crtcs,
                                      const struct drm_plane_funcs *funcs,
                                      const uint32_t *formats,
                                      unsigned int format_count,
                                      const uint64_t *format_modifiers,
                                      enum drm_plane_type type,
                                      const char *name, va_list ap)
{
    struct drm_mode_config *config = &dev->mode_config;
    static const uint64_t default_modifiers[] = { DRM_FORMAT_MOD_LINEAR };
    int ret;

    /* Plane index 用于 32bit 位掩码 */
    if (WARN_ON(config->num_total_plane >= 32))
        return -EINVAL;

    /* 最多 64 种格式 (内部用 u64 位掩码表示) */
    if (WARN_ON(format_count > 64))
        return -EINVAL;

    ret = drm_mode_object_add(dev, &plane->base, DRM_MODE_OBJECT_PLANE);
    
    drm_modeset_lock_init(&plane->mutex);
    plane->base.properties = &plane->properties;
    plane->dev = dev;
    plane->funcs = funcs;
    
    /* 复制支持的格式 */
    plane->format_types = kmalloc_array(format_count, sizeof(uint32_t), GFP_KERNEL);
    memcpy(plane->format_types, formats, format_count * sizeof(uint32_t));
    plane->format_count = format_count;
    
    /* 处理 format modifiers */
    if (format_modifiers) {
        /* 统计 modifier 数量 (以 DRM_FORMAT_MOD_INVALID 结尾) */
        while (*temp_modifiers++ != DRM_FORMAT_MOD_INVALID)
            format_modifier_count++;
    } else if (!dev->mode_config.fb_modifiers_not_supported) {
        format_modifiers = default_modifiers;
        format_modifier_count = ARRAY_SIZE(default_modifiers);
    }
    
    plane->modifier_count = format_modifier_count;
    plane->modifiers = kmalloc_array(format_modifier_count, sizeof(uint64_t), GFP_KERNEL);
    memcpy(plane->modifiers, format_modifiers, ...);
    
    plane->possible_crtcs = possible_crtcs;
    plane->type = type;
    
    list_add_tail(&plane->head, &config->plane_list);
    plane->index = config->num_total_plane++;
    
    /* 附加标准属性 */
    drm_object_attach_property(&plane->base, config->plane_type_property, plane->type);
    
    if (drm_core_check_feature(dev, DRIVER_ATOMIC)) {
        /* Atomic 标准属性: FB_ID, IN_FENCE_FD, CRTC_ID, CRTC_X/Y/W/H, SRC_X/Y/W/H */
        drm_object_attach_property(&plane->base, config->prop_fb_id, 0);
        drm_object_attach_property(&plane->base, config->prop_in_fence_fd, -1);
        drm_object_attach_property(&plane->base, config->prop_crtc_id, 0);
        drm_object_attach_property(&plane->base, config->prop_crtc_x, 0);
        /* ... crtc_y, crtc_w, crtc_h, src_x, src_y, src_w, src_h ... */
    }
    
    /* 创建 IN_FORMATS blob (格式+modifier 配对列表) */
    if (format_modifier_count)
        create_in_format_blob(dev, plane);
    
    return 0;
}
```

---

## 4. Connector (连接器)

### 4.1 `struct drm_connector` — 物理输出接口

定义于 `include/drm/drm_connector.h`

```c
struct drm_connector {
    struct drm_device *dev;
    struct device *kdev;             /* sysfs 设备 */
    struct device_attribute *attr;
    struct fwnode_handle *fwnode;    /* 固件节点关联 */
    struct list_head head;           /* mode_config.connector_list */
    struct list_head global_connector_list_entry;
    struct drm_mode_object base;
    char *name;
    struct mutex mutex;              /* 保护 registered 状态 */
    unsigned index;
    
    int connector_type;              /* DRM_MODE_CONNECTOR_* */
    int connector_type_id;           /* 同类 connector 的序号 */
    bool interlace_allowed;
    bool doublescan_allowed;
    bool stereo_allowed;
    bool ycbcr_420_allowed;
    
    enum drm_connector_registration_state registration_state;
    
    struct list_head modes;          /* 可用模式列表 */
    enum drm_connector_status status; /* connected / disconnected / unknown */
    struct list_head probed_modes;   /* 探测到的原始模式 */
    struct drm_display_info display_info; /* 显示器信息 (EDID 解析结果) */
    
    const struct drm_connector_funcs *funcs;
    struct drm_property_blob *edid_blob_ptr; /* EDID blob 属性 */
    struct drm_object_properties properties;
    
    uint8_t polled;                  /* 轮询模式: HPD / CONNECT / DISCONNECT */
    int dpms;                        /* 当前 DPMS 状态 */
    const struct drm_connector_helper_funcs *helper_private;
    struct drm_cmdline_mode cmdline_mode; /* 内核命令行模式 */
    enum drm_connector_force force;  /* 强制状态 */
    bool override_edid;
    u64 epoch_counter;
    
    u32 possible_encoders;           /* 可驱动的 encoder 位掩码 */
    struct drm_encoder *encoder;     /* [Legacy] 当前 encoder */
    
    uint8_t eld[MAX_ELD_BYTES];      /* EDID-like data (音频) */
    struct i2c_adapter *ddc;         /* DDC/I2C 适配器 */
    int null_edid_counter;
    unsigned bad_edid_counter;
    bool edid_corrupt;
    u8 real_edid_checksum;
    struct dentry *debugfs_entry;
    
    struct drm_connector_state *state; /* [ATOMIC] 当前原子状态 */
    
    /* DP MST Tile 相关 */
    struct drm_property_blob *tile_blob_ptr;
    bool has_tile;
    struct drm_tile_group *tile_group;
    /* ... */
    
    struct hdr_sink_metadata hdr_sink_metadata;
};
```

### 4.2 `struct drm_connector_state` — 可变 Connector 状态

```c
struct drm_connector_state {
    struct drm_connector *connector;
    struct drm_crtc *crtc;           /* 绑定的 CRTC (NULL = disabled) */
    struct drm_encoder *best_encoder; /* 选中的 encoder */
    enum drm_link_status link_status; /* GOOD / BAD (DP 链路训练) */
    struct drm_atomic_state *state;
    struct drm_crtc_commit *commit;
    struct drm_tv_connector_state tv; /* TV 特有状态 */
    bool self_refresh_aware;
    
    enum hdmi_picture_aspect picture_aspect_ratio;
    unsigned int content_type;
    unsigned int hdcp_content_type;
    unsigned int scaling_mode;
    unsigned int content_protection;
    u32 colorspace;
    struct drm_writeback_job *writeback_job; /* Writeback connector */
    u8 max_requested_bpc;
    u8 max_bpc;
    enum drm_privacy_screen_status privacy_screen_sw_state;
    struct drm_property_blob *hdr_output_metadata;
};
```

### 4.3 Connector 状态枚举

```c
enum drm_connector_status {
    connector_status_connected = 1,      /* 确定已连接 */
    connector_status_disconnected = 2,     /* 确定未连接 */
    connector_status_unknown = 3,        /* 无法可靠检测 */
};

enum drm_connector_registration_state {
    DRM_CONNECTOR_INITIALIZING = 0,      /* 正在初始化 */
    DRM_CONNECTOR_REGISTERED = 1,        /* 已向 userspace 注册 */
    DRM_CONNECTOR_UNREGISTERED = 2,        /* 已注销 */
};
```

### 4.4 `struct drm_connector_funcs` — Connector 回调

```c
struct drm_connector_funcs {
    int (*dpms)(struct drm_connector *, int mode); /* Legacy */
    void (*reset)(struct drm_connector *);
    
    /* 检测回调 */
    enum drm_connector_status (*detect)(struct drm_connector *, bool force);
    void (*force)(struct drm_connector *); /* 强制状态更新 */
    int (*fill_modes)(struct drm_connector *, uint32_t max_width, uint32_t max_height);
    
    int (*set_property)(...);
    int (*late_register)(struct drm_connector *);
    void (*early_unregister)(struct drm_connector *);
    void (*destroy)(struct drm_connector *);
    
    /* Atomic 必需回调 */
    struct drm_connector_state *(*atomic_duplicate_state)(...);
    void (*atomic_destroy_state)(...);
    int (*atomic_set_property)(...);
    int (*atomic_get_property)(...);
    void (*atomic_print_state)(...);
    
    void (*oob_hotplug_event)(struct drm_connector *); /* 外部热插拔 */
    void (*debugfs_init)(struct drm_connector *, struct dentry *root);
};
```

### 4.5 `struct drm_display_info` — 显示器运行时信息

```c
struct drm_display_info {
    unsigned int width_mm, height_mm;    /* 物理尺寸 */
    unsigned int bpc;                    /* 每通道最大位深 */
    enum subpixel_order subpixel_order;  /* 子像素排序 */
    int panel_orientation;               /* 面板方向 */
    u32 color_formats;                   /* HDMI 颜色格式 */
    const u32 *bus_formats;              /* 总线像素格式 (MEDIA_BUS_FMT_*) */
    unsigned int num_bus_formats;
    u32 bus_flags;                       /* 总线信号极性 (enum drm_bus_flags) */
    int max_tmds_clock;                  /* 最大 TMDS 时钟 (kHz) */
    bool dvi_dual;
    bool is_hdmi;
    bool has_hdmi_infoframe;
    bool rgb_quant_range_selectable;
    u8 cea_rev;
    struct drm_hdmi_info hdmi;           /* HDMI 2.0+ 特性 */
    bool non_desktop;                    /* VR/HMD */
    struct drm_monitor_range_info monitor_range;
    struct drm_luminance_range_info luminance_range;
    u8 mso_stream_count;                 /* eDP MSO */
    u8 mso_pixel_overlap;
};
```

---

## 5. Encoder (编码器)

### 5.1 `struct drm_encoder` — 信号格式转换器

定义于 `include/drm/drm_encoder.h`

```c
struct drm_encoder {
    struct drm_device *dev;
    struct list_head head;           /* mode_config.encoder_list */
    struct drm_mode_object base;
    char *name;
    
    int encoder_type;                /* DRM_MODE_ENCODER_* */
    unsigned index;
    
    uint32_t possible_crtcs;           /* 可绑定的 CRTC 位掩码 */
    uint32_t possible_clones;        /* 可克隆的 encoder 位掩码 */
    
    struct drm_crtc *crtc;           /* [Legacy] 当前 CRTC */
    struct list_head bridge_chain;   /* 连接的 drm_bridge 链 */
    
    const struct drm_encoder_funcs *funcs;
    const struct drm_encoder_helper_funcs *helper_private;
};
```

**Encoder 类型：**

| 类型 | 用途 |
|------|------|
| `DRM_MODE_ENCODER_DAC` | VGA, DVI-A 模拟输出 |
| `DRM_MODE_ENCODER_TMDS` | DVI, HDMI, eDP/DP (TMDS/DP 信号) |
| `DRM_MODE_ENCODER_LVDS` | LVDS 面板 |
| `DRM_MODE_ENCODER_TVDAC` | TV 输出 (CVBS/S-Video) |
| `DRM_MODE_ENCODER_VIRTUAL` | 虚拟机显示 |
| `DRM_MODE_ENCODER_DSI` | MIPI-DSI 串行面板 |
| `DRM_MODE_ENCODER_DPI` | DPI 并行面板 |
| `DRM_MODE_ENCODER_DPMST` | DP MST 虚拟 encoder |

### 5.2 `struct drm_encoder_funcs`

```c
struct drm_encoder_funcs {
    void (*reset)(struct drm_encoder *);
    void (*destroy)(struct drm_encoder *);
    int (*late_register)(struct drm_encoder *);
    void (*early_unregister)(struct drm_encoder *);
};
```

Encoder 结构相对简单，大部分工作由 `drm_encoder_helper_funcs` (在 helper 层) 和 `drm_bridge` 链完成。

---

## 6. 四组件之间的关系

### 6.1 绑定关系图

```
┌────────────────────────────────────────────────────────────────────────┐
│                         绑定关系 (Binding)                               │
├────────────────────────────────────────────────────────────────────────┤
│                                                                         │
│   Plane.possible_crtcs ──────┐                                          │
│                               │                                          │
│   CRTC ───────────────────────┼──→ 一个 Plane 可绑定到多个 CRTC          │
│   (index → bitmask)          │    (但同一时刻只在一个上 active)           │
│                               │                                          │
│   Encoder.possible_crtcs ────┘                                          │
│                               │                                          │
│   Connector.possible_encoders ──→ 一个 Connector 可由多个 Encoder 驱动   │
│   (通过 drm_connector_attach_encoder)                                   │
│                                                                         │
│   CRTC.primary / CRTC.cursor ──→ 每个 CRTC 有固定的 primary/cursor plane │
│                                                                         │
│   [ATOMIC] 实际绑定通过 state 对象体现:                                  │
│   - plane_state.crtc         - crtc_state.plane_mask                     │
│   - connector_state.crtc     - crtc_state.connector_mask                 │
│   - connector_state.best_encoder - encoder_mask                          │
│                                                                         │
└────────────────────────────────────────────────────────────────────────┘
```

### 6.2 掩码计算规则

```c
// include/drm/drm_crtc.h
static inline uint32_t drm_crtc_mask(const struct drm_crtc *crtc)
{
    return 1 << drm_crtc_index(crtc);    /* CRTC 0 → bit 0, CRTC 1 → bit 1 ... */
}

// include/drm/drm_plane.h
static inline u32 drm_plane_mask(const struct drm_plane *plane)
{
    return 1 << drm_plane_index(plane);
}

// include/drm/drm_connector.h
static inline u32 drm_connector_mask(const struct drm_connector *connector)
{
    return 1 << connector->index;
}

// include/drm/drm_encoder.h
static inline u32 drm_encoder_mask(const struct drm_encoder *encoder)
{
    return 1 << drm_encoder_index(encoder);
}
```

**关键约束：** 由于使用 32bit 位掩码，每个类型最多支持 32 个实例。

### 6.3 RK3588 VOP 实例

在 RK3588 上，Rockchip VOP (Video Output Processor) 的 KMS 配置大致如下：

```
RK3588 VOP2 (双 VOP 架构):
├── VOP0 (Main VOP)
│   ├── CRTC-0
│   ├── Primary Plane-0
│   ├── Overlay Planes (2~4 个)
│   ├── Cursor Plane-0
│   └── 输出到: HDMI0 / DP0 / MIPI-DSI0 / LVDS
│
└── VOP1 (Secondary VOP)
    ├── CRTC-1
    ├── Primary Plane-N
    ├── Overlay Planes
    ├── Cursor Plane-1
    └── 输出到: HDMI1 / DP1 / MIPI-DSI1

Encoder 层:
├── dw_hdmi_encoder (HDMI)
├── analogix_dp_encoder (DisplayPort)
├── rockchip_dsi_encoder (MIPI-DSI)
└── rockchip_lvds_encoder (LVDS)

Connector 层:
├── hdmi_connector
├── dp_connector
├── dsi_connector (可接 drm_panel 或 drm_bridge)
└── lvds_connector
```

---

## 7. 标准属性系统

### 7.1 CRTC 标准属性

| 属性名 | 类型 | 说明 |
|--------|------|------|
| `ACTIVE` | Atomic | CRTC 电源状态 (0/1)。ACTIVE=0 不得释放资源 |
| `MODE_ID` | Atomic Blob | 显示模式 blob ID。设为 0 禁用 CRTC |
| `SCALING_FILTER` | Atomic Enum | 缩放滤波器 (Default / Nearest Neighbor) |

### 7.2 Plane 标准属性

| 属性名 | 类型 | 说明 |
|--------|------|------|
| `type` | Immutable Enum | Primary / Cursor / Overlay |
| `FB_ID` | Atomic | Framebuffer 对象 ID |
| `IN_FENCE_FD` | Atomic | 显式同步 fence |
| `CRTC_ID` | Atomic | 目标 CRTC |
| `CRTC_X/Y/W/H` | Atomic | 目标矩形 (CRTC 坐标) |
| `SRC_X/Y/W/H` | Atomic | 源矩形 (16.16 定点 framebuffer 坐标) |
| `alpha` | Optional | 全局 alpha 混合 |
| `zpos` | Optional | Z-order 层级 |
| `rotation` | Optional | 旋转/翻转 |
| `pixel blend mode` | Optional | Alpha 混合模式 |
| `IN_FORMATS` | Immutable Blob | 支持的格式+modifier 列表 |

### 7.3 Connector 标准属性

| 属性名 | 类型 | 说明 |
|--------|------|------|
| `CRTC_ID` | Atomic | 绑定的 CRTC |
| `DPMS` | Legacy Enum | 电源管理 (Off/On/Suspend/Standby) |
| `EDID` | Immutable Blob | EDID 数据 |
| `PATH` | Immutable | DP MST 路径 |
| `TILE` | Immutable Blob | 拼接显示器信息 |
| `link-status` | Atomic Enum | GOOD / BAD (DP 链路训练) |
| `non-desktop` | Immutable | 非桌面显示器 (VR) |
| `HDR_OUTPUT_METADATA` | Atomic Blob | HDR 元数据 |
| `content type` | Atomic Enum | 内容类型 |
| `Colorspace` | Atomic Enum | 色彩空间 |
| `max bpc` | Atomic Range | 最大位深限制 |
| `panel orientation` | Immutable Enum | 面板物理方向 |
| `privacy-screen sw-state` | Atomic Enum | 隐私屏开关 |

---

## 8. 关键调用链速查

| 操作 | 入口函数 | 实现文件 |
|------|---------|---------|
| 初始化 CRTC | `drm_crtc_init_with_planes()` | `drm_crtc.c` |
| 分配管理 CRTC | `drmm_crtc_alloc_with_planes()` | `drm_crtc.c` |
| 注册所有 CRTC | `drm_crtc_register_all()` | `drm_crtc.c` |
| 初始化 Plane | `drm_universal_plane_init()` | `drm_plane.c` |
| 分配管理 Plane | `drmm_universal_plane_alloc()` | `drm_plane.c` |
| 初始化 Connector | `drm_connector_init()` / `drmm_connector_init()` | `drm_connector.c` |
| 注册 Connector | `drm_connector_register()` | `drm_connector.c` |
| 附加 Encoder | `drm_connector_attach_encoder()` | `drm_connector.c` |
| 初始化 Encoder | `drm_encoder_init()` / `drmm_encoder_init()` | `drm_encoder.c` |
| 遍历所有 CRTC | `drm_for_each_crtc()` | `drm_crtc.h` |
| 遍历所有 Plane | `drm_for_each_plane()` | `drm_plane.h` |
| 遍历所有 Connector | `drm_for_each_connector_iter()` | `drm_connector.h` |
| 遍历所有 Encoder | `drm_for_each_encoder()` | `drm_encoder.h` |
| CRTC 掩码 | `drm_crtc_mask()` | `drm_crtc.h` |
| Plane 掩码 | `drm_plane_mask()` | `drm_plane.h` |
| Connector 掩码 | `drm_connector_mask()` | `drm_connector.h` |
| Encoder 掩码 | `drm_encoder_mask()` | `drm_encoder.h` |
| 查找 CRTC (index) | `drm_crtc_from_index()` | `drm_crtc.c` |
| 查找 CRTC (id) | `drm_crtc_find()` | `drm_crtc.h` |

---

## 9. 源码参考索引

| 结构/函数 | 文件 | 行号范围 |
|-----------|------|---------|
| `struct drm_crtc` | `include/drm/drm_crtc.h` | ~350-470 |
| `struct drm_crtc_state` | `include/drm/drm_crtc.h` | ~55-340 |
| `struct drm_crtc_funcs` | `include/drm/drm_crtc.h` | ~480-780 |
| `__drm_crtc_init_with_planes()` | `drivers/gpu/drm/drm_crtc.c` | ~215-290 |
| `struct drm_plane` | `include/drm/drm_plane.h` | ~280-380 |
| `struct drm_plane_state` | `include/drm/drm_plane.h` | ~55-270 |
| `struct drm_plane_funcs` | `include/drm/drm_plane.h` | ~390-580 |
| `__drm_universal_plane_init()` | `drivers/gpu/drm/drm_plane.c` | ~170-300 |
| `create_in_format_blob()` | `drivers/gpu/drm/drm_plane.c` | ~115-170 |
| `struct drm_connector` | `include/drm/drm_connector.h` | ~550-720 |
| `struct drm_connector_state` | `include/drm/drm_connector.h` | ~380-480 |
| `struct drm_connector_funcs` | `include/drm/drm_connector.h` | ~490-700 |
| `struct drm_display_info` | `include/drm/drm_connector.h` | ~280-380 |
| `struct drm_encoder` | `include/drm/drm_encoder.h` | ~80-150 |
| `struct drm_encoder_funcs` | `include/drm/drm_encoder.h` | ~40-75 |
| `drm_encoder_init()` | `drivers/gpu/drm/drm_encoder.c` | ~40-90 |

---

*Part 2 完成。接下来 Part 3 将分析 RK3588 平台驱动层（Rockchip VOP + 设备树绑定）。*

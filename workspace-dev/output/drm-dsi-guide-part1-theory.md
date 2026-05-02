# Linux 嵌入式 DRM + MIPI DSI 面试指南 — Part 1：基础理论

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从内核源码级理解 DRM/KMS 显示子系统与 MIPI DSI 协议，建立从硬件到用户的完整知识图谱
> **深度要求**：不仅讲"是什么"，更讲"为什么"和"内核怎么实现"

---

## 1. DRM/KMS 子系统架构

### 1.1 从 fbdev 到 DRM：显示子系统的演进

#### fbdev 的局限性

在 DRM（Direct Rendering Manager）出现之前，Linux 的显示接口是 **fbdev（Framebuffer Device）**。fbdev 诞生于早期嵌入式和桌面环境，设计简单但已无法满足现代 GPU/显示控制器的需求：

| 局限 | 说明 |
|------|------|
| **单缓冲、无显存管理** | fbdev 仅提供一块固定内存作为帧缓冲，无 buffer object 概念，无法支持多 surface、offscreen render |
| **无原子更新** | 每次修改显示参数（分辨率、颜色格式、层叠顺序）都是独立 ioctl，中间态可见，导致画面撕裂和闪屏 |
| **无硬件加速接口** | 无法描述 GPU 的 3D 渲染管线，无法管理 texture、shader、command buffer |
| **无多显示输出抽象** | 现代 SoC 有多个 CRTC/Connector，fbdev 假设单一固定输出 |
| **无 KMS（Kernel Mode Setting）** | 分辨率、刷新率由用户态（如 X11）通过 BIOS/VBE 设置，内核无法掌控显示模式 |

#### DRM/KMS 的诞生

DRM 子系统由 Intel、AMD、NVIDIA 等厂商在 2000 年代初期推动，核心目标：

1. **统一显存管理（GEM/TTM）**：引入 Buffer Object（BO），支持 mmap、跨设备共享（dma-buf）
2. **内核模式设置（KMS）**：将分辨率、刷新率、色彩格式等配置权收归内核，支持原子提交（atomic commit）
3. **多显示抽象（CRTC/Encoder/Connector/Plane）**：用对象化模型描述现代显示控制器的复杂 pipeline
4. **GPU 渲染集成**：DRM 同时管理 GPU 渲染（GEM BO → GPU render → scanout），实现"一子系统管显示+图形"

**DRM vs fbdev 架构对比：**

```
fbdev 时代（单一线性模型）：
┌─────────────┐
│  Userspace  │
│  X11 / fbcon │
└──────┬──────┘
       │ ioctl: FBIOPUT_VSCREENINFO
       ▼
┌─────────────┐
│ /dev/fb0    │
│ 固定帧缓冲   │
└──────┬──────┘
       │ mmap()
       ▼
┌─────────────┐
│ 物理内存    │
│ (固定大小)  │
└─────────────┘

DRM/KMS 时代（对象化 Pipeline 模型）：
┌─────────────────────────────────────────────────────────────┐
│                     Userspace                               │
│  ┌─────────┐  ┌─────────────┐  ┌───────────────────────┐   │
│  │ modetest│  │ kmscube     │  │ Weston / Xorg / GLFW  │   │
│  │ (debug) │  │ (GLES test) │  │ (compositor)          │   │
│  └────┬────┘  └──────┬──────┘  └───────────┬───────────┘   │
├───────┼──────────────┼─────────────────────┼──────────────┤
│       │              │                     │               │
│  ┌────▼────┐   ┌────▼────┐          ┌────▼────┐           │
│  │ /dev/dri/card0 │ │ /dev/dri/card1 │     │ libdrm             │
│  │ (DRM master)   │ │ (render)         │     │ (ioctl wrapper)    │
│  └────┬────┘   └────┬────┘          └─────────────────┘
├───────┼──────────────┼──────────────────────────────────────┤
│       │              Kernel Space                          │
│  ┌────▼────────────────────────────────────────────┐      │
│  │           DRM Core (drm_drv.c / drm_ioctl.c)   │      │
│  │  ioctl 分发 → GEM → KMS → atomic commit         │      │
│  └────┬────────────────────────────────────────────┘      │
│       │                                                   │
│  ┌────▼────┐  ┌────────┐  ┌────────┐  ┌────────────┐   │
│  │ KMS     │  │ KMS    │  │ KMS    │  │ GEM        │   │
│  │ CRTC    │  │ Encoder│  │Connector│  │ Buffer     │   │
│  │ Plane   │  │        │  │        │  │ Object     │   │
│  └────┬────┘  └───┬────┘  └────┬───┘  └─────┬──────┘   │
│       │           │            │            │          │
│  ┌────▼───────────▼────────────▼────────────▼──────┐   │
│  │              SoC Display Controller              │   │
│  │  VOP / DCU / DU / DPU（硬件扫描输出引擎）        │   │
│  └─────────────────────────────────────────────────┘   │
├──────────────────────────────────────────────────────────┤
│       │           Hardware Abstraction                │
│  ┌────▼────┐  ┌────────┐  ┌────────┐  ┌────────────┐  │
│  │ MIPI    │  │ HDMI   │  │ eDP/DP │  │ Panel/Bridge│  │
│  │ DSI     │  │ TX     │  │        │  │            │  │
│  └────┬────┘  └────────┘  └────────┘  └────────────┘  │
├───────┼────────────────────────────────────────────────┤
│       │         SoC 内部总线                          │
│  ┌────▼──────────────────────────────────────────────┐  │
│  │              RK3588 内部互联                        │  │
│  │  AXI / AHB / APB → DMA → DDR / SRAM              │  │
│  └──────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────┘
```

---

### 1.2 DRM 核心数据结构（源码级）

#### `struct drm_device`

```c
// include/drm/drm_device.h
/*
 * drm_device - DRM 子系统的核心设备结构
 * 每个 DRM 设备（如 /dev/dri/card0）对应一个 drm_device 实例
 * 管理 driver、mode_config、file 列表、GEM BO 链表等
 */
struct drm_device {
    struct device *dev;                    /* 指向底层 struct device（platform_device / pci_dev） */
    struct drm_driver *driver;             /* 指向所属的 drm_driver */
    void *dev_private;                     /* 驱动私有数据（如 rockchip_drm_private） */

    struct drm_mode_config mode_config;    /* KMS 模式配置，管理 CRTC/Encoder/Connector/Plane */

    struct list_head filelist;             /* 所有打开此 DRM 设备的 drm_file 链表 */
    struct mutex filelist_mutex;           /* 保护 filelist */

    struct list_head clientlist;           /* DRM 客户端（master + render）链表 */
    struct spinlock_t clientlist_lock;

    /* GEM 相关 */
    struct list_head gem_objects;          /* 所有 GEM Buffer Object 链表 */
    struct mutex object_name_lock;         /* 保护 GEM 全局名表 */
    struct idr object_name_idr;            /* GEM 对象名 → 指针映射 */

    /* ... 其他：vblank、primary/secondary/render 节点、debugfs ... */
};
```

**生命周期：**
```c
/* drivers/gpu/drm/drm_drv.c */
int drm_dev_init(struct drm_device *dev, struct drm_driver *driver, struct device *parent);
int drm_dev_register(struct drm_device *dev, unsigned long flags);
void drm_dev_unregister(struct drm_device *dev);
void drm_dev_put(struct drm_device *dev);
```

在 RK3588 的 `rockchip_drm_drv.c` 中，`drm_device` 作为整个 Rockchip DRM 子系统的顶层结构，VOP、DSI、HDMI 等子驱动都通过 `rockchip_drm_private` 挂接。

#### `struct drm_driver`

```c
// include/drm/drm_drv.h
/*
 * drm_driver - 每个 DRM 驱动必须注册的操作表
 * 定义了设备的加载/卸载、打开/释放、GEM 回调、IOCTL 权限等
 */
struct drm_driver {
    int (*load)(struct drm_device *dev, unsigned long flags);   /* 旧接口，现多用 .dumb_create */
    int (*open)(struct drm_device *dev, struct drm_file *file_priv);
    void (*postclose)(struct drm_device *dev, struct drm_file *file_priv);
    void (*lastclose)(struct drm_device *dev);

    /* Dumb Buffer 创建（简单显存分配，无需 GPU 加速） */
    int (*dumb_create)(struct drm_file *file_priv,
                        struct drm_device *dev,
                        struct drm_mode_create_dumb *args);
    int (*dumb_map_offset)(struct drm_file *file_priv,
                            struct drm_device *dev, u32 handle,
                            u64 *offset);
    int (*dumb_destroy)(struct drm_file *file_priv,
                        struct drm_device *dev, u32 handle);

    /* Prime（dma-buf 跨设备共享） */
    struct dma_buf * (*gem_prime_export)(struct drm_gem_object *obj, int flags);
    struct drm_gem_object * (*gem_prime_import)(struct drm_device *dev,
                                                struct dma_buf *dma_buf);

    /* fops 覆盖 */
    const struct file_operations *fops;

    /* 能力标志 */
    u32 driver_features;
    /* ... */
};
```

**关键标志：**
```c
#define DRIVER_GEM          0x0001   /* 支持 GEM 显存管理 */
#define DRIVER_MODESET      0x0002   /* 支持 KMS（Mode Setting） */
#define DRIVER_RENDER       0x0004   /* 支持 Render 节点 */
#define DRIVER_ATOMIC       0x0008   /* 支持 Atomic Commit */
```

Rockchip DRM 驱动在 `rockchip_drm_drv.c` 中注册：
```c
static struct drm_driver rockchip_drm_driver = {
    .driver_features    = DRIVER_GEM | DRIVER_MODESET | DRIVER_ATOMIC | DRIVER_RENDER,
    .dumb_create        = rockchip_gem_dumb_create,
    .gem_prime_export   = drm_gem_prime_export,
    .gem_prime_import   = drm_gem_prime_import,
    .fops               = &rockchip_drm_fops,
    .name               = "rockchip",
    .desc               = "RockChip Soc DRM",
    .date               = "20140818",
    .major              = 1,
    .minor              = 0,
};
```

#### `struct drm_file`

```c
// include/drm/drm_file.h
/*
 * drm_file - 每个打开 /dev/dri/cardX 的 fd 对应一个 drm_file
 * 用户态每个进程/线程通过 fd 与内核 DRM 交互，drm_file 保存其上下文
 */
struct drm_file {
    struct drm_device *minor;             /* 指向所属的 DRM 次设备 */
    struct file *filp;                    /* 关联的 struct file */
    pid_t pid;                            /* 打开者 pid */
    pid_t tgid;                           /* 线程组 id */
    unsigned long magic;                  /* 认证用的 magic 值 */
    bool authenticated;                   /* 是否通过 DRM_AUTH */

    struct list_head lhead;               /* 挂入 drm_device->filelist */
    struct drm_master *master;            /* 若此 fd 是 master，指向 drm_master */
    struct drm_master *is_master;         /* 此 fd 是否为 master */

    /* GEM 句柄表：此 fd 可见的所有 GEM BO */
    struct idr object_idr;                /* 用户态 handle → 内核 drm_gem_object */
    spinlock_t table_lock;                /* 保护 object_idr */

    /* ... event、vma、syncobj 等 ... */
};
```

**关键机制：**
- **Master 权限**：只有第一个打开 DRM 设备的进程成为 Master（通常由 Display Server 如 Xorg/Weston 持有），拥有 KMS 配置权
- **Render 节点**：`/dev/dri/renderD128` 无需 Master 即可做 GPU 渲染，供普通应用使用
- **Handle 空间**：每个 `drm_file` 有自己的 GEM handle 命名空间，同一物理 BO 在不同 fd 中可有不同 handle

#### `struct drm_mode_config`

```c
// include/drm/drm_mode_config.h
/*
 * drm_mode_config - KMS 全局配置，管理所有 KMS 对象的注册与关联
 * 包含 CRTC、Encoder、Connector、Plane 的链表，以及显示模式数据库
 */
struct drm_mode_config {
    struct mutex mutex;                    /* 保护所有 KMS 配置的互斥锁 */

    /* 四大对象链表 */
    struct list_head crtc_list;            /* 所有 drm_crtc */
    struct list_head encoder_list;         /* 所有 drm_encoder */
    struct list_head connector_list;       /* 所有 drm_connector */
    struct list_head plane_list;           /* 所有 drm_plane */
    struct list_head bridge_list;          /* 所有 drm_bridge（外部转接芯片） */

    int num_crtc;                          /* CRTC 数量 */
    int num_encoder;                       /* Encoder 数量 */
    int num_connector;                     /* Connector 数量 */

    /* 显示模式数据库 */
    struct list_head probed_modes;         /* 探测到的模式 */
    struct list_head preferred_mode;       /* 首选模式 */

    /* 最小/最大分辨率限制 */
    int min_width, min_height;
    int max_width, max_height;

    /* 光标限制 */
    int cursor_width, cursor_height;

    /* FB（帧缓冲）管理 */
    struct drm_framebuffer *fb;            /* 当前主 framebuffer */

    /* 异步页面翻转 */
    struct workqueue_struct *async_page_flip_wq;

    /* ... 原子提交、Blob 属性、Tile 组等 ... */
};
```

**初始化：**
```c
/* drivers/gpu/drm/drm_mode_config.c */
void drm_mode_config_init(struct drm_device *dev);
void drm_mode_config_cleanup(struct drm_device *dev);
```

在 RK3588 的 `rockchip_drm_drv.c` 中，`rockchip_drm_bind()` 会调用 `drm_mode_config_init()` 初始化 KMS 子系统，随后注册 VOP 的 CRTC、DSI/HDMI 的 Encoder 和 Connector。

---

### 1.3 KMS 四大对象详解

KMS（Kernel Mode Setting）是 DRM 子系统中负责**显示模式配置**的核心。它将显示控制器抽象为四个对象：**CRTC**、**Encoder**、**Connector**、**Plane**。理解它们的关系是掌握 DRM 驱动的关键。

#### 对象关系总图

```
┌─────────────────────────────────────────────────────────────┐
│                     Display Pipeline                        │
│                                                             │
│  ┌─────────────┐                                            │
│  │  Plane(s)   │  ← 图像层叠输入（Frame Buffer → GEM BO）  │
│  │  Primary    │    必须：主显示层                          │
│  │  Overlay    │    可选：叠加层（如视频、UI）               │
│  │  Cursor     │    可选：鼠标光标                          │
│  └──────┬──────┘                                            │
│         │                                                   │
│         ▼                                                   │
│  ┌─────────────┐                                            │
│  │    CRTC     │  ← 扫描输出引擎，将 Plane 合成后的图像     │
│  │  (VOP/DPU)  │    按行扫描输出到 Encoder                  │
│  └──────┬──────┘                                            │
│         │                                                   │
│         ▼                                                   │
│  ┌─────────────┐                                            │
│  │   Encoder   │  ← 信号格式转换（RGB/DP → MIPI/HDMI/eDP）  │
│  │  (DSI/HDMI) │    将 CRTC 的并行 RGB 转为串行差分信号   │
│  └──────┬──────┘                                            │
│         │                                                   │
│         ▼                                                   │
│  ┌─────────────┐                                            │
│  │  Connector  │  ← 物理输出接口                            │
│  │ (DSI/HDMI/eDP) │ 检测连接状态、读取 EDID、提供 mode 列表  │
│  └──────┬──────┘                                            │
│         │                                                   │
│         ▼                                                   │
│  ┌─────────────┐                                            │
│  │   Panel/    │  ← 物理显示设备（LCD/OLED/HDMI 显示器）    │
│  │   Bridge    │                                            │
│  └─────────────┘                                            │
│                                                             │
└─────────────────────────────────────────────────────────────┘

调用链（数据流向）：
  GEM BO → Plane → CRTC → Encoder → Connector → Panel/Bridge → 物理显示
```

#### `struct drm_crtc`

```c
// include/drm/drm_crtc.h
/*
 * drm_crtc - CRT Controller 抽象，代表 SoC 内部的显示扫描输出引擎
 * 职责：接收 Plane 合成后的帧，按扫描时序（HSA/HBP/HACT/HFP/VSA/VBP/VACT/VFP）输出像素流
 * RK3588 中对应 VOP2/VOP3（Video Output Processor）
 */
struct drm_crtc {
    struct drm_device *dev;                /* 所属 DRM 设备 */
    struct list_head head;                 /* 挂入 mode_config->crtc_list */

    char *name;                            /* 名称，如 "vopb" / "vopl" */

    struct drm_mode_object base;           /* KMS 对象基类（包含 id、type、properties） */

    /* 状态 */
    struct drm_crtc_state *state;          /* 当前状态（原子提交时使用） */
    const struct drm_crtc_funcs *funcs;    /* CRTC 操作回调 */

    /* 当前模式 */
    struct drm_display_mode mode;          /* 当前生效的显示模式（分辨率、刷新率） */
    bool enabled;                          /* 是否启用 */

    /* 关联的 Plane */
    struct drm_plane *primary;             /* 主 Plane（必须） */
    struct drm_plane *cursor;              /* 光标 Plane（可选） */

    /* 辅助 */
    struct drm_crtc *next;                 /* 用于克隆/镜像输出 */
    struct drm_property_blob *degamma_lut; /* Degamma LUT */
    struct drm_property_blob *gamma_lut;   /* Gamma LUT */
    struct drm_property_blob *ctm;          /* Color Transformation Matrix */

    /* ... */
};
```

**核心回调 `struct drm_crtc_funcs`：**
```c
struct drm_crtc_funcs {
    int (*set_config)(struct drm_mode_set *set);  /* Legacy 模式设置（已废弃） */

    /* Atomic 接口（现代驱动使用） */
    int (*atomic_check)(struct drm_crtc *crtc, struct drm_crtc_state *state);
    void (*atomic_begin)(struct drm_crtc *crtc, struct drm_crtc_state *old_crtc_state);
    void (*atomic_flush)(struct drm_crtc *crtc, struct drm_crtc_state *old_crtc_state);
    void (*atomic_enable)(struct drm_crtc *crtc, struct drm_crtc_state *old_crtc_state);
    void (*atomic_disable)(struct drm_crtc *crtc, struct drm_crtc_state *old_crtc_state);

    int (*gamma_set)(struct drm_crtc *crtc, u16 *r, u16 *g, u16 *b, uint size);
    void (*destroy)(struct drm_crtc *crtc);
    /* ... */
};
```

**面试关键点：**
- 一个 `drm_crtc` 对应 SoC 内部一个独立的显示扫描输出引擎。RK3588 有 4 个 VOP，因此最多同时驱动 4 路独立显示输出
- `primary` Plane 必须存在，它是 CRTC 的基础图像层；没有 Primary Plane，CRTC 无法输出
- `.atomic_flush()` 是配置寄存器的关键时机，通常在此将计算好的时序参数写入 VOP 寄存器
- `.atomic_enable()` 启动扫描输出；`.atomic_disable()` 停止

#### `struct drm_encoder`

```c
// include/drm/drm_encoder.h
/*
 * drm_encoder - 编码器抽象，负责信号格式转换
 * 将 CRTC 输出的并行 RGB 信号转换为特定接口要求的串行差分信号
 * 如：RGB → MIPI DSI、RGB → HDMI TMDS、RGB → eDP/DP
 */
struct drm_encoder {
    struct drm_device *dev;
    struct list_head head;                 /* 挂入 mode_config->encoder_list */

    struct drm_mode_object base;

    char *name;

    int encoder_type;                      /* 类型：DRM_MODE_ENCODER_DSI / HDMI / TMDS / DP / eDP */
    uint32_t possible_crtcs;               /* 位图：此 Encoder 可连接哪些 CRTC */
    uint32_t possible_clones;              /* 位图：可与哪些 Encoder 克隆输出 */

    struct drm_crtc *crtc;                 /* 当前连接的 CRTC（Legacy） */
    const struct drm_encoder_funcs *funcs;
    const struct drm_encoder_helper_funcs *helper_private;

    /* ... */
};
```

**常见 encoder_type：**
```c
#define DRM_MODE_ENCODER_TMDS   2   /* HDMI, DVI */
#define DRM_MODE_ENCODER_LVDS   3   /* LVDS */
#define DRM_MODE_ENCODER_TVDAC  4   /* Composite/S-Video */
#define DRM_MODE_ENCODER_VIRTUAL 5
#define DRM_MODE_ENCODER_DSI    6   /* MIPI DSI */
#define DRM_MODE_ENCODER_DPMST  7   /* DP Multi-Stream */
#define DRM_MODE_ENCODER_DPI    8   /* Display Parallel Interface */
```

**面试关键点：**
- `possible_crtcs` 是位图（bitmask），若 bit0=1 表示可连接 CRTC-0。RK3588 VOP0 的 Encoder 通常只能连 VOP0
- 一个 CRTC 可以连接到多个 Encoder（克隆输出），但一个 Encoder 同一时刻只能连一个 CRTC
- Encoder 不直接对接物理显示器，而是通过 Connector 对接

#### `struct drm_connector`

```c
// include/drm/drm_connector.h
/*
 * drm_connector - 物理连接器抽象，代表硬件上的输出接口
 * 职责：检测连接状态（connected/disconnected/unknown）、读取显示器 EDID、提供 mode 列表
 * 对应硬件：MIPI DSI 接口、HDMI 插座、eDP 接口
 */
struct drm_connector {
    struct drm_device *dev;
    struct list_head head;                 /* 挂入 mode_config->connector_list */

    struct drm_mode_object base;

    char *name;
    int connector_type;                    /* 类型：DRM_MODE_CONNECTOR_DSI / HDMI / eDP / Panel */
    unsigned int connector_type_id;        /* 同类 Connector 的序号 */

    struct drm_encoder *encoder;           /* 当前连接的 Encoder */
    struct list_head chain;                /* 关联的 bridge 链 */

    /* 连接状态 */
    enum drm_connector_status status;      /* connector_status_connected / disconnected / unknown */

    /* EDID 与模式 */
    struct edid *edid;                     /* 从显示器读取的 EDID 数据 */
    struct list_head probed_modes;         /* 探测到的所有显示模式 */
    struct list_head modes;                /* 合法模式列表 */
    struct drm_display_mode *preferred_mode; /* 首选模式 */

    const struct drm_connector_funcs *funcs;
    const struct drm_connector_helper_funcs *helper_private;

    /* ... */
};
```

**连接状态枚举：**
```c
enum drm_connector_status {
    connector_status_connected = 1,
    connector_status_disconnected = 2,
    connector_status_unknown = 3,
};
```

**面试关键点：**
- Connector 是用户态可见的"输出端口"，`modetest` 中列出的 connector 就是此对象
- 对于 DSI Panel，Connector 的状态通常是固定的 `connected`（Panel 直接焊接在主板上，不可热插拔）
- 对于 HDMI，Connector 通过 HPD（Hot Plug Detect）GPIO 或电平变化检测连接状态
- EDID 是 HDMI/DP 显示器自描述能力的数据结构（128~256 字节），包含分辨率、刷新率、厂商信息
- DSI Panel 通常没有 EDID，其显示模式（分辨率、时序）由 Panel 驱动的 `panel_desc` 或设备树硬编码提供

#### `struct drm_plane`

```c
// include/drm/drm_plane.h
/*
 * drm_plane - 平面层抽象，代表一帧图像的输入源
 * 职责：从 Frame Buffer（GEM BO）读取像素数据，输出到 CRTC 做层叠合成
 * RK3588 VOP 支持多 Plane 硬件合成（Primary + Overlay + Cursor）
 */
struct drm_plane {
    struct drm_device *dev;
    struct list_head head;                 /* 挂入 mode_config->plane_list */

    struct drm_mode_object base;

    char *name;
    enum drm_plane_type type;              /* PRIMARY / OVERLAY / CURSOR */

    uint32_t possible_crtcs;               /* 可归属的 CRTC 位图 */

    struct drm_crtc *crtc;                 /* 当前归属的 CRTC */
    struct drm_framebuffer *fb;            /* 当前绑定的 framebuffer（指向 GEM BO） */

    /* 状态 */
    struct drm_plane_state *state;
    const struct drm_plane_funcs *funcs;
    const struct drm_plane_helper_funcs *helper_private;

    /* zpos 属性：层叠顺序 */
    int zpos;
    unsigned int zpos_default;
    unsigned int zpos_min, zpos_max;

    /* 格式限制 */
    uint32_t *format_types;                /* 支持的像素格式数组 */
    unsigned int format_count;
    unsigned int format_default;

    /* ... */
};
```

**Plane 类型：**
```c
enum drm_plane_type {
    DRM_PLANE_TYPE_PRIMARY = 0,   /* 主平面，每个 CRTC 必须有且仅有一个 */
    DRM_PLANE_TYPE_OVERLAY = 1,   /* 叠加平面，用于视频、UI 层叠 */
    DRM_PLANE_TYPE_CURSOR  = 2,   /* 光标平面，小尺寸、硬件鼠标 */
};
```

**面试关键点：**
- **Primary Plane**：每个 CRTC 必须有，通常全屏，用于桌面背景或主显示内容
- **Overlay Plane**：可选，RK3588 VOP2 每个 CRTC 支持 4+ 个 Overlay Plane，可做硬件视频叠加（零拷贝）
- **Cursor Plane**：可选，通常 64×64 或 128×128，专用于鼠标光标，更新时不影响全屏
- `zpos` 决定层叠顺序，值大的 Plane 覆盖值小的（或相反，取决于硬件）
- Plane 的 `fb` 指向 `drm_framebuffer`，后者又指向 `drm_gem_object`（显存 BO）

---

### 1.4 GEM：Graphics Execution Manager（显存管理）

#### 为什么需要 GEM？

传统 Linux 内存管理（kmalloc/vmalloc）不适用于 GPU/显示控制器的需求：

| 需求 | 说明 |
|------|------|
| **物理连续性** | DMA 扫描输出需要物理连续的 buffer，vmalloc 仅虚拟连续 |
| **大页对齐** | GPU texture、framebuffer 需要页面对齐，甚至大页（hugepage） |
| **跨设备共享** | 同一帧 buffer 需被 GPU（渲染）和 VOP（显示）同时访问，需 dma-buf |
| **用户态映射** | 应用需要 mmap() 直接读写显存，避免拷贝 |
| **生命周期管理** | Buffer 可能被多进程、多 fd、多设备引用，需引用计数 |

#### `struct drm_gem_object`

```c
// include/drm/drm_gem.h
/*
 * drm_gem_object - GEM Buffer Object 基类
 * 代表一块由 DRM 子系统管理的显存，可被 mmap、被不同设备 import/export
 */
struct drm_gem_object {
    struct drm_device *dev;                /* 所属 DRM 设备 */

    kref refcount;                         /* 引用计数 */
    struct dma_buf *dma_buf;               /* 若已 export 为 dma-buf，指向其 */
    struct list_head export_list;          /* 挂入 dev->gem_objects 链表 */

    struct drm_vma_offset_node vma_node;   /* 用于 mmap 的 VMA 偏移管理 */

    /* 内存页 */
    struct page **pages;                   /* 物理页数组（scatter-gather 时） */
    struct sg_table *sgt;                   /* scatterlist 表 */
    void *vaddr;                           /* 内核虚拟地址（可选） */

    size_t size;                           /* 总字节数 */

    /* 句柄：用户态通过 handle 引用此 BO */
    struct idr *name;                       /* GEM 全局名（可选） */

    /* ... */
};
```

**核心 API：**
```c
/* 初始化 GEM BO */
void drm_gem_object_init(struct drm_device *dev,
                         struct drm_gem_object *obj, size_t size);

/* Dumb Buffer 创建（最简单的显存分配，无 GPU 加速，专用于 KMS） */
int drm_gem_dumb_create(struct drm_file *file_priv,
                        struct drm_device *dev,
                        struct drm_mode_create_dumb *args);

/* mmap 映射到用户态 */
int drm_gem_mmap(struct file *filp, struct vm_area_struct *vma);

/* 引用计数 */
struct drm_gem_object *drm_gem_object_get(struct drm_gem_object *obj);
void drm_gem_object_put(struct drm_gem_object *obj);

/* dma-buf 跨设备共享 */
struct dma_buf *drm_gem_prime_export(struct drm_gem_object *obj, int flags);
struct drm_gem_object *drm_gem_prime_import(struct drm_device *dev,
                                            struct dma_buf *dma_buf);
```

**Dumb Buffer 机制（KMS 帧缓冲的核心）：**

```
Userspace (libdrm / modetest / kmscube)
   │
   │  drmModeCreateDumbBuffer(width, height, bpp)
   ├──────────────────────────────────────────────────►
   │                       Kernel
   │                       drm_ioctl(DRM_IOCTL_MODE_CREATE_DUMB)
   │                              │
   │                              ▼
   │                       rockchip_gem_dumb_create()
   │                              │
   │                              ├──► 计算 size = width * height * bpp / 8
   │                              │
   │                              ├──► 对齐到页大小 (PAGE_ALIGN)
   │                              │
   │                              ├──► drm_gem_object_init()
   │                              │        └── 分配/初始化 GEM BO
   │                              │
   │                              ├──► rockchip_gem_alloc_buf()
   │                              │        └── dma_alloc_coherent() 或 CMA
   │                              │
   │                              └──► 返回 handle (用户态引用 ID)
   │
   │  drmModeMapDUMB(handle)
   ├──────────────────────────────────────────────────►
   │                       drm_ioctl(DRM_IOCTL_MODE_MAP_DUMB)
   │                              │
   │                              └──► 返回 offset（用于 mmap）
   │
   │  mmap(fd, offset, size)
   ├──────────────────────────────────────────────────►
   │                       drm_gem_mmap()
   │                              │
   │                              └──► 建立页表映射，用户态获得 VA
   │
   ◄──────────────────────────────────────────────────
   用户态可直接读写 framebuffer 内存
```

**面试关键点：**
- **Dumb Buffer** 是 KMS 显示专用的简单显存分配，不做 tiling/compression，直接线性存储像素
- `drmModeCreateDumbBuffer` 分配的内存通常是 **CMA（Contiguous Memory Allocator）** 或 `dma_alloc_coherent` 提供的物理连续内存
- 用户态通过 `mmap()` 映射后，可直接读写像素； Weston/kmscube 就是这么做的
- **dma-buf** 允许将 GEM BO 导出为文件描述符，被 V4L2、OpenGL、Vulkan 等其他子系统导入，实现零拷贝

---

## 2. MIPI DSI 协议

### 2.1 DSI vs CSI-2：同源异流

MIPI DSI（Display Serial Interface）和 MIPI CSI-2（Camera Serial Interface 2）同属 MIPI Alliance 定义的移动设备高速串行接口，但目标方向相反：

| 特性 | MIPI DSI | MIPI CSI-2 |
|------|----------|------------|
| **方向** | Host → Panel（输出） | Sensor → Host（输入） |
| **协议层** | 基于 DCS（Display Command Set）或 Generic 包 | 基于 CSI-2 数据类型定义 |
| **物理层** | D-PHY（1 CLK + 1~4 DATA lane） | D-PHY（1 CLK + 1~4 DATA lane）或 C-PHY |
| **工作模式** | **HS（高速）+ LP（低功耗）** | HS + LP（控制/初始化） |
| **差分对** | 专用的 Clock Lane（Host → Panel 提供） | Clock Lane 由 Sensor 提供 |
| **命令类型** | DCS 命令（panel 标准）+ Generic 命令（厂商自定义） | 短包/长包（帧/行/数据同步） |
| **应用场景** | 手机 LCD/OLED、车载仪表、嵌入式显示屏 | 手机 Camera、机器视觉、车载 ADAS |

**关键区别：**
- DSI 的 **Clock Lane 由 Host（SoC）提供**，Panel 作为从设备接收时钟；CSI-2 的 Clock Lane 由 Sensor 提供，SoC 作为从设备接收
- DSI 支持 **命令模式（Command Mode）** 和 **视频模式（Video Mode）**；CSI-2 只有连续数据流模式
- DSI 协议层定义了 **DCS（Display Command Set）**，一套标准化的显示控制命令集（如 SoftReset、SetAddressMode、WriteMemoryStart）；CSI-2 没有此类高层命令集

---

### 2.2 DSI 数据包格式

DSI 数据包分为 **短包（Short Packet）** 和 **长包（Long Packet）**，结构与 CSI-2 类似但有 DSI 特有的 header 定义。

#### 短包（Short Packet）— 4 字节

```
┌──────────┬──────────┬──────────┬──────────┐
│  Data ID │  CMD/DT  │  Param   │   ECC    │
│  (8 bit) │  (8 bit) │  (8 bit) │  (8 bit) │
└──────────┴──────────┴──────────┴──────────┘

Data ID [7:6] = Virtual Channel (VC, 0~3)
Data ID [5:0] = Data Type (DT)

常见 DT：
  0x05 = DCS Short Write, 0 parameter  (如 DCS NOP)
  0x15 = DCS Short Write, 1 parameter   (如 DCS SetBrightness + 1 byte 值)
  0x37 = Set Maximum Return Packet Size
```

**用途：** 发送简单的 DCS 命令（无 payload 或仅 1 byte payload），如 `DCS_SoftReset`、`DCS_SetPixelFormat`。

#### 长包（Long Packet）— 6~65541 字节

```
┌──────────┬──────────┬──────────┬──────────┬──────────┬──────────┐
│  Data ID │ WC[7:0]  │ WC[15:8] │   ECC    │ Payload  │  CRC     │
│  (8 bit) │  (8 bit) │  (8 bit) │  (8 bit) │(WC bytes)│ (16 bit) │
└──────────┴──────────┴──────────┴──────────┴──────────┴──────────┘
         ▲          ▲          ▲          ▲          ▲
         │          │          │          │          │
      SoT (HS)      │          │          │          EoT (HS)
                    │          │          │
              Header (protected by ECC)   │
                                          │
                                    Payload (protected by CRC)

Data ID [7:6] = Virtual Channel (VC)
Data ID [5:0] = Data Type (DT)

常见 DT：
  0x39 = DCS Long Write                  (如初始化命令序列)
  0x29 = Generic Long Write              (厂商自定义长包)
  0x0E = Compressed Pixel Stream         (部分 Panel 支持)
```

**ECC（Error Correction Code）：** 8 bit，可纠正 header 中 1 bit 错误，检测 2 bit 错误。
**CRC（Cyclic Redundancy Check）：** 16 bit，保护整个 payload。

#### DCS 命令 vs Generic 命令

| 类型 | 定义 | 用途 | 示例 |
|------|------|------|------|
| **DCS 命令** | MIPI Alliance 标准 Display Command Set | Panel 通用控制 | `0x01` SoftReset、`0x36` SetAddressMode、`0x2A` SetColumnAddress |
| **Generic 命令** | 厂商自定义，无标准语义 | Panel 特有功能 | 伽马校准、触控同步、亮度曲线、初始化序列中的自定义寄存器 |

**常用 DCS 命令速查：**

| DCS 命令 | 编码 | 功能 |
|----------|------|------|
| `DCS_NOP` | 0x00 | 空操作 |
| `DCS_SoftReset` | 0x01 | 软件复位 Panel |
| `DCS_GetDisplayPowerMode` | 0x0A | 读取显示电源状态 |
| `DCS_GetPixelFormat` | 0x0C | 读取当前像素格式 |
| `DCS_SetGammaCurve` | 0x26 | 设置伽马曲线 |
| `DCS_SetDisplayOff` | 0x28 | 关闭显示 |
| `DCS_SetDisplayOn` | 0x29 | 开启显示 |
| `DCS_SetColumnAddress` | 0x2A | 设置列地址（GRAM 写入窗口） |
| `DCS_SetPageAddress` | 0x2B | 设置行地址 |
| `DCS_WriteMemoryStart` | 0x2C | 开始写入 GRAM |
| `DCS_SetTearScanline` | 0x44 | 设置撕裂扫描线（TE 同步） |
| `DCS_WriteDisplayBrightness` | 0x51 | 写入显示亮度 |
| `DCS_SetAddressMode` | 0x36 | 设置地址模式（扫描方向、RGB/BGR） |
| `DCS_SetPixelFormat` | 0x3A | 设置像素格式（RGB565/666/888） |

---

### 2.3 DSI 工作模式：HS vs LP

DSI 物理层（D-PHY）定义了两种基本工作模式：

#### LP（Low Power）模式

- **信号方式**：单端信号（LP-DP / LP-DN），非差分
- **速率**：< 10 Mbps
- **用途**：
  - 发送初始化命令序列（Panel 上电后的配置）
  - 发送 DCS 控制命令（如亮度调节、地址模式设置）
  - 低功耗待机（Panel 不刷新时）
- **电气特性**：LP-11（空闲，高电平）、LP-00（进入请求，低电平）、LP-01、LP-10

#### HS（High Speed）模式

- **信号方式**：差分信号（D+ / D-），低电压摆幅
- **速率**：每 lane 80 Mbps ~ 1.5 Gbps（D-PHY v1.2）或 2.5 Gbps（D-PHY v2.1）
- **用途**：传输视频像素数据流
- **进入时序**：
  ```
  LP-11（Idle） → LP-00（请求） → HS-0（准备） → 持续 HS 差分传输
  ```

#### 命令模式（Command Mode）vs 视频模式（Video Mode）

| 模式 | 工作原理 | 适用场景 | 优点 | 缺点 |
|------|---------|---------|------|------|
| **Command Mode** | Host 仅在需要更新画面时发送命令写入 GRAM；Panel 内部有帧缓冲（GRAM），自行扫描刷新 | 静态 UI、电子书、低功耗设备 | 低功耗（无数据时不发）、可用 TE（Tearing Effect）同步避免撕裂 | 需要 Panel 有 GRAM，成本高，视频播放时带宽压力大 |
| **Video Mode** | Host 持续以像素流形式发送视频数据，Panel 无内部帧缓冲，直接显示接收到的像素 | 视频播放、游戏、动态 UI | 无需 GRAM，成本低，适合高速视频 | 功耗高（持续传输），需要精确时序匹配 |

**RK3588 嵌入式 DSI Panel 几乎全部采用 Video Mode**，因为：
1. 成本低（省去 GRAM）
2. 视频流畅（无 GRAM 刷新延迟）
3. Linux DRM/KMS 天然支持持续扫描输出（CRTC 持续输出像素流）

---

### 2.4 DSI 物理层：Lane 与时钟

#### Lane 配置

DSI 物理层采用 **1 对 Clock Lane + 1~4 对 Data Lane** 的差分结构：

| Lane 数 | 最大带宽（D-PHY v1.2） | 典型应用 |
|---------|----------------------|---------|
| 1-lane | 1.5 Gbps | 低分辨率、小屏（< 480p） |
| 2-lane | 3.0 Gbps | 720p 级显示屏 |
| 4-lane | 6.0 Gbps | 1080p/2K 级显示屏 |

**带宽计算公式（Video Mode）：**

```
所需带宽 = 分辨率宽 × 分辨率高 × 刷新率 × 每像素 bit 数 × (1 + 开销)

实际 DSI 带宽 = lane数 × 每lane数据率 × 编码效率

编码效率 ≈ 80%（考虑 8b/10b 编码、包头开销、消隐期）
```

**示例计算（1080p@60fps RGB888）：**

```
分辨率：1920 × 1080
刷新率：60 Hz
格式：RGB888（24 bit/像素）

原始像素带宽 = 1920 × 1080 × 60 × 24 = 2.986 Gbps

考虑消隐期（H-blanking + V-blanking）约占 20%：
总带宽需求 ≈ 2.986 / 0.8 = 3.73 Gbps

4-lane DSI 最大带宽 = 4 × 1.5 = 6.0 Gbps ✓（满足）
2-lane DSI 最大带宽 = 2 × 1.5 = 3.0 Gbps ✗（不足）
```

#### Clock Lane 与 Data Lane 的相位关系

- **Clock Lane**：由 DSI Host（SoC）持续输出差分时钟，Panel 用此时钟采样 Data Lane
- **Data Lane**：在 CLK 已稳定于 HS 模式后，独立进入 HS 模式传输数据包
- **DDR（Double Data Rate）**：数据在 CLK 的 **上升沿和下降沿** 都被采样
  ```
  有效数据率 = CLK 频率 × 2 × lane数
  ```
- **Escape Mode**：Data Lane 在 LP 状态下可进入 Escape Mode，用于 LPDT（低功耗数据传输）和 ULPS（超低功耗状态）

---

### 2.5 DSI 时序：HSA / HBP / HACT / HFP

DSI Video Mode 的时序与 MIPI CSI-2 类似，也是基于扫描行的概念，但方向相反（Host → Panel）。

#### 水平时序参数

| 参数 | 全称 | 含义 | 对应 DSI 包类型 |
|------|------|------|----------------|
| **HSA** | Horizontal Sync Active | 行同步有效期 | 短包：HSync Start + HSync End |
| **HBP** | Horizontal Back Porch | 行后肩，同步后到有效数据前的空白 | 空白包（Null Packet）或 LP |
| **HACT** | Horizontal Active | 有效像素数据传输期 | 长包：Pixel Data |
| **HFP** | Horizontal Front Porch | 行前肩，有效数据后到下一行同步前的空白 | 空白包（Null Packet）或 LP |

**水平扫描序列（一行）：**

```
HSync Active (HSA) → H Back Porch (HBP) → H Active (HACT, 像素数据) → H Front Porch (HFP)
      │                    │                      │                      │
      ▼                    ▼                      ▼                      ▼
  短包: HSync         空白/Null 包            长包: Pixel Data        空白/Null 包
```

#### 垂直时序参数

| 参数 | 全称 | 含义 |
|------|------|------|
| **VSA** | Vertical Sync Active | 帧同步有效期（若干行） |
| **VBP** | Vertical Back Porch | 帧后肩，同步后到第一行有效数据前的空白行数 |
| **VACT** | Vertical Active | 有效显示行数（即分辨率高度） |
| **VFP** | Vertical Front Porch | 帧前肩，最后一行有效数据后到下一帧同步前的空白行数 |

**一帧扫描序列：**

```
VSync Active (VSA) → V Back Porch (VBP) → V Active (VACT, 逐行像素) → V Front Porch (VFP)
      │                    │                      │                      │
      ▼                    ▼                      ▼                      ▼
  短包: VSync         空白行 (HSA+HBP+HACT+HFP)   有效行               空白行
```

#### Burst Mode 与 Non-Burst Mode

DSI Video Mode 下，像素数据传输有两种组织方式：

| 模式 | 描述 | 带宽需求 | 适用场景 |
|------|------|---------|---------|
| **Non-Burst Mode with Sync Events** | 每行都发完整的 HSA/HBP/HACT/HFP 时序包 | 与实际分辨率时序一致 | 通用兼容性最好 |
| **Non-Burst Mode with Sync Pulses** | 类似 Sync Events，但 Sync Pulse 更宽 | 略高 | 需要更宽同步窗口的 Panel |
| **Burst Mode** | 每帧的有效像素数据在尽可能短的时间内突发传输，其余时间进入 LP | 峰值带宽高，平均带宽低 | 低功耗、支持快速 LP 切换的 Panel |

**面试关键点：**
- RK3588 的 DW MIPI DSI Host Controller 默认使用 **Non-Burst Mode with Sync Events**，兼容性最好
- Burst Mode 需要 Panel 支持快速进入/退出 HS，且 DSI Host 能精确控制突发时长
- 时序参数（HSA/HBP/HACT/HFP/VSA/VBP/VACT/VFP）由 Panel 驱动从设备树或 `panel_desc` 读取，传递给 DSI Host 配置

---

## 3. RK3588 显示架构

### 3.1 VOP2 / VOP3 架构（Video Output Processor）

RK3588 是瑞芯微旗舰 SoC，其显示子系统由 **VOP（Video Output Processor）** 作为核心扫描输出引擎。RK3588 使用的是 **VOP2 架构**（部分文档也称 VOP3，实际指同一代架构）。

#### VOP 在 SoC 中的位置

```
                    RK3588 Display Subsystem
┌─────────────────────────────────────────────────────────────┐
│                                                             │
│  DDR / SRAM（显存 Frame Buffer）                            │
│       │                                                     │
│       ▼                                                     │
│  ┌─────────────────────────────────────────────────────┐   │
│  │                  AXI Interconnect                      │   │
│  │  （DMA 读取 Frame Buffer → VOP Plane → CRTC 扫描输出）  │   │
│  └─────────────────────────────────────────────────────┘   │
│       │                                                     │
│       ▼                                                     │
│  ┌─────────────────────────────────────────────────────┐   │
│  │                    VOP2 / VOP3                         │   │
│  │  ┌─────────┐  ┌─────────┐  └─────────┐  ┌─────────┐ │   │
│  │  │  VOP0   │  │  VOP1   │  │  VOP2   │  │  VOP3   │ │   │
│  │  │ (CRTC0) │  │ (CRTC1) │  │ (CRTC2) │  │ (CRTC3) │ │   │
│  │  │ 4 Plane │  │ 4 Plane │  │ 4 Plane │  │ 4 Plane │ │   │
│  │  │ HDMI0   │  │ HDMI1   │  │  DSI0   │  │  DSI1   │ │   │
│  │  │  eDP0   │  │  DP0    │  │  DP1    │  │         │ │   │
│  │  └────┬────┘  └────┬────┘  └────┬────┘  └────┬────┘ │   │
│  │       │            │            │            │        │   │
│  │       └────────────┴────────────┴────────────┘        │   │
│  │                      │                                 │   │
│  │                      ▼                                 │   │
│  │               AHB/APB 配置总线                          │   │
│  └─────────────────────────────────────────────────────┘   │
│       │                                                     │
│       ▼                                                     │
│  ┌─────────────┐  ┌─────────────┐  ┌─────────────┐        │
│  │  MIPI DSI0  │  │  MIPI DSI1  │  │   HDMI TX   │        │
│  │  (4-lane)   │  │  (4-lane)   │  │             │        │
│  │  Encoder    │  │  Encoder    │  │  Encoder    │        │
│  └──────┬──────┘  └──────┬──────┘  └──────┬──────┘        │
│         │                │                │               │
│         ▼                ▼                ▼               │
│  ┌─────────────┐  ┌─────────────┐  ┌─────────────┐     │
│  │  DSI Panel  │  │  DSI Panel  │  │ HDMI Monitor│     │
│  │  Connector  │  │  Connector  │  │  Connector  │     │
│  └─────────────┘  └─────────────┘  └─────────────┘     │
│                                                             │
└─────────────────────────────────────────────────────────────┘
```

#### RK3588 显示资源总览

| 资源 | 数量 | 说明 |
|------|------|------|
| **VOP（CRTC）** | 4 个 | VOP0~VOP3，每个独立扫描输出 |
| **MIPI DSI** | 2 组 | DSI0（4-lane）、DSI1（4-lane），可接 2 块 DSI Panel |
| **HDMI** | 2 组 | HDMI0（支持 8K）、HDMI1（支持 4K） |
| **eDP** | 1 组 | Embedded DisplayPort |
| **DP** | 2 组 | DisplayPort（可与 Type-C 复用） |
| **Plane/VOP** | 4+ 个 | 每个 VOP 支持 Primary + 3~4 Overlay + 1 Cursor |

**面试关键点：**
- RK3588 可同时驱动 **4 路独立显示输出**（如 DSI + HDMI + eDP + DP 各一路），每路有独立的分辨率和刷新率
- VOP 内部有 **多 Plane 硬件合成器**，可在硬件层面叠加多层图像，无需 GPU 做合成（节省带宽和功耗）
- VOP 到各接口的映射是**硬件固定的**（通过设备树 `ports` → `remote-endpoint` 描述），但部分 VOP 可通过内部 mux 选择输出到不同 Encoder

---

### 3.2 显示输出链路：VOP → MIPI DSI

以 RK3588 接 MIPI DSI LCD Panel 为例，完整数据链路如下：

```
┌─────────────────────────────────────────────────────────────┐
│                       DDR Memory                            │
│  ┌────────────────────────────────────────────────────────┐ │
│  │              Frame Buffer (GEM BO)                      │ │
│  │  [Pixel Data: RGB888 / RGB565 / ARGB8888]              │ │
│  │  stride = width × bytes_per_pixel（可能含 padding）      │ │
│  └────────────────────────────────────────────────────────┘ │
│       │                                                     │
│       │ DMA read (AXI)                                     │
│       ▼                                                     │
│  ┌─────────────────────────────────────────────────────────┐│
│  │                     VOP (e.g. VOP2)                      ││
│  │  ┌─────────┐  ┌─────────┐  ┌─────────┐  ┌─────────┐   ││
│  │  │ Plane 0 │  │ Plane 1 │  │ Plane 2 │  │ Plane 3 │   ││
│  │  │ Primary │  │ Overlay │  │ Overlay │  │ Cursor  │   ││
│  │  │ (FB)    │  │ (Video) │  │ (UI)    │  │ (Mouse) │   ││
│  │  └────┬────┘  └────┬────┘  └────┬────┘  └────┬────┘   ││
│  │       └────────────┴────────────┴────────────┘        ││
│  │                      │                                ││
│  │                      ▼                                ││
│  │              ┌───────────────┐                        ││
│  │              │  HW Composer  │  ← 硬件层叠合成        ││
│  │              │ (alpha/zpos)  │                        ││
│  │              └───────┬───────┘                        ││
│  │                      │                                ││
│  │                      ▼                                ││
│  │              ┌───────────────┐                        ││
│  │              │     CRTC      │  ← 扫描输出引擎        ││
│  │              │ (HSA/HBP/     │                        ││
│  │              │  HACT/HFP...)  │                        ││
│  │              └───────┬───────┘                        ││
│  └──────────────────────┼─────────────────────────────────┘│
│                         │                                  │
│                         ▼                                  │
│  ┌─────────────────────────────────────────────────────────┐│
│  │              MIPI DSI Host Controller                  ││
│  │  (DesignWare MIPI DSI IP，dw-mipi-dsi.c)               ││
│  │  • 并行 RGB → 串行 DSI 转换                           ││
│  │  • 生成 D-PHY Clock Lane + Data Lane                    ││
│  │  • 打包像素数据为 DSI 长包                              ││
│  │  • 发送 DCS 初始化命令（LP 模式）                       ││
│  │  • Video Mode: Non-Burst with Sync Events               ││
│  └──────────────────────┬─────────────────────────────────┘│
│                         │                                  │
│                         │ 4-lane differential              │
│                         ▼                                  │
│  ┌─────────────────────────────────────────────────────────┐│
│  │                   DSI Panel Module                       ││
│  │  (LCD/OLED Driver IC，如 JD9365 / ILI9881C / ST7701S)  ││
│  │  • 解析 DSI 包，恢复像素数据                             ││
│  │  • 按扫描时序驱动 TFT/OLED 阵列                          ││
│  │  • 内置 Gamma / Vcom / Source/Gate 驱动电路              ││
│  └─────────────────────────────────────────────────────────┘│
└─────────────────────────────────────────────────────────────┘
```

#### 显示内存：Frame Buffer → VOP → GEM BO

```
Userspace (Weston / kmscube / Qt)
   │
   │ 1. 申请 GEM BO（显存）
   ├────────────────────────────────────────►
   │    drmModeCreateDumbBuffer()
   │         └── GEM BO 分配（CMA / dma_alloc_coherent）
   │
   │ 2. 将 GEM BO 绑定为 Framebuffer
   ├────────────────────────────────────────►
   │    drmModeAddFB2()
   │         └── 创建 drm_framebuffer，指向 GEM BO
   │         └── fb_id 返回用户态
   │
   │ 3. 将 Framebuffer 设置到 Plane
   ├────────────────────────────────────────►
   │    drmModeSetPlane()
   │    或 drmModeAtomicCommit()
   │         └── 配置 Plane 的 fb_id、crtc_id、src/dst rect
   │         └── 触发 CRTC 扫描输出
   │
   │ 4. 用户态 mmap GEM BO，直接绘制像素
   ├────────────────────────────────────────►
   │    mmap(fd, gem_offset)
   │         └── 用户态 VA 指向显存物理页
   │         └── 直接 write() RGB 像素
   │
   ◄────────────────────────────────────────
   VOP DMA 持续读取 GEM BO 的物理地址
   输出到 DSI Host → Panel 显示
```

**面试关键点：**
- **stride（pitch）**：每行实际占用的字节数，通常 `stride = ALIGN(width * bpp / 8, 64)`，VOP 需要按 burst 对齐读取
- ** tiling / linear**：GEM Dumb Buffer 是 linear（线性）存储，即逐行连续；GPU 渲染常用 tiled（块存储）以优化缓存，但 KMS scanout 要求 linear
- **CMA（Contiguous Memory Allocator）**：RK3588 的 GEM BO 通常由 CMA 分配，需要在内核命令行或设备树中预留 CMA 区域（如 `cma=64M`）

---

## 4. Display Pipeline 基础

### 4.1 DRM Plane：Primary / Overlay / Cursor

Plane 是 DRM/KMS 中**层叠合成**的核心抽象。现代 SoC 的 VOP/DPU 支持硬件层面的多平面合成，避免依赖 GPU 做全屏合成（节省大量内存带宽和功耗）。

#### 三种 Plane 类型详解

| 类型 | 数量/CRTC | 尺寸限制 | 用途 | RK3588 VOP 支持 |
|------|----------|---------|------|----------------|
| **Primary** | 必须有且仅有 1 个 | 全屏（通常等于 CRTC 分辨率） | 桌面背景、主显示层 | 1 个/CRTC |
| **Overlay** | 0~N 个 | 任意（受硬件限制） | 视频层、UI 层、弹窗 | 3~4 个/CRTC |
| **Cursor** | 0~1 个 | 小尺寸（64×64 或 128×128） | 鼠标光标 | 1 个/CRTC |

#### Plane 属性（Atomic 属性）

现代 DRM/KMS 使用 **Atomic Commit** 配置 Plane，通过 property 设置：

| 属性 | 类型 | 说明 |
|------|------|------|
| `FB_ID` | blob | 绑定的 framebuffer ID（指向 GEM BO） |
| `CRTC_ID` | object | 归属的 CRTC |
| `SRC_X/Y/W/H` | range | 源矩形（从 framebuffer 中裁切） |
| `DST_X/Y/W/H` | range | 目标矩形（在 CRTC 输出中的位置） |
| `ZPOS` | range | 层叠顺序，值大的在上层 |
| `alpha` | range | 透明度（0~255 或 0.0~1.0） |
| `pixel blend mode` | enum | 混合模式（Pre-multiplied / Coverage） |

**Plane 层叠合成示例：**

```
ZPOS=0: Primary Plane  → 全屏桌面背景 (1920×1080, RGBA8888)
ZPOS=1: Overlay Plane 0 → 视频层 (1280×720, NV12, 居中)
ZPOS=2: Overlay Plane 1 → UI 弹窗 (400×300, RGBA8888, 右上角)
ZPOS=3: Cursor Plane    → 鼠标光标 (32×32, 跟随鼠标)

VOP HW Composer 按 ZPOS 顺序合成：
  Primary → Overlay 0 → Overlay 1 → Cursor
  每层可独立配置 alpha blending、color key、rotation
```

**面试关键点：**
- RK3588 VOP2 的每个 CRTC 支持 **4 个 Overlay Plane**，意味着可同时硬件合成 4 层图像（如背景 + 2 路视频 + UI）
- 若 Plane 数量不足，上层（如 Weston）会退化为 **GPU 合成**（将所有层先渲染到一个 texture，再提交给 Primary Plane），功耗和延迟增加
- `SRC_RECT` 和 `DST_RECT` 支持**硬件缩放和裁切**：如视频原始 3840×2160，但只显示 1920×1080，VOP 可在扫描时硬件缩小（节省 DMA 带宽）

---

### 4.2 CRTC：扫描输出到哪个 Connector

CRTC 是 DRM/KMS 的**扫描输出核心**。一个 CRTC 在同一时刻只能输出到一个 Connector（通过 Encoder 转换），但可以通过克隆（clone）同时输出到多个 Encoder/Connector。

#### CRTC 状态（Atomic 状态机）

```c
// include/drm/drm_crtc.h
struct drm_crtc_state {
    struct drm_crtc *crtc;

    bool enable;                         /* 是否启用此 CRTC */
    bool active;                         /* 是否正在扫描输出 */
    bool planes_changed;                 /* Plane 配置是否变化 */
    bool mode_changed;                   /* 显示模式是否变化 */
    bool active_changed;                 /* active 状态是否变化 */

    struct drm_display_mode mode;        /* 目标显示模式 */
    struct drm_display_mode adjusted_mode; /* 硬件实际配置的模式（可能微调） */

    uint16_t *gamma_lut;                 /* Gamma LUT（若支持） */
    struct drm_property_blob *degamma_lut_blob;
    struct drm_property_blob *ctm_blob;

    /* 关联 */
    struct drm_connector **connectors;   /* 此 CRTC 驱动的 connector 列表 */
    int num_connectors;
    struct drm_plane **planes;           /* 此 CRTC 使用的 plane 列表 */
    int num_planes;

    /* ... */
};
```

**CRTC 配置流程（Atomic Commit）：**

```
用户态（Weston / modetest）
   │
   │ 1. 创建 drmModeAtomicReqPtr req
   ├────────────────────────────────────────►
   │
   │ 2. 设置 Plane 属性
   ├────────────────────────────────────────►
   │    drmModeAtomicAddProperty(req, plane_id, "FB_ID", fb_id)
   │    drmModeAtomicAddProperty(req, plane_id, "CRTC_ID", crtc_id)
   │    drmModeAtomicAddProperty(req, plane_id, "SRC_X", 0)
   │    drmModeAtomicAddProperty(req, plane_id, "SRC_W", 1920 << 16)
   │    drmModeAtomicAddProperty(req, plane_id, "DST_X", 0)
   │    drmModeAtomicAddProperty(req, plane_id, "DST_W", 1920)
   │
   │ 3. 设置 CRTC 属性
   ├────────────────────────────────────────►
   │    drmModeAtomicAddProperty(req, crtc_id, "MODE_ID", mode_blob_id)
   │    drmModeAtomicAddProperty(req, crtc_id, "ACTIVE", 1)
   │
   │ 4. 设置 Connector 属性
   ├────────────────────────────────────────►
   │    drmModeAtomicAddProperty(req, conn_id, "CRTC_ID", crtc_id)
   │
   │ 5. 提交 Atomic Commit
   ├────────────────────────────────────────►
   │    drmModeAtomicCommit(fd, req, DRM_MODE_ATOMIC_NONBLOCK, NULL)
   │         │
   │         ▼
   │    内核 drm_atomic_commit()
   │         │
   │         ├──► drm_atomic_check_only()  ← 校验所有状态合法性
   │         │         ├──► crtc->funcs->atomic_check()
   │         │         ├──► plane->funcs->atomic_check()
   │         │         └──► connector->helper->atomic_check()
   │         │
   │         ├──► drm_atomic_helper_commit()
   │         │         ├──► 等待前一帧完成（vblank）
   │         │         ├──► crtc->funcs->atomic_begin()
   │         │         ├──► plane->funcs->atomic_update()  ← 配置 FB 地址
   │         │         ├──► crtc->funcs->atomic_flush()      ← 配置时序寄存器
   │         │         └──► crtc->funcs->atomic_enable()     ← 启动扫描
   │         │
   │         └──► 返回 0（成功）或错误码
   │
   ◄────────────────────────────────────────
```

---

### 4.3 Encoder：信号转换（RGB→MIPI/HDMI/eDP）

Encoder 是 DRM/KMS 中**信号格式转换**的抽象层。SoC 内部的 VOP 输出的是并行 RGB 信号，需要转换为各种物理接口所需的串行差分信号。

#### 各类 Encoder 的职责

| Encoder 类型 | 输入 | 输出 | 典型芯片/IP |
|-------------|------|------|------------|
| **MIPI DSI** | 并行 RGB + 控制 | D-PHY 差分（1~4 lane） | DesignWare MIPI DSI Host（RK3588 内置） |
| **HDMI** | 并行 RGB + 音频 | TMDS 差分 | Synopsys HDMI TX / Rockchip HDMI TX |
| **eDP** | 并行 RGB | DP 差分（1~4 lane） | Rockchip eDP TX |
| **DP** | 并行 RGB | DP 差分（1~4 lane） | Synopsys DP TX / Rockchip DP TX |
| **LVDS** | 并行 RGB | LVDS 差分 | 部分 SoC 内置 LVDS Encoder |

**RK3588 DSI Encoder 链路：**

```
VOP CRTC (并行 RGB)
   │
   ▼
┌─────────────────────┐
│   MIPI DSI Host     │  ← dw-mipi-dsi.c / dw-mipi-dsi-rockchip.c
│  (DesignWare IP)    │
│  • 接收并行 RGB 像素 │
│  • 按 HSA/HBP/HACT/HFP 打包为 DSI 长包
│  • 生成 D-PHY CLK Lane（HS 模式）
│  • 输出 4-lane Data Lane 差分信号
└──────────┬──────────┘
           │ MIPI DSI 差分对
           ▼
┌─────────────────────┐
│     DSI Panel       │  ← panel-xxx.c
│  (LCD/OLED Driver IC)│
│  • 解析 DSI 包      │
│  • 驱动 TFT 像素阵列 │
│  • 输出显示          │
└─────────────────────┘
```

---

### 4.4 Connector：物理输出接口

Connector 是用户态可见的**物理输出端口**抽象。`modetest` 工具列出的 connector 列表就是 `drm_connector` 对象。

#### Connector 的关键回调

```c
struct drm_connector_funcs {
    /* 检测连接状态 */
    enum drm_connector_status (*detect)(struct drm_connector *connector, bool force);

    /* 填充模式列表 */
    int (*fill_modes)(struct drm_connector *connector, uint32_t max_x, uint32_t max_y);

    /* 读取 EDID（若支持） */
    struct edid * (*get_edid)(struct drm_connector *connector, struct i2c_adapter *i2c);

    /* 设置属性 */
    int (*set_property)(struct drm_connector *connector,
                        struct drm_property *property, uint64_t val);

    void (*destroy)(struct drm_connector *connector);
    /* ... */
};

struct drm_connector_helper_funcs {
    /* 获取最佳 Encoder */
    int (*get_modes)(struct drm_connector *connector);
    enum drm_mode_status (*mode_valid)(struct drm_connector *connector,
                                        struct drm_display_mode *mode);
    struct drm_encoder * (*best_encoder)(struct drm_connector *connector);
    /* ... */
};
```

**DSI Connector 的特殊性：**

与 HDMI/DP 不同，DSI Panel 通常是**直接焊接在主板上**的，不可热插拔：
- `detect()` 直接返回 `connector_status_connected`（无 HPD GPIO）
- 无 EDID，模式列表由 Panel 驱动的 `panel_desc` 或设备树硬编码提供
- `get_modes()` 从 `drm_panel` 的 `timings` 数组获取支持的时序

---

### 4.5 Bridge：外部转接芯片

Bridge 是 DRM/KMS 中介于 **Encoder 和 Connector** 之间的可选中间层，用于抽象**外部转接芯片**。

#### 为什么需要 Bridge？

现代嵌入式系统中，SoC 的 Encoder 输出信号可能需要经过外部芯片做**协议转换**：

| Bridge 芯片 | 功能 | 典型应用 |
|------------|------|---------|
| **IT6505** | MIPI DSI → HDMI | 无原生 HDMI 的 SoC 转 HDMI 输出 |
| **ANX7625** | MIPI DSI → DP/eDP | DSI 转 DP/Type-C DP Alt Mode |
| **LT9611** | MIPI DSI → HDMI | 车载/工业 DSI 转 HDMI |
| **SN65DSI83/84/86** | MIPI DSI → LVDS | DSI 转 LVDS 驱动传统 LCD |
| **TC358775/6** | MIPI DSI → eDP | DSI 转 eDP 高分辨率屏 |

#### Bridge 注册与链路

```c
// include/drm/drm_bridge.h
struct drm_bridge {
    struct device *dev;
    struct list_head list;                 /* 挂入 mode_config->bridge_list */

    struct drm_bridge *next;               /* 级联的下一个 bridge（链式结构） */

    const struct drm_bridge_funcs *funcs;

    /* ... */
};

struct drm_bridge_funcs {
    int (*attach)(struct drm_bridge *bridge, enum drm_bridge_attach_flags flags);
    void (*detach)(struct drm_bridge *bridge);

    /* 模式设置 */
    enum drm_mode_status (*mode_valid)(struct drm_bridge *bridge,
                                        const struct drm_display_info *info,
                                        const struct drm_display_mode *mode);
    void (*mode_set)(struct drm_bridge *bridge,
                      const struct drm_display_mode *mode,
                      const struct drm_display_mode *adjusted_mode);

    /* 启用/禁用 */
    void (*enable)(struct drm_bridge *bridge);
    void (*disable)(struct drm_bridge *bridge);

    /* 原子接口 */
    int (*atomic_check)(struct drm_bridge *bridge,
                        struct drm_bridge_state *bridge_state);
    void (*atomic_pre_enable)(struct drm_bridge *bridge,
                               struct drm_bridge_state *old_bridge_state);
    void (*atomic_enable)(struct drm_bridge *bridge,
                           struct drm_bridge_state *old_bridge_state);
    void (*atomic_disable)(struct drm_bridge *bridge,
                            struct drm_bridge_state *old_bridge_state);
    void (*atomic_post_disable)(struct drm_bridge *bridge,
                                 struct drm_bridge_state *old_bridge_state);
};
```

**Bridge 链路示例（DSI → HDMI）：**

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

**面试关键点：**
- Bridge 是**可选的**，若 SoC 的 Encoder 直接对接 Panel/显示器，则无需 Bridge
- Bridge 可以**级联**（`bridge->next`），如 DSI → LVDS → Panel，形成 chain
- Bridge 驱动通常通过 I2C/SPI 配置外部芯片寄存器，需要在设备树中声明 `bridge@xx` 节点
- `drm_bridge_add()` 将 bridge 注册到全局链表，`drm_bridge_attach()` 将其绑定到 Encoder/Connector

---

## 附录：关键结构体速查表

| 结构体 | 定义文件 | 作用 | 面试频率 |
|--------|---------|------|----------|
| `struct drm_device` | `drm/drm_device.h` | DRM 顶层设备 | ⭐⭐⭐⭐⭐ |
| `struct drm_driver` | `drm/drm_drv.h` | DRM 驱动操作表 | ⭐⭐⭐⭐⭐ |
| `struct drm_file` | `drm/drm_file.h` | 每个 fd 的 DRM 上下文 | ⭐⭐⭐⭐ |
| `struct drm_mode_config` | `drm/drm_mode_config.h` | KMS 全局配置 | ⭐⭐⭐⭐⭐ |
| `struct drm_crtc` | `drm/drm_crtc.h` | 扫描输出引擎（VOP） | ⭐⭐⭐⭐⭐ |
| `struct drm_encoder` | `drm/drm_encoder.h` | 信号转换器（DSI/HDMI） | ⭐⭐⭐⭐⭐ |
| `struct drm_connector` | `drm/drm_connector.h` | 物理输出接口 | ⭐⭐⭐⭐⭐ |
| `struct drm_plane` | `drm/drm_plane.h` | 图像层叠输入 | ⭐⭐⭐⭐⭐ |
| `struct drm_gem_object` | `drm/drm_gem.h` | GEM Buffer Object | ⭐⭐⭐⭐⭐ |
| `struct drm_framebuffer` | `drm/drm_framebuffer.h` | 帧缓冲描述 | ⭐⭐⭐⭐ |
| `struct drm_atomic_state` | `drm/drm_atomic.h` | 原子提交状态 | ⭐⭐⭐⭐⭐ |
| `struct drm_display_mode` | `drm/drm_modes.h` | 显示模式（分辨率/时序） | ⭐⭐⭐⭐⭐ |
| `struct drm_bridge` | `drm/drm_bridge.h` | 外部转接芯片 | ⭐⭐⭐⭐ |

---

## 附录：关键 IOCTL 速查表

| ioctl | 请求/响应结构 | 功能 | 面试频率 |
|-------|-------------|------|----------|
| `DRM_IOCTL_MODE_GETRESOURCES` | `struct drm_mode_card_res` | 获取 CRTC/Encoder/Connector/FB 数量 | ⭐⭐⭐⭐ |
| `DRM_IOCTL_MODE_GETCRTC` | `struct drm_mode_crtc` | 获取 CRTC 配置 | ⭐⭐⭐⭐ |
| `DRM_IOCTL_MODE_SETCRTC` | `struct drm_mode_crtc` | 设置 CRTC（Legacy） | ⭐⭐⭐ |
| `DRM_IOCTL_MODE_GETPLANE` | `struct drm_mode_get_plane` | 获取 Plane 配置 | ⭐⭐⭐⭐ |
| `DRM_IOCTL_MODE_SETPLANE` | `struct drm_mode_set_plane` | 设置 Plane（Legacy） | ⭐⭐⭐ |
| `DRM_IOCTL_MODE_ATOMIC` | `struct drm_mode_atomic` | 原子提交（现代方式） | ⭐⭐⭐⭐⭐ |
| `DRM_IOCTL_MODE_CREATE_DUMB` | `struct drm_mode_create_dumb` | 创建 Dumb Buffer | ⭐⭐⭐⭐⭐ |
| `DRM_IOCTL_MODE_MAP_DUMB` | `struct drm_mode_map_dumb` | 获取 Dumb Buffer mmap 偏移 | ⭐⭐⭐⭐ |
| `DRM_IOCTL_GEM_OPEN` | `struct drm_gem_open` | 通过全局名打开 GEM BO | ⭐⭐⭐ |
| `DRM_IOCTL_GEM_CLOSE` | `struct drm_gem_close` | 关闭 GEM 句柄 | ⭐⭐⭐⭐ |
| `DRM_IOCTL_PRIME_HANDLE_TO_FD` | `struct drm_prime_handle` | GEM BO → dma-buf fd | ⭐⭐⭐⭐ |
| `DRM_IOCTL_PRIME_FD_TO_HANDLE` | `struct drm_prime_handle` | dma-buf fd → GEM handle | ⭐⭐⭐⭐ |

---

## 附录：显示时序速查

| 参数 | 全称 | 含义 | 典型值（1080p@60） |
|------|------|------|-------------------|
| **HSA** | Horizontal Sync Active | 行同步宽度 | 44 像素 |
| **HBP** | Horizontal Back Porch | 行后肩 | 148 像素 |
| **HACT** | Horizontal Active | 有效显示宽度 | 1920 像素 |
| **HFP** | Horizontal Front Porch | 行前肩 | 88 像素 |
| **HTOTAL** | Horizontal Total | 总行宽 | HSA+HBP+HACT+HFP = 2200 |
| **VSA** | Vertical Sync Active | 帧同步高度 | 5 行 |
| **VBP** | Vertical Back Porch | 帧后肩 | 36 行 |
| **VACT** | Vertical Active | 有效显示高度 | 1080 行 |
| **VFP** | Vertical Front Porch | 帧前肩 | 4 行 |
| **VTOTAL** | Vertical Total | 总帧高 | VSA+VBP+VACT+VFP = 1125 |
| **PCLK** | Pixel Clock | 像素时钟 | 148.5 MHz (1080p60) |

---

> **文档版本**：Part 1 - 基础理论（DRM/KMS 子系统 + MIPI DSI 协议 + RK3588 显示架构 + Display Pipeline）
> **适用平台**：通用 Linux DRM/KMS + RK3588 专项
> **建议后续**：Part 2a DRM 核心源码走读（drm_drv.c / drm_mode_config.c / drm_atomic.c / drm_gem.c）
> **建议后续**：Part 2b RK3588 VOP + DSI 驱动源码（rockchip_drm_vop.c / dw-mipi-dsi.c / panel-xxx.c）

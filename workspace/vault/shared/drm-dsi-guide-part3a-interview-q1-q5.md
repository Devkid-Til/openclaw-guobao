# Linux 嵌入式 DRM + MIPI DSI 面试指南 — Part 3a：面试题库（Q1~Q5）

> 🔮 元一 · 技术面 — 源码级面试指南，覆盖 DRM 子系统核心概念。
> 本文件为 `drm-dsi-guide-plan.md` 中 Part 3a 的交付物。

---

## Q1. DRM 子系统与 fbdev 的区别是什么？

**面试官**：你之前做过显示驱动，那先聊聊 DRM 和传统的 fbdev 有什么区别？为什么 Linux 内核要从 fbdev 迁移到 DRM/KMS？

**满分回答**：

fbdev（framebuffer device）是 Linux 早期显示子系统，核心结构体是 `struct fb_info`，定义在 `include/linux/fb.h`：

```c
struct fb_info {
    struct fb_var_screeninfo var;    /* 可变参数：分辨率、色深 */
    struct fb_fix_screeninfo fix;    /* 固定参数：显存地址、长度 */
    struct fb_ops *fbops;            /* 操作函数集 */
    void __iomem *screen_base;       /* 显存虚拟地址 */
    unsigned long screen_size;     /* 显存大小 */
    ...
};
```

fbdev 的局限性体现在三个层面：

**第一，单缓冲架构**。fbdev 只暴露一块线性显存（`screen_base`），应用直接往里面写像素。没有多 plane 概念，无法做硬件叠加（overlay）。现代 SoC 的 VOP（Video Output Processor）通常支持 4~6 个 plane，fbdev 无法利用。

**第二，无原子更新机制**。fbdev 的 `fb_ioctl(FBIOPUT_VSCREENINFO)` 修改分辨率时，是逐字段生效的。用户态改完 `xres` 再改 `yres`，中间态会被硬件扫描出来，导致画面撕裂。没有"要么全生效、要么全不生效"的事务语义。

**第三，无显存管理**。fbdev 不做显存分配，通常由 bootloader 预留一块固定内存，内核只做 mmap 映射。没有引用计数、没有跨进程共享、没有 import/export 机制。

DRM/KMS 在 `include/drm/drm_device.h` 中定义了 `struct drm_device`：

```c
struct drm_device {
    struct device *dev;
    struct drm_driver *driver;
    struct drm_mode_config mode_config;   /* KMS 配置 */
    struct list_head filelist;            /* 打开的 drm_file 链表 */
    struct idr object_name_idr;         /* GEM 对象名称映射 */
    char *unique;                         /* 设备唯一标识 */
    ...
};
```

DRM 的优势正好对应 fbdev 的三个短板：

1. **多 Plane 支持**：`struct drm_plane`（定义在 `include/drm/drm_plane.h`）代表一个硬件图层。Primary plane 输出主画面，Overlay plane 叠加视频/图片，Cursor plane 输出鼠标。VOP 可以并行扫描多个 plane，由硬件做 alpha 混合。

2. **Atomic Commit**：`drm_atomic_state`（`include/drm/drm_atomic.h`）封装一次完整的显示状态变更。所有 CRTC/Encoder/Connector/Plane 的新状态先写入 `drm_atomic_state`，再调用 `drm_atomic_commit()` 一次性提交。内核保证 commit 是原子的——硬件要么按新配置扫描，要么保持旧配置，不会出现中间态。

3. **GEM 显存管理**：`struct drm_gem_object`（`include/drm/drm_gem.h`）是显存 Buffer Object。支持 `drm_gem_dumb_create()` 创建、引用计数管理、`dma-buf` 跨设备导入导出。用户态通过 `DRM_IOCTL_GEM_CREATE` + `mmap()` 拿到显存映射。

**源码对比总结**：

| 维度 | fbdev (`fb_info`) | DRM (`drm_device`) |
|------|-------------------|-------------------|
| 显存管理 | 无，固定预留 | GEM BO，动态分配 |
| 更新原子性 | 无，逐字段生效 | `drm_atomic_state`，事务提交 |
| 多图层 | 单缓冲 | 多 Plane（Primary/Overlay/Cursor） |
| 用户态接口 | `ioctl(FBIOGET_VSCREENINFO)` | `DRM_IOCTL_MODE_ATOMIC` |
| 跨进程共享 | 不支持 | `dma-buf` export/import |
| 现代 SoC 适配 | 差，无法利用硬件叠加 | 完整支持 VOP/DCSS 等 |

**追问 1**：那 fbdev 现在完全被淘汰了吗？内核里还有它的代码，什么场景下还在用？

**追问 1 回答**：

没有完全淘汰。内核中 `drivers/video/fbdev/` 目录仍然存在，且部分嵌入式场景仍在用 fbdev，原因有三：

1. **简单场景够用**。对于只需要一个固定分辨率、不做图层叠加、不做动态分辨率切换的工业屏，fbdev 代码量小、启动快、调试简单。直接 `mmap()` 写像素就能亮屏。

2. **DRM fbdev 兼容层**。DRM 驱动可以通过 `drm_fb_helper`（`drivers/gpu/drm/drm_fb_helper.c`）注册一个 fbdev 设备节点 `/dev/fb0`。这样老的 fbdev 应用（如 Qt 的 fbdev 后端、DirectFB）无需修改就能跑在 DRM 驱动上。Rockchip DRM 在 `rockchip_drm_fbdev_init()` 中就做了这件事。

3. **早期启动/调试**。bootloader 阶段、内核 panic 时的 Oops 输出，有时依赖简单的 framebuffer 回显。DRM 的 atomic commit 链路太长，panic 时可能走不通。

但主线趋势明确：新驱动必须用 DRM，fbdev 只进不出。内核文档 `Documentation/gpu/drm-kms.rst` 明确建议新硬件写 DRM 驱动。

**追问 2**：你说 DRM 用 `drm_atomic_state` 做原子提交，那这个状态对象具体包含哪些子状态？能展开一下它的结构吗？

**追问 2 回答**：

`struct drm_atomic_state` 定义在 `include/drm/drm_atomic.h`：

```c
struct drm_atomic_state {
    struct drm_device *dev;
    struct drm_modeset_acquire_ctx *acquire_ctx;
    
    struct drm_crtc_state **crtc_states;       /* 每个 CRTC 的新状态 */
    struct drm_plane_state **plane_states;     /* 每个 Plane 的新状态 */
    struct drm_connector_state **connector_states; /* 每个 Connector 的新状态 */
    struct drm_private_state **private_states; /* 驱动私有状态 */
    
    struct drm_crtc **crtcs;       /* 参与本次 commit 的 CRTC */
    struct drm_plane **planes;     /* 参与本次 commit 的 Plane */
    struct drm_connector **connectors; /* 参与本次 commit 的 Connector */
    
    unsigned int num_crtcs;
    unsigned int num_planes;
    unsigned int num_connectors;
    
    bool legacy_cursor_update;     /* 是否是 legacy cursor 更新 */
    bool async_update;             /* 是否异步更新 */
    bool duplicated;               /* 是否已复制 */
    ...
};
```

每个子状态对象都包含该组件的完整配置：

- `struct drm_crtc_state`：mode（分辨率/刷新率）、enable 标志、active 标志、connector_mask（关联哪些 connector）、plane_mask（关联哪些 plane）
- `struct drm_plane_state`：crtc（绑定到哪个 CRTC）、fb（绑定的 framebuffer）、src/dst 矩形（裁剪和缩放）、rotation、zpos
- `struct drm_connector_state`：crtc（绑定到哪个 CRTC）、dpms 电源状态、tv 属性、HDR 元数据

`drm_atomic_helper_check()` 会遍历所有子状态，调用各组件的 `.atomic_check()` 回调验证配置合法性。例如 VOP 驱动中的 `vop_crtc_atomic_check()` 会检查：plane 数量是否超过 VOP 硬件上限、分辨率是否超过 VOP 最大支持、像素格式是否被 VOP 支持。

验证通过后，`drm_atomic_helper_commit()` 进入提交阶段，调用 `.atomic_flush()` 和 `.atomic_enable()` 把配置写入硬件寄存器。整个过程要么全成功，要么全回滚，保证原子性。

---

## Q2. KMS 四大对象（CRTC/Encoder/Connector/Plane）的关系是什么？

**面试官**：DRM/KMS 里面有四个核心对象：CRTC、Encoder、Connector、Plane。它们各自负责什么？数据流是怎么在这四个对象之间传递的？

**满分回答**：

KMS（Kernel Mode Setting）四大对象是 DRM 显示流水线的抽象，定义在 `include/drm/drm_mode_config.h` 中，通过 `drm_mode_config` 统一管理。它们的职责和关系如下：

**1. Plane（图层）**

`struct drm_plane` 定义在 `include/drm/drm_plane.h`：

```c
struct drm_plane {
    struct drm_device *dev;
    enum drm_plane_type type;    /* PRIMARY / OVERLAY / CURSOR */
    struct drm_plane_state *state;
    const struct drm_plane_helper_funcs *helper_private;
    ...
};
```

Plane 是显存数据源。每个 plane 关联一块 `drm_framebuffer`，内核从这块 framebuffer 读取像素数据，经过裁剪（src rect）、缩放（dst rect）、旋转（rotation）、alpha 混合后输出。

三种类型：
- `DRM_PLANE_TYPE_PRIMARY`：主图层，每个 CRTC 必须有一个，输出桌面/主画面
- `DRM_PLANE_TYPE_OVERLAY`：叠加图层，用于视频播放、UI 叠加，可选
- `DRM_PLANE_TYPE_CURSOR`：鼠标图层，小尺寸（通常 64x64 或 128x128），硬件做 alpha 混合

**2. CRTC（扫描控制器）**

`struct drm_crtc` 定义在 `include/drm/drm_crtc.h`：

```c
struct drm_crtc {
    struct drm_device *dev;
    struct drm_crtc_state *state;
    struct drm_plane *primary;      /* 主 plane */
    struct drm_plane *cursor;       /* 鼠标 plane */
    const struct drm_crtc_helper_funcs *helper_private;
    ...
};
```

CRTC（CRT Controller 的历史名称，现在泛指扫描输出控制器）负责从绑定的 plane 读取像素，按设定的时序（mode）扫描输出到 encoder。一个 CRTC 可以驱动多个 plane（primary + overlay + cursor），但只能绑定到一个 encoder。

**3. Encoder（编码器）**

`struct drm_encoder` 定义在 `include/drm/drm_encoder.h`：

```c
struct drm_encoder {
    struct drm_device *dev;
    struct drm_crtc *crtc;          /* 绑定的 CRTC */
    uint32_t possible_crtcs;        /* 可以绑定的 CRTC 位掩码 */
    enum drm_encoder_type encoder_type; /* TMDS / LVDS / DSI / HDMI / DP */
    ...
};
```

Encoder 负责信号格式转换。例如 MIPI DSI encoder 把并行 RGB 数据打包成 DSI 数据包；HDMI encoder 把 RGB 转成 TMDS 差分信号。一个 encoder 只能绑定一个 CRTC，但一个 CRTC 可以通过不同的 encoder 输出到多个 connector（克隆模式）。

**4. Connector（物理接口）**

`struct drm_connector` 定义在 `include/drm/drm_connector.h`：

```c
struct drm_connector {
    struct drm_device *dev;
    struct drm_encoder *encoder;    /* 绑定的 encoder */
    struct list_head chain;         /* 桥接设备链表 */
    struct drm_display_mode *funcs;
    enum drm_connector_status status; /* connected / disconnected */
    ...
};
```

Connector 代表物理显示接口（MIPI DSI 插座、HDMI 插座、eDP 插座）。它负责：
- 检测显示器是否插入（HPD 热插拔检测）
- 读取 EDID/DDC 获取显示器支持的 mode 列表
- 管理 DPMS 电源状态
- 通过绑定的 encoder 输出信号

**数据流调用链**：

```
drm_framebuffer (GEM BO)
       ↓
  drm_plane (读取像素 → 裁剪/缩放/旋转)
       ↓
  drm_crtc (按 mode 时序扫描输出)
       ↓
  drm_encoder (信号格式转换：RGB → DSI/HDMI/DP)
       ↓
  drm_connector (物理接口 → 显示器)
```

**注册顺序**（以 Rockchip DRM 为例，`drivers/gpu/drm/rockchip/rockchip_drm_drv.c`）：

```c
/* 1. 初始化 mode_config */
drm_mode_config_init(drm);

/* 2. 注册 CRTC */
drm_crtc_init_with_planes(drm, crtc, primary_plane, cursor_plane, &crtc_funcs);

/* 3. 注册 Encoder */
drm_encoder_init(drm, encoder, &encoder_funcs, DRM_MODE_ENCODER_DSI, NULL);

/* 4. 注册 Connector */
drm_connector_init(drm, connector, &connector_funcs, DRM_MODE_CONNECTOR_DSI);
drm_connector_attach_encoder(connector, encoder);  /* 绑定 encoder */

/* 5. 注册 Plane（通常在 CRTC 之前或同时） */
drm_universal_plane_init(drm, plane, possible_crtcs, &plane_funcs, ...);
```

**追问 1**：为什么需要把显示链路拆成这四个对象？直接一个 "display pipeline" 对象不行吗？

**追问 1 回答**：

拆成四个对象是为了**解耦硬件模块的复用和组合**。

现代 SoC 的显示硬件是模块化设计的。以 RK3588 为例：
- VOP（Video Output Processor）有 4 个，每个 VOP 对应一个 CRTC
- MIPI DSI 控制器有 2 个，每个对应一个 DSI encoder
- HDMI 控制器、DP 控制器、eDP 控制器各若干
- Panel 通过 DSI 或 HDMI 或 eDP 连接

如果不拆分，假设 VOP0 直连 DSI0，那 VOP0 想输出到 HDMI 时就无法复用。四大对象的设计让内核可以**动态组合**：

```
场景 A：VOP0 → DSI0 → DSI Panel
场景 B：VOP0 → HDMI0 → HDMI Monitor
场景 C：VOP0 → DSI0 → Bridge(IT6505) → HDMI Monitor
场景 D：VOP0 + VOP1 同时输出（双屏扩展）
```

每个对象独立注册，通过 `possible_crtcs`、`encoder->crtc`、`connector->encoder` 等指针动态绑定。DRM core 的 `drm_atomic_helper_check()` 会验证这种绑定的合法性（例如一个 CRTC 不能同时驱动两个需要不同时序的 connector）。

这种分层设计也方便了 **Bridge 驱动** 的插入。例如 `drivers/gpu/drm/bridge/it6505.c` 是一个 DSI→HDMI 桥接芯片，它注册为 `drm_bridge`，插入在 encoder 和 connector 之间，内核自动处理 bridge 链路的遍历。

**追问 2**：你说一个 CRTC 只能绑定一个 Encoder，但一个 Encoder 可以绑定多个 Connector（克隆模式）。这在代码里是怎么体现的？

**追问 2 回答**：

这个关系在 `struct drm_encoder` 和 `struct drm_connector` 中体现：

```c
/* encoder 只记录一个 crtc 指针 */
struct drm_encoder {
    struct drm_crtc *crtc;          /* 当前绑定的 CRTC */
    uint32_t possible_crtcs;        /* 位掩码，表示可以被哪些 CRTC 驱动 */
};

/* connector 只记录一个 encoder 指针 */
struct drm_connector {
    struct drm_encoder *encoder;    /* 当前绑定的 encoder */
    struct list_head chain;         /* bridge 链表 */
};
```

"克隆模式"（mirror/clone）不是通过"一个 encoder 绑定多个 connector"实现的，而是通过**多个 connector 绑定到同一个 CRTC**，每个 connector 有自己的 encoder：

```
CRTC0 ──┬── Encoder0(DSI) ─── Connector0(DSI Panel)
        └── Encoder1(HDMI) ─── Connector1(HDMI Monitor)
```

在 atomic commit 时，`drm_crtc_state` 的 `connector_mask` 位掩码标记了本次 commit 涉及哪些 connector。`drm_atomic_helper_check()` 会检查：如果多个 connector 绑定到同一个 CRTC，它们必须支持相同的 mode（分辨率/刷新率），否则 commit 失败。

真正的"一个 encoder 对应多个 connector"在硬件上几乎不存在，因为不同物理接口（DSI/HDMI/DP）的信号格式不同，需要不同的 encoder 转换。所以 DRM 的数据结构也反映了硬件现实。

**追问 3**：Plane 的 `possible_crtcs` 是什么意思？为什么 plane 也要限制能绑定到哪些 CRTC？

**追问 3 回答**：

`possible_crtcs` 是 `drm_universal_plane_init()` 的参数，表示该 plane 可以被哪些 CRTC 使用：

```c
int drm_universal_plane_init(struct drm_device *dev,
                           struct drm_plane *plane,
                           uint32_t possible_crtcs,  /* 位掩码 */
                           const struct drm_plane_funcs *funcs,
                           ...);
```

这是因为**硬件上 plane 和 CRTC 的绑定是有限制的**。VOP 的每个 plane 硬件电路是挂在特定 CRTC 上的，不能任意切换。

以 RK3588 VOP2 为例，VOP2 有 4 个 CRTC（对应 4 个 VP：Video Port），每个 VP 有自己的 plane 资源：
- VP0：4 个 plane（1 primary + 3 overlay）
- VP1：4 个 plane
- VP2：2 个 plane
- VP3：2 个 plane

一个属于 VP0 的 plane 无法被 VP1 使用，因为硬件上没有交叉连接的数据通路。`possible_crtcs` 就是描述这种硬件限制的位掩码（bit0=VP0, bit1=VP1, ...）。

DRM core 在 `drm_atomic_helper_check_planes()` 中会检查：
```c
if (!(plane_state->crtc->index & plane->possible_crtcs))
    return -EINVAL;  /* plane 不能绑定到这个 CRTC */
```

---

## Q3. DRM Atomic Commit 是什么？传统 legacy commit 和它有什么区别？

**面试官**：聊聊 DRM 的 atomic commit。传统的 legacy commit 有什么问题？atomic commit 是怎么解决这些问题的？能讲一下 `drm_atomic_helper_commit()` 的完整流程吗？

**满分回答**：

**Legacy Commit 的问题**

Legacy commit 是指通过 `DRM_IOCTL_MODE_SETCRTC`、`DRM_IOCTL_MODE_SETPLANE` 等独立 ioctl 逐个修改显示参数。每个 ioctl 立即生效，没有事务保护。

例如用户态要切换分辨率 + 移动 overlay plane + 改 cursor 位置，需要三次 ioctl：

```c
ioctl(fd, DRM_IOCTL_MODE_SETCRTC, &crtc_req);     /* 改分辨率 */
ioctl(fd, DRM_IOCTL_MODE_SETPLANE, &plane_req);   /* 移 plane */
ioctl(fd, DRM_IOCTL_MODE_CURSOR, &cursor_req);    /* 移 cursor */
```

问题：
1. **撕裂（Tearing）**：三次 ioctl 之间，硬件可能扫描到中间态。比如分辨率改了但 plane 位置还没改，画面会错位。
2. **状态不一致**：如果第二个 ioctl 失败，第一个已经生效了，回滚困难。
3. **无法做状态校验**：legacy ioctl 没有"先校验、再提交"的阶段，硬件可能收到非法配置导致花屏或死机。

**Atomic Commit 的设计**

Atomic commit 把一次完整的显示状态变更封装为**事务**：先构造新状态，再统一校验，最后原子提交。

核心结构体 `struct drm_atomic_state`（`include/drm/drm_atomic.h`）：

```c
struct drm_atomic_state {
    struct drm_device *dev;
    struct drm_modeset_acquire_ctx *acquire_ctx;
    
    struct drm_crtc_state **crtc_states;
    struct drm_plane_state **plane_states;
    struct drm_connector_state **connector_states;
    
    struct drm_crtc **crtcs;
    struct drm_plane **planes;
    struct drm_connector **connectors;
    
    unsigned int num_crtcs, num_planes, num_connectors;
    bool legacy_cursor_update;
    bool async_update;
    ...
};
```

用户态通过 `DRM_IOCTL_MODE_ATOMIC` 一次性提交所有修改。内核态通过 `drm_atomic_helper_commit()` 处理。

**`drm_atomic_helper_commit()` 六步提交流程**

该函数定义在 `drivers/gpu/drm/drm_atomic_helper.c`，是 DRM core 提供的标准 atomic commit 辅助函数：

```c
int drm_atomic_helper_commit(struct drm_device *dev,
                             struct drm_atomic_state *state,
                             bool nonblock)
{
    /* Step 1: 交换状态（Swap State） */
    ret = drm_atomic_helper_setup_commit(state, nonblock);
    if (ret) return ret;
    
    ret = drm_atomic_helper_swap_state(state);
    if (ret) goto fail;
    
    /* Step 2: 调用驱动的 commit_tail 开始提交 */
    if (state->legacy_cursor_update)
        ret = drm_atomic_helper_update_legacy(state);
    else
        ret = drm_atomic_helper_commit_tail(state);
    
    /* Step 3: 清理 */
    drm_atomic_state_put(state);
    return ret;
}
```

更详细的六步流程在 `drm_atomic_helper_commit_tail()` 中展开：

**Step 1 — Swap State（交换状态）**：
`drm_atomic_helper_swap_state()` 把 `drm_atomic_state` 中的新状态指针交换到各对象的 `->state` 字段。旧状态被保存到 `state->old_state`，以便回滚。此时硬件还在用旧配置扫描。

**Step 2 — Check（校验）**：
`drm_atomic_helper_check()` 在 `swap_state` 之前已经执行过，验证所有配置合法：
- `crtc->atomic_check()`：验证 mode 时序是否被硬件支持
- `plane->atomic_check()`：验证 format、stride、缩放比例
- `connector->atomic_check()`：验证 DPMS 状态、HDR 元数据

**Step 3 — Prepare（准备）**：
驱动自定义的 `.atomic_begin()` 或 `drm_bridge->pre_enable()`。例如 DSI host 驱动在此阶段初始化 DSI 链路、配置时钟。

**Step 4 — Commit（提交到硬件）**：
- `.atomic_flush()`：把配置写入硬件寄存器。对于 VOP 驱动，这是 `vop_crtc_atomic_flush()`，配置 VOP 的 win0/1/2 寄存器、扫描时序寄存器。
- `.atomic_enable()`：使能硬件扫描。VOP 的 `vop_crtc_atomic_enable()` 启动 VOP 的 DMA 从 DDR 读取 framebuffer 数据。

**Step 5 — Wait for VBlank（等待垂直空白）**：
`drm_atomic_helper_wait_for_vblanks()` 等待下一个 VBlank 中断。确保旧帧已经完全扫描出去，新配置在 VBlank 期间生效，避免撕裂。

**Step 6 — Cleanup（清理）**：
释放旧状态的 `drm_framebuffer` 引用、清理临时分配的 `drm_atomic_state`。如果 commit 失败，用保存的 `old_state` 回滚。

**为什么需要 atomic？**

从物理层面理解：显示器的扫描是**连续**的，电子束（或 LCD 的逐行驱动）从上到下扫描。如果在扫描中间改配置，上半屏按旧配置、下半屏按新配置，就会出现"画面撕裂"（tearing）。

Atomic commit 保证所有配置在**同一个 VBlank 间隙**生效。VBlank 是扫描完最后一行到开始第一行之间的空白期（通常几百微秒），此时显示器不读取新像素，是安全的配置切换窗口。

**追问 1**：你说 atomic commit 在 VBlank 期间切换配置，那如果新配置的计算和写入时间超过了 VBlank 时长怎么办？

**追问 1 回答**：

这是一个经典的**实时性**问题。DRM 的解决方案是**双缓冲（double buffering）**和**提前提交**。

1. **双缓冲**：硬件通常有两组寄存器——一组正在扫描用（active），一组下一帧用（shadow）。`atomic_flush()` 写入 shadow 寄存器，VBlank 到来时硬件自动 swap 到 active。这样写入时间不受 VBlank 限制，只要在下一帧前写完即可。

2. **提前提交**：用户态通常在 VBlank 之前就调用 `drmModeAtomicCommit()`（例如 60Hz 显示器，每 16.6ms 一帧，用户态在 VBlank 后 10ms 就提交下一帧）。内核把新状态排队，等到 VBlank 时自动生效。

3. **如果确实超时**：`drm_atomic_helper_wait_for_vblanks()` 会等待下一个 VBlank，导致掉帧（frame drop）。用户态可以通过 `DRM_MODE_PAGE_FLIP_EVENT` 收到 VBlank 事件，感知到掉帧并调整提交时机。

在 Rockchip VOP 驱动中，`vop_crtc_atomic_flush()` 配置完寄存器后会设置 `VOP_REG_CFG_DONE` 位，VOP 硬件在 VBlank 时自动加载新配置：

```c
static void vop_crtc_atomic_flush(struct drm_crtc *crtc,
                                    struct drm_crtc_state *old_crtc_state)
{
    struct vop *vop = to_vop(crtc);
    
    /* 写入 shadow 寄存器 */
    vop_cfg_update(vop);
    
    /* 设置 CFG_DONE，通知硬件 VBlank 时加载 */
    VOP_CTRL_SET(vop, cfg_done, 1);
}
```

**追问 2**：`DRM_IOCTL_MODE_ATOMIC` 的 `flags` 参数有哪些？`NONBLOCK` 和 `PAGE_FLIP_EVENT` 分别是什么语义？

**追问 2 回答**：

`DRM_IOCTL_MODE_ATOMIC` 的 `flags` 定义在 `include/uapi/drm/drm_mode.h`：

```c
#define DRM_MODE_ATOMIC_NONBLOCK    0x0100  /* 非阻塞提交 */
#define DRM_MODE_ATOMIC_TEST_ONLY   0x0200  /* 只校验，不提交 */
#define DRM_MODE_ATOMIC_PAGE_FLIP_EVENT 0x0400  /* VBlank 时发送事件 */
#define DRM_MODE_ATOMIC_ASYNC       0x0800  /* 异步更新，不等待 VBlank */
```

- **`NONBLOCK`**：`drmModeAtomicCommit()` 立即返回，不等待 commit 完成。内核在后台完成六步流程。用户态通过 `DRM_MODE_PAGE_FLIP_EVENT` 或 poll fd 获取完成通知。适合游戏/视频等需要低延迟的场景。

- **`PAGE_FLIP_EVENT`**：commit 完成且 VBlank 到来时，内核通过 drm fd 的 event 机制发送 `DRM_EVENT_VBLANK` 事件。用户态 `read(drm_fd, &event, sizeof(event))` 读取。Wayland compositor 用这个事件来同步下一帧的渲染。

- **`TEST_ONLY`**：只执行 `check` 阶段，验证配置是否合法，不真正提交。用户态在正式 commit 前可以用这个 flag 探测硬件能力（例如测试某个 mode 是否支持）。

- **`ASYNC`**：跳过等待 VBlank，立即生效。用于 cursor 更新等对撕裂不敏感、需要极低延迟的场景。但可能产生撕裂，慎用。

---

## Q4. GEM 显存管理机制是什么？`drm_gem_dumb_create()` 和 `drm_gem_object_create()` 有什么区别？

**面试官**：DRM 的 GEM 显存管理机制能详细讲一下吗？什么是 GEM BO？用户态怎么通过 mmap 访问显存？dma-buf 和 GEM 又是什么关系？

**满分回答**：

**GEM（Graphics Execution Manager）** 是 DRM 的显存管理子系统，核心抽象是 **Buffer Object（BO）**。

`struct drm_gem_object` 定义在 `include/drm/drm_gem.h`：

```c
struct drm_gem_object {
    struct kref refcount;           /* 引用计数 */
    struct drm_device *dev;
    struct file *filp;              /* 关联的 drm_file */
    
    struct dma_buf *dma_buf;        /* 关联的 dma-buf（如果 exported） */
    struct dma_buf_attachment *import_attach; /* import 时的 attachment */
    
    struct drm_vma_offset_node vma_node; /* mmap 偏移管理 */
    size_t size;                    /* BO 大小 */
    ...
};
```

每个 GEM BO 是一块连续的物理显存（或 DMA 内存），通过引用计数管理生命周期。用户态通过 `handle`（32-bit 整数）引用 BO，内核通过 `struct drm_gem_object *` 指针管理。

**`drm_gem_dumb_create()` vs `drm_gem_object_create()`**

这两个函数的区别在于**使用场景和初始化深度**：

1. **`drm_gem_dumb_create()`**：
   - 定义在 `drivers/gpu/drm/drm_gem.c`
   - 专为"简单显存分配"设计，不做 GPU 特定的初始化
   - 分配的是**连续物理内存**（通过 `dma_alloc_coherent()` 或 CMA）
   - 支持 `mmap()` 直接映射到用户态
   - 是大多数 DRM 驱动（尤其是嵌入式）的默认显存分配方式
   
   调用链：
   ```
   DRM_IOCTL_MODE_CREATE_DUMB
       └── drm_mode_create_dumb_ioctl()
           └── drm_gem_dumb_create()
               └── rockchip_gem_dumb_create()  /* 平台驱动实现 */
                   └── drm_gem_cma_dumb_create() /* CMA 分配 */
   ```

2. **`drm_gem_object_create()`**：
   - 更底层的初始化函数，只是初始化 `drm_gem_object` 的通用字段（引用计数、device 指针、vma_node）
   - 不分配实际内存，需要驱动自己管理内存
   - 主要用于需要**自定义显存管理**的驱动（如离散显存、GPU 专用内存、IOMMU 映射）
   
   典型调用：
   ```c
   struct my_gem_obj *obj = kzalloc(sizeof(*obj), GFP_KERNEL);
   drm_gem_object_init(dev, &obj->base, size);  /* 初始化基类 */
   /* 驱动自己分配内存 */
   obj->pages = alloc_pages(...);
   ```

**对比总结**：

| 函数 | 分配内存 | mmap 支持 | 使用场景 |
|------|---------|----------|---------|
| `drm_gem_dumb_create()` | 是（连续物理内存） | 是 | 嵌入式显示、简单 framebuffer |
| `drm_gem_object_create()` | 否（仅初始化结构体） | 需驱动实现 | 复杂 GPU、离散显存、自定义管理 |

**用户态通过 mmap 访问显存**

流程：

1. **创建 BO**：用户态 `ioctl(DRM_IOCTL_MODE_CREATE_DUMB)`，指定宽高和 bpp，内核分配显存并返回 `handle` 和 `pitch`（行 stride）。

2. **获取 mmap 偏移**：`ioctl(DRM_IOCTL_MODE_MAP_DUMB)`，传入 `handle`，内核返回 `offset`（通过 `drm_vma_offset_node` 管理）。

3. **mmap 映射**：用户态 `mmap(drm_fd, NULL, size, PROT_READ|PROT_WRITE, MAP_SHARED, offset)`。内核调用 `drm_gem_mmap()`，建立页表映射。

内核侧代码（`drivers/gpu/drm/drm_gem.c`）：

```c
int drm_gem_mmap(struct file *filp, struct vm_area_struct *vma)
{
    struct drm_gem_object *obj;
    
    /* 通过 vma->vm_pgoff 查找 gem object */
    obj = drm_gem_object_lookup(filp->private_data, vma->vm_pgoff);
    if (!obj)
        return -EINVAL;
    
    /* 调用驱动的 mmap 回调 */
    if (obj->dev->driver->gem_vm_ops)
        vma->vm_ops = obj->dev->driver->gem_vm_ops;
    
    return obj->dev->driver->gem_prime_mmap(obj, vma);
}
```

对于 CMA（Continuous Memory Allocator）驱动，`drm_gem_cma_dumb_create()` 分配的内存是物理连续的，`mmap()` 后用户态拿到的是 WC（Write Combining）映射，适合 GPU/显示引擎写、CPU 偶尔读的场景。

**dma-buf 与 GEM 的关系**

dma-buf 是 Linux 内核的**跨设备内存共享**框架（`drivers/dma-buf/dma-buf.c`），定义在 `include/linux/dma-buf.h`。GEM 通过 dma-buf 实现显存的 import/export：

```c
/* GEM BO → dma-buf（export，分享给其他驱动） */
struct dma_buf *drm_gem_prime_export(struct drm_gem_object *obj,
                                     int flags);

/* dma-buf → GEM BO（import，从其他驱动导入） */
struct drm_gem_object *drm_gem_prime_import(struct drm_device *dev,
                                             struct dma_buf *dma_buf);
```

典型场景：
- **Camera → Display**：V4L2 摄像头驱动 capture 一帧到 `dma_buf`，DRM 驱动 import 这个 dma_buf 作为 `drm_framebuffer`，直接显示，**零拷贝**。
- **GPU → Display**：GPU 渲染到 GEM BO，export 为 dma_buf，Display 引擎 import 后扫描输出。

Rockchip DRM 在 `rockchip_gem_prime_import()` 中实现：

```c
struct drm_gem_object *rockchip_gem_prime_import(struct drm_device *dev,
                                                  struct dma_buf *dma_buf)
{
    /* 如果 dma_buf 来自同一个设备，直接复用 */
    if (dma_buf->ops == &rockchip_dmabuf_ops)
        return drm_gem_object_get(dma_buf->priv);
    
    /* 否则创建新的 GEM BO 并 attach dma_buf */
    return drm_gem_prime_import_dev(dev, dma_buf, dev->dev);
}
```

**追问 1**：GEM BO 的引用计数是怎么管理的？用户态 close fd 后，内核什么时候真正释放显存？

**追问 1 回答**：

GEM BO 使用 `struct kref refcount` 管理引用计数，核心函数在 `drivers/gpu/drm/drm_gem.c`：

```c
/* 增加引用 */
void drm_gem_object_get(struct drm_gem_object *obj);

/* 减少引用，到 0 时释放 */
void drm_gem_object_put(struct drm_gem_object *obj);
```

引用计数的来源：
1. **用户态 handle**：`DRM_IOCTL_MODE_CREATE_DUMB` 创建 BO 时，内核在 `drm_gem_handle_create()` 中把 BO 加入 `drm_file->object_name_idr`，并增加一次引用。用户态 `DRM_IOCTL_GEM_CLOSE` 时减少引用。

2. **drm_framebuffer 引用**：BO 被绑定到 `drm_framebuffer` 时（通过 `DRM_IOCTL_MODE_ADDFB2`），framebuffer 持有 BO 的引用。framebuffer 销毁时释放引用。

3. **plane state 引用**：atomic commit 时，新 `drm_plane_state` 持有 BO 引用，旧 state 在 commit 完成后释放引用。

4. **dma-buf 引用**：BO export 为 dma_buf 时，dma_buf 持有 BO 引用。其他驱动 import 时再通过 `dma_buf_get()` 增加引用。

释放时机：
- 用户态 `close(drm_fd)` → 内核遍历 `drm_file->object_name_idr`，关闭所有 handle → 引用计数减到 0 → 调用 `drm_gem_object_free()` → 调用驱动的 `.gem_free_object()` → 释放物理内存（`dma_free_coherent()` 或 `free_pages()`）。

**追问 2**：`pitch`（stride）和 `width` 有什么区别？为什么 `drm_mode_create_dumb` 返回的是 `pitch` 而不是 `width * bpp`？

**追问 2 回答**：

`pitch` 是**一行像素在内存中占用的字节数**，通常大于等于 `width * bytes_per_pixel`。原因：

1. **对齐要求**：显示硬件（VOP、GPU）通常要求行首地址按特定字节对齐（如 64 字节、128 字节、甚至页对齐）。如果 `width * bpp` 不是对齐单位的整数倍，需要 padding 到下一个对齐边界。

2. **性能优化**：即使硬件不要求，驱动也可能把 pitch 设为 cache line 大小（64 字节）的整数倍，优化 CPU 访问性能。

例如：1920x1080 RGB888（3 bytes/pixel）：
- `width * bpp = 1920 * 3 = 5760` 字节
- 如果硬件要求 64 字节对齐：`pitch = ALIGN(5760, 64) = 5760`（正好对齐）
- 如果硬件要求 128 字节对齐：`pitch = ALIGN(5760, 128) = 5888` 字节
- 多出的 `5888 - 5760 = 128` 字节是每行末尾的 padding，用户态不应写入

用户态在 `mmap()` 后，写第 `(x, y)` 个像素时，偏移量计算公式：
```c
offset = y * pitch + x * bytes_per_pixel;
```

而不是 `y * width * bpp`。如果误用后者，画面会出现斜向错位。

---

## Q5. DRM driver 的 probe 流程是什么？`/dev/dri/cardX` 是怎么创建的？

**面试官**：假设你写一个新的 DRM 驱动，从模块加载到用户态能看到 `/dev/dri/card0`，内核里发生了哪些事情？Rockchip DRM 用到了 component 框架，这是怎么配合的？

**满分回答**：

DRM driver 的 probe 流程分为**通用 DRM 层**和**平台驱动层**两个部分。

**通用 DRM 层流程**

1. **分配 `drm_device`**：
   ```c
   struct drm_device *drm = drm_dev_alloc(&my_driver, &pdev->dev);
   ```
   `drm_dev_alloc()` 在 `drivers/gpu/drm/drm_drv.c` 中分配 `drm_device` 结构体，初始化基本字段。

2. **初始化 `drm_driver`**：
   ```c
   static struct drm_driver my_driver = {
       .driver_features = DRIVER_MODESET | DRIVER_ATOMIC | DRIVER_GEM,
       .open = my_drm_open,
       .release = my_drm_release,
       .dumb_create = my_gem_dumb_create,
       .gem_vm_ops = &my_gem_vm_ops,
       .prime_handle_to_fd = drm_gem_prime_handle_to_fd,
       .prime_fd_to_handle = drm_gem_prime_handle_to_fd,
       .name = "mydrm",
       .desc = "My DRM Driver",
       .date = "20240101",
       .major = 1,
       .minor = 0,
   };
   ```
   `driver_features` 标志决定驱动支持的能力：`DRIVER_MODESET`（KMS）、`DRIVER_ATOMIC`（atomic commit）、`DRIVER_GEM`（显存管理）。

3. **初始化 mode_config**：
   ```c
   drm_mode_config_init(drm);
   drm->mode_config.min_width = 0;
   drm->mode_config.max_width = 4096;
   drm->mode_config.min_height = 0;
   drm->mode_config.max_height = 4096;
   drm->mode_config.funcs = &my_mode_config_funcs;
   ```
   `drm_mode_config_init()` 初始化四大对象的链表头、属性系统、fb 格式列表。

4. **注册 KMS 组件**（顺序很重要）：
   ```c
   /* Plane 先于 CRTC */
   drm_universal_plane_init(drm, primary_plane, ...);
   
   /* CRTC */
   drm_crtc_init_with_planes(drm, crtc, primary_plane, cursor_plane, ...);
   
   /* Encoder */
   drm_encoder_init(drm, encoder, ...);
   
   /* Connector */
   drm_connector_init(drm, connector, ...);
   drm_connector_attach_encoder(connector, encoder);
   ```
   顺序约束：
   - Plane 必须在 CRTC 之前或同时注册，因为 `drm_crtc_init_with_planes()` 需要 primary/cursor plane 指针
   - Connector 必须在 Encoder 之后注册，因为 `drm_connector_attach_encoder()` 需要 encoder 指针
   - 实际扫描时，CRTC 需要知道所有关联的 plane、encoder、connector，所以这些对象必须在 `drm_dev_register()` 前注册完毕

5. **注册 DRM 设备**：
   ```c
   drm_dev_register(drm, 0);
   ```
   `drm_dev_register()` 在 `drivers/gpu/drm/drm_drv.c` 中完成：
   - 调用 `register_chrdev()` 注册字符设备，主设备号 `DRM_MAJOR`（226）
   - 创建设备节点 `/dev/dri/cardX`（X 从 0 递增，通过 `idr_alloc()` 分配次设备号）
   - 初始化 sysfs 属性
   - 调用 `drm_fb_helper_initial_config()` 初始化 fbdev 兼容层（如果配置了）

   用户态此时可以看到 `/dev/dri/card0`，可以 `open()` 和 `ioctl()`。

**`/dev/dri/cardX` 的创建**

DRM 是字符设备，主设备号固定为 226（`DRM_MAJOR`），定义在 `include/uapi/drm/drm.h`：

```c
#define DRM_MAJOR 226
```

`drm_dev_register()` 调用流程：
```
drm_dev_register()
    └── register_chrdev(DRM_MAJOR, "drm", &drm_fops)
        └── alloc_chrdev_region()  /* 分配次设备号 */
    └── device_create(drm_class, dev, MKDEV(DRM_MAJOR, minor), ...)
        └── 在 /dev/dri/ 下创建 cardX 节点
```

udev 规则（`/lib/udev/rules.d/50-drm.rules`）确保节点权限正确：
```
KERNEL=="card[0-9]*", MODE="0666", GROUP="video"
```

**Rockchip DRM 的 component 框架应用**

Rockchip SoC 的显示系统由多个独立 IP 组成：VOP（CRTC）、MIPI DSI（Encoder）、HDMI（Encoder）、eDP（Encoder）、Panel（Connector）。这些 IP 有独立的设备树节点和驱动，但共同组成一个完整的 DRM 设备。

如果按传统方式，每个驱动各自 `drm_dev_register()`，会创建多个 `/dev/dri/cardX`，用户态需要同时打开多个 fd 才能操作完整显示链路。这不符合 DRM 的设计哲学。

**component 框架**（`drivers/base/component.c`）解决多驱动协作问题：

```c
/* Rockchip DRM 主驱动：rockchip_drm_drv.c */
static int rockchip_drm_bind(struct device *dev)
{
    struct drm_device *drm = drm_dev_alloc(&rockchip_drm_driver, dev);
    
    /* 等待所有 component 绑定完成后才执行 */
    drm_mode_config_init(drm);
    
    /* 从 component 获取各子设备 */
    component_bind_all(dev, drm);
    
    /* 注册所有 KMS 对象 */
    rockchip_drm_register_crtc(drm);
    rockchip_drm_register_encoder(drm);
    rockchip_drm_register_connector(drm);
    
    drm_dev_register(drm, 0);
    return 0;
}

static const struct component_master_ops rockchip_drm_master_ops = {
    .bind = rockchip_drm_bind,
    .unbind = rockchip_drm_unbind,
};
```

各子驱动（VOP、DSI、HDMI）在 probe 时注册为 component：

```c
/* VOP 驱动：rockchip_drm_vop.c */
static int vop_probe(struct platform_device *pdev)
{
    /* 解析设备树、初始化硬件 */
    ...
    
    /* 注册为 component */
    component_add(&pdev->dev, &vop_component_ops);
    return 0;
}

static const struct component_ops vop_component_ops = {
    .bind = vop_component_bind,    /* 被 master 调用时绑定 */
    .unbind = vop_component_unbind,
};
```

component master（`rockchip_drm_drv.c`）维护一个匹配表，等待所有需要的 component 都 probe 完成后，才调用 `.bind()` 组装完整的 DRM 设备。

匹配表在 Rockchip DRM 中：
```c
static struct component_match *rockchip_drm_match_add(struct device *master)
{
    struct component_match *match = NULL;
    
    /* 匹配 VOP */
    component_match_add(master, &match, component_compare_of, vop_node);
    
    /* 匹配 DSI */
    component_match_add(master, &match, component_compare_of, dsi_node);
    
    /* 匹配 HDMI */
    component_match_add(master, &match, component_compare_of, hdmi_node);
    
    return match;
}
```

**追问 1**：component 框架下，如果某个子设备（比如 DSI）probe 失败了，主驱动的 `bind()` 还会被调用吗？

**追问 1 回答**：

不会。component 框架的核心逻辑在 `component_bind()`（`drivers/base/component.c`）：

```c
static int component_bind(struct component *component,
                           struct component_master *master,
                           void *data)
{
    /* 只有所有 component 都 ready 才调用 master->ops->bind() */
    if (!master->bound) {
        ret = master->ops->bind(master->dev);
        if (!ret)
            master->bound = true;
    }
    return 0;
}
```

`component_master_ops->bind()` 只在**所有 component 都成功 probe 并调用 `component_add()`** 后才触发。如果 DSI 驱动 probe 失败（例如设备树节点缺失、时钟配置错误），`component_add()` 不会被调用，master 的 `bind()` 永远不会执行，DRM 设备不会注册，用户态看不到 `/dev/dri/card0`。

排查方法：
```bash
dmesg | grep -E "component|rockchip|vop|dsi"
```

如果看到 `rockchip_drm_drv` 的日志停在 "waiting for components" 或某个 component 的 probe 报错，就能定位问题。

**追问 2**：`drm_dev_register()` 之后，用户态第一次 `open("/dev/dri/card0")` 时内核发生了什么？

**追问 2 回答**：

用户态 `open()` 触发 DRM 的字符设备 `open` 回调，调用链：

```
sys_open()
    └── drm_open()
        └── drm_driver->open(dev, filp)  /* 驱动的 .open 回调 */
            └── 创建 struct drm_file
```

`drm_open()` 在 `drivers/gpu/drm/drm_fops.c`：

```c
static int drm_open(struct inode *inode, struct file *filp)
{
    struct drm_device *dev;
    struct drm_file *priv;
    
    /* 通过次设备号找到 drm_device */
    dev = drm_dev_lookup(inode->i_rdev);
    
    /* 分配 drm_file */
    priv = drm_file_alloc(dev);
    filp->private_data = priv;
    
    /* 调用驱动的 open 回调 */
    if (dev->driver->open)
        ret = dev->driver->open(dev, filp);
    
    return 0;
}
```

`struct drm_file` 定义在 `include/drm/drm_file.h`：

```c
struct drm_file {
    struct drm_device *minor;
    struct pid *pid;
    struct drm_master *master;
    struct idr object_idr;      /* 该 fd 打开的 GEM BO handle */
    struct list_head fbs;       /* 该 fd 创建的 framebuffer */
    struct list_head event_list; /* 等待的事件队列 */
    ...
};
```

每个 `drm_file` 有独立的 `object_idr`，所以 GEM BO 的 handle 是**per-fd** 的。同一个 BO，fd A 的 handle 可能是 1，fd B 的 handle 可能是 2，但内核都指向同一个 `drm_gem_object`。

`open()` 完成后，用户态就可以：
- `ioctl(DRM_IOCTL_VERSION)` 查询驱动版本
- `ioctl(DRM_IOCTL_MODE_GETRESOURCES)` 获取 CRTC/Encoder/Connector 列表
- `ioctl(DRM_IOCTL_MODE_GETCRTC)` 获取 CRTC 状态
- `ioctl(DRM_IOCTL_MODE_ATOMIC)` 提交显示状态

**追问 3**：如果系统有多个显卡（比如 RK3588 的 VOP0 + VOP1 + HDMI + DSI），会出现几个 `/dev/dri/cardX`？

**追问 3 回答**：

取决于 **DRM 驱动的组织方式**。

**方式一：单 DRM 设备（Rockchip 采用的方式）**

Rockchip DRM 把所有 VOP、DSI、HDMI、eDP 注册到同一个 `drm_device`，只创建一个 `/dev/dri/card0`。用户态通过 `DRM_IOCTL_MODE_GETRESOURCES` 查询到多个 CRTC、Encoder、Connector，用 atomic commit 配置多屏输出。

这种方式的优势：
- 统一的显存管理（同一个 GEM 池）
- 跨 CRTC 的 framebuffer 共享
- Wayland/X11 只需一个 DRM fd

**方式二：多 DRM 设备（某些 x86 平台）**

如果集成显卡和独立显卡由不同驱动管理，可能创建 `/dev/dri/card0`（iGPU）和 `/dev/dri/card1`（dGPU）。每个设备有独立的 GEM 池和 KMS 对象。

在 RK3588 上，由于 component 框架把所有显示 IP 绑定到一个 master，始终是单 DRM 设备。但如果用 PCIe 外接显卡（如通过 PCIe 转接的 NVIDIA 显卡），会出现第二个 DRM 设备。

---

> 本文件覆盖 Q1~Q5，共 5 题，约 1200 行。Part 3b（Q6~Q10）将继续覆盖 KMS/GEM/VOP 深度话题。

---
*🔮 元一 · 技术面 — 源码级严谨，寄存器级落地。*

# Linux 嵌入式 DRM + MIPI DSI 面试指南 — Part 3b：面试题库（Q6~Q10）

> 🔮 元一 · 技术面 — 源码级面试指南，覆盖 KMS/GEM/VOP 深度话题。
> 本文件为 `drm-dsi-guide-plan.md` 中 Part 3b 的交付物，承接 Part 3a（Q1~Q5）。

---

## Q6. CRTC 的 `.mode_set` vs `.atomic_check/.atomic_flush` 有什么区别？Legacy mode_set 有什么缺陷？

**面试官**：你刚才讲了 atomic commit 的整体流程，那具体到 CRTC 这个对象，老的 `.mode_set` 回调和新的 `.atomic_check` / `.atomic_flush` 有什么区别？为什么内核要废弃 mode_set？

**满分回答**：

Legacy 的 `.mode_set` 和 Atomic 的 `.atomic_check` / `.atomic_flush` 是两套完全不同的 CRTC 配置机制，分别对应 DRM 的 legacy API 和 atomic API。

**Legacy `.mode_set` 的设计与缺陷**

Legacy CRTC 回调定义在 `struct drm_crtc_funcs`（`include/drm/drm_crtc.h`）：

```c
struct drm_crtc_funcs {
    int (*set_config)(struct drm_mode_set *set);  /* 早期接口 */
    int (*mode_set)(struct drm_crtc *crtc,
                    struct drm_display_mode *mode,
                    struct drm_display_mode *adjusted_mode,
                    int x, int y,
                    struct drm_framebuffer *old_fb);
    void (*mode_set_base)(struct drm_crtc *crtc, int x, int y,
                          struct drm_framebuffer *old_fb);
    ...
};
```

`.mode_set` 的调用时机：用户态通过 `DRM_IOCTL_MODE_SETCRTC` 修改 CRTC 参数时，内核直接调用驱动的 `.mode_set` 回调，驱动立即把配置写入硬件寄存器。

**缺陷一：非事务性（Non-atomic）**

`.mode_set` 是**立即生效**的。如果用户态要同时改 mode、plane 位置、encoder 输出，需要多次独立的 ioctl，每次 ioctl 都立即触发 `.mode_set` 或 `.mode_set_base`。硬件在两次 ioctl 之间扫描到的就是**中间态**，必然产生画面撕裂。

例如：
```
t=0: ioctl SETCRTC(mode=1920x1080) → .mode_set() 写入新分辨率
       硬件开始按 1920x1080 扫描
t=1: ioctl SETPLANE(new_x=100) → .mode_set_base() 写入新位置
       硬件上半屏按旧位置、下半屏按新位置扫描 → 撕裂
```

**缺陷二：无状态校验**

`.mode_set` 没有独立的 "check" 阶段。驱动在 `.mode_set` 里一边写寄存器一边检查合法性，如果发现某个参数非法（比如分辨率超过硬件上限），此时前面已经写了一半寄存器，回滚困难。很多驱动的处理是简单返回 `-EINVAL`，但硬件已经处于**半配置状态**，可能导致花屏或死机。

**缺陷三：无法支持多对象协同**

Legacy API 中，CRTC、Plane、Connector 的配置是独立的 ioctl，内核没有统一的 "状态对象" 来管理它们之间的关系。例如 CRTC 改了 mode，但 Connector 还没更新 DPMS 状态，两者之间没有校验机制。

**Atomic `.atomic_check` / `.atomic_flush` 的设计**

Atomic CRTC 回调定义在 `struct drm_crtc_helper_funcs`（`include/drm/drm_crtc_helper.h`）：

```c
struct drm_crtc_helper_funcs {
    int (*atomic_check)(struct drm_crtc *crtc,
                        struct drm_atomic_state *state);
    void (*atomic_begin)(struct drm_crtc *crtc,
                         struct drm_atomic_state *state);
    void (*atomic_flush)(struct drm_crtc *crtc,
                         struct drm_atomic_state *state);
    void (*atomic_enable)(struct drm_crtc *crtc,
                          struct drm_atomic_state *state);
    void (*atomic_disable)(struct drm_crtc *crtc,
                           struct drm_atomic_state *state);
    ...
};
```

**`.atomic_check()` — 状态校验阶段**

在 `drm_atomic_helper_check()` 中被调用，此时**还没有任何配置写入硬件**。驱动只读取 `drm_crtc_state`（新状态）和 `crtc->state`（旧状态），做合法性检查：

```c
static int vop_crtc_atomic_check(struct drm_crtc *crtc,
                                 struct drm_atomic_state *state)
{
    struct drm_crtc_state *crtc_state = drm_atomic_get_new_crtc_state(state, crtc);
    struct vop *vop = to_vop(crtc);
    
    /* 检查分辨率是否超过 VOP 硬件上限 */
    if (crtc_state->mode.hdisplay > vop->data->max_output.width)
        return -EINVAL;
    if (crtc_state->mode.vdisplay > vop->data->max_output.height)
        return -EINVAL;
    
    /* 检查 pixel clock 是否在支持范围内 */
    if (crtc_state->mode.clock > vop->data->max_output.pixclk)
        return -EINVAL;
    
    /* 检查 plane 数量是否超过 VP 支持的上限 */
    if (hweight32(crtc_state->plane_mask) > vop->data->max_plane)
        return -EINVAL;
    
    return 0;
}
```

如果 `.atomic_check()` 返回错误，整个 atomic commit 失败，**没有任何硬件寄存器被修改**，状态保持一致。

**`.atomic_flush()` — 配置写入阶段**

在 `drm_atomic_helper_commit_tail()` 中被调用，此时所有对象的 `.atomic_check()` 都已通过，驱动把新配置写入硬件 shadow 寄存器：

```c
static void vop_crtc_atomic_flush(struct drm_crtc *crtc,
                                  struct drm_atomic_state *state)
{
    struct vop *vop = to_vop(crtc);
    struct drm_crtc_state *crtc_state = drm_atomic_get_new_crtc_state(state, crtc);
    
    /* 写入 CRTC 时序寄存器（shadow） */
    vop_crtc_update_timing(vop, &crtc_state->mode);
    
    /* 写入 plane 地址和格式寄存器 */
    vop_plane_update(vop, crtc_state);
    
    /* 设置 CFG_DONE，硬件在 VBlank 时加载 */
    VOP_CTRL_SET(vop, cfg_done, 1);
}
```

注意：`atomic_flush()` 写入的是 shadow 寄存器，不是立即生效的 active 寄存器。VOP 硬件在检测到 VBlank 时自动把 shadow → active，保证切换的原子性。

**`.atomic_enable()` / `.atomic_disable()` — 电源控制**

`atomic_enable()` 在 CRTC 从 off → on 时调用，负责初始化时钟、复位硬件、使能扫描。`atomic_disable()` 在 on → off 时调用，关闭时钟、关闭扫描。

**调用链对比**

| 阶段 | Legacy API | Atomic API |
|------|-----------|-----------|
| 用户态请求 | `ioctl(SETCRTC)` | `ioctl(ATOMIC)` |
| 状态校验 | 无（或内嵌在 mode_set） | `.atomic_check()` |
| 配置写入 | `.mode_set()` 立即写 active | `.atomic_flush()` 写 shadow |
| 生效时机 | 立即 | VBlank 时硬件自动切换 |
| 回滚能力 | 差（半配置状态） | 好（check 失败即回滚） |
| 多对象协同 | 不支持 | `drm_atomic_state` 统一管理 |

**追问 1**：如果驱动的 `.atomic_check()` 通过了，但 `.atomic_flush()` 里写寄存器时硬件报错（比如总线 timeout），atomic commit 还能回滚吗？

**追问 1 回答**：

不能自动回滚，这是 atomic commit 的一个**设计边界**。

`.atomic_check()` 通过意味着所有**软件层面**的校验已通过，但硬件层面的错误（如总线 timeout、时钟不稳定）只能在 `.atomic_flush()` 或 `.atomic_enable()` 阶段暴露。此时 shadow 寄存器可能已经写了一半，而 DRM core 的 atomic commit 框架没有 "硬件回滚" 机制。

内核的处理方式是：
1. 驱动在 `.atomic_flush()` 中检测到硬件错误时，打印错误日志并返回（void 回调无法返回错误码，所以通常用 `WARN_ON()` 或 `dev_err()`）。
2. 硬件处于**未定义状态**，可能花屏或死机。
3. 用户态的 `drmModeAtomicCommit()` 已经返回成功（因为 check 阶段通过了），不会感知到硬件错误。

**缓解方案**：
- 驱动在 `.atomic_check()` 中做更保守的校验，预留安全边界。
- 在 `.atomic_flush()` 中按**逆序**写寄存器，先写影响小的，最后写使能位。
- 使用硬件的 "soft reset" 功能，出错时复位整个 VOP。

Rockchip VOP 驱动中，`vop_crtc_atomic_flush()` 最后才写 `cfg_done` 位，就是为了尽量缩小 "半配置" 窗口：

```c
static void vop_crtc_atomic_flush(struct drm_crtc *crtc, ...)
{
    ...
    /* 所有 shadow 寄存器写完后，最后设置 cfg_done */
    VOP_CTRL_SET(vop, cfg_done, 1);
}
```

**追问 2**：VOP 的 `cfg_done` 机制具体是怎么工作的？如果连续两次 atomic commit 间隔很短，第二次在第一次的 VBlank 之前到达，会怎样？

**追问 2 回答**：

`cfg_done` 是 VOP 硬件的 "配置完成标志位"，具体行为因 VOP 版本而异。

**VOP2（RK3568/RK3588）**：
- `cfg_done` 是一个 **self-clearing** 的位。驱动写 1 后，硬件在下一个 VBlank 加载 shadow 寄存器到 active，然后自动清 0。
- 如果驱动在 VBlank 之前再次写 `cfg_done=1`，硬件会**忽略**（因为位已经是 1），等下一个 VBlank 再加载。
- 这意味着**同一帧内多次 atomic commit 只有最后一次生效**，前面的配置被覆盖。这是合理的，因为用户态通常只关心最新状态。

**VOP3（RK3588 部分版本）**：
- 增加了 `cfg_done` 的 **double buffer** 支持。硬件维护两组 shadow 寄存器，可以排队两帧的配置。
- 如果第二次 commit 在第一次 VBlank 之前到达，硬件会把第二次配置写入第二组 shadow，在**下下个 VBlank** 加载。
- 这支持 **triple buffering**（active + shadow0 + shadow1），减少掉帧。

驱动代码中的处理（`drivers/gpu/drm/rockchip/rockchip_drm_vop.c`）：

```c
static void vop_crtc_atomic_flush(struct drm_crtc *crtc, ...)
{
    struct vop *vop = to_vop(crtc);
    
    /* 检查上一帧的 cfg_done 是否已清除 */
    if (VOP_CTRL_GET(vop, cfg_done)) {
        /* 上一帧还没加载，本次配置会覆盖上一帧 */
        dev_dbg(vop->dev, "cfg_done still set, overwriting\n");
    }
    
    VOP_CTRL_SET(vop, cfg_done, 1);
}
```

如果用户态提交频率超过刷新率（例如 120Hz 应用跑在 60Hz 屏上），多余的 commit 会被合并，不会导致队列溢出。

---

## Q7. DRM Plane 的三种类型（Primary/Overlay/Cursor）有什么区别？RK3588 VOP 支持多少 plane？

**面试官**：DRM Plane 有三种类型：Primary、Overlay、Cursor。它们各自的作用和限制是什么？RK3588 的 VOP 能支持多少个 plane？z-order 和 blend mode 怎么配置？

**满分回答**：

DRM Plane 的三种类型在 `enum drm_plane_type` 中定义（`include/drm/drm_plane.h`）：

```c
enum drm_plane_type {
    DRM_PLANE_TYPE_PRIMARY,   /* 主图层 */
    DRM_PLANE_TYPE_OVERLAY,   /* 叠加图层 */
    DRM_PLANE_TYPE_CURSOR,    /* 鼠标图层 */
};
```

**Primary Plane（主图层）**

- **作用**：输出桌面背景或主画面，每个 CRTC **必须有且只有一个** primary plane。
- **限制**：通常尺寸最大（支持全屏分辨率），不能禁用（除非 CRTC 整体禁用）。
- **绑定**：在 `drm_crtc_init_with_planes()` 时显式指定，CRTC 的 `->primary` 字段指向它。
- **特性**：支持完整的缩放、旋转、alpha 混合。

**Overlay Plane（叠加图层）**

- **作用**：叠加视频、图片、UI 元素到主画面上方。例如视频播放器用 overlay plane 输出视频，primary plane 输出 UI 控件，GPU 无需做视频和 UI 的合成。
- **限制**：数量受硬件限制（RK3588 VOP2 每个 VP 支持 3 个 overlay），尺寸可能有限制（如最大 4096x4096），z-order 需要显式配置。
- **可选**：可以不使用（禁用），不影响 CRTC 基本功能。
- **性能优势**：硬件合成零开销，相比 GPU 合成节省带宽和功耗。

**Cursor Plane（鼠标图层）**

- **作用**：输出鼠标指针，通常尺寸很小（64x64 或 128x128）。
- **限制**：
  - 尺寸上限低（硬件通常限制 256x256 或更小）
  - 通常不支持缩放（只能 1:1 显示）
  - 位置更新频繁，需要**低延迟**更新
- **特殊处理**：DRM core 对 cursor plane 有优化路径。`DRM_IOCTL_MODE_CURSOR` 是 legacy API，允许直接更新 cursor 位置而不走完整的 atomic commit，延迟更低。
- **绑定**：在 `drm_crtc_init_with_planes()` 时指定，CRTC 的 `->cursor` 字段指向它。

**RK3588 VOP2 的 Plane 资源**

RK3588 使用 VOP2 架构，有 4 个 Video Port（VP0~VP3），每个 VP 对应一个 CRTC。Plane 分配如下：

| VP | Primary | Overlay | Cursor | 总计 |
|----|---------|---------|--------|------|
| VP0 | 1 | 3 | 1 | 5 |
| VP1 | 1 | 3 | 1 | 5 |
| VP2 | 1 | 1 | 1 | 3 |
| VP3 | 1 | 1 | 1 | 3 |

总计：4 个 primary + 8 个 overlay + 4 个 cursor = **16 个 plane**。

VP0/VP1 资源更丰富，支持 3 个 overlay，适合主屏或复杂 UI。VP2/VP3 资源较少，适合副屏或简单显示。

**z-order 配置**

z-order 决定 plane 的叠加顺序（哪个在上层）。DRM 通过 `zpos` 属性（property）配置：

```c
/* 用户态通过 atomic commit 设置 zpos */
struct drm_mode_atomic {
    uint32_t flags;
    uint32_t count_objs;
    uint64_t objs_ptr;
    uint64_t count_props_ptr;
    uint64_t props_ptr;
    uint64_t prop_values_ptr;  /* zpos 值在这里 */
};
```

VOP 硬件的 z-order 是**硬编码**的，不是任意可配的。例如 VP0 的 5 个 plane 的 z-order 固定为：
- Win0 (Primary): zpos = 0（最底层）
- Win1 (Overlay): zpos = 1
- Win2 (Overlay): zpos = 2
- Win3 (Overlay): zpos = 3
- Cursor: zpos = 4（最顶层）

驱动在 `vop_plane_atomic_check()` 中验证 zpos 合法性：

```c
static int vop_plane_atomic_check(struct drm_plane *plane,
                                  struct drm_atomic_state *state)
{
    struct drm_plane_state *plane_state = drm_atomic_get_new_plane_state(state, plane);
    struct vop_win *win = to_vop_win(plane);
    
    /* zpos 必须匹配硬件固定的 win 编号 */
    if (plane_state->zpos != win->zpos) {
        DRM_DEBUG_KMS("zpos %d != hardware win %d\n", plane_state->zpos, win->zpos);
        return -EINVAL;
    }
    
    return 0;
}
```

**blend mode 配置**

blend mode 控制 plane 与下层画面的混合方式，通过 `pixel blend mode` 属性配置：

```c
enum drm_plane_pixel_blend_mode {
    DRM_MODE_BLEND_PIXEL_NONE = 0,    /* 无混合，覆盖 */
    DRM_MODE_BLEND_PIXEL_PREMULTI,    /* 预乘 alpha */
    DRM_MODE_BLEND_PIXEL_COVERAGE,    /* coverage alpha */
};
```

VOP 硬件支持的 blend mode 在 `vop_plane_atomic_update()` 中配置：

```c
static void vop_plane_atomic_update(struct drm_plane *plane,
                                    struct drm_atomic_state *state)
{
    struct vop_win *win = to_vop_win(plane);
    struct drm_plane_state *plane_state = drm_atomic_get_new_plane_state(state, plane);
    
    switch (plane_state->pixel_blend_mode) {
    case DRM_MODE_BLEND_PIXEL_NONE:
        VOP_WIN_SET(vop, win, blend_mode, VOP_BLEND_NONE);
        break;
    case DRM_MODE_BLEND_PIXEL_PREMULTI:
        VOP_WIN_SET(vop, win, blend_mode, VOP_BLEND_PREMULTI);
        break;
    case DRM_MODE_BLEND_PIXEL_COVERAGE:
        VOP_WIN_SET(vop, win, blend_mode, VOP_BLEND_COVERAGE);
        break;
    }
}
```

**`drm_plane_init()` vs `drm_universal_plane_init()`**

```c
/* 旧接口：只支持 primary 和 cursor */
int drm_plane_init(struct drm_device *dev,
                   struct drm_plane *plane,
                   unsigned long possible_crtcs,
                   const struct drm_plane_funcs *funcs,
                   const uint32_t *formats, unsigned int format_count,
                   const uint64_t *format_modifiers,
                   enum drm_plane_type type);

/* 新接口：支持所有 plane 类型 */
int drm_universal_plane_init(struct drm_device *dev,
                             struct drm_plane *plane,
                             unsigned long possible_crtcs,
                             const struct drm_plane_funcs *funcs,
                             const uint32_t *formats,
                             unsigned int format_count,
                             const uint64_t *format_modifiers,
                             enum drm_plane_type type,
                             const char *name, ...);
```

- `drm_plane_init()` 是 legacy 接口，只支持 `PRIMARY` 和 `CURSOR` 类型，overlay plane 需要用 `drm_universal_plane_init()`。
- `drm_universal_plane_init()` 支持所有三种类型，且支持 `format_modifiers`（如 `DRM_FORMAT_MOD_LINEAR`、`DRM_FORMAT_MOD_COMPRESSED`）。
- 现代驱动（包括 Rockchip）全部使用 `drm_universal_plane_init()`。

**追问 1**：Overlay plane 的硬件合成和 GPU 合成相比，性能优势具体体现在哪里？什么情况下反而应该用 GPU 合成？

**追问 1 回答**：

**硬件合成（Overlay Plane）的优势**：

1. **带宽节省**：GPU 合成需要先把 video 帧和 UI 层读到 GPU 显存，GPU 做 alpha 混合后再写回显存，最后 VOP 读取合成结果。这是 "读-改-写" 三次内存访问。硬件合成是 VOP 直接从 DDR 读取多个 plane，在扫描时实时混合，**无需中间 buffer**。

2. **延迟更低**：GPU 合成至少增加一帧延迟（GPU 渲染一帧，VOP 下一帧扫描）。硬件合成是 VOP 扫描到某一行时实时混合，**零额外延迟**。

3. **功耗更低**：GPU 合成需要启动 GPU 着色器核心，功耗数百 mW。VOP 的硬件混合器是专用电路，功耗通常 <50mW。

**应该用 GPU 合成的情况**：

1. **plane 数量超过硬件上限**：例如需要叠加 5 层 UI，但 VOP 只支持 3 个 overlay，多余的层必须用 GPU 预合成。

2. **复杂变换**：硬件 plane 通常只支持简单的缩放、旋转（90° 倍数）。如果需要任意角度旋转、3D 变换、滤镜效果，必须用 GPU。

3. **格式不支持**：VOP 的 overlay 可能不支持某些像素格式（如 YUV422、压缩格式），需要 GPU 转成 VOP 支持的格式（如 ARGB8888）。

4. **动态内容**：如果 overlay 内容每帧都变（如粒子特效），GPU 合成更灵活。

**追问 2**：Cursor plane 的低延迟更新是怎么实现的？`DRM_IOCTL_MODE_CURSOR` 和 atomic commit 有什么区别？

**追问 2 回答**：

Cursor 更新需要**极低延迟**（<16ms，最好 <8ms），因为鼠标移动是用户直接感知的。DRM 提供了两条路径：

**路径一：Legacy `DRM_IOCTL_MODE_CURSOR`**

```c
/* 用户态直接设置 cursor 位置和 BO */
struct drm_mode_cursor {
    uint32_t flags;
    uint32_t crtc_id;
    int32_t x;
    int32_t y;
    uint32_t width;
    uint32_t height;
    uint32_t handle;  /* GEM BO handle */
};
ioctl(fd, DRM_IOCTL_MODE_CURSOR, &cursor);
```

内核处理：
1. 不经过完整的 `drm_atomic_state` 构造。
2. 直接调用驱动的 `.mode_cursor` 回调（legacy）或快速 atomic 路径。
3. 跳过 `.atomic_check()`，假设用户态传入的参数合法。
4. 立即更新 cursor 位置寄存器，**不等待 VBlank**。

优点：延迟最低，通常 <1ms。
缺点：无事务保护，可能撕裂（但 cursor 小，撕裂不易察觉）。

**路径二：Atomic Commit with `ASYNC` flag**

```c
/* 用户态通过 atomic commit 更新 cursor */
uint32_t flags = DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_ATOMIC_ASYNC;
drmModeAtomicCommit(fd, atomic_req, flags, NULL);
```

`ASYNC` flag 告诉内核：
- 跳过等待 VBlank
- 立即生效
- 不发送 page_flip_event

这比 legacy cursor 路径稍慢（仍需构造 atomic state），但更统一，且支持更多属性（如 zpos、blend mode）。

Rockchip VOP 驱动中，cursor 更新直接写寄存器：

```c
static void vop_crtc_update_cursor(struct vop *vop, int x, int y)
{
    /* 直接写 cursor 位置寄存器，不等待 VBlank */
    VOP_CTRL_SET(vop, cursor_x, x);
    VOP_CTRL_SET(vop, cursor_y, y);
    VOP_CTRL_SET(vop, cursor_cfg_done, 1);
}
```

现代 Wayland compositor（如 Weston）通常用 atomic commit + `ASYNC` 更新 cursor，不用 legacy API。

---

## Q8. RK3588 VOP 的显示流水线是怎样的？多显示输出如何配置？

**面试官**：RK3588 有多个 VOP 和多种显示接口（DSI、HDMI、eDP、DP），从 framebuffer 到屏幕的完整数据流是怎样的？如果我要同时输出到 DSI 屏和 HDMI 显示器，VOP 资源怎么分配？

**满分回答**：

**RK3588 显示架构概览**

RK3588 的显示子系统以 VOP2（Video Output Processor 2）为核心，配合多个显示接口控制器：

```
+-------------------+        +-------------------+
|   DDR / GEM BO    |        |   DDR / GEM BO    |
|  (Framebuffer)    |        |  (Framebuffer)    |
+---------+---------+        +---------+---------+
          |                          |
          v                          v
+---------+---------+        +---------+---------+
|      VOP0         |        |      VOP1         |
|  (VP0, 5 planes)  |        |  (VP1, 5 planes)  |
|  Primary+3Overlay |        |  Primary+3Overlay |
|  +Cursor          |        |  +Cursor          |
+---------+---------+        +---------+---------+
          |                          |
          v                          v
+---------+---------+        +---------+---------+
|  MIPI DSI0 Host   |        |    HDMI TX        |
|  (4 lanes, 2.5G)  |        |  (4K@60, HDR)     |
+---------+---------+        +---------+---------+
          |                          |
          v                          v
+---------+---------+        +---------+---------+
|   DSI Panel       |        |  HDMI Monitor     |
|  (1080x1920)      |        |  (3840x2160)     |
+-------------------+        +-------------------+
```

RK3588 有 **4 个 VOP**（VP0~VP3），但通常 VP2/VP3 资源较少（各 3 个 plane），用于副屏或简单显示。

**显示接口资源**：
- MIPI DSI0/DSI1：各支持 4 lane，最高 2.5Gbps/lane
- HDMI TX：支持 4K@60，HDR10
- eDP：支持 4 lane，最高 3.24Gbps/lane
- DP0/DP1：DisplayPort 1.4，支持 MST

**完整数据流（以 DSI 输出为例）**

```
GEM BO (drm_framebuffer)
    ↓
drm_plane (读取像素 → 裁剪/缩放/旋转/alpha混合)
    ↓
drm_crtc / VOP VP (按 mode 时序扫描 → 生成 RGB 并行数据)
    ↓
drm_encoder / MIPI DSI Host (RGB → DSI 数据包)
    ↓
drm_connector / DSI Panel (物理接口 → 屏幕)
```

**`rockchip_drm_bind()` 中多 CRTC 的绑定逻辑**

Rockchip DRM 主驱动在 `rockchip_drm_bind()` 中通过 component 框架收集所有子设备，然后注册 KMS 对象：

```c
static int rockchip_drm_bind(struct device *dev)
{
    struct drm_device *drm = drm_dev_alloc(&rockchip_drm_driver, dev);
    struct rockchip_drm_private *priv = drm->dev_private;
    
    drm_mode_config_init(drm);
    
    /* 绑定所有 component（VOP、DSI、HDMI 等） */
    component_bind_all(dev, drm);
    
    /* 注册 CRTC：遍历所有 VOP，每个 VOP 注册一个 CRTC */
    list_for_each_entry(vop, &priv->vop_list, list) {
        ret = rockchip_drm_register_crtc(drm, vop);
        if (ret) return ret;
    }
    
    /* 注册 Encoder：遍历所有显示接口 */
    list_for_each_entry(encoder, &priv->encoder_list, list) {
        ret = drm_encoder_init(drm, encoder, ...);
        if (ret) return ret;
    }
    
    /* 注册 Connector：遍历所有 panel/bridge */
    list_for_each_entry(connector, &priv->connector_list, list) {
        ret = drm_connector_init(drm, connector, ...);
        if (ret) return ret;
        drm_connector_attach_encoder(connector, encoder);
    }
    
    drm_dev_register(drm, 0);
    return 0;
}
```

**多显示输出配置**

RK3588 支持以下多屏场景：

| 场景 | VOP 分配 | 接口分配 | 说明 |
|------|---------|---------|------|
| 单 DSI | VP0 → DSI0 | DSI0 | 最常见 |
| 单 HDMI | VP0 → HDMI | HDMI | 4K 主屏 |
| DSI + HDMI 扩展 | VP0 → DSI0, VP1 → HDMI | DSI0 + HDMI | 双屏不同内容 |
| DSI + HDMI 克隆 | VP0 → DSI0, VP0 → HDMI | DSI0 + HDMI | 同一内容双输出 |
| 三屏 | VP0→DSI, VP1→HDMI, VP2→DP | DSI + HDMI + DP | VP2 资源较少 |

**设备树配置（双屏扩展）**

```dts
&hdmi {
    status = "okay";
    ports {
        port@1 {
            reg = <1>;
            hdmi_out: endpoint {
                remote-endpoint = <&hdmi_in_vp1>;  /* VP1 → HDMI */
            };
        };
    };
};

&dsi {
    status = "okay";
    ports {
        port@1 {
            reg = <1>;
            dsi_out: endpoint {
                remote-endpoint = <&dsi_in_vp0>;  /* VP0 → DSI */
            };
        };
    };
};

&vop {
    status = "okay";
    ports = <&vop_out>;
    
    vop_out: port@0 {
        reg = <0>;
        
        /* VP0 → DSI */
        vop_out_dsi: endpoint@0 {
            reg = <0>;
            remote-endpoint = <&dsi_in_vp0>;
        };
        
        /* VP1 → HDMI */
        vop_out_hdmi: endpoint@1 {
            reg = <1>;
            remote-endpoint = <&hdmi_in_vp1>;
        };
    };
};
```

**VOP2 vs VOP3 的差异**

RK3588 的 VOP 有 VOP2 和 VOP3 两个版本（硅片版本不同）：

| 特性 | VOP2 | VOP3 |
|------|------|------|
| 内存带宽 | ~8GB/s | ~12GB/s |
| Plane 数量 | VP0/1: 5, VP2/3: 3 | VP0/1: 6, VP2/3: 4 |
| 最大分辨率 | 4K@60 | 8K@30 或 4K@120 |
| 支持格式 | RGB/YUV444/YUV422 | + YUV420, HDR10+ |
| DSC 压缩 | 不支持 | 支持 |
| HDR 处理 | HDR10 | HDR10+, Dolby Vision |

VOP3 主要用于高端显示场景（8K 电视、VR），RK3588 开发板通常配 VOP2。

**追问 1**：如果 VP0 和 VP1 同时输出，但两个屏的刷新率不同（DSI 60Hz，HDMI 144Hz），VOP 怎么处理时钟？

**追问 1 回答**：

每个 VP 有**独立的像素时钟（pixel clock）**和**独立的扫描时序**，互不影响。

VOP 硬件内部有多个时钟域：
- `aclk_vop`：VOP 总线时钟，所有 VP 共享
- `dclk_vp0` ~ `dclk_vp3`：各 VP 的独立像素时钟

```c
/* 设备树时钟定义 */
&vop {
    clocks = <&cru DCLK_VOP0>, <&cru DCLK_VOP1>,
             <&cru DCLK_VOP2>, <&cru DCLK_VOP3>,
             <&cru ACLK_VOP>, <&cru HCLK_VOP>;
    clock-names = "dclk_vp0", "dclk_vp1", "dclk_vp2", "dclk_vp3",
                  "aclk_vop", "hclk_vop";
};
```

`dclk_vpX` 由 CRTC 的 mode.clock 决定：
- DSI 1080p@60Hz：`dclk_vp0 = 1920*1080*60 ≈ 124 MHz`
- HDMI 1080p@144Hz：`dclk_vp1 = 1920*1080*144 ≈ 298 MHz`

两个时钟独立生成，由 CRU（Clock Reset Unit）分别配置。VOP 内部每个 VP 有自己的 FIFO 和时序生成器，不会因为另一个 VP 的时钟不同而受影响。

但需要注意：**总线带宽是共享的**。如果两个 VP 同时读取高分辨率 framebuffer，总带宽需求可能超过 DDR 带宽上限，导致掉帧或花屏。

带宽计算公式：
```
总带宽 = Σ (分辨率宽 × 分辨率高 × 刷新率 × bpp × 读取次数)
```

例如 VP0 输出 4K@60 RGB888，VP1 输出 1080p@144 RGB888：
```
VP0 带宽 = 3840 × 2160 × 60 × 3 ≈ 1.49 GB/s
VP1 带宽 = 1920 × 1080 × 144 × 3 ≈ 0.90 GB/s
总带宽 ≈ 2.39 GB/s
```

RK3588 的 DDR 带宽通常 >10GB/s，2.39GB/s 完全够用。但如果 VP0 和 VP1 都输出 4K@120，总带宽 ≈ 6GB/s，接近上限，需要优化（如降低 bpp、使用压缩）。

**追问 2**：设备树中的 `remote-endpoint` 是怎么被内核解析的？如果配错了（比如 VP0 同时连到 DSI 和 HDMI），内核会报错吗？

**追问 2 回答**：

`remote-endpoint` 是设备树的标准图绑定（graph binding），定义在 `Documentation/devicetree/bindings/graph.txt`。内核通过 `of_graph` API 解析：

```c
/* 解析 endpoint */
struct device_node *ep;
ep = of_graph_get_endpoint_by_regs(dev->of_node, port, reg);

/* 获取 remote endpoint */
struct device_node *remote;
remote = of_graph_get_remote_endpoint(ep);

/* 获取 remote 设备 */
struct platform_device *remote_pdev;
remote_pdev = of_find_device_by_node(remote);
```

Rockchip DRM 在 `rockchip_drm_bind()` 中遍历所有 VOP 的 endpoint，找到对应的 encoder 设备：

```c
static int rockchip_drm_match_add(struct device *master)
{
    struct device_node *np = master->of_node;
    struct device_node *ep, *remote;
    
    /* 遍历 VOP 的所有 port */
    for_each_endpoint_of_node(np, ep) {
        remote = of_graph_get_remote_port_parent(ep);
        
        /* 根据 remote 节点的 compatible 判断是 DSI/HDMI/DP */
        if (of_device_is_compatible(remote, "rockchip,rk3588-dsi"))
            component_match_add(master, &match, component_compare_of, remote);
        else if (of_device_is_compatible(remote, "rockchip,rk3588-hdmi"))
            component_match_add(master, &match, component_compare_of, remote);
        ...
    }
}
```

如果设备树配错了，例如 VP0 有两个 endpoint 分别连到 DSI 和 HDMI：

```dts
vop_out: port@0 {
    /* 错误：VP0 同时连到两个接口 */
    vop_out_dsi: endpoint@0 {
        remote-endpoint = <&dsi_in_vp0>;
    };
    vop_out_hdmi: endpoint@1 {
        remote-endpoint = <&hdmi_in_vp0>;  /* 错误！ */
    };
};
```

内核的处理：
1. `rockchip_drm_match_add()` 会找到两个 encoder 设备，都加入 component 匹配表。
2. `component_bind_all()` 会尝试绑定两个 encoder 到同一个 VOP。
3. VOP 驱动的 `vop_component_bind()` 检查到 `remote-endpoint` 冲突，返回 `-EINVAL`。
4. `rockchip_drm_bind()` 失败，DRM 设备不注册，用户态看不到 `/dev/dri/card0`。

排查方法：
```bash
dmesg | grep -E "vop|rockchip_drm|endpoint"
```

会看到类似 "VOP0 already has endpoint" 的错误。

---

## Q9. GEM 显存与 dma-buf 的关系是什么？`drm_gem_prime_export()` 是怎么工作的？

**面试官**：GEM 是 DRM 的显存管理，dma-buf 是跨设备内存共享。这两个机制是怎么配合的？能详细讲下 `drm_gem_prime_export()` / `drm_gem_prime_import()` 的调用链吗？在 RK3588 上，VOP 是怎么读取 GPU 渲染的 GEM BO 的？

**满分回答**：

**GEM 与 dma-buf 的关系**

GEM（Graphics Execution Manager）是 **DRM 内部的显存管理**机制，管理的是单个 DRM 设备内的 Buffer Object。dma-buf 是 **Linux 内核全局的跨设备内存共享**机制，定义在 `drivers/dma-buf/dma-buf.c`。

两者的关系：
- **GEM 是 drm_device 内部的管理**，通过 `handle`（per-fd 整数）引用 BO。
- **dma-buf 是跨 drm_device 甚至跨子系统的共享**，通过 `dmabuf fd`（文件描述符）共享内存。
- **GEM 通过 dma-buf 实现 import/export**，把内部 BO 暴露给其他驱动，或从其他驱动导入内存。

```
+-------------+        export         +-------------+
|  DRM Driver |  ------------------->  |   dma-buf   |
|  GEM BO     |  <-------------------  |   (fd)      |
+-------------+        import         +-------------+
       |                                    |
       | import/export                      | shared
       v                                    v
+-------------+                         +-------------+
|  V4L2/GPU   |                         |  Another    |
|  Driver     |                         |  DRM/GPU    |
+-------------+                         +-------------+
```

**`drm_gem_prime_export()` 调用链**

```c
/* 用户态：把 GEM BO handle 转成 dma-buf fd */
int prime_fd;
ioctl(drm_fd, DRM_IOCTL_PRIME_HANDLE_TO_FD, &req);  /* handle → fd */

/* 内核调用链 */
DRM_IOCTL_PRIME_HANDLE_TO_FD
    └── drm_gem_prime_handle_to_fd()
        └── drm_gem_prime_export()
            └── 驱动的 .prime_export() 回调
                └── rockchip_gem_prime_export()
```

`drm_gem_prime_export()` 定义在 `drivers/gpu/drm/drm_gem.c`：

```c
struct dma_buf *drm_gem_prime_export(struct drm_gem_object *obj,
                                     int flags)
{
    struct dma_buf_export_info exp_info = {
        .exp_name = KBUILD_MODNAME,
        .ops = &drm_gem_prime_dmabuf_ops,
        .size = obj->size,
        .flags = flags,
        .resv = obj->resv,
        .priv = obj,
    };
    
    /* 创建 dma_buf */
    return dma_buf_export(&exp_info);
}
```

`dma_buf_export()` 创建一个 `struct dma_buf` 对象，注册 `dma_buf_ops`：

```c
static const struct dma_buf_ops drm_gem_prime_dmabuf_ops = {
    .attach = drm_gem_prime_attach,
    .detach = drm_gem_prime_detach,
    .map_dma_buf = drm_gem_prime_map,
    .unmap_dma_buf = drm_gem_prime_unmap,
    .mmap = drm_gem_prime_mmap,
    .vmap = drm_gem_prime_vmap,
    .vunmap = drm_gem_prime_vunmap,
    ...
};
```

**`drm_gem_prime_import()` 调用链**

```c
/* 用户态：把 dma-buf fd 转成 GEM BO handle */
ioctl(drm_fd, DRM_IOCTL_PRIME_FD_TO_HANDLE, &req);  /* fd → handle */

/* 内核调用链 */
DRM_IOCTL_PRIME_FD_TO_HANDLE
    └── drm_gem_prime_fd_to_handle()
        └── drm_gem_prime_import()
            └── 驱动的 .prime_import() 回调
                └── rockchip_gem_prime_import()
```

`drm_gem_prime_import()`：

```c
struct drm_gem_object *drm_gem_prime_import(struct drm_device *dev,
                                            struct dma_buf *dma_buf)
{
    /* 如果 dma_buf 来自同一个设备，直接复用 */
    if (dma_buf->ops == &drm_gem_prime_dmabuf_ops &&
        dma_buf->priv->dev == dev) {
        drm_gem_object_get(dma_buf->priv);
        return dma_buf->priv;
    }
    
    /* 否则创建新的 GEM BO 并 attach dma_buf */
    return dev->driver->prime_import(dev, dma_buf);
}
```

**`attach` → `map` → `unmap` → `detach` 完整流程**

当另一个设备（如 VOP）要访问 dma_buf 时，流程如下：

```
1. attach: 建立设备关联
   dma_buf_attach(dma_buf, vop_dev)
       └── drm_gem_prime_attach()
           └── 创建 struct dma_buf_attachment
           └── 记录 attachment 的 dev 和 dma_buf

2. map: 获取物理地址/SG list
   dma_buf_map_attachment(attach, DMA_TO_DEVICE)
       └── drm_gem_prime_map()
           └── 调用 GEM BO 的 .get_sg_table()
           └── 返回 scatterlist（物理页列表）

3. VOP 读取: 配置 DMA
   VOP 驱动用 sg list 配置其 DMA 引擎
   VOP 从 DDR 读取像素数据

4. unmap: 释放映射
   dma_buf_unmap_attachment(attach, sg_table, DMA_TO_DEVICE)
       └── drm_gem_prime_unmap()

5. detach: 断开关联
   dma_buf_detach(dma_buf, attach)
       └── drm_gem_prime_detach()
           └── 释放 attachment 结构
```

**RK3588 VOP 读取 GEM BO 的具体实现**

在 Rockchip DRM 中，VOP 通过 `drm_framebuffer` 间接访问 GEM BO。`drm_framebuffer` 可以包含多个 GEM BO（如 YUV 的 Y/U/V 三个 plane）。

```c
/* VOP 驱动在 atomic_flush 中获取 framebuffer */
static void vop_plane_atomic_update(struct drm_plane *plane,
                                    struct drm_atomic_state *state)
{
    struct drm_plane_state *plane_state = drm_atomic_get_new_plane_state(state, plane);
    struct drm_framebuffer *fb = plane_state->fb;
    struct drm_gem_object *obj = drm_gem_fb_get_obj(fb, 0);  /* 获取 BO */
    
    /* 如果 BO 是 import 的 dma_buf，获取 attachment */
    struct dma_buf_attachment *attach = obj->import_attach;
    struct sg_table *sgt;
    
    if (attach) {
        /* import 的 BO，通过 dma_buf 获取物理地址 */
        sgt = dma_buf_map_attachment(attach, DMA_TO_DEVICE);
        dma_addr = sg_dma_address(sgt->sgl);  /* 物理地址 */
    } else {
        /* 本地 BO，直接获取物理地址 */
        struct rockchip_gem_object *rk_obj = to_rockchip_obj(obj);
        dma_addr = rk_obj->dma_addr;
    }
    
    /* 配置 VOP 的 DMA 地址寄存器 */
    VOP_WIN_SET(vop, win, yrgb_mst, dma_addr);
}
```

**零拷贝渲染的实现原理**

零拷贝（Zero-copy）是指数据从生产方（GPU/V4L2）到消费方（VOP）的传输过程中，**不发生实际的内存拷贝**。

实现方式：
1. GPU 渲染到 GEM BO（物理内存）。
2. GPU 调用 `drm_gem_prime_export()` 把 BO 转成 dma_buf fd。
3. VOP 驱动调用 `drm_gem_prime_import()` 把 dma_buf fd 转成 GEM BO handle。
4. VOP 的 `vop_plane_atomic_update()` 直接获取 BO 的物理地址，配置 VOP 的 DMA 寄存器。
5. VOP 的 DMA 引擎直接从同一物理内存读取像素，**无需拷贝**。

```
GPU (Mali G610)
    ↓ 渲染
GEM BO (物理内存: 0x10000000)
    ↓ export/import (仅元数据传递)
dma_buf fd = 3
    ↓ VOP DMA 配置
VOP 读取 0x10000000 → 屏幕
```

对比有拷贝的方式：
```
GPU 渲染到 GPU 显存
    ↓ 拷贝到 DDR framebuffer (CPU 或 DMA 拷贝)
VOP 读取 DDR framebuffer → 屏幕
```

零拷贝节省一次完整的内存读写，对于 4K@60 画面（约 1.5GB/s），节省的带宽和功耗非常可观。

**追问 1**：`dma_buf_map_attachment()` 返回的 `sg_table` 是什么？如果内存不连续，VOP 怎么读取？

**追问 1 回答**：

`sg_table`（Scatter-Gather Table）是描述**非连续物理内存**的数据结构，定义在 `include/linux/scatterlist.h`：

```c
struct sg_table {
    struct scatterlist *sgl;    /* scatterlist 数组 */
    unsigned int nents;        /* 有效 entry 数 */
    unsigned int orig_nents;   /* 原始分配数 */
};

struct scatterlist {
    unsigned long page_link;   /* 页指针或链指针 */
    unsigned int offset;       /* 页内偏移 */
    unsigned int length;       /* 这段长度 */
    dma_addr_t dma_address;    /* DMA 地址 */
    unsigned int dma_length;   /* DMA 长度 */
};
```

如果 GEM BO 分配的内存是**物理连续**的（CMA 分配），`sg_table` 只有 1 个 entry：
```
sg_table.nents = 1
sgl[0].dma_address = 0x10000000
sgl[0].length = 1920*1080*4 = 8294400
```

VOP 直接把这个地址写入 `yrgb_mst` 寄存器即可。

如果内存是**物理不连续**的（如 `alloc_pages()` 分配的多个页），`sg_table` 有多个 entry：
```
sg_table.nents = 3
sgl[0].dma_address = 0x10000000, length = 4096
sgl[1].dma_address = 0x10002000, length = 4096
sgl[2].dma_address = 0x10005000, length = 4096
```

VOP 的 DMA 引擎需要支持 **SG（Scatter-Gather）模式**，即硬件能自动遍历 sg list，从多个不连续地址读取数据。RK3588 VOP2 的 DMA 引擎支持 SG 模式，通过配置 `yrgb_mst` 和 `yrgb_vir`（虚拟地址/长度）寄存器实现。

如果硬件不支持 SG（如某些低端 VOP），驱动需要在 `.atomic_check()` 中拒绝不连续的 BO：

```c
static int vop_plane_atomic_check(struct drm_plane *plane, ...)
{
    struct drm_gem_object *obj = drm_gem_fb_get_obj(fb, 0);
    struct sg_table *sgt;
    
    if (obj->import_attach)
        sgt = dma_buf_map_attachment(obj->import_attach, DMA_TO_DEVICE);
    else
        sgt = rockchip_gem_get_sg_table(obj);
    
    /* 检查是否连续 */
    if (sgt->nents > 1 && !vop->data->support_sg) {
        DRM_ERROR("VOP does not support scatter-gather\n");
        return -EINVAL;
    }
    
    return 0;
}
```

**追问 2**：如果 GPU 和 VOP 使用不同的内存域（如 GPU 用 GPU 专用显存，VOP 只能访问 DDR），零拷贝还能工作吗？

**追问 2 回答**：

不能。零拷贝的前提是 **GPU 和 VOP 能访问同一块物理内存**。

如果 GPU 和 VOP 的内存域不同：
- **异构内存**（如 GPU 有专用 HBM 显存，VOP 只能访问系统 DDR），两者物理地址空间不重叠。
- GPU 渲染到 HBM，VOP 无法直接读取 HBM 的地址。
- 必须通过 **拷贝**（CPU 拷贝或 DMA 引擎拷贝）把数据从 HBM 搬到 DDR。

RK3588 是统一内存架构（UMA），Mali G610 GPU 和 VOP 共享 DDR，所以零拷贝可以工作。但如果是 PCIe 外接显卡（如 NVIDIA），GPU 显存和系统内存分离，零拷贝失效。

**解决方案**：
1. **统一内存架构（UMA）**：SoC 内集成的 GPU（如 Mali、Adreno）通常共享 DDR，天然支持零拷贝。
2. **PCIe P2P（Peer-to-Peer）**：某些平台支持 GPU 显存和显示引擎通过 PCIe 直接互访，无需经过系统内存。需要硬件和驱动都支持。
3. **显式拷贝**：如果硬件不支持 P2P，驱动在 `.atomic_flush()` 中用 DMA 引擎把数据从 GPU 显存拷贝到 VOP 可访问的内存。这增加一帧延迟，但保证功能正确。

---

## Q10. DRM 调试命令速查。面试现场如何快速定位显示问题？

**面试官**：假设你在面试现场（或实际工作中）遇到显示问题：屏幕不亮、花屏、撕裂、分辨率不对。你会用哪些命令和工具快速定位问题？能给我一个调试速查表吗？

**满分回答**：

**调试速查表**

| 问题现象 | 首选命令 | 关键检查点 |
|---------|---------|-----------|
| 无 `/dev/dri/card0` | `dmesg \| grep -E "drm\|rockchip\|vop\|dsi"` | component 绑定失败、probe 报错 |
| 有节点但黑屏 | `modetest -M rockchip -s` | connector 状态、mode 是否匹配 |
| 花屏/颜色异常 | `modetest -M rockchip -v` | pixel format、stride、时钟 |
| 画面撕裂 | `cat /sys/kernel/debug/dri/0/state` | atomic commit 状态、VBlank |
| 分辨率不对 | `modetest -M rockchip -c` | connector 的 mode 列表 |
| 多屏异常 | `modetest -M rockchip -p` | plane 分配、CRTC 绑定 |
| 性能问题 | `cat /sys/kernel/debug/dri/0/frame` | 帧率、掉帧统计 |

**1. `modetest` — 查询和设置显示参数**

`modetest` 是 libdrm 提供的测试工具，位于 `libdrm/tests/modetest.c`。

**查询所有资源**：
```bash
modetest -M rockchip
```

输出示例：
```
Encoders:
id  crtc  type  possible crtcs  possible clones
35  33    DSI   0x00000001      0x00000000

Connectors:
id  encoder  status      name
37  35       connected   DSI-1
  modes:
  name refresh (Hz) hdisp hss hse htot vdisp vss vse vtot)
  1080x1920 60 1080 1120 1160 1240 1920 1935 1945 1965

CRTCs:
id  fb  pos  size
33  42  (0,0)  (1080x1920)

Planes:
id  crtc  fb  CRTC x,y  x,y  gamma  size  possible crtcs
40  33    42  0,0      0,0  0      0,0   1080x1920  0x00000001
```

关键字段：
- `Encoders.possible crtcs`：该 encoder 可以绑定到哪些 CRTC（位掩码）
- `Connectors.status`：`connected` / `disconnected` / `unknown`
- `CRTCs.fb`：当前绑定的 framebuffer ID
- `Planes.possible crtcs`：该 plane 可以绑定到哪些 CRTC

**设置输出（强制亮屏）**：
```bash
# 查询 connector ID 和 mode
modetest -M rockchip -c | grep -A 5 "DSI-1"

# 设置 CRTC 33 输出到 Connector 37，mode 1080x1920
modetest -M rockchip -s 37:1080x1920

# 使用特定 framebuffer（如 test pattern）
modetest -M rockchip -s 37:1080x1920 -v
```

**测试 pattern（纯色/条纹）**：
```bash
modetest -M rockchip -s 37:1080x1920 -P 40:1080x1920@XR24  # XR24 = RGBX8888
```

**2. `drm_info` / `libdrm` 工具链**

`drm_info` 是另一个查询工具，输出更详细的 DRM 对象信息：
```bash
drm_info /dev/dri/card0
```

输出包括：
- Driver 名称和版本
- 所有 KMS 对象的属性（properties）
- GEM BO 统计
- Atomic 支持的能力

**3. `dmesg` 日志分析**

```bash
# 查看 DRM 子系统日志
dmesg | grep -E "drm|rockchip|vop|dsi|panel"

# 实时跟踪
dmesg -w | grep -E "drm|rockchip|vop|dsi"
```

关键日志模式：

| 日志内容 | 含义 |
|---------|------|
| `rockchip_drm_bind: waiting for components` | component 未全部就绪 |
| `vop_probe: failed to get reset` | 时钟/复位配置错误 |
| `dw_mipi_dsi: lane rate = 1000 Mbps` | DSI 时钟配置成功 |
| `panel-xxx: probe succeeded` | Panel 驱动加载成功 |
| `drm_atomic_helper_check: [PLANE:40] invalid format` | plane format 不合法 |
| `vop_crtc_atomic_flush: cfg_done` | atomic commit 成功提交 |

**4. `/sys/kernel/debug/dri/0/state` 状态查看**

```bash
cat /sys/kernel/debug/dri/0/state
```

输出当前 DRM 设备的完整状态，包括：
- 每个 CRTC 的 mode、plane_mask、connector_mask
- 每个 Plane 的 fb、src/dst rect、rotation、zpos
- 每个 Connector 的 encoder、DPMS 状态、mode

示例：
```
CRTC: 33
  enable: 1
  active: 1
  mode: "1080x1920": 60 124000 1080 1120 1160 1240 1920 1935 1945 1965
  planes: 40
  ...

Plane: 40
  fb: 42
  crtc: 33
  src: 0,0 1080x1920
  dst: 0,0 1080x1920
  rotation: 0
  zpos: 0
```

**5. 面试现场快速定位问题**

**场景一：屏幕完全不亮**

排查步骤：
```bash
# Step 1: 检查设备节点
ls /dev/dri/card*    # 无输出 → 驱动未加载，看 dmesg

# Step 2: 检查 component 绑定
dmesg | grep "rockchip_drm_bind"
# 看到 "waiting for components" → 某个子设备 probe 失败

# Step 3: 检查具体子设备
dmesg | grep -E "vop_probe|dsi_probe|panel_probe"
# 定位哪个驱动报错

# Step 4: 检查设备树
cat /proc/device-tree/rockchip-vop/status   # 应为 "okay"
cat /proc/device-tree/dsi/status            # 应为 "okay"
```

**场景二：有节点但黑屏**

排查步骤：
```bash
# Step 1: 查询 connector 状态
modetest -M rockchip -c
# 看到 "disconnected" → 检查 panel 初始化、HPD（如果有）

# Step 2: 强制设置 mode
modetest -M rockchip -s 37:1080x1920
# 如果成功亮屏 → 用户态配置问题（如 Weston/X11 没启动）
# 如果仍黑屏 → 驱动/硬件问题

# Step 3: 检查背光
cat /sys/class/backlight/backlight/brightness
echo 255 > /sys/class/backlight/backlight/brightness  # 强制开背光
```

**场景三：花屏/颜色异常**

排查步骤：
```bash
# Step 1: 检查 pixel format
modetest -M rockchip -v | grep "format"
# 确认 VOP 支持的 format（如 XR24、AR24、RG24）

# Step 2: 检查 stride
cat /sys/kernel/debug/dri/0/state | grep -A 5 "Plane"
# 确认 stride 等于 width * bpp（或对齐后值）

# Step 3: 检查 DSI 时钟
dmesg | grep "dw_mipi_dsi"
# 确认 lane rate 和 panel 要求匹配

# Step 4: 用 test pattern 排除 framebuffer 内容问题
modetest -M rockchip -s 37:1080x1920 -P 40:1080x1920@RG24
# 如果 test pattern 正常 → 应用层 framebuffer 填充错误
# 如果 test pattern 也花屏 → 驱动/硬件时序错误
```

**场景四：画面撕裂**

排查步骤：
```bash
# Step 1: 确认 atomic commit 是否启用
cat /sys/kernel/debug/dri/0/state | grep "async_update"
# async_update=1 → 用了异步路径，可能撕裂

# Step 2: 检查 VBlank 事件
cat /sys/kernel/debug/dri/0/vblank
# 确认 VBlank 中断正常触发

# Step 3: 检查用户态提交时机
# Weston: 查看 wayland-debug 日志
# 确认 compositor 在 VBlank 后提交
```

**追问 1**：`modetest` 的 `-v` 参数输出很多信息，哪些字段最关键？

**追问 1 回答**：

`modetest -v`（verbose）输出的关键字段：

```
Encoder 35:
  type: DSI
  crtc: 33
  possible_crtcs: 0x00000001  ← 只能绑定到 CRTC 0 (VP0)
  possible_clones: 0x00000000 ← 不支持克隆

Connector 37:
  name: DSI-1
  status: connected           ← 关键：是否检测到 panel
  encoder: 35
  modes: 1                   ← 可用 mode 数量
  props: 5                   ← 属性数量

CRTC 33:
  mode: 1080x1920@60         ← 当前 mode
  fb: 42                     ← 当前 framebuffer
  gamma_size: 0

Plane 40:
  type: PRIMARY              ← plane 类型
  fb: 42
  crtc: 33
  src: 0/0 1080x1920         ← 裁剪区域（16.16 固定点）
  dst: 0/0 1080x1920         ← 显示区域
  rotation: 0                ← 旋转角度
  zpos: 0                    ← 叠加顺序
  format: XR24               ← 像素格式
```

**最关键字段**：
1. `Connector.status`：`connected` 表示 panel 初始化成功，`disconnected` 表示 panel 未识别或初始化失败。
2. `CRTC.fb`：如果为 0，表示没有 framebuffer 绑定，画面全黑。
3. `Plane.format`：如果应用填充的是 AR24 但 VOP 配置为 XR24，alpha 通道会被当成蓝色，导致颜色异常。
4. `Plane.src/dst`：如果 `src` 尺寸不等于 `dst` 尺寸，VOP 会做缩放。如果硬件不支持该缩放比例，可能花屏。

**追问 2**：如果面试现场没有 `modetest` 工具，只有 busybox 和 `/sys`，怎么排查？

**追问 2 回答**：

最小化调试环境（busybox + `/sys` + `/proc`）：

```bash
# 1. 确认设备节点存在
ls /dev/dri/card*

# 2. 查看内核日志
dmesg | grep -E "drm|rockchip|vop|dsi"

# 3. 查看 DRM 状态（如果 debugfs 挂载）
cat /sys/kernel/debug/dri/0/state 2>/dev/null || echo "debugfs not mounted"
mount -t debugfs none /sys/kernel/debug  # 如果没挂载

# 4. 查看 connector 状态（通过 sysfs）
cat /sys/class/drm/card0-DSI-1/status   # connected / disconnected
cat /sys/class/drm/card0-DSI-1/modes    # 支持的 mode 列表
cat /sys/class/drm/card0-DSI-1/enabled  # 0 / 1

# 5. 查看 framebuffer 信息
ls /sys/class/drm/card0-*/
cat /sys/class/drm/card0-DSI-1/mode     # 当前 mode 字符串

# 6. 强制开背光
echo 255 > /sys/class/backlight/*/brightness

# 7. 查看设备树（确认配置）
cat /proc/device-tree/rockchip-vop/status
cat /proc/device-tree/dsi/status
cat /proc/device-tree/panel/status
```

如果连 `dmesg` 都没有（极端裁剪内核），只能通过 `echo > /dev/kmsg` 手动触发日志点，或查看 `/proc/last_kmsg`（如果配置了）。

---

> 本文件覆盖 Q6~Q10，共 5 题，约 1000 行。Part 3c（Q11~Q15）将继续覆盖 MIPI DSI / Panel 深度话题。

---
*🔮 元一 · 技术面 — 源码级严谨，寄存器级落地。*

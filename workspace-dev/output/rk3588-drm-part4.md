# Part 4: Atomic Commit 流程

> 源码范围: `drivers/gpu/drm/drm_atomic.c`, `drm_atomic_helper.c`  
> 头文件: `include/drm/drm_atomic.h`  
> 分析平台: RK3588 (Linux 内核源码)

---

## 1. Atomic 状态结构

### 1.1 `struct drm_atomic_state`

```c
// include/drm/drm_atomic.h
struct drm_atomic_state {
    struct kref ref;                    /* 引用计数 */
    struct drm_device *dev;
    
    struct drm_modeset_acquire_ctx *acquire_ctx;  /* WW mutex 获取上下文 */
    
    /* 数组大小由 mode_config 决定 */
    struct __drm_crtc_state *crtcs;     /* CRTC 状态数组 */
    struct __drm_plane_state *planes;   /* Plane 状态数组 */
    struct __drm_connector_state *connectors; /* Connector 状态数组 */
    int num_connector;                  /* Connector 数组大小 */
    
    struct drm_crtc_commit **commits;   /* 每个 CRTC 的 commit 对象 */
    
    struct work_struct commit_work;     /* Nonblocking commit 工作队列 */
    
    bool allow_modeset : 1;             /* 是否允许 full modeset */
    bool legacy_cursor_update : 1;      /* Legacy cursor ioctl */
    bool async_update : 1;              /* Async commit */
    bool fake_commit : 1;               /* Fake commit (无 vblank) */
    bool duplicated : 1;                /* 状态是否已复制 */
    
    struct drm_private_state **priv_states; /* 驱动私有状态 */
    int num_priv_states;
};
```

### 1.2 `struct drm_crtc_commit` — Commit 追踪

```c
struct drm_crtc_commit {
    struct kref ref;
    struct drm_crtc *crtc;
    
    struct completion hw_done;        /* 硬件提交完成 */
    struct completion flip_done;      /* 帧切换完成 (vblank) */
    struct completion cleanup_done;   /* 清理完成 */
    
    struct list_head commit_entry;    /* crtc->commit_list 链表节点 */
    struct drm_pending_vblank_event *event; /* 可选事件 */
    
    struct work_struct cleanup_work;  /* 清理工作队列 */
};
```

**三个完成信号的意义：**
- `hw_done`: 驱动已完成所有硬件寄存器写入（cfg_done 已触发）
- `flip_done`: 硬件已完成帧切换（vblank ISR 中 signal）
- `cleanup_done`: 旧 framebuffer 已安全释放，状态清理完毕

---

## 2. 用户态入口

### 2.1 IOCTL 入口

```
userspace: drmModeAtomicCommit()
  └── DRM_IOCTL_MODE_ATOMIC
        └── drm_mode_atomic_ioctl()
              ├── 解析 userspace 提供的 property/value 对
              ├── 为每个对象创建/修改 state
              ├── drm_atomic_commit() 或 drm_atomic_nonblocking_commit()
              └── 返回结果
```

### 2.2 `drm_atomic_commit()` — 同步 Commit

```c
// drivers/gpu/drm/drm_atomic.c
int drm_atomic_commit(struct drm_atomic_state *state)
{
    struct drm_mode_config *config = &state->dev->mode_config;
    int ret;

    /* 打印状态（调试用） */
    if (drm_debug_enabled(DRM_UT_STATE))
        drm_atomic_print_new_state(state, &p);

    /* Step 1: Check */
    ret = drm_atomic_check_only(state);
    if (ret)
        return ret;

    /* Step 2: Commit */
    return config->funcs->atomic_commit(state->dev, state, false);
    /*   → drm_atomic_helper_commit(dev, state, false) */
}
```

### 2.3 `drm_atomic_nonblocking_commit()` — 非阻塞 Commit

```c
int drm_atomic_nonblocking_commit(struct drm_atomic_state *state)
{
    struct drm_mode_config *config = &state->dev->mode_config;
    int ret;

    ret = drm_atomic_check_only(state);
    if (ret)
        return ret;

    return config->funcs->atomic_commit(state->dev, state, true);
    /*   → drm_atomic_helper_commit(dev, state, true) */
}
```

---

## 3. Check 阶段

### 3.1 `drm_atomic_check_only()` — 状态验证

```c
// drivers/gpu/drm/drm_atomic.c
int drm_atomic_check_only(struct drm_atomic_state *state)
{
    struct drm_device *dev = state->dev;
    struct drm_mode_config *config = &dev->mode_config;
    unsigned int requested_crtc = 0;
    unsigned int affected_crtc = 0;
    int ret = 0;

    /* Step 1: 统计用户请求的 CRTC */
    for_each_new_crtc_in_state(state, crtc, new_crtc_state, i) {
        if (new_crtc_state->enable)
            requested_crtc |= drm_crtc_mask(crtc);
    }

    /* Step 2: Plane 层面检查 */
    for_each_oldnew_plane_in_state(state, plane, old, new, i) {
        ret = drm_atomic_plane_check(old_plane_state, new_plane_state);
        if (ret) return ret;
    }

    /* Step 3: CRTC 层面检查 */
    for_each_oldnew_crtc_in_state(state, crtc, old, new, i) {
        ret = drm_atomic_crtc_check(old_crtc_state, new_crtc_state);
        if (ret) return ret;
    }

    /* Step 4: Connector 层面检查 */
    for_each_new_connector_in_state(state, conn, conn_state, i) {
        ret = drm_atomic_connector_check(conn, conn_state);
        if (ret) return ret;
    }

    /* Step 5: 驱动层面的 atomic_check */
    if (config->funcs->atomic_check) {
        ret = config->funcs->atomic_check(state->dev, state);
        if (ret) return ret;
    }

    /* Step 6: 验证 modeset 许可 */
    if (!state->allow_modeset) {
        for_each_new_crtc_in_state(state, crtc, new_crtc_state, i) {
            if (drm_atomic_crtc_needs_modeset(new_crtc_state))
                return -EINVAL;   /* 不允许 modeset 但配置需要 */
        }
    }

    /* Step 7: 验证 driver 没有偷偷添加未请求的 CRTC */
    for_each_new_crtc_in_state(state, crtc, new_crtc_state, i) {
        if (new_crtc_state->enable)
            affected_crtc |= drm_crtc_mask(crtc);
    }
    if (affected_crtc != requested_crtc && !state->allow_modeset)
        WARN(...);   /* driver 添加了额外 CRTC */

    return 0;
}
```

### 3.2 `drm_atomic_crtc_needs_modeset()` — 判断是否需要 Full Modeset

```c
static inline bool drm_atomic_crtc_needs_modeset(
    const struct drm_crtc_state *state)
{
    return state->mode_changed || state->active_changed ||
           state->connectors_changed;
}
```

触发条件：
- `mode_changed`: 分辨率/时序变更
- `active_changed`: CRTC active 状态切换（DPMS ON/OFF）
- `connectors_changed`: 连接的 connector 变更

**纯 plane update（如光标移动、视频层位置变化）不触发 modeset。**

---

## 4. Commit 阶段 — `drm_atomic_helper_commit()`

### 4.1 整体流程图

```
drm_atomic_helper_commit(dev, state, nonblock)
  │
  ├── [if async_update]
  │     ├── drm_atomic_helper_prepare_planes()
  │     ├── drm_atomic_helper_async_commit()
  │     └── drm_atomic_helper_cleanup_planes()
  │     └── return
  │
  ├── drm_atomic_helper_setup_commit(state, nonblock)
  │     └── 初始化 commit 对象和完成信号
  │     └── 与旧 commit 建立依赖关系（防止乱序）
  │
  ├── INIT_WORK(&state->commit_work, commit_work)
  │
  ├── drm_atomic_helper_prepare_planes(dev, state)
  │     └── 对每个 plane 调用 helper_funcs->prepare_fb()
  │     └── 如失败则 cleanup 已成功的
  │
  ├── [if nonblock]
  │     └── 不等待 fence（放到 worker 中等待）
  ├── [if !nonblock]
  │     └── drm_atomic_helper_wait_for_fences(dev, state, true)
  │         └── 等待所有 plane state 中的 dma_fence
  │
  ├── <<=== Point of No Return ===>>
  │
  ├── drm_atomic_helper_swap_state(state, true)
  │     └── 将 new state 变为 current state
  │     └── old state 移到 atomic_state 中保存
  │
  ├── drm_atomic_state_get(state)   // 为 worker 增加引用
  │
  ├── [if nonblock]
  │     └── queue_work(system_unbound_wq, &state->commit_work)
  │         └── commit_work → commit_tail(state)
  ├── [if !nonblock]
  │     └── commit_tail(state)      // 直接在当前线程执行
  │
  └── return 0
```

### 4.2 源码实现

```c
// drivers/gpu/drm/drm_atomic_helper.c
int drm_atomic_helper_commit(struct drm_device *dev,
                             struct drm_atomic_state *state,
                             bool nonblock)
{
    int ret;

    /* Async update 路径（光标等） */
    if (state->async_update) {
        ret = drm_atomic_helper_prepare_planes(dev, state);
        if (ret) return ret;
        drm_atomic_helper_async_commit(dev, state);
        drm_atomic_helper_cleanup_planes(dev, state);
        return 0;
    }

    /* Step 1: 设置 commit 追踪 */
    ret = drm_atomic_helper_setup_commit(state, nonblock);
    if (ret) return ret;

    INIT_WORK(&state->commit_work, commit_work);

    /* Step 2: Prepare planes */
    ret = drm_atomic_helper_prepare_planes(dev, state);
    if (ret) return ret;

    /* Step 3: 阻塞模式下提前等待 fence */
    if (!nonblock) {
        ret = drm_atomic_helper_wait_for_fences(dev, state, true);
        if (ret) goto err;
    }

    /* ===== Point of No Return ===== */

    /* Step 4: 交换状态 */
    ret = drm_atomic_helper_swap_state(state, true);
    if (ret) goto err;

    /* Step 5: 调度或执行 commit tail */
    drm_atomic_state_get(state);
    if (nonblock)
        queue_work(system_unbound_wq, &state->commit_work);
    else
        commit_tail(state);

    return 0;

err:
    drm_atomic_helper_cleanup_planes(dev, state);
    return ret;
}
```

---

## 5. Commit Tail 阶段

### 5.1 `commit_tail()` — 硬件提交核心

```c
static void commit_tail(struct drm_atomic_state *old_state)
{
    struct drm_device *dev = old_state->dev;
    const struct drm_mode_config_helper_funcs *funcs;
    struct drm_crtc_state *new_crtc_state;
    struct drm_crtc *crtc;
    ktime_t start;
    unsigned int i, new_self_refresh_mask = 0;

    funcs = dev->mode_config.helper_private;
    start = ktime_get();

    /* Step 1: 等待 fence（nonblocking 模式） */
    drm_atomic_helper_wait_for_fences(dev, old_state, false);

    /* Step 2: 等待依赖的前序 commit 完成 hw_done */
    drm_atomic_helper_wait_for_dependencies(old_state);

    /* Step 3: 记录 self-refresh 状态 */
    for_each_new_crtc_in_state(old_state, crtc, new_crtc_state, i)
        if (new_crtc_state->self_refresh_active)
            new_self_refresh_mask |= BIT(i);

    /* Step 4: 调用 driver 的 commit_tail */
    if (funcs && funcs->atomic_commit_tail)
        funcs->atomic_commit_tail(old_state);
    else
        drm_atomic_helper_commit_tail(old_state);

    /* Step 5: 更新 self-refresh 统计 */
    commit_time_ms = ktime_ms_delta(ktime_get(), start);
    if (commit_time_ms > 0)
        drm_self_refresh_helper_update_avg_times(...);

    /* Step 6: 通知 cleanup 完成 */
    drm_atomic_helper_commit_cleanup_done(old_state);

    /* Step 7: 释放 atomic_state */
    drm_atomic_state_put(old_state);
}
```

### 5.2 `drm_atomic_helper_commit_tail()` — 默认 Tail

```c
void drm_atomic_helper_commit_tail(struct drm_atomic_state *old_state)
{
    struct drm_device *dev = old_state->dev;

    /* Phase 1: 关闭需要禁用的输出 */
    drm_atomic_helper_commit_modeset_disables(dev, old_state);
    /*   → disable_outputs()   // 关闭旧 connector/encoder
     *   → crtc_set_mode()     // 设置新时序 */

    /* Phase 2: 提交 plane 状态 */
    drm_atomic_helper_commit_planes(dev, old_state, 0);
    /*   → atomic_begin()      // 每个 CRTC
     *   → atomic_update/disable() // 每个 Plane
     *   → atomic_flush()      // 每个 CRTC */

    /* Phase 3: 启用新输出 */
    drm_atomic_helper_commit_modeset_enables(dev, old_state);
    /*   → atomic_enable()     // 每个 CRTC
     *   → bridge chain enable // 每个 Connector */

    /* Phase 4: 通知 hw_done */
    drm_atomic_helper_commit_hw_done(old_state);

    /* Phase 5: 等待 vblank / flip_done */
    drm_atomic_helper_wait_for_vblanks(dev, old_state);
    /*   → 等待所有 affected CRTC 的 vblank */

    /* Phase 6: 清理 planes */
    drm_atomic_helper_cleanup_planes(dev, old_state);
    /*   → helper_funcs->cleanup_fb() */
}
```

### 5.3 `drm_atomic_helper_commit_tail_rpm()` — Runtime PM 版本

```c
void drm_atomic_helper_commit_tail_rpm(struct drm_atomic_state *old_state)
{
    struct drm_device *dev = old_state->dev;

    /* 顺序不同：先 enable CRTC，再 commit planes */
    drm_atomic_helper_commit_modeset_disables(dev, old_state);
    drm_atomic_helper_commit_modeset_enables(dev, old_state);
    drm_atomic_helper_commit_planes(dev, old_state,
                                    DRM_PLANE_COMMIT_ACTIVE_ONLY);
    drm_atomic_helper_commit_hw_done(old_state);
    drm_atomic_helper_wait_for_vblanks(dev, old_state);
    drm_atomic_helper_cleanup_planes(dev, old_state);
}
```

**适用场景：** 使用 runtime PM 的驱动（如 Rockchip VOP），确保 CRTC enable 后 planes 才更新。

---

## 6. Planes Commit

### 6.1 `drm_atomic_helper_commit_planes()`

```c
void drm_atomic_helper_commit_planes(struct drm_device *dev,
                                     struct drm_atomic_state *old_state,
                                     uint32_t flags)
{
    struct drm_crtc *crtc;
    struct drm_plane *plane;
    bool active_only = flags & DRM_PLANE_COMMIT_ACTIVE_ONLY;
    bool no_disable = flags & DRM_PLANE_COMMIT_NO_DISABLE_AFTER_MODESET;

    /* Phase 1: CRTC atomic_begin */
    for_each_oldnew_crtc_in_state(old_state, crtc, old_crtc_state, new_crtc_state, i) {
        funcs = crtc->helper_private;
        if (funcs && funcs->atomic_begin)
            funcs->atomic_begin(crtc, old_state);
    }

    /* Phase 2: Plane update/disable */
    for_each_oldnew_plane_in_state(old_state, plane, old_plane_state, new_plane_state, i) {
        funcs = plane->helper_private;
        disabling = drm_atomic_plane_disabling(old_plane_state, new_plane_state);

        /* 跳过 inactive CRTC 相关的 planes */
        if (active_only) {
            if (!disabling && !plane_crtc_active(new_plane_state)) continue;
            if (disabling && !plane_crtc_active(old_plane_state)) continue;
        }

        /* 禁用 plane（如果支持 atomic_disable） */
        if (disabling && funcs->atomic_disable) {
            crtc_state = old_plane_state->crtc->state;
            if (drm_atomic_crtc_needs_modeset(crtc_state) && no_disable)
                continue;   /* modeset 时跳过 disable */
            funcs->atomic_disable(plane, old_state);
        }
        /* 更新 plane */
        else if (new_plane_state->crtc || disabling) {
            funcs->atomic_update(plane, old_state);
        }
    }

    /* Phase 3: CRTC atomic_flush */
    for_each_oldnew_crtc_in_state(old_state, crtc, old_crtc_state, new_crtc_state, i) {
        funcs = crtc->helper_private;
        if (funcs && funcs->atomic_flush)
            funcs->atomic_flush(crtc, old_state);
    }
}
```

---

## 7. Modeset Enable/Disable

### 7.1 `drm_atomic_helper_commit_modeset_disables()`

```c
void drm_atomic_helper_commit_modeset_disables(struct drm_device *dev,
                                               struct drm_atomic_state *old_state)
{
    disable_outputs(dev, old_state);
    /*   → connector dpms off
     *   → encoder disable
     *   → bridge disable
     *   → crtc disable */

    drm_atomic_helper_update_legacy_modeset_state(dev, old_state);
    drm_atomic_helper_calc_timestamping_constants(old_state);

    crtc_set_mode(dev, old_state);
    /*   → 对每个需要 modeset 的 CRTC 设置新时序 */
}
```

### 7.2 `drm_atomic_helper_commit_modeset_enables()`

```c
void drm_atomic_helper_commit_modeset_enables(struct drm_device *dev,
                                              struct drm_atomic_state *old_state)
{
    /* 启用 CRTC */
    for_each_oldnew_crtc_in_state(old_state, crtc, old_crtc_state, new_crtc_state, i) {
        if (!drm_atomic_crtc_needs_modeset(new_crtc_state)) continue;
        if (!new_crtc_state->active) continue;

        funcs = crtc->helper_private;
        if (new_crtc_state->enable) {
            if (funcs->atomic_enable)
                funcs->atomic_enable(crtc, old_state);
        }
    }

    /* 启用 Encoder + Bridge */
    for_each_new_connector_in_state(old_state, connector, new_conn_state, i) {
        if (!new_conn_state->best_encoder) continue;
        if (!new_conn_state->crtc->state->active) continue;

        encoder = new_conn_state->best_encoder;
        bridge = drm_bridge_chain_get_first_bridge(encoder);

        drm_atomic_bridge_chain_pre_enable(bridge, old_state);
        if (funcs->atomic_enable)
            funcs->atomic_enable(encoder, old_state);
        drm_atomic_bridge_chain_enable(bridge, old_state);
    }
}
```

---

## 8. Nonblocking Commit 机制

### 8.1 完成信号时序

```
┌─────────────────────────────────────────────────────────────────┐
│                    Nonblocking Commit Timeline                    │
├─────────────────────────────────────────────────────────────────┤
│                                                                   │
│  T0: drm_atomic_helper_commit() 返回                            │
│      ↓                                                            │
│  T1: Worker 开始: commit_tail()                                   │
│      ↓                                                            │
│  T2: wait_for_fences() 完成                                       │
│      ↓                                                            │
│  T3: commit_planes() → atomic_flush()                           │
│      ↓                                                            │
│  T4: drm_atomic_helper_commit_hw_done()                          │
│      → complete_all(&commit->hw_done)                           │
│      → 后续 commit 可以开始 (wait_for_dependencies 解除)          │
│      ↓                                                            │
│  T5: ISR: Frame Start → drm_crtc_handle_vblank()                  │
│      ↓                                                            │
│  T6: ISR: 发送 event → complete_all(&commit->flip_done)          │
│      ↓                                                            │
│  T7: cleanup_planes()                                             │
│      ↓                                                            │
│  T8: drm_atomic_helper_commit_cleanup_done()                     │
│      → complete_all(&commit->cleanup_done)                        │
│      → drm_atomic_state_put()                                    │
│                                                                   │
└─────────────────────────────────────────────────────────────────┘
```

### 8.2 Commit 依赖关系

```c
// drm_atomic_helper_setup_commit()
static int stall_checks(struct drm_crtc *crtc, bool nonblock)
{
    struct drm_crtc_commit *commit, *stall_commit = NULL;
    bool completed = true;
    int i;
    long ret = 0;

    spin_lock(&crtc->commit_lock);
    i = 0;

    /* 遍历 crtc->commit_list，找到需要等待的前序 commit */
    list_for_each_entry_reverse(commit, &crtc->commit_list, commit_entry) {
        if (i >= 2)   /* 最多检查前 2 个 commit */
            break;
        i++;

        /* 如果前序 commit 的 hw_done 已完成，跳过 */
        if (try_wait_for_completion(&commit->hw_done))
            continue;

        stall_commit = drm_crtc_commit_get(commit);
        completed = false;
        break;
    }
    spin_unlock(&crtc->commit_lock);

    if (!completed) {
        if (nonblock) {
            ret = -EBUSY;   /* nonblock 模式直接返回 busy */
        } else {
            /* 阻塞等待前序 commit 的 hw_done */
            ret = wait_for_completion_interruptible(&stall_commit->hw_done);
        }
    }

    if (stall_commit)
        drm_crtc_commit_put(stall_commit);

    return ret;
}
```

**关键约束：** 同一个 CRTC 上的 commit 必须串行执行，后一个 commit 必须等待前一个 commit 的 `hw_done`。

---

## 9. Async Commit（异步更新）

### 9.1 使用场景

Async commit 用于**光标更新**等需要低延迟的场景，不等待 vblank，直接修改硬件：

```c
int drm_atomic_helper_async_check(struct drm_device *dev,
                                   struct drm_atomic_state *state)
{
    struct drm_plane *plane = NULL;
    int n_planes = 0;

    /* 不能涉及 modeset */
    for_each_new_crtc_in_state(state, crtc, crtc_state, i) {
        if (drm_atomic_crtc_needs_modeset(crtc_state))
            return -EINVAL;
    }

    /* 只能更新单个 plane */
    for_each_oldnew_plane_in_state(state, plane, old, new, i)
        n_planes++;
    if (n_planes != 1) return -EINVAL;

    /* 不能切换 CRTC */
    if (!new_plane_state->crtc ||
        old_plane_state->crtc != new_plane_state->crtc)
        return -EINVAL;

    /* 驱动必须支持 atomic_async_update */
    funcs = plane->helper_private;
    if (!funcs->atomic_async_update)
        return -EINVAL;

    /* 不能有 fence */
    if (new_plane_state->fence)
        return -EINVAL;

    /* 不能有正在进行的 commit */
    if (old_plane_state->commit &&
        !try_wait_for_completion(&old_plane_state->commit->hw_done))
        return -EBUSY;

    return funcs->atomic_async_check(plane, state);
}
```

### 9.2 Async Commit 执行

```c
void drm_atomic_helper_async_commit(struct drm_device *dev,
                                      struct drm_atomic_state *state)
{
    for_each_new_plane_in_state(state, plane, plane_state, i) {
        funcs = plane->helper_private;
        funcs->atomic_async_update(plane, state);

        /* atomic_async_update 必须原地修改 plane->state */
        WARN_ON(plane->state->fb != new_fb);
        WARN_ON(plane_state->fb != old_fb);   /* fb 已交换 */
    }
}
```

**VOP 中的 async_update 实现：**

```c
static void vop_plane_atomic_async_update(struct drm_plane *plane,
                                          struct drm_atomic_state *state)
{
    struct drm_plane_state *new_state = drm_atomic_get_new_plane_state(state, plane);
    struct vop *vop = to_vop(plane->state->crtc);
    struct drm_framebuffer *old_fb = plane->state->fb;

    /* 直接修改当前 state（不交换） */
    plane->state->crtc_x = new_state->crtc_x;
    plane->state->crtc_y = new_state->crtc_y;

    /* ... 更新其他属性 ... */

    swap(plane->state->fb, new_state->fb);   /* 交换 fb 指针 */

    /* 直接写寄存器，不等待 vblank */
    spin_lock(&vop->reg_lock);
    VOP_WIN_SET(vop, win, yrgb_mst, dma_addr);
    vop_cfg_done(vop);
    spin_unlock(&vop->reg_lock);
}
```

---

## 10. State 交换 — `drm_atomic_helper_swap_state()`

```c
int drm_atomic_helper_swap_state(struct drm_atomic_state *state,
                                  bool stall)
{
    /* 对每个 object:
     * 1. 保存 old state 到 state->obj[i].old_state
     * 2. 将 new state 设为 object->state
     * 3. 递增 object state 序列号
     */

    for_each_oldnew_crtc_in_state(state, crtc, old_crtc_state, new_crtc_state, i) {
        state->crtcs[i].old_state = crtc->state;   /* 保存旧状态 */
        crtc->state = new_crtc_state;              /* 设为当前状态 */
    }

    for_each_oldnew_plane_in_state(state, plane, old_plane_state, new_plane_state, i) {
        state->planes[i].old_state = plane->state;
        plane->state = new_plane_state;
    }

    for_each_oldnew_connector_in_state(state, connector, old_conn_state, new_conn_state, i) {
        state->connectors[i].old_state = connector->state;
        connector->state = new_conn_state;
    }

    /* ... encoder 等 ... */
}
```

**关键点：**
- `swap_state` 后，object->state 指向 new state，旧 state 被 atomic_state 持有
- 所有在 `commit_tail` 中访问的 "current state" 实际上是 new state（因为已 swap）
- 要访问 old state，必须通过 `drm_atomic_get_old_*_state(state, obj)`

---

## 11. RK3588 VOP 中的 Atomic 路径

```
userspace: drmModeAtomicCommit()
  └── drm_atomic_commit(state)
        └── drm_atomic_helper_commit(dev, state, nonblock)
              ├── drm_atomic_helper_setup_commit()
              ├── drm_atomic_helper_prepare_planes()
              │     └── prepare_fb() [if exists]
              ├── drm_atomic_helper_swap_state()
              └── commit_tail(state) [or queue_work]
                    ├── wait_for_fences()
                    ├── wait_for_dependencies()
                    └── drm_atomic_helper_commit_tail_rpm(old_state)
                          │   /* Rockchip 使用 rpm 版本 */
                          ├── drm_atomic_helper_commit_modeset_disables()
                          │     └── vop_crtc_atomic_disable()
                          ├── drm_atomic_helper_commit_modeset_enables()
                          │     └── vop_crtc_atomic_enable()
                          │         └── vop_enable()
                          │             └── pm_runtime_get_sync()
                          │             └── clk_enable(dclk)
                          │             └── 配置时序寄存器
                          │             └── VOP_REG_SET(standby, 0)
                          ├── drm_atomic_helper_commit_planes()
                          │     ├── atomic_begin() → vop_crtc_atomic_begin()
                          │     │     └── gamma update
                          │     ├── atomic_update() → vop_plane_atomic_update()
                          │     │     └── 配置窗口寄存器 (format, addr, size)
                          │     └── atomic_flush() → vop_crtc_atomic_flush()
                          │         └── VOP_AFBC_SET(enable, afbc)
                          │         └── vop_cfg_done()  ← 触发硬件更新
                          ├── drm_atomic_helper_commit_hw_done()
                          ├── wait_for_vblanks() / wait_for_flip_done()
                          │     └── ISR: vop_isr() → FS_INTR
                          │         └── drm_crtc_handle_vblank()
                          │         └── send_vblank_event()
                          └── cleanup_planes()
```

---

## 12. 关键调用链速查

| 操作 | 入口函数 | 文件 |
|------|---------|------|
| 分配 atomic state | `drm_atomic_state_alloc()` | `drm_atomic.c` |
| 初始化 atomic state | `drm_atomic_state_init()` | `drm_atomic.c` |
| 纯 check | `drm_atomic_check_only()` | `drm_atomic.c` |
| 同步 commit | `drm_atomic_commit()` | `drm_atomic.c` |
| 非阻塞 commit | `drm_atomic_nonblocking_commit()` | `drm_atomic.c` |
| Helper commit | `drm_atomic_helper_commit()` | `drm_atomic_helper.c` |
| 设置 commit 追踪 | `drm_atomic_helper_setup_commit()` | `drm_atomic_helper.c` |
| 等待 fence | `drm_atomic_helper_wait_for_fences()` | `drm_atomic_helper.c` |
| 交换状态 | `drm_atomic_helper_swap_state()` | `drm_atomic_helper.c` |
| Commit tail | `commit_tail()` | `drm_atomic_helper.c` |
| 默认 tail | `drm_atomic_helper_commit_tail()` | `drm_atomic_helper.c` |
| RPM tail | `drm_atomic_helper_commit_tail_rpm()` | `drm_atomic_helper.c` |
| 禁用输出 | `drm_atomic_helper_commit_modeset_disables()` | `drm_atomic_helper.c` |
| 启用输出 | `drm_atomic_helper_commit_modeset_enables()` | `drm_atomic_helper.c` |
| 提交 planes | `drm_atomic_helper_commit_planes()` | `drm_atomic_helper.c` |
| HW done | `drm_atomic_helper_commit_hw_done()` | `drm_atomic_helper.c` |
| Cleanup done | `drm_atomic_helper_commit_cleanup_done()` | `drm_atomic_helper.c` |
| 等待 vblank | `drm_atomic_helper_wait_for_vblanks()` | `drm_atomic_helper.c` |
| 等待 flip | `drm_atomic_helper_wait_for_flip_done()` | `drm_atomic_helper.c` |
| Async check | `drm_atomic_helper_async_check()` | `drm_atomic_helper.c` |
| Async commit | `drm_atomic_helper_async_commit()` | `drm_atomic_helper.c` |

---

*Part 4 完成。接下来 Part 5 将汇总所有发现，绘制完整调用链。*

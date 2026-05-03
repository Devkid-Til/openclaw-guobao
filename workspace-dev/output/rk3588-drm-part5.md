# Part 5: 架构总结 + 关键调用链整理

> 汇总: Part 1~4 所有发现  
> 分析平台: RK3588 (Linux 内核源码)

---

## 1. 整体架构图

```
┌─────────────────────────────────────────────────────────────────────────────────┐
│                              Userspace                                           │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐        │
│  │  drmModeSetCrtc  │  │drmModeAtomicCommit│  │ drmModePageFlip │  │ drmModeCursorSet│        │
│  │   (Legacy)     │  │   (Atomic)     │  │   (Legacy)     │  │  (Legacy)    │        │
│  └──────┬───────┘  └──────┬───────┘  └──────┬───────┘  └──────┬───────┘        │
│         │                │                │                │                  │
│         └────────────────┴────────────────┴────────────────┘                  │
│                              │                                                   │
│                    ┌─────────▼─────────┐                                         │
│                    │   libdrm / Mesa   │                                         │
│                    └─────────┬─────────┘                                         │
│                              │  ioctl()                                            │
└──────────────────────────────┼──────────────────────────────────────────────────┘
                               │
┌──────────────────────────────┼──────────────────────────────────────────────────┐
│                              ▼                                                   │
│                         DRM Core (drivers/gpu/drm/)                              │
│  ┌──────────────────────────────────────────────────────────────────────────┐   │
│  │                    drm_ioctl() / drm_mode_atomic_ioctl()                  │   │
│  │                         │                                              │   │
│  │    ┌────────────────────┼────────────────────┐                          │   │
│  │    ▼                    ▼                    ▼                          │   │
│  │ drm_atomic_commit()  drm_atomic_check_only()  drm_atomic_state_alloc() │   │
│  │    │                    │                    │                          │   │
│  │    ▼                    ▼                    ▼                          │   │
│  │ ┌──────────────────────────────────────────────────────────────────┐   │   │
│  │ │              drm_atomic_helper_commit(dev, state, nonblock)       │   │   │
│  │ │  ┌─────────────┐  ┌─────────────┐  ┌─────────────────────────┐   │   │   │
│  │ │  │setup_commit │  │swap_state   │  │      commit_tail()       │   │   │   │
│  │ │  │prepare_planes│  │             │  │  ┌─────────────────────┐ │   │   │   │
│  │ │  │wait_fences  │  │             │  │  │modeset_disables()   │ │   │   │   │
│  │ │  └─────────────┘  └─────────────┘  │  │commit_planes()      │ │   │   │   │
│  │ │                                    │  │  ├─atomic_begin()    │ │   │   │   │
│  │ │                                    │  │  ├─atomic_update()   │ │   │   │   │
│  │ │                                    │  │  ├─atomic_flush()    │ │   │   │   │
│  │ │                                    │  │modeset_enables()    │ │   │   │   │
│  │ │                                    │  │hw_done              │ │   │   │   │
│  │ │                                    │  │wait_vblank          │ │   │   │   │
│  │ │                                    │  │cleanup_planes       │ │   │   │   │
│  │ │                                    │  └─────────────────────┘ │   │   │   │
│  │ └──────────────────────────────────────────────────────────────────┘   │   │
│  └──────────────────────────────────────────────────────────────────────────┘   │
│                                    │                                              │
│                                    ▼                                              │
│                         Rockchip DRM Driver                                       │
│  ┌──────────────────────────────────────────────────────────────────────────┐   │
│  │                     rockchip_drm_bind() (Component Master)               │   │
│  │  ┌────────────┐  ┌────────────┐  ┌────────────┐  ┌────────────┐          │   │
│  │  │ VOP/HDMI/  │  │ VOP/HDMI/  │  │ VOP/HDMI/  │  │ VOP/HDMI/  │          │   │
│  │  │   DSI/DP   │  │   DSI/DP   │  │   DSI/DP   │  │   DSI/DP   │          │   │
│  │  │  .bind()   │  │  .bind()   │  │  .bind()   │  │  .bind()   │          │   │
│  │  └─────┬──────┘  └─────┬──────┘  └─────┬──────┘  └─────┬──────┘          │   │
│  │        └────────────────┴────────────────┴────────────────┘               │   │
│  │                              │                                            │   │
│  │                              ▼                                            │   │
│  │                    vop_bind() / vop2_bind()                                 │   │
│  │  ┌────────────────────────────────────────────────────────────────────┐    │   │
│  │  │  vop_create_crtc()                                                  │    │   │
│  │  │   ├─ drm_crtc_init_with_planes()                                    │    │   │
│  │  │   ├─ drm_universal_plane_init()  [primary]                        │    │   │
│  │  │   ├─ drm_universal_plane_init()  [cursor]                         │    │   │
│  │  │   └─ drm_universal_plane_init()  [overlay x N]                    │    │   │
│  │  │  devm_ioremap_resource()  [regs]                                   │    │   │
│  │  │  devm_request_irq()       [vop_isr]                                │    │   │
│  │  │  pm_runtime_enable()                                               │    │   │
│  │  └────────────────────────────────────────────────────────────────────┘    │   │
│  └──────────────────────────────────────────────────────────────────────────┘   │
│                                    │                                              │
│                                    ▼                                              │
│                              Hardware Layer                                       │
│  ┌──────────────────────────────────────────────────────────────────────────┐   │
│  │                              VOP2 (RK3588)                               │   │
│  │  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐               │   │
│  │  │  Cluster0│  │  Cluster1│  │  Cluster2│  │  Cluster3│               │   │
│  │  │  (CRTC0) │  │  (CRTC1) │  │  (CRTC2) │  │  (CRTC3) │               │   │
│  │  │ Primary  │  │ Primary  │  │ Primary  │  │ Primary  │               │   │
│  │  │ Overlay  │  │ Overlay  │  │ Overlay  │  │ Overlay  │               │   │
│  │  │ Cursor   │  │ Cursor   │  │ Cursor   │  │ Cursor   │               │   │
│  │  └────┬─────┘  └────┬─────┘  └────┬─────┘  └────┬─────┘               │   │
│  │       └─────────────┴─────────────┴─────────────┘                       │   │
│  │                              │                                            │   │
│  │                              ▼                                            │   │
│  │  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐               │   │
│  │  │  HDMI0   │  │  HDMI1   │  │ MIPI-DSI0│  │ DisplayPort│             │   │
│  │  │   TX     │  │   TX     │  │   TX     │  │   TX       │             │   │
│  │  └──────────┘  └──────────┘  └──────────┘  └──────────┘               │   │
│  └──────────────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────────────┘
```

---

## 2. 完整初始化调用链

### 2.1 系统启动路径

```
start_kernel()
  └── do_initcalls()
        └── rockchip_drm_init()                    [rockchip_drm_drv.c]
              ├── platform_register_drivers(rockchip_sub_drivers)
              │     ├── vop2_platform_driver.probe() → vop2_probe()
              │     ├── dw_hdmi_rockchip_pltfm_driver.probe()
              │     ├── dw_mipi_dsi_rockchip_driver.probe()
              │     └── ...
              │
              └── platform_driver_register(rockchip_drm_platform_driver)
                    └── rockchip_drm_platform_probe()
                          ├── rockchip_drm_platform_of_probe()    // 检查 "ports"
                          ├── rockchip_drm_match_add()           // 收集所有子组件
                          └── component_master_add_with_match()
                                └── 等待所有 component 就绪...
                                      └── rockchip_drm_ops.bind()
                                            └── rockchip_drm_bind()
```

### 2.2 Component Master Bind 详解

```
rockchip_drm_bind(struct device *dev)
  ├── drm_aperture_remove_framebuffers(false, &rockchip_drm_driver)
  ├── drm_dev_alloc(&rockchip_drm_driver, dev)
  │     ├── drm_dev_init(dev, driver, parent)
  │     │     ├── kref_init(&dev->ref)
  │     │     ├── init managed resources
  │     │     ├── drm_minor_alloc(PRIMARY + RENDER)
  │     │     └── drm_gem_init()
  │     └── drmm_add_final_kfree()
  │
  ├── devm_kzalloc(rockchip_drm_private)
  │     └── dev_private = private
  │
  ├── drmm_mode_config_init(drm_dev)
  │     └── init mode_config (max width/height, helper funcs)
  │
  ├── rockchip_drm_mode_config_init(drm_dev)
  │     └── config->max_width = 8192; config->max_height = 8192
  │
  ├── component_bind_all(dev, drm_dev)     ← 逐个绑定子组件
  │     ├── vop2_bind()                   [rockchip_drm_vop2.c]
  │     │     ├── vop2_win_init()
  │     │     ├── devm_ioremap_resource()  [VOP2 寄存器]
  │     │     ├── vop2_create_crtc()
  │     │     │     ├── drm_universal_plane_init() [Primary]
  │     │     │     ├── drm_universal_plane_init() [Cursor]
  │     │     │     ├── drm_crtc_init_with_planes() [CRTC]
  │     │     │     └── drm_universal_plane_init() [Overlay x N]
  │     │     ├── devm_request_irq(vop2_isr)
  │     │     └── pm_runtime_enable()
  │     │
  │     ├── dw_hdmi_rockchip_bind()
  │     │     ├── drm_encoder_init()
  │     │     ├── drm_connector_init()
  │     │     └── dw_hdmi_bind()
  │     │
  │     ├── dw_mipi_dsi_rockchip_bind()
  │     │     ├── drm_encoder_init()
  │     │     ├── drm_connector_init()
  │     │     └── mipi_dsi_host_register()
  │     │
  │     └── ...
  │
  ├── rockchip_drm_init_iommu(drm_dev)
  │     ├── iommu_domain_alloc()
  │     └── drm_mm_init(&private->mm)
  │
  ├── drm_vblank_init(drm_dev, num_crtc)
  │     └── 为每个 CRTC 初始化 vblank 追踪
  │
  ├── drm_mode_config_reset(drm_dev)
  │     └── 对每个 object 调用 reset()，初始化 state
  │
  ├── drm_kms_helper_poll_init(drm_dev)
  │     └── 启动 HPD 轮询工作队列
  │
  ├── drm_dev_register(drm_dev)
  │     ├── drm_minor_register(PRIMARY)
  │     ├── drm_minor_register(RENDER)
  │     └── drm_modeset_register_all()
  │           ├── drm_crtc_register_all()
  │           ├── drm_plane_register_all()
  │           ├── drm_connector_register_all()
  │           └── drm_encoder_register_all()
  │
  └── drm_fbdev_generic_setup(drm_dev, 0)
        └── 创建 fbdev 模拟 framebuffer
```

---

## 3. Atomic Commit 完整调用链

### 3.1 用户态请求 → 硬件生效

```
userspace: drmModeAtomicCommit(fd, req, flags, user_data)
  │
  └── DRM_IOCTL_MODE_ATOMIC
        └── drm_mode_atomic_ioctl()
              ├── 解析 flags (NONBLOCK, TEST_ONLY, PAGE_FLIP_EVENT)
              ├── 从 req 中提取 property blob (MODE_ID)
              ├── 为每个 object ID 设置 property 值到 state
              │     ├── drm_atomic_set_crtc_for_plane()
              │     ├── drm_atomic_set_fb_for_plane()
              │     ├── drm_atomic_set_crtc_for_connector()
              │     └── drm_atomic_connector_set_property()
              │
              ├── [if TEST_ONLY]
              │     └── drm_atomic_check_only(state)
              │     └── return result
              │
              ├── [if !NONBLOCK]
              │     └── drm_atomic_commit(state)
              │           └── drm_atomic_helper_commit(dev, state, false)
              │                 └── commit_tail(state)  [当前线程]
              │
              └── [if NONBLOCK]
                    └── drm_atomic_nonblocking_commit(state)
                          └── drm_atomic_helper_commit(dev, state, true)
                                └── queue_work(system_unbound_wq, commit_work)
```

### 3.2 Commit Tail 内部详细流程

```
commit_tail(struct drm_atomic_state *old_state)
  │
  ├── drm_atomic_helper_wait_for_fences(dev, old_state, false)
  │     └── 对每个 plane state 中的 fence:
  │           └── dma_fence_wait(fence, false)
  │
  ├── drm_atomic_helper_wait_for_dependencies(old_state)
  │     └── 对每个 CRTC 上的 commit:
  │           └── wait_for_completion(&prev_commit->hw_done)
  │
  └── drm_atomic_helper_commit_tail(old_state)   [或 driver 自定义]
        │
        ├── Phase 1: drm_atomic_helper_commit_modeset_disables()
        │     ├── disable_outputs()
        │     │     ├── connector->funcs->dpms(DPMS_OFF)
        │     │     ├── encoder_helper->disable()
        │     │     ├── drm_bridge_chain_disable()
        │     │     └── crtc_helper->atomic_disable()
        │     │           └── vop_crtc_atomic_disable()
        │     │                 ├── drm_crtc_vblank_off()
        │     │                 ├── VOP_REG_SET(standby, 1)
        │     │                 ├── wait_for_completion(dsp_hold_completion)
        │     │                 ├── rockchip_drm_dma_detach_device()
        │     │                 └── clk_disable(dclk)
        │     │
        │     ├── drm_atomic_helper_update_legacy_modeset_state()
        │     └── drm_atomic_helper_calc_timestamping_constants()
        │
        ├── Phase 2: drm_atomic_helper_commit_planes()
        │     ├── [每个 affected CRTC]
        │     │     └── crtc_helper->atomic_begin()
        │     │           └── vop_crtc_atomic_begin()
        │     │                 └── [if color_mgmt_changed] vop_crtc_gamma_set()
        │     │
        │     ├── [每个 changed Plane]
        │     │     └── plane_helper->atomic_update()
        │     │           └── vop_plane_atomic_update()
        │     │                 ├── 计算 act_info, dsp_info, dsp_st
        │     │                 ├── 计算 dma_addr (GEM obj + offset)
        │     │                 ├── [if AFBC] VOP_AFBC_SET()
        │     │                 ├── VOP_WIN_SET(format, yrgb_mst, ...)
        │     │                 ├── [if YUV] VOP_WIN_SET(uv_mst, y2r_en)
        │     │                 ├── [if scale] scl_vop_cal_scl_fac()
        │     │                 └── VOP_WIN_SET(enable, 1)
        │     │
        │     └── [每个 affected CRTC]
        │           └── crtc_helper->atomic_flush()
        │                 └── vop_crtc_atomic_flush()
        │                       ├── VOP_AFBC_SET(enable, enable_afbc)
        │                       └── vop_cfg_done()    ←★ 硬件生效点
        │
        ├── Phase 3: drm_atomic_helper_commit_modeset_enables()
        │     ├── [每个需要 enable 的 CRTC]
        │     │     └── crtc_helper->atomic_enable()
        │     │           └── vop_crtc_atomic_enable()
        │     │                 ├── vop_enable()
        │     │                 │     ├── pm_runtime_get_sync()
        │     │                 │     ├── clk_enable(dclk)
        │     │                 │     ├── rockchip_drm_dma_attach_device()
        │     │                 │     ├── restore regsbak
        │     │                 │     ├── disable all windows
        │     │                 │     └── VOP_REG_SET(standby, 0)
        │     │                 │
        │     │                 ├── [switch output_type]
        │     │                 │     ├── HDMI: VOP_REG_SET(hdmi_en, 1)
        │     │                 │     ├── MIPI-DSI: VOP_REG_SET(mipi_en, 1)
        │     │                 │     ├── DP: VOP_REG_SET(dp_en, 1)
        │     │                 │     └── LVDS: VOP_REG_SET(rgb_en, 1)
        │     │                 │
        │     │                 ├── VOP_REG_SET(htotal_pw, ...)
        │     │                 ├── VOP_REG_SET(hact_st_end, ...)
        │     │                 ├── VOP_REG_SET(vtotal_pw, ...)
        │     │                 ├── VOP_REG_SET(vact_st_end, ...)
        │     │                 ├── clk_set_rate(dclk, clock * 1000)
        │     │                 └── VOP_REG_SET(standby, 0)
        │     │
        │     └── [每个需要 enable 的 Connector]
        │           ├── drm_atomic_bridge_chain_pre_enable()
        │           ├── encoder_helper->atomic_enable()
        │           └── drm_atomic_bridge_chain_enable()
        │
        ├── Phase 4: drm_atomic_helper_commit_hw_done()
        │     └── complete_all(&commit->hw_done)
        │
        ├── Phase 5: drm_atomic_helper_wait_for_vblanks()
        │     └── [每个 active CRTC]
        │           ├── drm_crtc_vblank_get()
        │           ├── wait_event_timeout(vblank[i].queue)
        │           │     ← 由 vop_isr() 的 FS_INTR 唤醒
        │           └── drm_crtc_vblank_put()
        │
        └── Phase 6: drm_atomic_helper_cleanup_planes()
              └── [每个 changed plane]
                    └── plane_helper->cleanup_fb()
                          └── drm_gem_fb_release(to_drm_gem_fb(fb))
```

### 3.3 Vblank ISR 路径

```
vop_isr(int irq, void *data)
  │
  ├── [FS_INTR] Frame Start
  │     ├── drm_crtc_handle_vblank(&vop->crtc)
  │     │     └── update vblank count + timestamp
  │     │     └── wake_up(&dev->vblank[pipe].queue)
  │     │
  │     ├── [if vop->event]
  │     │     ├── drm_crtc_send_vblank_event(crtc, vop->event)
  │     │     │     └── send event to userspace
  │     │     ├── vop->event = NULL
  │     │     └── drm_crtc_vblank_put(crtc)
  │     │
  │     └── [if VOP_PENDING_FB_UNREF]
  │           └── drm_flip_work_commit(&vop->fb_unref_work)
  │                 └── vop_fb_unref_worker()
  │                       └── drm_framebuffer_put(fb)
  │
  ├── [DSP_HOLD_VALID_INTR]
  │     └── complete_all(&vop->dsp_hold_completion)
  │
  ├── [LINE_FLAG_INTR]
  │     └── complete_all(&vop->line_flag_completion)
  │
  └── VOP_INTR_SET(clear, handled_intrs)
```

---

## 4. 关键技术洞察

### 4.1 设计模式总结

| 模式 | 应用场景 | 源码体现 |
|------|---------|---------|
| **Component Helper** | 多模块显示管线初始化 | `rockchip_drm_drv.c` |
| **Atomic State** | 显示状态原子更新 | `drm_atomic.c` |
| **State Subclassing** | 驱动扩展 CRTC/Plane state | `rockchip_crtc_state` |
| **Managed Resources (drmm)** | 自动资源释放 | `drmm_*` API |
| **Write-Mask Register** | RK 硬件寄存器访问 | `vop_reg_set()` |
| **Shadow Register** | 缓存寄存器值 | `regsbak[]` |
| **Commit Ordering** | Nonblocking 串行化 | `commit_list` + `hw_done` |
| **Flip Work** | 延迟释放 framebuffer | `drm_flip_work` |

### 4.2 RK3588 特有设计要点

1. **VOP2 多 Cluster 架构**
   - RK3588 的 VOP2 有 3~4 个独立 Cluster，每个对应一个 CRTC
   - 每个 Cluster 有独立的 scaler、blender 和输出接口
   - 支持 3 路独立显示输出（如 HDMI + DP + DSI 同时工作）

2. **AFBC 压缩支持**
   - `ROCKCHIP_AFBC_MOD` = `ARM_AFBC(BLOCK_SIZE_16x16 | SPARSE | YTR)`
   - VOP 支持单窗口 AFBC，通过 `VOP_AFBC_SET()` 配置
   - 限制：AFBC 不支持偏移、旋转、多窗口同时启用

3. **IOMMU 共享映射**
   - 所有显示组件共享同一 IOMMU domain
   - GEM buffer 的 dma_addr 可直接用于 VOP 的 `yrgb_mst` 寄存器
   - `rockchip_drm_dma_attach_device()` 在 VOP enable 时 attach

4. **Self-Refresh (PSR)**
   - 通过 `drm_self_refresh_helper` 实现面板自刷新省电
   - 进入 self-refresh 时仅禁用窗口，保持 CRTC 运行
   - 退出时恢复窗口使能

5. **YUV→RGB 转换**
   - BT.601 固定系数矩阵硬编码在内核中
   - 每个窗口可独立启用 Y2R 转换
   - YUV 格式有对齐约束（x 坐标必须为偶数）

### 4.3 性能关键路径

```
┌────────────────────────────────────────────────────────────────┐
│                     帧提交延迟分析                              │
├────────────────────────────────────────────────────────────────┤
│                                                                 │
│  1. Userspace 准备新帧 (GPU 渲染)                               │
│     └─→ dma_fence 信号化                                       │
│                                                                 │
│  2. drmModeAtomicCommit() [~0.1-0.5ms]                         │
│     ├─ check: ~0.05ms                                          │
│     ├─ swap_state: ~0.01ms                                     │
│     └─ queue_work (nonblock) 或 commit_tail (block)            │
│                                                                 │
│  3. Fence wait [可变，取决于 GPU 渲染完成时间]                    │
│     └─→ dma_fence_wait()                                       │
│                                                                 │
│  4. Commit tail [~0.1-0.3ms]                                    │
│     ├─ atomic_begin: ~0.01ms                                   │
│     ├─ atomic_update (per plane): ~0.02ms                      │
│     ├─ atomic_flush (vop_cfg_done): ~0.01ms                    │
│     └─ hw_done: immediate                                      │
│                                                                 │
│  5. 等待 vblank [0-16.7ms @ 60Hz]                               │
│     └─→ 硬件在下一帧开始时应用配置                                │
│                                                                 │
│  6. Flip done [ISR: ~0.01ms]                                   │
│     └─→ send_vblank_event() → userspace                         │
│                                                                 │
│  总延迟 (nonblock): ~0.2ms (CPU) + fence_wait + vblank_wait    │
│  总延迟 (block): 同上，但 commit() 返回时已完成                   │
│                                                                 │
└────────────────────────────────────────────────────────────────┘
```

### 4.4 调试要点

| 问题 | 调试方法 | 相关源码 |
|------|---------|---------|
| 黑屏 | `dmesg | grep -i vop` 检查 enable 错误 | `vop_enable()` |
| 画面撕裂 | 检查 async_update 误用 | `drm_atomic_helper_async_check()` |
| 闪烁 | 检查 fence 等待是否正确 | `drm_atomic_helper_wait_for_fences()` |
| 分辨率错误 | 检查 adjusted_mode vs mode | `vop_crtc_atomic_enable()` |
| 颜色异常 | 检查 Y2R/BPC/dither 配置 | `vop_plane_atomic_update()` |
| 卡顿 | 检查 vblank 超时 | `vop_isr()` |
| 内存泄漏 | 检查 fb_unref_work | `vop_fb_unref_worker()` |

---

## 5. 源码文件索引

| 文件 | 功能 | 关键行号 |
|------|------|---------|
| `drivers/gpu/drm/drm_drv.c` | DRM 核心初始化 | 1-1000 |
| `drivers/gpu/drm/drm_atomic.c` | Atomic 状态管理 | 1-1800 |
| `drivers/gpu/drm/drm_atomic_helper.c` | Atomic Helper | 1-3000 |
| `drivers/gpu/drm/drm_crtc.c` | CRTC 核心 | 1-1000 |
| `drivers/gpu/drm/drm_plane.c` | Plane 核心 | 1-1600 |
| `drivers/gpu/drm/drm_connector.c` | Connector 核心 | 1-2800 |
| `drivers/gpu/drm/drm_encoder.c` | Encoder 核心 | 1-200 |
| `drivers/gpu/drm/rockchip/rockchip_drm_drv.c` | Rockchip 顶层 | 1-400 |
| `drivers/gpu/drm/rockchip/rockchip_drm_vop.c` | VOP1 驱动 | 1-2300 |
| `drivers/gpu/drm/rockchip/rockchip_drm_vop2.c` | VOP2 驱动 (RK3588) | ~5000+ |
| `drivers/gpu/drm/rockchip/rockchip_drm_vop.h` | VOP 寄存器定义 | 1-400 |
| `include/drm/drm_device.h` | drm_device | 1-260 |
| `include/drm/drm_drv.h` | drm_driver | 1-320 |
| `include/drm/drm_crtc.h` | drm_crtc / state | 1-800 |
| `include/drm/drm_plane.h` | drm_plane / state | 1-400 |
| `include/drm/drm_connector.h` | drm_connector | 1-900 |
| `include/drm/drm_encoder.h` | drm_encoder | 1-200 |
| `include/drm/drm_atomic.h` | drm_atomic_state | 1-500 |

---

## 6. 产出文件清单

| 文件 | 内容 | 大小 |
|------|------|------|
| `rk3588-drm-part1.md` | DRM Core 数据结构 + 设备初始化 | ~14KB |
| `rk3588-drm-part2.md` | KMS 子系统 (CRTC/Plane/Connector/Encoder) | ~30KB |
| `rk3588-drm-part3.md` | RK3588 平台驱动层 (VOP + DT) | ~34KB |
| `rk3588-drm-part4.md` | Atomic Commit 流程 | ~26KB |
| `rk3588-drm-part5.md` | 架构总结 + 调用链 | 本文档 |

---

*RK3588 DRM 子系统架构源码研究全部完成。*

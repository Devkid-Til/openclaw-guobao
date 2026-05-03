# Part 1: DRM Core 核心数据结构 + 设备初始化

> 源码范围: `drivers/gpu/drm/drm_drv.c`, `include/drm/drm_device.h`, `include/drm/drm_drv.h`
> 分析平台: RK3588 (Linux 内核源码)
> 分析时间: 2026-05-03

---

## 1. 核心数据结构

### 1.1 `struct drm_device` — DRM 设备实例

定义于 `include/drm/drm_device.h`，代表一块完整的显卡/显示控制器，可能包含多个 head（CRTC）。

```c
struct drm_device {
    int if_version;                     /* 最高接口版本 */
    struct kref ref;                   /* 对象引用计数 */
    struct device *dev;                /* 底层 bus device */
    
    /* Managed resources 生命周期管理 */
    struct {
        struct list_head resources;
        void *final_kfree;
        spinlock_t lock;
    } managed;
    
    const struct drm_driver *driver;   /* 关联的驱动 */
    void *dev_private;                  /* [DEPRECATED] 驱动私有数据 */
    
    struct drm_minor *primary;          /* Primary 节点 (/dev/dri/cardN) */
    struct drm_minor *render;         /* Render 节点 (/dev/dri/renderD<N>) */
    bool registered;                  /* 是否已注册 */
    struct drm_master *master;        /* 当前 master (受 master_mutex 保护) */
    
    u32 driver_features;              /* 每设备特性掩码（可覆盖 driver 级别） */
    bool unplugged;                   /* 热插拔移除标志 */
    struct inode *anon_inode;        /* 私有地址空间的 inode */
    char *unique;                     /* 设备唯一名 */
    
    /* 锁 */
    struct mutex struct_mutex;        /* [LEGACY] 通用锁 */
    struct mutex master_mutex;        /* master 相关锁 */
    struct mutex filelist_mutex;
    struct mutex clientlist_mutex;
    
    atomic_t open_count;             /* 打开引用计数 */
    struct list_head filelist;        /* 用户态客户端列表 */
    struct list_head filelist_internal; /* 内核客户端 */
    struct list_head clientlist;     /* in-kernel clients */
    
    /* Vblank */
    bool vblank_disable_immediate;
    struct drm_vblank_crtc *vblank;  /* 每 CRTC 一个 */
    spinlock_t vblank_time_lock;
    spinlock_t vbl_lock;
    u32 max_vblank_count;
    struct list_head vblank_event_list;
    spinlock_t event_lock;
    
    unsigned int num_crtcs;          /* CRTC 数量 */
    struct drm_mode_config mode_config; /* KMS 模式配置 */
    
    /* GEM */
    struct mutex object_name_lock;
    struct idr object_name_idr;
    struct drm_vma_offset_manager *vma_offset_manager;
    struct drm_vram_mm *vram_mm;
    
    enum switch_power_state switch_power_state;
    struct drm_fb_helper *fb_helper; /* fbdev 模拟 */
    
    /* LEGACY 字段（新驱动不应使用）... */
};
```

**关键设计要点：**
- `managed` 子系统：通过 `drmm_*` 系列函数实现资源自动释放，替代旧式的 `dev_private` + 手动清理
- `primary` / `render`：分离显示控制（modeset）和渲染（GPU compute/GLES）的访问路径
- `driver_features` 允许同一驱动在不同设备实例上禁用某些特性
- 引用计数 `kref` + `drm_dev_get/put` 管理生命周期

---

### 1.2 `struct drm_driver` — DRM 驱动模板

定义于 `include/drm/drm_drv.h`，代表一类卡的公共代码。一个 `drm_driver` 可以服务多个 `drm_device` 实例。

```c
struct drm_driver {
    /* [DEPRECATED] 向后兼容的加载/卸载回调 */
    int (*load)(struct drm_device *, unsigned long flags);
    void (*unload)(struct drm_device *);
    void (*release)(struct drm_device *);
    
    /* 文件操作回调 */
    int (*open)(struct drm_device *, struct drm_file *);
    void (*postclose)(struct drm_device *, struct drm_file *);
    void (*lastclose)(struct drm_device *);
    
    /* master 切换回调（主要为 vmwgfx 使用） */
    void (*master_set)(...);
    void (*master_drop)(...);
    
    /* debugfs */
    void (*debugfs_init)(struct drm_minor *minor);
    
    /* GEM / PRIME */
    struct drm_gem_object *(*gem_create_object)(...);
    int (*prime_handle_to_fd)(...);
    int (*prime_fd_to_handle)(...);
    struct drm_gem_object *(*gem_prime_import)(...);
    struct drm_gem_object *(*gem_prime_import_sg_table)(...);
    int (*gem_prime_mmap)(...);
    
    /* Dumb Buffer */
    int (*dumb_create)(struct drm_file *, struct drm_device *,
                       struct drm_mode_create_dumb *args);
    int (*dumb_map_offset)(...);
    int (*dumb_destroy)(...);
    
    int major, minor, patchlevel;
    char *name, *desc, *date;
    
    u32 driver_features;            /* 特性标志 */
    const struct drm_ioctl_desc *ioctls; /* 驱动私有 ioctl */
    int num_ioctls;
    const struct file_operations *fops; /* 设备节点文件操作 */
    
    /* LEGACY 字段... */
};
```

**Feature Flags (`enum drm_driver_feature`)：**

| Flag | 含义 | RK3588 是否相关 |
|------|------|----------------|
| `DRIVER_GEM` | 使用 GEM 内存管理 | ✅ 必须 |
| `DRIVER_MODESET` | 支持 KMS 模式设置 | ✅ 必须 |
| `DRIVER_RENDER` | 支持独立 render 节点 | ✅ 通常设置 |
| `DRIVER_ATOMIC` | 支持完整 atomic userspace API | ✅ RK3588 支持 |
| `DRIVER_SYNCOBJ` | 显式同步 (syncobj) | 可选 |
| `DRIVER_SYNCOBJ_TIMELINE` | Timeline syncobj | 可选 |

---

## 2. 设备初始化与注册流程

### 2.1 标准初始化调用链

```
driver_probe()
  └── devm_drm_dev_alloc(parent, driver, type, member)
        └── kzalloc(container)
        └── devm_drm_dev_init(parent, drm, driver)
              └── drm_dev_init(dev, driver, parent)
                    ├── kref_init(&dev->ref)
                    ├── get_device(parent)
                    ├── init managed resources list
                    ├── init mutexes / spinlocks / lists
                    ├── drmm_add_action_or_reset(drm_dev_init_release)
                    ├── drm_fs_inode_new()           [anon_inode]
                    ├── drm_minor_alloc(RENDER)      [if DRIVER_RENDER]
                    ├── drm_minor_alloc(PRIMARY)
                    ├── drm_legacy_create_map_hash()
                    ├── drm_legacy_ctxbitmap_init()
                    ├── drm_gem_init()               [if DRIVER_GEM]
                    └── drm_dev_set_unique()
        └── drmm_add_final_kfree(container)
        └── devm_add_action_or_reset(devm_drm_dev_init_release)
  └── drmm_mode_config_init(drm)     [KMS 驱动]
  └── ... 驱动特定的硬件初始化 ...
  └── platform_set_drvdata(pdev, drm)
  └── drm_mode_config_reset(drm)
  └── drm_dev_register(drm)          ← 向用户空间公布
        ├── drm_minor_register(RENDER)
        ├── drm_minor_register(PRIMARY)
        ├── create_compat_control_link()
        ├── dev->registered = true
        ├── driver->load() [DEPRECATED]
        └── drm_modeset_register_all() [if DRIVER_MODESET]
  └── drm_fbdev_generic_setup(drm, 32)  [fbdev 模拟]
```

### 2.2 关键函数源码分析

#### `drm_dev_init()` — 设备初始化核心

```c
// drivers/gpu/drm/drm_drv.c
static int drm_dev_init(struct drm_device *dev,
                        const struct drm_driver *driver,
                        struct device *parent)
{
    struct inode *inode;
    int ret;

    if (!drm_core_init_complete)
        return -ENODEV;              /* DRM core 未就绪 */

    if (WARN_ON(!parent))
        return -EINVAL;

    kref_init(&dev->ref);
    dev->dev = get_device(parent);   /* 引用底层 device */
    dev->driver = driver;

    INIT_LIST_HEAD(&dev->managed.resources);
    spin_lock_init(&dev->managed.lock);

    dev->driver_features = ~0u;      /* 默认启用所有 driver 特性 */

    drm_legacy_init_members(dev);
    INIT_LIST_HEAD(&dev->filelist);
    INIT_LIST_HEAD(&dev->filelist_internal);
    INIT_LIST_HEAD(&dev->clientlist);
    INIT_LIST_HEAD(&dev->vblank_event_list);

    spin_lock_init(&dev->event_lock);
    mutex_init(&dev->struct_mutex);
    mutex_init(&dev->filelist_mutex);
    mutex_init(&dev->clientlist_mutex);
    mutex_init(&dev->master_mutex);

    /* 注册 managed cleanup action */
    ret = drmm_add_action_or_reset(dev, drm_dev_init_release, NULL);
    if (ret)
        return ret;

    /* 分配匿名 inode（用于 mmap 地址空间） */
    inode = drm_fs_inode_new();
    ...
    dev->anon_inode = inode;

    /* 分配 minor 节点 */
    if (drm_core_check_feature(dev, DRIVER_RENDER)) {
        ret = drm_minor_alloc(dev, DRM_MINOR_RENDER);
        if (ret)
            goto err;
    }
    ret = drm_minor_alloc(dev, DRM_MINOR_PRIMARY);
    if (ret)
        goto err;

    drm_legacy_create_map_hash(dev);
    drm_legacy_ctxbitmap_init(dev);

    /* GEM 初始化 */
    if (drm_core_check_feature(dev, DRIVER_GEM)) {
        ret = drm_gem_init(dev);
        if (ret)
            goto err;
    }

    drm_dev_set_unique(dev, dev_name(parent));
    return 0;

err:
    drm_managed_release(dev);
    return ret;
}
```

#### `__devm_drm_dev_alloc()` — 资源管理分配

```c
// drivers/gpu/drm/drm_drv.c
void *__devm_drm_dev_alloc(struct device *parent,
                           const struct drm_driver *driver,
                           size_t size, size_t offset)
{
    void *container;
    struct drm_device *drm;
    int ret;

    container = kzalloc(size, GFP_KERNEL);
    if (!container)
        return ERR_PTR(-ENOMEM);

    drm = container + offset;        /* 从 container 偏移定位 drm_device */
    ret = devm_drm_dev_init(parent, drm, driver);
    if (ret) {
        kfree(container);
        return ERR_PTR(ret);
    }
    drmm_add_final_kfree(drm, container);  /* 注册最终 kfree */

    return container;
}
```

**设计模式：** 驱动将 `struct drm_device` 嵌入到自己的私有结构中，通过宏 `devm_drm_dev_alloc()` 自动计算偏移。这样整个 container 的生命周期由 devres + drmm 双重管理。

#### `drm_dev_register()` — 向用户空间注册

```c
// drivers/gpu/drm/drm_drv.c
int drm_dev_register(struct drm_device *dev, unsigned long flags)
{
    const struct drm_driver *driver = dev->driver;
    int ret;

    if (!driver->load)
        drm_mode_config_validate(dev);   /* 无 legacy load 时验证配置 */

    if (drm_dev_needs_global_mutex(dev))
        mutex_lock(&drm_global_mutex);

    /* 注册 render 节点 */
    ret = drm_minor_register(dev, DRM_MINOR_RENDER);
    if (ret)
        goto err_minors;

    /* 注册 primary 节点 */
    ret = drm_minor_register(dev, DRM_MINOR_PRIMARY);
    if (ret)
        goto err_minors;

    /* 创建 compat controlD 链接 */
    ret = create_compat_control_link(dev);
    if (ret)
        goto err_minors;

    dev->registered = true;

    /* [DEPRECATED] legacy load 回调 */
    if (dev->driver->load) {
        ret = dev->driver->load(dev, flags);
        if (ret)
            goto err_minors;
    }

    /* 注册 KMS 相关 sysfs / debugfs */
    if (drm_core_check_feature(dev, DRIVER_MODESET))
        drm_modeset_register_all(dev);

    DRM_INFO("Initialized %s %d.%d.%d %s for %s on minor %d\n", ...);
    return 0;

err_minors:
    /* 回滚 */
    remove_compat_control_link(dev);
    drm_minor_unregister(dev, DRM_MINOR_PRIMARY);
    drm_minor_unregister(dev, DRM_MINOR_RENDER);
    return ret;
}
```

---

### 2.3 Minor 节点管理机制

```c
// drivers/gpu/drm/drm_drv.c
static struct drm_minor **drm_minor_get_slot(struct drm_device *dev,
                                             unsigned int type)
{
    switch (type) {
    case DRM_MINOR_PRIMARY:
        return &dev->primary;     /* /dev/dri/cardN */
    case DRM_MINOR_RENDER:
        return &dev->render;      /* /dev/dri/renderD<N> */
    default:
        BUG();
    }
}
```

**Minor 编号分配策略：**
- Primary minor: 范围 `0-63` (index 0-63)
- Render minor: 范围 `64-127` (index 64-127)
- 使用全局 `drm_minors_idr` 分配器管理

```c
static int drm_minor_alloc(struct drm_device *dev, unsigned int type)
{
    // idr_alloc 范围: [64*type, 64*(type+1))
    // 即 PRIMARY: [0, 64), RENDER: [64, 128)
    r = idr_alloc(&drm_minors_idr, NULL, 64 * type, 64 * (type + 1), ...);
}
```

---

## 3. 设备注销与清理

### 3.1 注销调用链

```
driver_remove()
  └── drm_dev_unregister(drm)
        ├── [if DRIVER_LEGACY] drm_lastclose()
        ├── dev->registered = false
        ├── drm_client_dev_unregister()
        ├── [if DRIVER_MODESET] drm_modeset_unregister_all()
        ├── driver->unload() [DEPRECATED]
        ├── drm_legacy_pci_agp_destroy()
        ├── drm_legacy_rmmaps()
        ├── remove_compat_control_link()
        ├── drm_minor_unregister(PRIMARY)
        └── drm_minor_unregister(RENDER)
  └── drm_atomic_helper_shutdown(drm)   [清理显示状态]
  └── devm 资源自动释放 → drm_dev_put()
        └── kref_put → drm_dev_release()
              ├── driver->release() [DEPRECATED]
              ├── drm_managed_release()  [释放所有 drmm 资源]
              └── kfree(final_kfree)     [释放 container]
```

### 3.2 热插拔安全路径 (`drm_dev_unplug`)

```c
void drm_dev_unplug(struct drm_device *dev)
{
    dev->unplugged = true;
    synchronize_srcu(&drm_unplug_srcu);   /* 等待所有 critical section 退出 */
    
    drm_dev_unregister(dev);
    
    /* 清除所有指向该设备的 mmap */
    unmap_mapping_range(dev->anon_inode->i_mapping, 0, 0, 1);
}
```

驱动中的关键 section 需用 `drm_dev_enter()` / `drm_dev_exit()` 保护：

```c
if (drm_dev_enter(dev, &idx)) {
    /* 访问设备寄存器... */
    drm_dev_exit(idx);
}
```

---

## 4. RK3588 上下文关联

### 4.1 Rockchip DRM 驱动初始化路径

在 RK3588 平台上，Rockchip DRM 驱动 (`rockchip_drm_drv.c`) 使用 component helper 模式管理多组件显示管线：

```
rockchip_drm_probe()
  └── devm_drm_dev_alloc(&pdev->dev, &rockchip_drm_driver,
                         struct rockchip_drm_private, drm)
  └── component_bind_all(dev, drm)    /* 绑定 VOP、DSI、HDMI 等组件 */
  └── drmm_mode_config_init(drm)
  └── rockchip_drm_mode_config_init()  /* 初始化 CRTC/Plane/Encoder/Connector */
  └── drm_dev_register(drm)
  └── drm_fbdev_generic_setup(drm, 32)
```

Rockchip DRM driver 声明的 feature flags（在 Part 3 中详述）：
- `DRIVER_GEM | DRIVER_MODESET | DRIVER_ATOMIC | DRIVER_RENDER`

### 4.2 与 V4L2 子系统的联系

RK3588 的 VOP (Video Output Processor) 同时服务于：
- **DRM KMS**：显示输出路径（CRTC/Plane）
- **V4L2 M2M**：RGA 图形加速器的 buffer 管理也使用 GEM 对象

这解释了为什么 `drm_device` 中 GEM 子系统 (`object_name_idr`, `vma_offset_manager`) 是跨子系统共享的基础设施。

---

## 5. 关键调用链速查

| 操作 | 入口函数 | 核心实现 |
|------|---------|---------|
| 分配 DRM 设备 | `devm_drm_dev_alloc()` | `drm_drv.c:__devm_drm_dev_alloc()` |
| 初始化 DRM 设备 | `drm_dev_init()` | `drm_drv.c:drm_dev_init()` |
| 注册 DRM 设备 | `drm_dev_register()` | `drm_drv.c:drm_dev_register()` |
| 注销 DRM 设备 | `drm_dev_unregister()` | `drm_drv.c:drm_dev_unregister()` |
| 释放 DRM 设备 | `drm_dev_put()` | `drm_drv.c:drm_dev_release()` |
| 分配 minor | `drm_minor_alloc()` | `drm_drv.c:drm_minor_alloc()` |
| 注册 minor | `drm_minor_register()` | `drm_drv.c:drm_minor_register()` |
| 检查特性 | `drm_core_check_feature()` | `drm_drv.h` (inline) |
| 热插拔保护进入 | `drm_dev_enter()` | `drm_drv.c:drm_dev_enter()` |
| 热插拔保护退出 | `drm_dev_exit()` | `drm_drv.c:drm_dev_exit()` |

---

## 6. 源码参考索引

| 结构/函数 | 文件 | 行号范围 |
|-----------|------|---------|
| `struct drm_device` | `include/drm/drm_device.h` | 35-258 |
| `struct drm_driver` | `include/drm/drm_drv.h` | 95-310 |
| `enum drm_driver_feature` | `include/drm/drm_drv.h` | 45-93 |
| `drm_dev_init()` | `drivers/gpu/drm/drm_drv.c` | ~520-600 |
| `__devm_drm_dev_alloc()` | `drivers/gpu/drm/drm_drv.c` | ~610-635 |
| `drm_dev_register()` | `drivers/gpu/drm/drm_drv.c` | ~840-890 |
| `drm_dev_unregister()` | `drivers/gpu/drm/drm_drv.c` | ~895-925 |
| `drm_dev_release()` | `drivers/gpu/drm/drm_drv.c` | ~640-655 |
| `drm_minor_alloc()` | `drivers/gpu/drm/drm_drv.c` | ~115-150 |
| `drm_minor_register()` | `drivers/gpu/drm/drm_drv.c` | ~152-185 |
| `drm_dev_enter/exit()` | `drivers/gpu/drm/drm_drv.c` | ~430-460 |

---

*Part 1 完成。接下来 Part 2 将分析 KMS 子系统（CRTC + Plane + Connector + Encoder）。*

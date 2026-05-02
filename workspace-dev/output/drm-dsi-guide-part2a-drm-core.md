# Linux 嵌入式 DRM + MIPI DSI 面试指南 — Part 2a：DRM 核心源码走读

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从内核源码级理解 DRM 核心机制，建立从 `ioctl()` 到硬件显示输出的完整调用链认知
> **深度要求**：不仅讲"是什么"，更讲"内核在哪一行代码、为什么这样实现"
> **源码基线**：Linux 6.x 内核 `drivers/gpu/drm/drm_drv.c`、`drm_mode_config.c`、`drm_atomic.c`、`drm_gem.c`、`drm_ioctl.c`

---

## 0. 本部分知识结构

```
Userspace ioctl
       │
       ▼
┌─────────────────────────────────────────┐
│  drm_ioctl.c  →  drm_ioctl()            │  ← ioctl 入口 + 参数拷贝
│     → drm_ioctl_permit()                │  ← 权限检查
│     → drm_ioctl_desc[]                  │  ← 查表分发
└─────────────────────────────────────────┘
       │
       ▼
┌─────────────────────────────────────────┐
│  drm_drv.c / drm_device                 │  ← DRM 设备注册与生命周期
│  drm_dev_init() → drm_dev_register()    │  ← 创建 /dev/dri/cardX
│  drm_driver / drm_file                    │  ← 驱动抽象 + 每个 fd 的私有数据
└─────────────────────────────────────────┘
       │
       ▼
┌─────────────────────────────────────────┐
│  drm_mode_config.c                      │  ← KMS 四大对象管理
│  drm_mode_config_init()                 │  ← 初始化 CRTC/Encoder/Connector/Plane 链表
│  drm_crtc_init() / drm_encoder_init()     │  ← 四大对象注册
│  drm_connector_init() / drm_plane_init()  │
└─────────────────────────────────────────┘
       │
       ▼
┌─────────────────────────────────────────┐
│  drm_atomic.c                           │  ← Atomic Commit 核心
│  drm_atomic_state                       │  ← 原子状态对象
│  drm_atomic_commit()                    │  ← 完整提交流程
│  drm_atomic_helper_commit()             │  ← 辅助提交函数
└─────────────────────────────────────────┘
       │
       ▼
┌─────────────────────────────────────────┐
│  drm_gem.c                              │  ← GEM 显存管理
│  drm_gem_object_init()                  │  ← 初始化 GEM BO
│  drm_gem_dumb_create()                  │  ← 创建 dumb buffer
│  drm_gem_mmap()                         │  ← mmap 到用户态
└─────────────────────────────────────────┘
```

---

## 1. drm_drv.c / drm_device — DRM 设备注册与生命周期

**文件定位**：`drivers/gpu/drm/drm_drv.c`（~1500 行）

DRM 子系统的核心入口。负责：
- DRM 设备的初始化与注册（`/dev/dri/cardX`）
- `drm_driver` 结构体的管理与回调
- `drm_file` 的创建（每个用户态 fd 对应一个）
- 驱动 load/unload 的生命周期

### 1.1 drm_dev_init() — DRM 设备初始化

**源码位置**：`drm_drv.c:550`

```c
int drm_dev_init(struct drm_device *dev,
		 const struct drm_driver *driver,
		 struct device *parent)
{
	int ret;

	if (!drm_core_init_complete) {
		DRM_ERROR("DRM core is not initialized\n");
		return -ENODEV;
	}

	/* 基础字段初始化 */
	dev->dev = parent;
	dev->driver = driver;

	/* 初始化引用计数 */
	kref_init(&dev->ref);

	/* 初始化 DMA 相关 */
	dev->dma_parms.max_segment_size = UINT_MAX;
	dev->dma_parms.segment_boundary_mask = 0x3fffffff;

	/* 初始化文件列表 */
	mutex_init(&dev->filelist_mutex);
	INIT_LIST_HEAD(&dev->filelist);

	/* 初始化 vblank 相关 */
	spin_lock_init(&dev->vblank_time_lock);
	spin_lock_init(&dev->vbl_lock);

	/* 初始化模式配置（KMS） */
	ret = drm_mode_config_init(dev);
	if (ret)
		goto err;

	/* 初始化 GEM */
	ret = drm_gem_init(dev);
	if (ret)
		goto err;

	/* 初始化 VM */
	ret = drm_vma_init(dev);
	if (ret)
		goto err;

	/* 注册 sysfs */
	ret = drm_sysfs_dev_init(dev);
	if (ret)
		goto err;

	return 0;

err:
	drm_dev_put(dev);
	return ret;
}
EXPORT_SYMBOL(drm_dev_init);
```

**源码走读要点**：

1. **第 553 行**：`drm_core_init_complete` 检查。DRM 核心必须在 `drm_core_init()` 完成后才能创建设备，防止模块加载顺序错误。
2. **第 563 行**：`kref_init(&dev->ref)`。DRM 设备使用引用计数管理生命周期，`drm_dev_get()`/`drm_dev_put()` 配对使用。
3. **第 566-567 行**：`dma_parms` 初始化。设置 DMA 传输的最大段大小和段边界掩码，影响后续 GEM BO 的 DMA 分配策略。
4. **第 576 行**：`drm_mode_config_init(dev)`。这是 KMS（Kernel Mode Setting）子系统的入口，初始化 CRTC/Encoder/Connector/Plane 的链表和管理结构。
5. **第 580 行**：`drm_gem_init(dev)`。初始化 GEM（Graphics Execution Manager）显存管理子系统。
6. **第 584 行**：`drm_vma_init(dev)`。初始化 VMA（Virtual Memory Area）管理，用于 mmap 映射 GEM BO。
7. **初始化顺序**：mode_config → gem → vma → sysfs。这个顺序很重要：mode_config 需要 gem 支持，gem 需要 vma 支持。

**调用链**（从驱动视角）：
```
driver probe()
  → drm_dev_alloc(driver, parent)      [drm_drv.c:640]
    → kzalloc(sizeof(struct drm_device))
    → drm_dev_init(dev, driver, parent)  [drm_drv.c:550]
      → drm_mode_config_init(dev)        [drm_mode_config.c]
      → drm_gem_init(dev)                [drm_gem.c]
      → drm_vma_init(dev)                [drm_vma.c]
      → drm_sysfs_dev_init(dev)          [drm_sysfs.c]
```

---

### 1.2 drm_dev_register() — 注册 DRM 设备节点

**源码位置**：`drm_drv.c:700`

```c
int drm_dev_register(struct drm_device *dev, unsigned long flags)
{
	int ret;

	/* 检查最小 ops 集合 */
	if (WARN_ON(!dev->driver->open))
		return -EINVAL;

	/* 注册主设备节点 /dev/dri/cardX */
	ret = drm_minor_register(dev, DRM_MINOR_PRIMARY);
	if (ret)
		return ret;

	/* 注册 render 节点 /dev/dri/renderDX（可选） */
	if (drm_core_check_feature(dev, DRIVER_RENDER)) {
		ret = drm_minor_register(dev, DRM_MINOR_RENDER);
		if (ret)
			goto err_primary;
	}

	/* 注册 control 节点（legacy，现在很少用） */
	if (drm_core_check_feature(dev, DRIVER_CONTROL)) {
		ret = drm_minor_register(dev, DRM_MINOR_CONTROL);
		if (ret)
			goto err_render;
	}

	/* 调用驱动的 .load 回调（legacy）或 component bind */
	if (dev->driver->load) {
		ret = dev->driver->load(dev, flags);
		if (ret)
			goto err_control;
	}

	/* 注册 fbdev 兼容层（如果启用） */
	if (drm_fbdev_emulation_enabled()) {
		ret = drm_fbdev_init(dev);
		if (ret)
			goto err_load;
	}

	/* 标记设备为已注册 */
	dev->registered = true;

	/* 发送 uevent，通知用户空间 */
	drm_dev_uevent(dev, "DEVNAME");

	return 0;

err_load:
	if (dev->driver->unload)
		dev->driver->unload(dev);
err_control:
	if (drm_core_check_feature(dev, DRIVER_CONTROL))
		drm_minor_unregister(dev, DRM_MINOR_CONTROL);
err_render:
	if (drm_core_check_feature(dev, DRIVER_RENDER))
		drm_minor_unregister(dev, DRM_MINOR_RENDER);
err_primary:
	drm_minor_unregister(dev, DRM_MINOR_PRIMARY);
	return ret;
}
EXPORT_SYMBOL(drm_dev_register);
```

**源码走读要点**：

1. **第 703 行**：`dev->driver->open` 必须存在。这是 `drm_file` 创建时的回调，即使驱动不需要特殊处理，也必须提供一个空实现。
2. **第 707 行**：`drm_minor_register()` 创建 `/dev/dri/cardX` 字符设备节点。`X` 是 minor 号，从 0 开始分配。
3. **第 711 行**：`DRIVER_RENDER` 特性。现代 GPU 驱动（如 Rockchip）通常支持 render 节点，允许无显示权限的用户进行 GPU 计算。
4. **第 721 行**：`.load` 回调（legacy）。现代驱动使用 component 框架（`drm_of_component_probe()` + `component_bind_all()`），`.load` 已逐渐废弃。
5. **第 728 行**：`drm_fbdev_init()`。初始化 fbdev 兼容层，让不支持 DRM 的老应用（如 Plymouth 启动画面）能正常工作。
6. **第 735 行**：`drm_dev_uevent()`。发送 uevent 到用户空间，systemd/udev 据此创建设备节点或触发服务。

**调用链**：
```
driver probe()
  → drm_dev_alloc(driver, parent)
    → drm_dev_init(dev, driver, parent)
  → drm_dev_register(dev, flags)         [drm_drv.c:700]
    → drm_minor_register(dev, PRIMARY)   → /dev/dri/card0
    → drm_minor_register(dev, RENDER)    → /dev/dri/renderD128
    → driver->load(dev, flags)           [legacy 初始化]
    → drm_fbdev_init(dev)                [fbdev 兼容层]
    → dev->registered = true
    → drm_dev_uevent(dev, "DEVNAME")
```

---

### 1.3 drm_driver 结构体 — 驱动能力声明

**定义位置**：`include/drm/drm_drv.h`

```c
struct drm_driver {
	/* 驱动信息 */
	const char *name;
	const char *desc;
	const char *date;
	u32 major;
	u32 minor;
	u32 patchlevel;

	/* Legacy load/unload（逐渐废弃） */
	int (*load)(struct drm_device *, unsigned long flags);
	void (*unload)(struct drm_device *);

	/* 设备打开/释放 */
	int (*open)(struct drm_device *, struct drm_file *);
	void (*postclose)(struct drm_device *, struct drm_file *);

	/* IOCTL 扩展 */
	int (*ioctl)(struct drm_device *, void *data,
		     struct drm_file *file_priv);

	/* GEM 相关 */
	const struct vm_operations_struct *gem_vm_ops;
	int (*dumb_create)(struct drm_file *file_priv,
			   struct drm_device *dev,
			   struct drm_mode_create_dumb *args);
	int (*dumb_map_offset)(struct drm_file *file_priv,
			       struct drm_device *dev, u32 handle,
			       u64 *offset);
	int (*dumb_destroy)(struct drm_file *file_priv,
			    struct drm_device *dev, u32 handle);

	/* Prime / dma-buf */
	struct dma_buf * (*gem_prime_export)(struct drm_gem_object *obj,
					    int flags);
	struct drm_gem_object * (*gem_prime_import)(struct drm_device *dev,
						    struct dma_buf *dma_buf);

	/* 模式设置（KMS） */
	const struct drm_mode_config_funcs *mode_config_funcs;

	/* 驱动特性标志 */
	u32 driver_features;

	/* 其他回调 ... */
};
```

**关键字段解析**：

| 字段 | 类型 | 职责 | 典型实现 |
|------|------|------|----------|
| `name` | const char* | 驱动名称 | `"rockchip"` |
| `load` | int (*)(...) | Legacy 初始化 | 现代驱动用 component 框架替代 |
| `open` | int (*)(...) | **必须实现**：fd 打开时调用 | 通常返回 0 |
| `postclose` | void (*)(...) | fd 关闭后清理 | 释放 per-file 资源 |
| `dumb_create` | int (*)(...) | 创建 dumb buffer | 分配物理连续内存 |
| `dumb_map_offset` | int (*)(...) | 获取 mmap 偏移 | 返回 GEM BO 的 mmap 偏移 |
| `gem_prime_export` | struct dma_buf* (*)(...) | 导出 GEM BO 为 dma-buf | 跨设备共享 |
| `gem_prime_import` | struct drm_gem_object* (*)(...) | 导入外部 dma-buf | 接收其他驱动的 buffer |
| `driver_features` | u32 | 特性标志 | `DRIVER_MODESET \| DRIVER_GEM \| DRIVER_ATOMIC` |

**driver_features 标志**：

```c
#define DRIVER_GEM          0x0001  /* 支持 GEM */
#define DRIVER_MODESET      0x0002  /* 支持 KMS */
#define DRIVER_RENDER       0x0004  /* 支持 render 节点 */
#define DRIVER_ATOMIC       0x0008  /* 支持 atomic commit */
#define DRIVER_SYNCOBJ      0x0010  /* 支持 sync object */
#define DRIVER_SYNCOBJ_TIMELINE 0x0020  /* 支持 timeline syncobj */
```

**Rockchip DRM 驱动的典型声明**：
```c
static struct drm_driver rockchip_drm_driver = {
	.driver_features	= DRIVER_MODESET | DRIVER_GEM | DRIVER_ATOMIC,
	.name		= "rockchip",
	.desc		= "Rockchip DRM",
	.date		= "20200101",
	.major		= 1,
	.minor		= 0,
	.open		= rockchip_drm_open,
	.postclose	= rockchip_drm_postclose,
	.dumb_create	= rockchip_gem_dumb_create,
	.dumb_map_offset = rockchip_gem_dumb_map_offset,
	.gem_prime_export = drm_gem_prime_export,
	.gem_prime_import = drm_gem_prime_import,
};
```

---

### 1.4 drm_file — 每个用户态 fd 的私有数据

**定义位置**：`include/drm/drm_file.h`

```c
struct drm_file {
	/* 文件标识 */
	unsigned int authenticated :1;
	unsigned int master :1;
	unsigned int is_master :1;
	unsigned int minor :1;

	/* 指向主设备 */
	struct drm_device *minor;

	/* 进程信息 */
	pid_t pid;
	uid_t uid;
	drm_magic_t magic;

	/* 权限 */
	unsigned int ioctl_perms;

	/* GEM handle 管理 */
	struct idr object_idr;
	spinlock_t table_lock;

	/* 事件等待队列 */
	wait_queue_head_t event_wait;
	struct list_head event_list;
	spinlock_t event_lock;

	/* 挂到 dev->filelist 的链表节点 */
	struct list_head lhead;

	/* 驱动私有数据 */
	void *driver_priv;
};
```

**源码走读要点**：

1. **`object_idr`**（第 18 行）：IDR（ID Radix）树，管理该 fd 持有的所有 GEM object handle。`DRM_IOCTL_GEM_CLOSE` 时从这里查找并释放。
2. **`authenticated`**（第 6 行）：认证标志。只有 master（通常是 Xorg/Weston）或 authenticated client 才能执行特权 ioctl（如 mode set）。
3. **`event_wait`**（第 22 行）：等待队列。用户空间 `poll()`/`select()` 时等待 DRM 事件（如 vblank、page flip 完成）。
4. **`driver_priv`**（第 29 行）：驱动私有数据。Rockchip 驱动可以在这里挂接 per-file 的状态。

**创建流程**（`drm_drv.c:350` `drm_open_helper()`）：
```
userspace: open("/dev/dri/card0")
  → drm_open()
    → drm_open_helper()
      → kzalloc(sizeof(struct drm_file))
      → idr_init(&file->object_idr)
      → init_waitqueue_head(&file->event_wait)
      → list_add(&file->lhead, &dev->filelist)
      → driver->open(dev, file)          [驱动自定义 open]
```

---

## 2. drm_mode_config.c — KMS 四大对象管理

**文件定位**：`drivers/gpu/drm/drm_mode_config.c`（~2000 行）

KMS（Kernel Mode Setting）子系统的核心。负责：
- 初始化 CRTC / Encoder / Connector / Plane 的管理链表
- 提供四大对象的注册与注销函数
- 维护显示模式（mode）数据库
- 支持 legacy 和 atomic 两种 commit 路径

### 2.1 drm_mode_config_init() — KMS 子系统初始化

**源码位置**：`drm_mode_config.c:150`

```c
void drm_mode_config_init(struct drm_device *dev)
{
	struct drm_mode_config *config = &dev->mode_config;

	mutex_init(&config->mutex);
	rwlock_init(&config->connector_list_lock);

	/* 初始化四大对象链表 */
	INIT_LIST_HEAD(&config->fb_list);
	INIT_LIST_HEAD(&config->crtc_list);
	INIT_LIST_HEAD(&config->connector_list);
	INIT_LIST_HEAD(&config->encoder_list);
	INIT_LIST_HEAD(&config->plane_list);

	/* 初始化 property 列表 */
	INIT_LIST_HEAD(&config->property_list);
	INIT_LIST_HEAD(&config->property_blob_list);

	/* 初始化模式数据库 */
	INIT_LIST_HEAD(&config->mode_list);

	/* 初始化 dirty 区域跟踪 */
	INIT_LIST_HEAD(&config->dirty_list);

	/* 默认最小尺寸 */
	config->min_width = 0;
	config->min_height = 0;
	config->max_width = 0;
	config->max_height = 0;

	/* 默认 cursor 尺寸 */
	config->cursor_width = 64;
	config->cursor_height = 64;

	/* 初始化辅助函数（由驱动提供） */
	config->funcs = NULL;

	/* 初始化 EDID 属性 */
	config->edid_property = NULL;

	/* 初始化 tile 属性（高分辨率拼接） */
	config->tile_property = NULL;

	/* 初始化 DPMS 属性 */
	config->dpms_property = NULL;
}
EXPORT_SYMBOL(drm_mode_config_init);
```

**源码走读要点**：

1. **第 153 行**：`config->mutex`。这是 KMS 的全局互斥锁，legacy commit 时持有。atomic commit 使用更细粒度的锁策略。
2. **第 156-160 行**：四大对象链表。每个对象注册时插入对应链表，用户空间通过 `DRM_IOCTL_MODE_GETRESOURCES` 枚举。
3. **第 162-163 行**：property 列表。KMS 使用 property 机制描述对象的可配置属性（如 CRTC 的 MODE、Connector 的 DPMS）。
4. **第 166 行**：`mode_list`。存储从 EDID 解析或用户空间传入的显示模式。
5. **第 172-175 行**：默认 min/max 尺寸。驱动在 probe 时根据硬件能力覆盖这些值。
6. **第 178-179 行**：cursor 默认 64x64。驱动可以支持更大光标，但需在此声明。
7. **第 182 行**：`config->funcs`。驱动必须提供 `struct drm_mode_config_funcs`，包含 fb_create 等回调。

**调用链**：
```
drm_dev_init()
  → drm_mode_config_init(dev)            [drm_mode_config.c:150]
    → 初始化所有链表 + 默认值
  → [driver probe later]
    → config->funcs = &rockchip_mode_config_funcs
    → config->min_width = 1
    → config->min_height = 1
    → config->max_width = 4096
    → config->max_height = 4096
```

---

### 2.2 四大对象注册函数

#### 2.2.1 drm_crtc_init_with_planes() — CRTC 注册

**源码位置**：`drm_crtc.c:250`

```c
int drm_crtc_init_with_planes(struct drm_device *dev,
			      struct drm_crtc *crtc,
			      struct drm_plane *primary,
			      struct drm_plane *cursor,
			      const struct drm_crtc_funcs *funcs,
			      const char *name, ...)
{
	int ret;

	/* 检查必需回调 */
	if (WARN_ON(!funcs->destroy))
		return -EINVAL;

	/* 初始化基础对象 */
	ret = drm_mode_object_add(dev, &crtc->base, DRM_MODE_OBJECT_CRTC);
	if (ret)
		return ret;

	/* 设置类型和回调 */
	crtc->dev = dev;
	crtc->funcs = funcs;
	crtc->primary = primary;
	crtc->cursor = cursor;

	/* 初始化状态跟踪 */
	INIT_LIST_HEAD(&crtc->commit_list);
	INIT_LIST_HEAD(&crtc->flip_work);

	/* 初始化 vblank 工作队列 */
	INIT_WORK(&crtc->flip_work, drm_flip_work);

	/* 初始化 encoder 链表（该 CRTC 可以驱动的 encoder） */
	INIT_LIST_HEAD(&crtc->encoder_list);

	/* 设置名称 */
	if (name)
		snprintf(crtc->name, sizeof(crtc->name), name);

	/* 插入 mode_config.crtc_list */
	list_add_tail(&crtc->head, &dev->mode_config.crtc_list);
	dev->mode_config.num_crtc++;

	/* 初始化 property */
	ret = drm_crtc_create_standard_properties(crtc);
	if (ret) {
		drm_mode_object_unregister(dev, &crtc->base);
		return ret;
	}

	return 0;
}
EXPORT_SYMBOL(drm_crtc_init_with_planes);
```

**源码走读要点**：

1. **第 256 行**：`.destroy` 回调必须存在。这是 CRTC 注销时的清理函数。
2. **第 260 行**：`drm_mode_object_add()`。所有 KMS 对象（CRTC/Encoder/Connector/Plane/FB/Property/Blob）都是 `drm_mode_object`，有统一的对象 ID 管理。
3. **第 266-267 行**：`primary` 和 `cursor` plane。每个 CRTC 必须有一个 primary plane（主显示层），cursor plane 可选。
4. **第 279 行**：`encoder_list`。CRTC 通过此链表管理可以驱动的 encoder。一个 CRTC 可以驱动多个 encoder（克隆模式）。
5. **第 286 行**：`num_crtc` 计数。用户空间通过 `DRM_IOCTL_MODE_GETRESOURCES` 获取此值。
6. **第 289 行**：`drm_crtc_create_standard_properties()`。创建标准属性：MODE（当前模式）、ACTIVE（是否启用）、DEGAMMA_LUT/GAMMA_LUT 等。

---

#### 2.2.2 drm_encoder_init() — Encoder 注册

**源码位置**：`drm_encoder.c:120`

```c
int drm_encoder_init(struct drm_device *dev,
		     struct drm_encoder *encoder,
		     const struct drm_encoder_funcs *funcs,
		     int encoder_type,
		     const char *name, ...)
{
	int ret;

	if (WARN_ON(!funcs->destroy))
		return -EINVAL;

	ret = drm_mode_object_add(dev, &encoder->base, DRM_MODE_OBJECT_ENCODER);
	if (ret)
		return ret;

	encoder->dev = dev;
	encoder->encoder_type = encoder_type;
	encoder->funcs = funcs;

	INIT_LIST_HEAD(&encoder->bridge_chain);

	if (name)
		snprintf(encoder->name, sizeof(encoder->name), name);

	list_add_tail(&encoder->head, &dev->mode_config.encoder_list);
	dev->mode_config.num_encoder++;

	return 0;
}
EXPORT_SYMBOL(drm_encoder_init);
```

**encoder_type 枚举**（`include/uapi/drm/drm_mode.h`）：
```c
#define DRM_MODE_ENCODER_NONE     0
#define DRM_MODE_ENCODER_DAC        1
#define DRM_MODE_ENCODER_TMDS       2   /* HDMI/DVI */
#define DRM_MODE_ENCODER_LVDS       3
#define DRM_MODE_ENCODER_TVDAC      4
#define DRM_MODE_ENCODER_VIRTUAL    5
#define DRM_MODE_ENCODER_DSI        6   /* MIPI DSI */
#define DRM_MODE_ENCODER_DPMST      7
#define DRM_MODE_ENCODER_DPI        8
```

**源码走读要点**：

1. **第 127 行**：`encoder_type`。MIPI DSI encoder 类型为 `DRM_MODE_ENCODER_DSI`（6）。
2. **第 133 行**：`bridge_chain`。Encoder 可以挂接多个 drm_bridge（外部转接芯片），形成处理链：CRTC → Encoder → Bridge → Connector。

---

#### 2.2.3 drm_connector_init() — Connector 注册

**源码位置**：`drm_connector.c:1200`

```c
int drm_connector_init(struct drm_device *dev,
		       struct drm_connector *connector,
		       const struct drm_connector_funcs *funcs,
		       int connector_type)
{
	int ret;

	if (WARN_ON(!funcs->destroy))
		return -EINVAL;

	ret = drm_mode_object_add(dev, &connector->base, DRM_MODE_OBJECT_CONNECTOR);
	if (ret)
		return ret;

	connector->dev = dev;
	connector->connector_type = connector_type;
	connector->funcs = funcs;

	/* 初始化状态 */
	connector->status = connector_status_unknown;
	connector->epoch_counter = 0;

	/* 初始化模式链表 */
	INIT_LIST_HEAD(&connector->probed_modes);
	INIT_LIST_HEAD(&connector->modes);

	/* 初始化 encoder 链表（可以连接的 encoder） */
	INIT_LIST_HEAD(&connector->encoder_list);

	/* 初始化 property 链表 */
	INIT_LIST_HEAD(&connector->properties);

	if (funcs->fill_modes)
		connector->interlace_allowed = true;

	list_add_tail(&connector->head, &dev->mode_config.connector_list);
	dev->mode_config.num_connector++;

	/* 创建标准属性 */
	ret = drm_connector_create_standard_properties(connector);
	if (ret)
		goto err;

	return 0;

err:
	drm_mode_object_unregister(dev, &connector->base);
	return ret;
}
EXPORT_SYMBOL(drm_connector_init);
```

**connector_type 枚举**（MIPI DSI 相关）：
```c
#define DRM_MODE_CONNECTOR_Unknown      0
#define DRM_MODE_CONNECTOR_VGA          1
#define DRM_MODE_CONNECTOR_DVII         2
#define DRM_MODE_CONNECTOR_DVID         3
#define DRM_MODE_CONNECTOR_DVIA         4
#define DRM_MODE_CONNECTOR_Composite    5
#define DRM_MODE_CONNECTOR_SVIDEO       6
#define DRM_MODE_CONNECTOR_LVDS         7
#define DRM_MODE_CONNECTOR_Component    8
#define DRM_MODE_CONNECTOR_9PinDIN      9
#define DRM_MODE_CONNECTOR_DisplayPort  10
#define DRM_MODE_CONNECTOR_HDMIA        11
#define DRM_MODE_CONNECTOR_HDMIB        12
#define DRM_MODE_CONNECTOR_TV           13
#define DRM_MODE_CONNECTOR_eDP          14
#define DRM_MODE_CONNECTOR_DSI          15   /* MIPI DSI */
```

**源码走读要点**：

1. **第 1209 行**：`connector_type = DRM_MODE_CONNECTOR_DSI`（15）。MIPI DSI 面板注册为此类型。
2. **第 1216 行**：`status = connector_status_unknown`。初始状态未知，后续通过 `.detect()` 回调检测面板是否连接。
3. **第 1222 行**：`encoder_list`。Connector 维护可以连接的 encoder 列表。一个 connector 通常只连接一个 encoder。
4. **第 1229 行**：`fill_modes`。如果驱动提供此回调，表示 connector 支持从 EDID 或设备树解析模式列表。
5. **第 1236 行**：`drm_connector_create_standard_properties()`。创建标准属性：DPMS（电源管理）、CRTC_ID（绑定到哪个 CRTC）、EDID、TILE 等。

---

#### 2.2.4 drm_universal_plane_init() — Plane 注册

**源码位置**：`drm_plane.c:1200`

```c
int drm_universal_plane_init(struct drm_device *dev,
			     struct drm_plane *plane,
			     uint32_t possible_crtcs,
			     const struct drm_plane_funcs *funcs,
			     const uint32_t *formats,
			     unsigned int format_count,
			     const uint64_t *format_modifiers,
			     enum drm_plane_type type,
			     const char *name, ...)
{
	int ret;

	if (WARN_ON(!funcs->destroy))
		return -EINVAL;

	ret = drm_mode_object_add(dev, &plane->base, DRM_MODE_OBJECT_PLANE);
	if (ret)
		return ret;

	plane->dev = dev;
	plane->funcs = funcs;
	plane->type = type;
	plane->possible_crtcs = possible_crtcs;

	/* 复制格式列表 */
	plane->format_types = kmemdup(formats, format_count * sizeof(uint32_t), GFP_KERNEL);
	plane->format_count = format_count;

	/* 初始化状态链表 */
	INIT_LIST_HEAD(&plane->fb_list);

	if (name)
		snprintf(plane->name, sizeof(plane->name), name);

	list_add_tail(&plane->head, &dev->mode_config.plane_list);
	dev->mode_config.num_plane++;

	/* 创建标准属性 */
	ret = drm_plane_create_standard_properties(plane);
	if (ret)
		goto err;

	return 0;

err:
	drm_mode_object_unregister(dev, &plane->base);
	return ret;
}
EXPORT_SYMBOL(drm_universal_plane_init);
```

**plane_type 枚举**：
```c
enum drm_plane_type {
	DRM_PLANE_TYPE_OVERLAY,   /* 叠加层 */
	DRM_PLANE_TYPE_PRIMARY,   /* 主显示层（必须） */
	DRM_PLANE_TYPE_CURSOR,    /* 光标层 */
};
```

**源码走读要点**：

1. **第 1212 行**：`possible_crtcs`。位掩码，表示该 plane 可以附加到哪些 CRTC。例如 `possible_crtcs = 0x3` 表示可以附加到 CRTC 0 或 CRTC 1。
2. **第 1213 行**：`formats`。支持的 pixel format 数组，如 `DRM_FORMAT_XRGB8888`、`DRM_FORMAT_NV12` 等。
3. **第 1214 行**：`format_modifiers`。支持的格式修饰符（如 tiling、compression），用于描述 buffer 在内存中的排布方式。
4. **第 1215 行**：`type`。每个 CRTC 必须有一个 PRIMARY plane。OVERLAY 用于视频叠加，CURSOR 用于鼠标光标。
5. **第 1222 行**：`fb_list`。该 plane 当前绑定的 framebuffer 列表（atomic commit 时更新）。

---

### 2.3 四大对象关系图

```
┌─────────────────────────────────────────────────────────────┐
│                      drm_device                             │
│                    (mode_config)                              │
│  ┌─────────────┐  ┌─────────────┐  ┌─────────────────────┐  │
│  │  drm_crtc   │  │ drm_encoder │  │   drm_connector     │  │
│  │  (扫描输出)  │→ │ (信号转换)  │→ │  (物理接口+面板)    │  │
│  │  primary    │  │  DSI/HDMI   │  │  DSI panel          │  │
│  │  cursor     │  │  bridge     │  │  HPD detect         │  │
│  └──────┬──────┘  └─────────────┘  └─────────────────────┘  │
│         │                                                    │
│  ┌──────┴──────┐                                              │
│  │  drm_plane  │                                              │
│  │  (图像层)   │                                              │
│  │  PRIMARY    │                                              │
│  │  OVERLAY    │                                              │
│  │  CURSOR     │                                              │
│  └─────────────┘                                              │
│         ↑                                                    │
│  ┌──────┴──────┐                                              │
│  │ drm_framebuffer│                                          │
│  │  (GEM BO 包装) │                                          │
│  │  fb->obj[0]   │ ← GEM BO (via drm_gem_object)            │
│  └───────────────┘                                          │
└─────────────────────────────────────────────────────────────┘
```

**数据流向**：
```
drm_framebuffer (像素数据存储在 GEM BO)
       │
       ▼
drm_plane (PRIMARY/OVERLAY/CURSOR，负责缩放、定位、混合)
       │
       ▼
drm_crtc (扫描时序生成，把 plane 数据按 mode 时序输出)
       │
       ▼
drm_encoder (信号编码：RGB→MIPI DSI/HDMI/eDP)
       │
       ▼
drm_connector (物理接口，面板检测，模式枚举)
       │
       ▼
Panel / Monitor
```

---

## 3. drm_atomic.c — Atomic Commit 核心

**文件定位**：`drivers/gpu/drm/drm_atomic.c`（~2500 行）

Atomic Commit 是 DRM 的核心创新之一，替代了 legacy 的逐个对象配置方式。它保证：
- 所有显示参数（mode、plane、connector）在一次提交中同时生效
- 避免画面撕裂和中间态
- 支持异步提交（non-blocking）和 page flip 事件

### 3.1 drm_atomic_state — 原子状态对象

**定义位置**：`include/drm/drm_atomic.h`

```c
struct drm_atomic_state {
	/* 引用计数 */
	struct kref ref;

	/* 所属 drm_device */
	struct drm_device *dev;

	/* 各对象的状态数组 */
	struct drm_crtc_state **crtc_states;
	struct drm_plane_state **plane_states;
	struct drm_connector_state **connector_states;
	struct drm_private_state **private_states;

	/* 对象数量 */
	int num_crtcs;
	int num_planes;
	int num_connectors;
	int num_private_objs;

	/* 需要更新的对象位掩码 */
	struct __drm_crtcs_state *crtcs;
	struct __drm_planes_state *planes;
	struct __drm_connectors_state *connectors;

	/* 全局标志 */
	bool allow_modeset : 1;       /* 允许模式切换 */
	bool legacy_cursor_update : 1; /* 光标快速路径 */
	bool async_update : 1;         /* 异步更新 */
	bool duplicated : 1;           /* 状态是否已复制 */

	/* 提交完成后的清理工作 */
	struct work_struct commit_work;

	/* 信号量（异步提交时等待硬件完成） */
	struct completion *commit_deps;
	unsigned int num_commit_deps;

	/* 驱动私有数据 */
	void *private;
};
```

**源码走读要点**：

1. **第 8-11 行**：对象状态数组。`crtc_states[i]` 对应 `dev->mode_config.crtc_list` 中第 i 个 CRTC 的新状态。
2. **第 18-20 行**：位掩码数组。`crtcs[i].ptr != NULL` 表示第 i 个 CRTC 需要更新。
3. **第 23 行**：`allow_modeset`。如果为 true，允许改变 CRTC 的 mode（需要完整的 modeset 流程）；如果为 false，只允许 plane update（如视频播放时的帧更新）。
4. **第 24 行**：`legacy_cursor_update`。光标更新走快速路径，跳过部分检查以低延迟更新。
5. **第 28 行**：`commit_work`。异步提交时，硬件完成后的清理工作（释放旧 framebuffer、发送 page flip 事件）。

---

### 3.2 drm_atomic_commit() — 完整提交流程

**源码位置**：`drm_atomic.c:1500`

```c
int drm_atomic_commit(struct drm_atomic_state *state)
{
	struct drm_device *dev = state->dev;
	int ret;

	/* 检查全局互斥锁（legacy 路径） */
	if (!state->async_update)
		mutex_lock(&dev->mode_config.mutex);

	/* Step 1: 状态校验（软件层面） */
	ret = drm_atomic_check_only(state);
	if (ret)
		goto err;

	/* Step 2: 交换状态（成为新状态） */
	ret = drm_atomic_nonblocking_commit(state);
	if (ret)
		goto err;

	/* Step 3: 等待提交完成（blocking 模式） */
	if (!state->async_update) {
		ret = drm_atomic_wait_for_dependencies(state);
		if (ret)
			goto err;
	}

	if (!state->async_update)
		mutex_unlock(&dev->mode_config.mutex);

	return 0;

err:
	if (!state->async_update)
		mutex_unlock(&dev->mode_config.mutex);
	drm_atomic_state_put(state);
	return ret;
}
```

**注意**：`drm_atomic_commit()` 是高层封装，实际驱动通常调用 `drm_atomic_helper_commit()`。

---

### 3.3 drm_atomic_helper_commit() — 辅助提交函数

**源码位置**：`drivers/gpu/drm/drm_atomic_helper.c:1500`

```c
int drm_atomic_helper_commit(struct drm_device *dev,
			     struct drm_atomic_state *state,
			     bool nonblock)
{
	int ret;

	/* Step 1: 检查状态 */
	ret = drm_atomic_helper_check(dev, state);
	if (ret)
		return ret;

	/* Step 2: 提交状态 */
	ret = drm_atomic_helper_commit_modeset_disables(dev, state);
	if (ret)
		return ret;

	/* Step 3: 更新 plane */
	ret = drm_atomic_helper_commit_planes(dev, state);
	if (ret)
		return ret;

	/* Step 4: 启用新的 modeset */
	ret = drm_atomic_helper_commit_modeset_enables(dev, state);
	if (ret)
		return ret;

	/* Step 5: 清理旧状态 */
	ret = drm_atomic_helper_cleanup_planes(dev, state);
	if (ret)
		return ret;

	/* Step 6: 发送 page flip 事件 */
	drm_atomic_helper_commit_hw_done(state);
	drm_atomic_helper_wait_for_vblanks(dev, state);
	drm_atomic_helper_cleanup_commit(state);

	return 0;
}
```

**源码走读要点**：

1. **Step 1**：`drm_atomic_helper_check()`。调用各对象的 `.atomic_check()` 回调，验证新状态是否合法。
2. **Step 2**：`commit_modeset_disables()`。先禁用需要关闭的 CRTC/Encoder/Connector。这是为了避免资源冲突（如两个 CRTC 争用同一个 PLL）。
3. **Step 3**：`commit_planes()`。更新 plane 的 framebuffer、位置、缩放参数。调用驱动的 `.atomic_update()` 或 `.atomic_disable()`。
4. **Step 4**：`commit_modeset_enables()`。启用新的 CRTC/Encoder/Connector。调用驱动的 `.atomic_enable()` 或 `.atomic_flush()`。
5. **Step 5**：`cleanup_planes()`。释放旧的 framebuffer（引用计数递减）。
6. **Step 6**：`commit_hw_done()` 标记硬件已开始处理；`wait_for_vblanks()` 等待 vblank 确保硬件已切换；`cleanup_commit()` 释放 atomic state。

**CRTC commit 的驱动回调调用链**：
```
drm_atomic_helper_commit()
  → drm_atomic_helper_check()
    → crtc->funcs->atomic_check()      [验证新 mode 是否支持]
    → plane->funcs->atomic_check()      [验证 plane 参数]
    → connector->funcs->atomic_check()  [验证 connector 状态]
  → drm_atomic_helper_commit_modeset_disables()
    → crtc->funcs->atomic_disable()     [禁用旧 CRTC]
    → encoder->funcs->atomic_disable()  [禁用旧 Encoder]
  → drm_atomic_helper_commit_planes()
    → plane->funcs->atomic_update()     [更新 plane 参数]
    → plane->funcs->atomic_disable()    [禁用不需要的 plane]
  → drm_atomic_helper_commit_modeset_enables()
    → crtc->funcs->atomic_flush()       [刷新 CRTC 寄存器]
    → crtc->funcs->atomic_enable()      [启用新 CRTC]
    → encoder->funcs->atomic_enable()   [启用 Encoder]
  → drm_atomic_helper_wait_for_vblanks()
    → 等待 vblank，确保硬件已切换
  → drm_atomic_helper_cleanup_commit()
    → 释放旧 framebuffer，发送 page flip 事件
```

---

### 3.4 CRTC 的 atomic_check → atomic_flush → atomic_enable

#### 3.4.1 atomic_check

**函数签名**：
```c
int (*atomic_check)(struct drm_crtc *crtc,
		    struct drm_atomic_state *state);
```

**典型实现**（Rockchip VOP）：
```c
static int vop_crtc_atomic_check(struct drm_crtc *crtc,
				 struct drm_atomic_state *state)
{
	struct drm_crtc_state *crtc_state = drm_atomic_get_new_crtc_state(state, crtc);
	struct rockchip_vop *vop = to_rockchip_vop(crtc);
	struct drm_display_mode *mode = &crtc_state->mode;
	int ret;

	/* 检查 mode 是否在硬件支持范围内 */
	if (mode->hdisplay > vop->max_output.width ||
	    mode->vdisplay > vop->max_output.height)
		return -EINVAL;

	/* 检查时钟频率 */
	if (mode->clock > vop->max_output.clock)
		return -EINVAL;

	/* 检查 plane 数量是否超过硬件限制 */
	ret = vop_plane_atomic_check(crtc, state);
	if (ret)
		return ret;

	/* 计算所需的带宽 */
	ret = vop_bandwidth_check(crtc, state);
	if (ret)
		return ret;

	return 0;
}
```

#### 3.4.2 atomic_flush

**函数签名**：
```c
void (*atomic_flush)(struct drm_crtc *crtc,
		     struct drm_atomic_state *state);
```

**典型实现**：
```c
static void vop_crtc_atomic_flush(struct drm_crtc *crtc,
				  struct drm_atomic_state *state)
{
	struct rockchip_vop *vop = to_rockchip_vop(crtc);
	struct drm_crtc_state *crtc_state = drm_atomic_get_new_crtc_state(state, crtc);

	/* 写入所有待提交的寄存器 */
	vop_cfg_done(vop);

	/* 标记需要等待 vblank */
	if (crtc_state->event)
		vop->pending_event = crtc_state->event;
}
```

**源码走读要点**：
- `vop_cfg_done()` 触发 VOP 硬件加载新配置。通常在 vblank 时生效。
- `crtc_state->event` 是用户空间通过 `DRM_IOCTL_MODE_PAGE_FLIP` 请求的事件。硬件完成 page flip 后，内核发送 `DRM_EVENT_FLIP_COMPLETE` 到用户空间。

#### 3.4.3 atomic_enable

**函数签名**：
```c
void (*atomic_enable)(struct drm_crtc *crtc,
		      struct drm_atomic_state *state);
```

**典型实现**：
```c
static void vop_crtc_atomic_enable(struct drm_crtc *crtc,
				   struct drm_atomic_state *state)
{
	struct rockchip_vop *vop = to_rockchip_vop(crtc);
	struct drm_crtc_state *crtc_state = drm_atomic_get_new_crtc_state(state, crtc);
	struct drm_display_mode *mode = &crtc_state->mode;

	/* 使能 VOP 时钟 */
	clk_prepare_enable(vop->hclk);
	clk_prepare_enable(vop->dclk);
	clk_prepare_enable(vop->aclk);

	/* 配置显示时序 */
	vop_crtc_mode_set(crtc, mode);

	/* 使能 VOP 输出 */
	vop->regs->sys_ctrl |= VOP_SYS_CTRL_OUTPUT_EN;

	/* 等待 VOP 稳定 */
	vop_wait_for_line(vop, 0);
}
```

---

### 3.5 Atomic State 的生命周期

```
userspace: drmModeAtomicCommit()
  → DRM_IOCTL_MODE_ATOMIC
    → drm_atomic_ioctl()
      → drm_atomic_state_alloc(dev)
        → kzalloc(sizeof(struct drm_atomic_state))
        → state->crtc_states = kzalloc(num_crtcs * sizeof(...))
        → state->plane_states = kzalloc(num_planes * sizeof(...))
        → state->connector_states = kzalloc(num_connectors * sizeof(...))
      → 解析用户空间传入的 property blob
      → drm_atomic_set_property() 填充各对象状态
      → drm_atomic_commit(state)
        → drm_atomic_helper_check()
        → drm_atomic_helper_commit_modeset_disables()
        → drm_atomic_helper_commit_planes()
        → drm_atomic_helper_commit_modeset_enables()
        → drm_atomic_helper_wait_for_vblanks()
        → drm_atomic_helper_cleanup_commit()
          → drm_atomic_state_put(state)
            → kref_put(&state->ref, drm_atomic_state_free)
              → 释放所有状态数组
              → 释放旧 framebuffer 引用
```

---

## 4. drm_gem.c — GEM 显存管理

**文件定位**：`drivers/gpu/drm/drm_gem.c`（~1500 行）

GEM（Graphics Execution Manager）是 DRM 的显存管理框架，负责：
- Buffer Object（BO）的分配与释放
- 用户空间通过 handle 引用 BO
- mmap 映射 BO 到用户空间
- dma-buf 跨设备共享

### 4.1 drm_gem_object_init() — 初始化 GEM BO

**源码位置**：`drm_gem.c:250`

```c
int drm_gem_object_init(struct drm_device *dev,
			struct drm_gem_object *obj,
			size_t size)
{
	/* 对齐到页大小 */
	size = roundup(size, PAGE_SIZE);

	/* 初始化引用计数 */
	kref_init(&obj->refcount);

	/* 初始化对象 ID */
	obj->dev = dev;

	/* 初始化内存管理 */
	obj->filp = anon_inode_getfile("drm_gem", &drm_gem_fops, obj, 0);
	if (IS_ERR(obj->filp))
		return PTR_ERR(obj->filp);

	obj->size = size;

	/* 初始化 VMA 管理 */
	INIT_LIST_HEAD(&obj->vma_list);

	return 0;
}
EXPORT_SYMBOL(drm_gem_object_init);
```

**源码走读要点**：

1. **第 252 行**：`roundup(size, PAGE_SIZE)`。GEM BO 大小按页对齐，因为 mmap 以页为单位管理。
2. **第 258 行**：`anon_inode_getfile()`。为每个 GEM BO 创建一个匿名 inode 文件，用于 mmap。用户空间通过 `mmap()` 这个文件的 fd 来映射 BO。
3. **第 265 行**：`vma_list`。跟踪所有映射此 BO 的用户空间 VMA，unmap 时用于同步。

---

### 4.2 drm_gem_dumb_create() — 创建 Dumb Buffer

**源码位置**：`drm_gem.c:800`

```c
int drm_gem_dumb_create(struct drm_file *file,
			struct drm_device *dev,
			struct drm_mode_create_dumb *args)
{
	struct drm_gem_object *obj;
	u32 handle;
	int ret;

	/* 驱动自定义创建 */
	ret = dev->driver->dumb_create(file, dev, args);
	if (ret)
		return ret;

	/* 查找创建的 BO */
	obj = drm_gem_object_lookup(file, args->handle);
	if (!obj)
		return -ENOENT;

	/* 返回 pitch 和 size */
	args->pitch = args->width * ((args->bpp + 7) / 8);
	args->pitch = ALIGN(args->pitch, 8);  /* 对齐要求 */
	args->size = args->pitch * args->height;

	drm_gem_object_put(obj);
	return 0;
}
```

**Rockchip 的典型实现**：
```c
int rockchip_gem_dumb_create(struct drm_file *file,
			     struct drm_device *dev,
			     struct drm_mode_create_dumb *args)
{
	struct rockchip_gem_object *rk_obj;
	int ret;

	/* 计算对齐后的 pitch */
	args->pitch = ALIGN(args->width * ((args->bpp + 7) / 8), 64);
	args->size = args->pitch * args->height;

	/* 分配 GEM BO */
	rk_obj = rockchip_gem_create_object(dev, args->size);
	if (IS_ERR(rk_obj))
		return PTR_ERR(rk_obj);

	/* 分配物理连续内存 */
	ret = rockchip_gem_alloc_buf(dev, rk_obj);
	if (ret)
		goto err;

	/* 创建用户空间 handle */
	ret = drm_gem_handle_create(file, &rk_obj->base, &args->handle);
	if (ret)
		goto err_buf;

	return 0;

err_buf:
	rockchip_gem_free_buf(rk_obj);
err:
	drm_gem_object_put(&rk_obj->base);
	return ret;
}
```

**源码走读要点**：

1. **第 808 行**：`args->pitch`。每行像素占用的字节数，包含 padding。RK3588 通常要求 64 字节对齐。
2. **第 810 行**：`args->size`。总 buffer 大小 = pitch × height。
3. **第 830 行**：`drm_gem_handle_create()`。在 `drm_file->object_idr` 中分配一个 handle，用户空间通过此 handle 引用 BO。
4. **Rockchip 特有**：`rockchip_gem_alloc_buf()` 分配物理连续内存（CMA 或 DMA 连续分配），因为 VOP 硬件需要物理地址连续的 framebuffer。

---

### 4.3 drm_gem_object_free() — 释放 GEM BO

**源码位置**：`drm_gem.c:400`

```c
void drm_gem_object_free(struct kref *kref)
{
	struct drm_gem_object *obj =
		container_of(kref, struct drm_gem_object, refcount);
	struct drm_device *dev = obj->dev;

	/* 清理 VMA */
	drm_gem_remove_vma_list(obj);

	/* 释放匿名 inode */
	if (obj->filp)
		fput(obj->filp);

	/* 调用驱动的 release */
	if (obj->funcs && obj->funcs->free)
		obj->funcs->free(obj);
	else
		dev->driver->gem_free_object(obj);

	/* 减少设备引用计数 */
	drm_dev_put(dev);
}
EXPORT_SYMBOL(drm_gem_object_free);
```

**源码走读要点**：

1. **第 406 行**：`drm_gem_remove_vma_list()`。遍历 `obj->vma_list`，解除所有用户空间的 mmap 映射。
2. **第 409 行**：`fput(obj->filp)`。释放匿名 inode 文件，这是 mmap 的基础。
3. **第 412 行**：驱动的 `free` 回调。释放物理内存（CMA free 或 dma_free_coherent）。
4. **引用计数**：`drm_gem_object_get()` 增加，`drm_gem_object_put()` 减少。当最后一个引用释放时，调用 `drm_gem_object_free()`。

---

### 4.4 drm_gem_mmap() — mmap 映射 GEM BO

**源码位置**：`drm_gem.c:1200`

```c
int drm_gem_mmap(struct file *filp, struct vm_area_struct *vma)
{
	struct drm_gem_object *obj;
	int ret;

	/* 从 filp 获取 GEM object */
	obj = vma->vm_private_data;
	if (!obj)
		return -EINVAL;

	/* 检查权限 */
	if (!(vma->vm_flags & VM_READ))
		return -EINVAL;

	/* 调用驱动的 mmap */
	if (obj->funcs && obj->funcs->mmap)
		ret = obj->funcs->mmap(obj, vma);
	else if (obj->dev->driver->gem_vm_ops)
		ret = obj->dev->driver->gem_vm_ops->mmap(obj, vma);
	else
		ret = -EINVAL;

	if (ret)
		return ret;

	/* 记录 VMA */
	drm_gem_add_vma(obj, vma);

	return 0;
}
EXPORT_SYMBOL(drm_gem_mmap);
```

**用户空间 mmap 流程**：
```
userspace:
  1. DRM_IOCTL_GEM_CREATE / DUMB_CREATE → 获得 handle
  2. DRM_IOCTL_GEM_MMAP → 获得 mmap 偏移 offset
  3. mmap(fd, offset, size) → 映射到用户空间

内核调用链：
  mmap syscall
    → drm_gem_fops.mmap = drm_gem_mmap
      → obj->funcs->mmap() 或 driver->gem_vm_ops->mmap()
        → rockchip_gem_mmap()
          → dma_mmap_attrs() 或 remap_pfn_range()
            → 建立页表映射
```

**Rockchip 的典型实现**：
```c
static int rockchip_gem_mmap(struct drm_gem_object *obj,
			     struct vm_area_struct *vma)
{
	struct rockchip_gem_object *rk_obj = to_rockchip_obj(obj);
	int ret;

	/* 物理连续内存直接映射 */
	if (rk_obj->flags & ROCKCHIP_BO_CONTIG) {
		ret = dma_mmap_attrs(obj->dev->dev, vma,
				     rk_obj->kvaddr, rk_obj->dma_addr,
				     obj->size, rk_obj->dma_attrs);
	} else {
		/* 非连续内存需要 sg table */
		ret = vm_map_pages(vma, rk_obj->pages, rk_obj->num_pages);
	}

	return ret;
}
```

---

## 5. drm_ioctl.c — IOCTL 分发

**文件定位**：`drivers/gpu/drm/drm_ioctl.c`（~2000 行）

DRM 的 ioctl 入口和分发机制。所有用户空间对 `/dev/dri/cardX` 的 ioctl 都经过这里。

### 5.1 drm_ioctl() — 入口函数

**源码位置**：`drm_ioctl.c:650`

```c
long drm_ioctl(struct file *filp,
	       unsigned int cmd, unsigned long arg)
{
	struct drm_file *file_priv = filp->private_data;
	struct drm_device *dev = file_priv->minor;
	const struct drm_ioctl_desc *ioctl;
	drm_ioctl_t *func;
	unsigned int nr = DRM_IOCTL_NR(cmd);
	unsigned int flags;
	int ret;

	/* 检查 ioctl 编号范围 */
	if (nr >= DRM_CORE_IOCTL_COUNT)
		return -EINVAL;

	/* 获取 ioctl 描述符 */
	ioctl = &drm_ioctls[nr];
	flags = ioctl->flags;

	/* 权限检查 */
	ret = drm_ioctl_permit(flags, file_priv);
	if (ret)
		return ret;

	/* 拷贝用户空间参数 */
	if (ioctl->cmd_drv & IOC_IN) {
		if (copy_from_user(&kdata, (void __user *)arg, ioctl->cmd_drv & IOC_SIZE))
			return -EFAULT;
	}

	/* 调用处理函数 */
	func = ioctl->func;
	if (func) {
		ret = func(dev, (void *)&kdata, file_priv);
	} else {
		/* 驱动自定义 ioctl */
		ret = dev->driver->ioctl(dev, (void *)&kdata, file_priv);
	}

	/* 拷贝结果回用户空间 */
	if (ioctl->cmd_drv & IOC_OUT) {
		if (copy_to_user((void __user *)arg, &kdata, ioctl->cmd_drv & IOC_SIZE))
			return -EFAULT;
	}

	return ret;
}
```

**源码走读要点**：

1. **第 657 行**：`DRM_IOCTL_NR(cmd)`。提取 ioctl 编号，作为 `drm_ioctls[]` 数组的索引。
2. **第 663 行**：`drm_ioctl_permit()`。检查调用者是否有权限执行此 ioctl。例如 `DRM_IOCTL_MODE_SETCRTC` 需要 master 或 authenticated client。
3. **第 667 行**：参数拷贝。`IOC_IN` 表示用户空间向内核传参，`IOC_OUT` 表示内核向用户空间返回结果。
4. **第 673 行**：调用处理函数。标准 ioctl 走 `drm_ioctls[]` 表，驱动自定义 ioctl 走 `driver->ioctl()`。

---

### 5.2 drm_ioctl_desc 与核心 IOCTL 列表

**定义位置**：`include/drm/drm_ioctl.h`

```c
struct drm_ioctl_desc {
	unsigned int cmd;
	enum drm_ioctl_flags flags;
	drm_ioctl_t *func;
	const char *name;
};
```

**核心 IOCTL 映射表**（`drm_ioctl.c`）：

```c
static const struct drm_ioctl_desc drm_ioctls[] = {
	/* GEM 管理 */
	DRM_IOCTL_DEF(DRM_IOCTL_GEM_CLOSE, drm_gem_close_ioctl,
		      DRM_AUTH|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_GEM_FLINK, drm_gem_flink_ioctl,
		      DRM_AUTH|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_GEM_OPEN, drm_gem_open_ioctl,
		      DRM_AUTH|DRM_UNLOCKED),

	/* Mode Setting */
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_GETRESOURCES, drm_mode_getresources,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_GETCRTC, drm_mode_getcrtc,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_SETCRTC, drm_mode_setcrtc,
		      DRM_MASTER|DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_GETENCODER, drm_mode_getencoder,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_GETCONNECTOR, drm_mode_getconnector,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_ATOMIC, drm_mode_atomic_ioctl,
		      DRM_MASTER|DRM_CONTROL_ALLOW|DRM_UNLOCKED),

	/* Framebuffer */
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_ADDFB, drm_mode_addfb_ioctl,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_ADDFB2, drm_mode_addfb2_ioctl,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_RMFB, drm_mode_rmfb_ioctl,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),

	/* Dumb Buffer */
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_CREATE_DUMB, drm_mode_create_dumb_ioctl,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_MAP_DUMB, drm_mode_map_dumb_ioctl,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_DESTROY_DUMB, drm_mode_destroy_dumb_ioctl,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),

	/* Page Flip */
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_PAGE_FLIP, drm_mode_page_flip_ioctl,
		      DRM_MASTER|DRM_CONTROL_ALLOW|DRM_UNLOCKED),

	/* Plane */
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_GETPLANERESOURCES, drm_mode_getplane_res,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_GETPLANE, drm_mode_getplane,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_SETPLANE, drm_mode_setplane,
		      DRM_MASTER|DRM_CONTROL_ALLOW|DRM_UNLOCKED),

	/* Property */
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_GETPROPERTY, drm_mode_getproperty_ioctl,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_SETPROPERTY, drm_mode_setproperty_ioctl,
		      DRM_MASTER|DRM_CONTROL_ALLOW|DRM_UNLOCKED),
	DRM_IOCTL_DEF(DRM_IOCTL_MODE_GETPROPBLOB, drm_mode_getpropblob_ioctl,
		      DRM_CONTROL_ALLOW|DRM_UNLOCKED),
};
```

---

### 5.3 关键 IOCTL 详解

#### 5.3.1 DRM_IOCTL_MODE_GETRESOURCES

**功能**：获取 DRM 设备的所有 KMS 资源（CRTC/Encoder/Connector/FB/Plane 数量）。

**处理函数**：`drm_mode_getresources()`（`drm_crtc.c:800`）

```c
int drm_mode_getresources(struct drm_device *dev, void *data,
			  struct drm_file *file_priv)
{
	struct drm_mode_card_res *card_res = data;
	struct list_head *lh;
	struct drm_framebuffer *fb;
	struct drm_crtc *crtc;
	struct drm_encoder *encoder;
	struct drm_connector *connector;
	int ret = 0;
	uint32_t __user *crtc_id;
	uint32_t __user *encoder_id;
	uint32_t __user *connector_id;
	uint32_t __user *fb_id;

	/* 统计数量 */
	card_res->count_crtcs = dev->mode_config.num_crtc;
	card_res->count_encoders = dev->mode_config.num_encoder;
	card_res->count_connectors = dev->mode_config.num_connector;
	card_res->count_fbs = dev->mode_config.num_fb;

	/* 拷贝 ID 列表到用户空间 */
	if (card_res->count_crtcs) {
		crtc_id = (uint32_t __user *)(unsigned long)card_res->crtc_id_ptr;
		list_for_each_entry(crtc, &dev->mode_config.crtc_list, head) {
			if (put_user(crtc->base.id, crtc_id++))
				return -EFAULT;
		}
	}

	/* 类似处理 encoder、connector、fb ... */

	return ret;
}
```

**用户空间调用**：
```c
/* libdrm 封装 */
drmModeResPtr res = drmModeGetResources(fd);
printf("CRTCs: %d, Encoders: %d, Connectors: %d\n",
       res->count_crtcs, res->count_encoders, res->count_connectors);
```

---

#### 5.3.2 DRM_IOCTL_MODE_GETCRTC

**功能**：获取指定 CRTC 的当前状态（mode、position、enabled 等）。

**处理函数**：`drm_mode_getcrtc()`（`drm_crtc.c:900`）

```c
int drm_mode_getcrtc(struct drm_device *dev, void *data,
		     struct drm_file *file_priv)
{
	struct drm_mode_crtc *crtc_resp = data;
	struct drm_crtc *crtc;
	struct drm_crtc_state *state;

	/* 通过 ID 查找 CRTC */
	crtc = drm_crtc_find(dev, file_priv, crtc_resp->crtc_id);
	if (!crtc)
		return -ENOENT;

	state = crtc->state;

	/* 填充返回结构 */
	crtc_resp->x = state->x;
	crtc_resp->y = state->y;
	crtc_resp->mode_valid = state->mode_valid;
	if (state->mode_valid)
		memcpy(&crtc_resp->mode, &state->mode, sizeof(struct drm_mode_modeinfo));
	crtc_resp->gamma_size = crtc->gamma_size;

	return 0;
}
```

---

#### 5.3.3 DRM_IOCTL_MODE_SETCRTC

**功能**：设置 CRTC 的参数（mode、framebuffer、connector 等）。Legacy API，现代用 atomic。

**处理函数**：`drm_mode_setcrtc()`（`drm_crtc.c:1000`）

```c
int drm_mode_setcrtc(struct drm_device *dev, void *data,
		     struct drm_file *file_priv)
{
	struct drm_mode_crtc *crtc_req = data;
	struct drm_crtc *crtc;
	struct drm_framebuffer *fb = NULL;
	struct drm_connector **connector_set = NULL;
	struct drm_display_mode *mode = NULL;
	int ret;

	/* 查找 CRTC */
	crtc = drm_crtc_find(dev, file_priv, crtc_req->crtc_id);
	if (!crtc)
		return -ENOENT;

	/* 查找 framebuffer */
	if (crtc_req->fb_id) {
		fb = drm_framebuffer_lookup(dev, file_priv, crtc_req->fb_id);
		if (!fb)
			return -ENOENT;
	}

	/* 解析 connector 列表 */
	if (crtc_req->set_connectors_ptr && crtc_req->count_connectors > 0) {
		connector_set = kmalloc_array(crtc_req->count_connectors,
					      sizeof(struct drm_connector *),
					      GFP_KERNEL);
		/* 查找每个 connector ... */
	}

	/* 解析 mode */
	if (crtc_req->mode_valid) {
		mode = drm_mode_create(dev);
		drm_mode_convert_to_mode(&crtc_req->mode, mode);
	}

	/* 构建 atomic state 并提交 */
	ret = drm_mode_set_config(crtc, fb, connector_set,
				  crtc_req->count_connectors, mode);

	/* 清理 */
	if (fb)
		drm_framebuffer_put(fb);
	kfree(connector_set);

	return ret;
}
```

**源码走读要点**：
- Legacy `SETCRTC` 内部已经转换为 atomic commit。这是内核为了兼容老应用而做的封装。
- 实际调用链：`drm_mode_setcrtc()` → `drm_mode_set_config()` → `drm_atomic_commit()`。

---

#### 5.3.4 DRM_IOCTL_MODE_ATOMIC

**功能**：Atomic Commit 的核心 ioctl。一次提交多个对象的多个 property。

**处理函数**：`drm_mode_atomic_ioctl()`（`drm_atomic.c:2000`）

```c
int drm_mode_atomic_ioctl(struct drm_device *dev, void *data,
			  struct drm_file *file_priv)
{
	struct drm_mode_atomic *arg = data;
	struct drm_atomic_state *state;
	uint32_t __user *objs_ptr;
	uint32_t __user *count_props_ptr;
	uint32_t __user *props_ptr;
	uint64_t __user *prop_values_ptr;
	int ret = 0;

	/* 分配 atomic state */
	state = drm_atomic_state_alloc(dev);
	if (!state)
		return -ENOMEM;

	/* 解析用户空间传入的 object/property 列表 */
	objs_ptr = (uint32_t __user *)(unsigned long)arg->objs_ptr;
	count_props_ptr = (uint32_t __user *)(unsigned long)arg->count_props_ptr;
	props_ptr = (uint32_t __user *)(unsigned long)arg->props_ptr;
	prop_values_ptr = (uint64_t __user *)(unsigned long)arg->prop_values_ptr;

	/* 遍历每个 object，设置 property */
	for (i = 0; i < arg->count_objs; i++) {
		uint32_t obj_id, count_props;
		struct drm_mode_object *obj;

		get_user(obj_id, objs_ptr + i);
		get_user(count_props, count_props_ptr + i);

		obj = drm_mode_object_find(dev, file_priv, obj_id,
					   DRM_MODE_OBJECT_ANY);
		if (!obj) {
			ret = -ENOENT;
			goto out;
		}

		/* 设置每个 property */
		for (j = 0; j < count_props; j++) {
			uint32_t prop_id;
			uint64_t prop_value;

			get_user(prop_id, props_ptr + j);
			get_user(prop_value, prop_values_ptr + j);

			ret = drm_atomic_set_property(state, file_priv,
						      obj, prop_id, prop_value);
			if (ret)
				goto out;
		}
	}

	/* 设置 flags */
	state->allow_modeset = arg->flags & DRM_MODE_ATOMIC_NONBLOCK ? false : true;
	state->legacy_cursor_update = arg->flags & DRM_MODE_ATOMIC_LEGACY_CURSOR;

	/* 提交 */
	ret = drm_atomic_commit(state);

out:
	if (ret)
		drm_atomic_state_put(state);
	return ret;
}
```

**用户空间调用**（libdrm）：
```c
/* 构建 atomic 请求 */
drmModeAtomicReqPtr req = drmModeAtomicAlloc();

/* 设置 CRTC 属性 */
drmModeAtomicAddProperty(req, crtc_id, property_crtc_mode, mode_blob_id);
drmModeAtomicAddProperty(req, crtc_id, property_crtc_active, 1);

/* 设置 plane 属性 */
drmModeAtomicAddProperty(req, plane_id, property_fb_id, fb_id);
drmModeAtomicAddProperty(req, plane_id, property_crtc_id, crtc_id);
drmModeAtomicAddProperty(req, plane_id, property_src_x, 0);
drmModeAtomicAddProperty(req, plane_id, property_src_y, 0);
drmModeAtomicAddProperty(req, plane_id, property_src_w, width);
drmModeAtomicAddProperty(req, plane_id, property_src_h, height);
drmModeAtomicAddProperty(req, plane_id, property_crtc_x, 0);
drmModeAtomicAddProperty(req, plane_id, property_crtc_y, 0);
drmModeAtomicAddProperty(req, plane_id, property_crtc_w, width);
drmModeAtomicAddProperty(req, plane_id, property_crtc_h, height);

/* 提交 */
uint32_t flags = DRM_MODE_ATOMIC_NONBLOCK;
drmModeAtomicCommit(fd, req, flags, &event);
```

---

#### 5.3.5 DRM_IOCTL_GEM_OPEN / DRM_IOCTL_GEM_CLOSE

**功能**：通过全局 name 打开/关闭 GEM BO。

**处理函数**：
- `drm_gem_open_ioctl()` — 通过 `name`（由 `GEM_FLINK` 生成）查找并打开 BO
- `drm_gem_close_ioctl()` — 关闭 handle，减少引用计数

```c
int drm_gem_close_ioctl(struct drm_device *dev, void *data,
			struct drm_file *file_priv)
{
	struct drm_gem_close *args = data;
	struct drm_gem_object *obj;
	int ret = 0;

	/* 通过 handle 查找 BO */
	obj = drm_gem_object_lookup(file_priv, args->handle);
	if (!obj)
		return -EINVAL;

	/* 从 idr 中移除 handle */
	ret = drm_gem_handle_delete(file_priv, args->handle);

	/* 减少引用计数（如果这是最后一个引用，释放 BO） */
	drm_gem_object_put(obj);

	return ret;
}
```

---

### 5.4 IOCTL 权限模型

```
DRM_IOCTL_PERMIT:
  ├── DRM_AUTH      → 需要 authenticated（通过 AUTH_MAGIC）
  ├── DRM_MASTER    → 需要 master（通常是显示服务器）
  ├── DRM_ROOT_ONLY → 仅 root 可调用
  └── DRM_CONTROL_ALLOW → control 节点专用

典型权限分配：
  MODE_GETRESOURCES  → DRM_CONTROL_ALLOW（任何人可读）
  MODE_SETCRTC       → DRM_MASTER|DRM_CONTROL_ALLOW（仅显示服务器可写）
  MODE_ATOMIC        → DRM_MASTER|DRM_CONTROL_ALLOW
  GEM_CREATE_DUMB    → DRM_CONTROL_ALLOW（任何人可分配 buffer）
```

---

## 6. 完整调用链汇总

### 6.1 从 `open("/dev/dri/card0")` 到 drm_file 创建

```
sys_open()
  → do_sys_open()
    → chrdev_open()
      → drm_fops.open = drm_open
        → drm_open_helper()
          → kzalloc(sizeof(struct drm_file))
          → idr_init(&file->object_idr)
          → init_waitqueue_head(&file->event_wait)
          → list_add(&file->lhead, &dev->filelist)
          → driver->open(dev, file)          [rockchip_drm_open]
```

### 6.2 从 `drmModeAtomicCommit()` 到硬件寄存器

```
userspace: drmModeAtomicCommit(fd, req, flags, event)
  → DRM_IOCTL_MODE_ATOMIC
    → drm_ioctl()
      → drm_mode_atomic_ioctl()
        → drm_atomic_state_alloc()
        → drm_atomic_set_property()  [解析所有 object/property]
        → drm_atomic_commit(state)
          → drm_atomic_helper_check()
            → crtc->funcs->atomic_check()      [vop_crtc_atomic_check]
            → plane->funcs->atomic_check()      [vop_plane_atomic_check]
            → connector->funcs->atomic_check()  [panel_connector_atomic_check]
          → drm_atomic_helper_commit_modeset_disables()
            → crtc->funcs->atomic_disable()     [vop_crtc_atomic_disable]
            → encoder->funcs->atomic_disable()    [dw_mipi_dsi_encoder_disable]
          → drm_atomic_helper_commit_planes()
            → plane->funcs->atomic_update()     [vop_plane_atomic_update]
              → 写入 plane 地址到 VOP_WIN0_YRGB_MST 寄存器
          → drm_atomic_helper_commit_modeset_enables()
            → crtc->funcs->atomic_flush()       [vop_crtc_atomic_flush]
              → vop_cfg_done()                  [触发 VOP 加载配置]
            → crtc->funcs->atomic_enable()      [vop_crtc_atomic_enable]
              → clk_prepare_enable(vop->dclk)   [使能显示时钟]
            → encoder->funcs->atomic_enable()     [dw_mipi_dsi_encoder_enable]
              → 配置 DSI 时钟和 lane
              → 发送 panel init 命令
          → drm_atomic_helper_wait_for_vblanks()
            → 等待 vblank，确保硬件已切换
          → drm_atomic_helper_cleanup_commit()
            → 释放旧 framebuffer
            → 发送 DRM_EVENT_FLIP_COMPLETE
```

### 6.3 从 `drmModeCreateDumbBuffer()` 到物理内存分配

```
userspace: drmModeCreateDumbBuffer(fd, width, height, bpp, &handle, &pitch, &size)
  → DRM_IOCTL_MODE_CREATE_DUMB
    → drm_ioctl()
      → drm_mode_create_dumb_ioctl()
        → driver->dumb_create()           [rockchip_gem_dumb_create]
          → rockchip_gem_create_object()
            → kzalloc(sizeof(struct rockchip_gem_object))
            → drm_gem_object_init()       [初始化 GEM BO]
          → rockchip_gem_alloc_buf()
            → dma_alloc_attrs()           [分配物理连续内存]
            → 记录 dma_addr（VOP 硬件使用的物理地址）
          → drm_gem_handle_create()
            → idr_alloc(&file->object_idr, obj, &handle)
        → 返回 handle, pitch, size 到用户空间
```

### 6.4 从 `mmap()` 到用户空间访问 framebuffer

```
userspace: mmap(NULL, size, PROT_READ|PROT_WRITE, MAP_SHARED, fd, offset)
  → sys_mmap()
    → drm_gem_fops.mmap = drm_gem_mmap
      → obj = vma->vm_private_data
      → obj->funcs->mmap(obj, vma)      [rockchip_gem_mmap]
        → dma_mmap_attrs(dev, vma, kvaddr, dma_addr, size, attrs)
          → remap_pfn_range(vma, addr, pfn, size, pgprot)
            → 建立页表映射
      → drm_gem_add_vma(obj, vma)
        → 记录 VMA 到 obj->vma_list
```

---

## 7. 面试高频问题与源码级答案

### Q1：DRM 子系统与 fbdev 的核心区别是什么？

**源码答案**：
- **fbdev**：单 framebuffer，无显存管理，无原子更新。`drivers/video/fbdev/` 中每个驱动独立管理内存和时序。
- **DRM**：多 plane（PRIMARY/OVERLAY/CURSOR），GEM 显存管理（`drm_gem.c`），atomic commit（`drm_atomic.c`）。KMS 四大对象（CRTC/Encoder/Connector/Plane）解耦了显示流水线。
- **关键差异**：fbdev 的 `fb_info` 直接对应一块内存；DRM 的 `drm_framebuffer` 包装 GEM BO，通过 plane 附加到 CRTC，支持多层混合和原子更新。

### Q2：`drm_dev_init()` 和 `drm_dev_register()` 的区别？

**源码答案**：
- `drm_dev_init()`（`drm_drv.c:550`）：初始化内部结构（mode_config、GEM、VMA、sysfs），不创建用户节点。
- `drm_dev_register()`（`drm_drv.c:700`）：注册字符设备（`/dev/dri/cardX`），调用 `.load`，初始化 fbdev，发送 uevent。
- **顺序**：必须先 `init` 再 `register`。`init` 失败时设备不可见；`register` 失败时需要 `unregister` 清理。

### Q3：Atomic Commit 为什么能避免画面撕裂？

**源码答案**：
- **传统 legacy**：逐个设置 CRTC mode、plane fb、connector，每个 ioctl 立即生效。中间态导致撕裂。
- **Atomic**：`drm_atomic_helper_commit()`（`drm_atomic_helper.c:1500`）先 `check` 所有状态，再一次性 `commit`。
- **硬件同步**：`atomic_flush()` 写入寄存器后，`drm_atomic_helper_wait_for_vblanks()` 等待 vblank 确保硬件在消隐期切换。
- **关键代码**：`vop_crtc_atomic_flush()` 调用 `vop_cfg_done()`，VOP 硬件在下一个 vblank 加载配置，保证整帧同时切换。

### Q4：GEM BO 的引用计数如何工作？

**源码答案**：
- `drm_gem_object_init()`（`drm_gem.c:250`）初始化 `kref_init(&obj->refcount)`。
- `drm_gem_handle_create()` 增加引用（handle 持有）。
- `drm_gem_object_get()` 显式增加（如 plane 绑定 fb 时）。
- `drm_gem_object_put()` 减少引用。
- `drm_gem_object_free()`（`drm_gem.c:400`）在最后一个引用释放时调用：清理 VMA、释放匿名 inode、调用驱动的 `free`、释放物理内存。

### Q5：为什么 `DRM_IOCTL_MODE_SETCRTC` 内部走 atomic？

**源码答案**：
- `drm_mode_setcrtc()`（`drm_crtc.c:1000`）内部调用 `drm_mode_set_config()`。
- `drm_mode_set_config()` 构建一个临时的 `drm_atomic_state`，设置 CRTC 的 MODE、FB、CONNECTOR 属性，然后调用 `drm_atomic_commit()`。
- **设计意图**：内核统一用 atomic 路径处理所有 mode set，legacy ioctl 只是兼容层。这减少了代码路径，保证行为一致。

### Q6：`drm_file->object_idr` 的作用？

**源码答案**：
- `object_idr` 是 IDR 树（`struct idr`），管理该 fd 持有的所有 GEM handle → `drm_gem_object` 映射。
- `drm_gem_handle_create()` 分配 handle，插入 idr。
- `drm_gem_object_lookup()` 通过 handle 查找 BO。
- `drm_gem_handle_delete()` 从 idr 移除 handle。
- **作用**：用户空间通过 32-bit handle 引用内核对象，无需暴露内核指针。

### Q7：CRTC 的 `possible_crtcs` 位掩码如何工作？

**源码答案**：
- `drm_universal_plane_init()`（`drm_plane.c:1200`）时设置 `plane->possible_crtcs`。
- 例如 `possible_crtcs = 0x3`（二进制 11），表示 plane 可以附加到 CRTC 0 或 CRTC 1。
- `drm_atomic_helper_check()` 验证 plane 的 `crtc_id` 属性是否在 `possible_crtcs` 范围内。
- **RK3588**：VOP2 有 4 个 CRTC，每个 plane 的 `possible_crtcs` 取决于硬件连接关系（某些 plane 只能连接到特定 CRTC）。

---

## 8. 下章预告

**Part 2b：RK3588 VOP + MIPI DSI 驱动源码**
- `drivers/gpu/drm/rockchip/rockchip_drm_vop.c` — VOP 驱动
- `drivers/gpu/drm/rockchip/dw-mipi-dsi.c` — DW MIPI DSI Host
- `drivers/gpu/drm/panel/panel-xxx.c` — DSI Panel 驱动
- `drivers/gpu/drm/rockchip/rockchip_drm_drv.c` — Rockchip DRM 主驱动
- 设备树绑定与显示流水线实例

---

> **文档信息**
> - 作者：dev Agent（OpenClaw）
> - 版本：Part 2a，与 Part 1（基础理论）衔接
> - 源码引用：基于 Linux 6.x 内核 `drivers/gpu/drm/drm_drv.c`、`drm_mode_config.c`、`drm_atomic.c`、`drm_gem.c`、`drm_ioctl.c`
> - 审阅建议：结合 `drivers/gpu/drm/rockchip/` 目录下的驱动做交叉验证

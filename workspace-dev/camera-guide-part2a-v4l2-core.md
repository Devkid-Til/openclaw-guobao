# Linux 嵌入式 Camera 面试指南 — Part 2a：V4L2 核心源码走读

> **面向读者**：Suhppi（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从内核源码级理解 V4L2 核心机制，建立从 `ioctl()` 到硬件 DMA 的完整调用链认知
> **深度要求**：不仅讲"是什么"，更讲"内核在哪一行代码、为什么这样实现"
> **源码基线**：Linux 6.x 内核 `drivers/media/v4l2-core/` 与 `drivers/media/common/videobuf2/`

---

## 0. 本部分知识结构

```
Userspace ioctl
       │
       ▼
┌─────────────────────────────────────────┐
│  v4l2-ioctl.c  →  video_ioctl2()        │  ← ioctl 入口 + 参数拷贝
│     → __video_do_ioctl()                │  ← 查表分发到 v4l2_ioctl_ops
│     → v4l2_ioctls[]                     │
└─────────────────────────────────────────┘
       │
       ▼
┌─────────────────────────────────────────┐
│  videobuf2-v4l2.c                       │  ← V4L2 适配层
│  vb2_ioctl_reqbufs / qbuf / dqbuf ...   │  ← 权限检查、flag 处理
│     → vb2_core_reqbufs / qbuf / dqbuf   │  ← 进入 VB2 核心
└─────────────────────────────────────────┘
       │
       ▼
┌─────────────────────────────────────────┐
│  videobuf2-core.c                       │  ← VB2 核心状态机 + 内存管理
│  vb2_core_queue_init / reqbufs / qbuf   │  ← buffer 生命周期管理
│  vb2_core_streamon / streamoff            │  ← streaming 控制
│     → vb2_ops (driver callbacks)        │  ← buf_queue / start_streaming
│     → vb2_mem_ops (allocator)             │  ← mmap / userptr / dmabuf
└─────────────────────────────────────────┘
       │
       ▼
┌─────────────────────────────────────────┐
│  v4l2-dev.c                             │  ← video_device 注册
│  video_register_device() → /dev/videoX  │
│  v4l2_device_register()                 │  ← 子设备链表管理
└─────────────────────────────────────────┘
       │
       ▼
┌─────────────────────────────────────────┐
│  v4l2-subdev.c                          │  ← v4l2_subdev 抽象
│  v4l2_subdev_init() / v4l2_subdev_call()│  ← sensor/isp bridge 调用
│  v4l2_subdev_link_validate()            │  ← pipeline 格式一致性检查
└─────────────────────────────────────────┘
```

---

## 1. videobuf2 核心：buffer 的生命周期与状态机

**文件定位**：`drivers/media/common/videobuf2/videobuf2-core.c`（~3000 行）

VB2 是 V4L2 的 buffer 管理核心，负责：
- 内存分配（MMAP / USERPTR / DMABUF 三种模型）
- buffer 状态机维护
- streaming 启停协调
- 驱动回调的生命周期管理

### 1.1 vb2_core_queue_init() — Queue 初始化

**源码位置**：`videobuf2-core.c:2430`

```c
int vb2_core_queue_init(struct vb2_queue *q)
{
	/*
	 * Sanity check: 驱动必须提供的最小 ops 集合
	 */
	if (WARN_ON(!q) 			||
	    WARN_ON(!q->ops)			||
	    WARN_ON(!q->mem_ops)		||
	    WARN_ON(!q->type)			||
	    WARN_ON(!q->io_modes)		||
	    WARN_ON(!q->ops->queue_setup)	||  /* 必须能回答"要多少 buffer" */
	    WARN_ON(!q->ops->buf_queue))		  /* 必须能把 buffer 交给驱动 */
		return -EINVAL;

	/* Request API 与 min_buffers_needed 互斥 */
	if (WARN_ON(q->requires_requests && !q->supports_requests))
		return -EINVAL;
	if (WARN_ON(q->supports_requests && q->min_buffers_needed))
		return -EINVAL;

	/* 初始化链表与同步原语 */
	INIT_LIST_HEAD(&q->queued_list);	/* 用户已入队、驱动未处理的 buffer */
	INIT_LIST_HEAD(&q->done_list);		/* 驱动已完成、待用户出队的 buffer */
	spin_lock_init(&q->done_lock);		/* done_list 的并发保护 */
	mutex_init(&q->mmap_lock);		/* mmap 与 queue 操作的互斥 */
	init_waitqueue_head(&q->done_wq);	/* poll / dqbuf 的等待队列 */

	q->memory = VB2_MEMORY_UNKNOWN;

	/* 默认 buffer 结构大小 */
	if (q->buf_struct_size == 0)
		q->buf_struct_size = sizeof(struct vb2_buffer);

	/* DMA 方向推断 */
	if (q->bidirectional)
		q->dma_dir = DMA_BIDIRECTIONAL;
	else
		q->dma_dir = q->is_output ? DMA_TO_DEVICE : DMA_FROM_DEVICE;

	/* 自动生成 queue 名字 */
	if (q->name[0] == '\0')
		 snprintf(q->name, sizeof(q->name), "%s-%p",
			  q->is_output ? "out" : "cap", q);

	return 0;
}
EXPORT_SYMBOL_GPL(vb2_core_queue_init);
```

**源码走读要点**：

1. **第 2439 行**：`queue_setup` 和 `buf_queue` 是驱动必须实现的最小 ops 集合。`queue_setup` 用于协商 buffer 数量/平面数/大小；`buf_queue` 用于把 buffer 交给驱动 DMA。
2. **第 2450 行**：Request API（用于请求式 pipeline 调度）要求 `min_buffers_needed == 0`，因为请求入队不能失败。
3. **第 2467 行**：`dma_dir` 自动推断——capture 队列是 `DMA_FROM_DEVICE`，output 队列是 `DMA_TO_DEVICE`。

**调用链**（从驱动视角）：
```
driver probe()
  → vb2_queue_init(q)
    → vb2_queue_init_name(q, NULL)       [videobuf2-v4l2.c:932]
      → vb2_core_queue_init(q)           [videobuf2-core.c:2430]
```

---

### 1.2 vb2_core_reqbufs() — REQBUFS 的内核后端

**源码位置**：`videobuf2-core.c:796`

```c
int vb2_core_reqbufs(struct vb2_queue *q, enum vb2_memory memory,
		     unsigned int flags, unsigned int *count)
{
	unsigned int num_buffers, allocated_buffers;
	unsigned int num_planes = 0;
	unsigned int plane_sizes[VB2_MAX_PLANES] = { };
	bool non_coherent_mem = flags & V4L2_MEMORY_FLAG_NON_COHERENT;
	int ret;

	/* 如果已有 buffer，先释放 */
	if (q->num_buffers && memory != q->memory) {
		/* ... 释放逻辑 ... */
		__vb2_queue_cancel(q);
		ret = __vb2_queue_free(q, q->num_buffers);
		if (ret)
			return ret;
	}
	if (*count == 0)
		return 0;

	/* 约束 buffer 数量 */
	num_buffers = max_t(unsigned int, *count, q->min_buffers_needed);
	num_buffers = min_t(unsigned int, num_buffers, VB2_MAX_FRAME);

	mutex_lock(&q->mmap_lock);
	q->memory = memory;
	mutex_unlock(&q->mmap_lock);
	set_queue_coherency(q, non_coherent_mem);

	/*
	 * 第 1 步：询问驱动"你想要多少 buffer、多少 plane、每个多大"
	 */
	ret = call_qop(q, queue_setup, q, &num_buffers,
		       &num_planes, plane_sizes, q->alloc_devs);
	if (ret)
		goto error;

	/* 驱动必须设置 num_planes */
	if (WARN_ON(!num_planes))
		return -EINVAL;

	/*
	 * 第 2 步：分配 buffer 结构 + 视频内存
	 */
	allocated_buffers = __vb2_queue_alloc(q, memory, num_buffers,
				      num_planes, plane_sizes);
	if (allocated_buffers == 0) {
		ret = -ENOMEM;
		goto error;
	}

	/* 分配数量 < 驱动最低要求 → 失败 */
	if (allocated_buffers < q->min_buffers_needed)
		ret = -ENOMEM;

	/* 第 3 步：如果实际分配 < 请求，再次询问驱动是否接受 */
	if (!ret && allocated_buffers < num_buffers) {
		num_buffers = allocated_buffers;
		num_planes = 0;  /* 0 表示这是 reqbufs 而非 create_bufs */
		ret = call_qop(q, queue_setup, q, &num_buffers,
			       &num_planes, plane_sizes, q->alloc_devs);
	}

	mutex_lock(&q->mmap_lock);
	q->num_buffers = allocated_buffers;
	if (ret < 0) {
		__vb2_queue_free(q, allocated_buffers);
		mutex_unlock(&q->mmap_lock);
		return ret;
	}
	mutex_unlock(&q->mmap_lock);

	*count = allocated_buffers;
	q->waiting_for_buffers = !q->is_output;
	return 0;

error:
	mutex_lock(&q->mmap_lock);
	q->memory = VB2_MEMORY_UNKNOWN;
	mutex_unlock(&q->mmap_lock);
	return ret;
}
EXPORT_SYMBOL_GPL(vb2_core_reqbufs);
```

**源码走读要点**：

1. **第 796 行入口**：这是 `VIDIOC_REQBUFS` ioctl 的最终落脚点。用户请求 `count` 个 buffer，内核实际可能分配更少。
2. **两次 `queue_setup` 调用**：
   - 第一次：用户请求 → 驱动返回"我需要 num_buffers 个、num_planes 平面、plane_sizes[] 大小"
   - 第二次（可选）：如果实际分配更少，再次询问驱动"给你 allocated_buffers 个，你接受吗？"
3. **`num_planes = 0` 的信号**：第二次调用时 `num_planes = 0` 是 reqbufs 与 create_bufs 的区分标志，驱动可以据此改变行为。
4. **`__vb2_queue_alloc()`**（`videobuf2-core.c:406`）：
   - 分配 `vb2_buffer` 结构体（kzalloc）
   - 对每个 MMAP buffer，调用 `mem_ops->alloc()` 分配物理内存
   - 对每个 buffer 调用驱动的 `buf_init` 回调

**调用链**（从 userspace 到核心）：
```
userspace: ioctl(fd, VIDIOC_REQBUFS, &req)
  → v4l2_ioctl()                    [v4l2-dev.c]
    → video_ioctl2()                [v4l2-ioctl.c:3428]
      → __video_do_ioctl()          [v4l2-ioctl.c:2965]
        → v4l2_ioctls[] 查表
          → v4l_reqbufs()           [v4l2-ioctl.c]
            → ops->vidioc_reqbufs() [driver's v4l2_ioctl_ops]
              → vb2_ioctl_reqbufs() [videobuf2-v4l2.c]
                → vb2_core_reqbufs() [videobuf2-core.c:796]
                  → call_qop(queue_setup)  → driver
                  → __vb2_queue_alloc()    → kzalloc + mem_ops->alloc
                  → call_vb_qop(buf_init)  → driver
```

---

### 1.3 vb2_core_qbuf() / vb2_core_dqbuf() — 入队与出队

#### 1.3.1 vb2_core_qbuf()

**源码位置**：`videobuf2-core.c:1708`

```c
int vb2_core_qbuf(struct vb2_queue *q, unsigned int index, void *pb,
		  struct media_request *req)
{
	struct vb2_buffer *vb;
	enum vb2_buffer_state orig_state;
	int ret;

	if (index >= q->num_buffers) {
		 dprintk(q, 1, "index out of range\n");
		 return -EINVAL;
	}

	vb = q->bufs[index];

	/* 状态检查：只能从 DEQUEUED 或 IN_REQUEST 状态入队 */
	if (vb->state != VB2_BUF_STATE_DEQUEUED &&
	    vb->state != VB2_BUF_STATE_IN_REQUEST) {
		 dprintk(q, 1, "invalid buffer state %s\n",
			 vb2_state_name(vb->state));
		 return -EINVAL;
	}

	/* buf_prepare: 内存同步、plane 参数校验 */
	ret = __buf_prepare(vb);
	if (ret)
		return ret;

	/* 加入 queued_list */
	orig_state = vb->state;
	list_add_tail(&vb->queued_entry, &q->queued_list);
	q->queued_count++;
	q->waiting_for_buffers = false;
	vb->state = VB2_BUF_STATE_QUEUED;

	trace_vb2_qbuf(q, vb);

	/* 如果 streaming 已启动，立刻把 buffer 交给驱动 */
	if (q->start_streaming_called)
		__enqueue_in_driver(vb);

	/* 填充用户空间可见的 buffer 信息 */
	if (pb)
		call_void_bufop(q, fill_user_buffer, vb, pb);

	/*
	 * 如果 streaming 已开启但 start_streaming 尚未调用
	 *（因为 buffer 数量不足 min_buffers_needed），
	 * 现在 buffer 够了，启动 streaming。
	 */
	if (q->streaming && !q->start_streaming_called &&
	    q->queued_count >= q->min_buffers_needed) {
		ret = vb2_start_streaming(q);
		if (ret) {
			/* 启动失败，把 buffer 退回 DEQUEUED */
			list_del(&vb->queued_entry);
			q->queued_count--;
			vb->state = orig_state;
			return ret;
		}
	}

	return 0;
}
EXPORT_SYMBOL_GPL(vb2_core_qbuf);
```

**源码走读要点**：

1. **第 1720 行**：状态机约束——只有 `DEQUEUED` 或 `IN_REQUEST` 状态的 buffer 才能入队。若 buffer 处于 `QUEUED`/`ACTIVE`/`DONE` 状态入队会返回 `-EINVAL`。
2. **第 1728 行**：`__buf_prepare()` 根据 memory 类型做不同准备：
   - MMAP：检查 plane 参数、sync
   - USERPTR：重新获取用户空间地址对应的 struct page
   - DMABUF：attach/import dmabuf
3. **第 1745 行**：`__enqueue_in_driver(vb)` 调用驱动的 `buf_queue` 回调，把 buffer 推入驱动的 DMA 队列。此时 buffer 状态变为 `ACTIVE`。
4. **第 1753 行**：延迟启动机制。如果用户先 `qbuf` 了 N 个 buffer 再调用 `streamon`，`streamon` 时因 buffer 不足不会立即启动；直到后续 `qbuf` 使 `queued_count >= min_buffers_needed`，才会在这里自动调用 `vb2_start_streaming()`。

#### 1.3.2 vb2_core_dqbuf()

**源码位置**：`videobuf2-core.c:1967`

```c
int vb2_core_dqbuf(struct vb2_queue *q, unsigned int *pindex, void *pb,
		   bool nonblocking)
{
	struct vb2_buffer *vb = NULL;
	int ret;

	/* 从 done_list 等待/获取一个已完成 buffer */
	ret = __vb2_get_done_vb(q, &vb, pb, nonblocking);
	if (ret < 0)
		return ret;

	switch (vb->state) {
	case VB2_BUF_STATE_DONE:
		 dprintk(q, 3, "returning done buffer\n");
		 break;
	case VB2_BUF_STATE_ERROR:
		 dprintk(q, 3, "returning done buffer with errors\n");
		 break;
	default:
		 return -EINVAL;
	}

	/* buf_finish: 反向 cache sync（MMAP 时通常是 invalidate） */
	call_void_vb_qop(vb, buf_finish, vb);
	vb->prepared = 0;

	if (pindex)
		*pindex = vb->index;

	/* 填充用户空间信息 */
	if (pb)
		call_void_bufop(q, fill_user_buffer, vb, pb);

	/* 从 queued_list 移除 */
	list_del(&vb->queued_entry);
	q->queued_count--;

	trace_vb2_dqbuf(q, vb);

	/* 回到 DEQUEUED 状态 */
	__vb2_dqbuf(vb);

	return 0;
}
EXPORT_SYMBOL_GPL(vb2_core_dqbuf);
```

**源码走读要点**：

1. **第 1972 行**：`__vb2_get_done_vb()` 从 `done_list` 获取 buffer。若 `nonblocking=false` 且 list 为空，则在 `done_wq` 上睡眠等待驱动完成处理。
2. **第 1983 行**：`buf_finish` 回调。对于 capture 场景，驱动在 `vb2_buffer_done()` 前已完成 DMA，这里通常做 `dma_sync_single_for_cpu()`（cache invalidate），确保 CPU 读到的数据一致。
3. **第 1999 行**：`__vb2_dqbuf()` 把状态重置为 `VB2_BUF_STATE_DEQUEUED`，并通过 `call_void_bufop(init_buffer)` 重置 buffer 的 userspace 可见字段。

**调用链**：
```
userspace: ioctl(fd, VIDIOC_QBUF, &buf)
  → video_ioctl2()
    → v4l_qbuf()            [v4l2-ioctl.c]
      → ops->vidioc_qbuf()
        → vb2_ioctl_qbuf()  [videobuf2-v4l2.c]
          → vb2_qbuf()      [videobuf2-v4l2.c]
            → vb2_core_qbuf() [videobuf2-core.c:1708]
              → __buf_prepare()
              → __enqueue_in_driver() → call_vb_qop(buf_queue) → driver

userspace: ioctl(fd, VIDIOC_DQBUF, &buf)
  → ... 
    → vb2_ioctl_dqbuf()
      → vb2_dqbuf()
        → vb2_core_dqbuf() [videobuf2-core.c:1967]
          → __vb2_get_done_vb()  ← 等待/获取 done_list
          → call_vb_qop(buf_finish)
          → __vb2_dqbuf()        ← 回到 DEQUEUED
```

---

### 1.4 vb2_core_streamon() / vb2_core_streamoff() — Streaming 控制

#### 1.4.1 vb2_core_streamon()

**源码位置**：`videobuf2-core.c:2130`

```c
int vb2_core_streamon(struct vb2_queue *q, unsigned int type)
{
	int ret;

	if (type != q->type)
		return -EINVAL;
	if (q->streaming)
		return 0;  /* 已经 streamon */
	if (!q->num_buffers)
		return -EINVAL;
	if (q->num_buffers < q->min_buffers_needed)
		return -EINVAL;

	/*
	 * 如果已 queue 的 buffer 数量满足最低要求，启动 streaming。
	 * 否则 streaming 标记置 1，延迟到后续 qbuf 时自动启动。
	 */
	if (q->queued_count >= q->min_buffers_needed) {
		ret = v4l_vb2q_enable_media_source(q);
		if (ret)
			return ret;
		ret = vb2_start_streaming(q);
		if (ret)
			return ret;
	}

	q->streaming = 1;
	return 0;
}
EXPORT_SYMBOL_GPL(vb2_core_streamon);
```

#### 1.4.2 vb2_start_streaming()（内部实现）

**源码位置**：`videobuf2-core.c:1571`

```c
static int vb2_start_streaming(struct vb2_queue *q)
{
	struct vb2_buffer *vb;
	int ret;

	/* 把 queued_list 中所有 buffer 推给驱动 */
	list_for_each_entry(vb, &q->queued_list, queued_entry)
		__enqueue_in_driver(vb);

	/* 调用驱动的 start_streaming */
	q->start_streaming_called = 1;
	ret = call_qop(q, start_streaming, q,
		       atomic_read(&q->owned_by_drv_count));
	if (!ret)
		return 0;

	q->start_streaming_called = 0;

	/* 驱动启动失败，回收 ACTIVE 状态的 buffer */
	if (WARN_ON(atomic_read(&q->owned_by_drv_count))) {
		for (i = 0; i < q->num_buffers; ++i) {
			vb = q->bufs[i];
			if (vb->state == VB2_BUF_STATE_ACTIVE)
				vb2_buffer_done(vb, VB2_BUF_STATE_QUEUED);
		}
	}
	return ret;
}
```

#### 1.4.3 vb2_core_streamoff()

**源码位置**：`videobuf2-core.c:2171`

```c
int vb2_core_streamoff(struct vb2_queue *q, unsigned int type)
{
	if (type != q->type)
		return -EINVAL;

	/*
	 * 停止 streaming，回收所有 buffer。
	 * 即使 q->streaming == 0 也执行：处理只 qbuf 没 streamon 的情况。
	 */
	__vb2_queue_cancel(q);
	q->waiting_for_buffers = !q->is_output;
	q->last_buffer_dequeued = false;

	return 0;
}
EXPORT_SYMBOL_GPL(vb2_core_streamoff);
```

**`__vb2_queue_cancel()` 内部逻辑**（`videobuf2-core.c:2030`）：
- 对每个 `ACTIVE` 状态的 buffer，强制调用 `vb2_buffer_done(vb, VB2_BUF_STATE_ERROR)`
- 对每个 `QUEUED` 状态的 buffer，调用 `__vb2_dqbuf()` 退回 `DEQUEUED`
- 调用驱动的 `stop_streaming`
- 重置 `streaming = 0`, `start_streaming_called = 0`

**源码走读要点**：

1. **streamon 的延迟启动**：如果调用 `streamon` 时 `queued_count < min_buffers_needed`，`streaming` 标记置 1，但不调用 `start_streaming`。后续 `qbuf` 达到阈值时自动触发。
2. **start_streaming 失败处理**：若驱动返回错误，vb2 会检查 `owned_by_drv_count`（驱动持有的 ACTIVE buffer 计数），若不为零则强制回收。这是防御性设计，防止驱动有 bug 时 buffer 泄漏。
3. **streamoff 的彻底性**：`__vb2_queue_cancel` 会强制把所有 buffer 从驱动和 vb2 队列中移除，回到 `DEQUEUED` 状态。这是保证用户能 `munmap` 的前提。

---

### 1.5 Buffer 状态机详解

**状态定义**（`include/media/videobuf2-core.h`）：

```c
enum vb2_buffer_state {
	VB2_BUF_STATE_DEQUEUED,	/* 用户持有，未交给驱动 */
	VB2_BUF_STATE_IN_REQUEST,	/* 已绑定到 request，尚未入队 */
	VB2_BUF_STATE_PREPARING,	/* 正在 prepare（短暂中间态） */
	VB2_BUF_STATE_QUEUED,		/* 已在 vb2 queued_list，未交给驱动 */
	VB2_BUF_STATE_ACTIVE,		/* 已交给驱动，驱动正在 DMA */
	VB2_BUF_STATE_DONE,		/* 驱动完成，在 done_list 等待 dqbuf */
	VB2_BUF_STATE_ERROR,		/* 驱动完成但出错了 */
};
```

**状态转换图**：

```
                    ┌─────────────────────────────────────┐
                    │                                     │
                    ▼                                     │
┌──────────┐   qbuf()   ┌──────────┐   streamon/qbuf   ┌──────────┐
│ DEQUEUED │ ──────────▶│  QUEUED  │ ─────────────────▶│  ACTIVE  │
│          │◀───────────│          │◀──────────────────│          │
│ (用户持有)│   dqbuf()  │(vb2队列中)│  vb2_buffer_done()│ (驱动持有)│
└──────────┘            └──────────┘                   └────┬─────┘
     ▲                                                    │
     │                                                    │ driver DMA complete
     │                                                    ▼
     │                                             ┌──────────┐
     │                                             │   DONE   │
     │                                             │  / ERROR │
     │                                             └────┬─────┘
     │                                                  │
     └──────────────────────────────────────────────────┘
                         dqbuf()
```

**关键转换的源码位置**：

| 转换 | 触发条件 | 源码位置 |
|------|----------|----------|
| DEQUEUED → QUEUED | `vb2_core_qbuf()` | `videobuf2-core.c:1739` |
| QUEUED → ACTIVE | `__enqueue_in_driver()` | `videobuf2-core.c:1395` |
| ACTIVE → DONE | `vb2_buffer_done(vb, DONE)` | `videobuf2-core.c:1058` |
| ACTIVE → ERROR | `vb2_buffer_done(vb, ERROR)` | `videobuf2-core.c:1058` |
| ACTIVE → QUEUED | `vb2_buffer_done(vb, QUEUED)` | `videobuf2-core.c:1058` |
| DONE/ERROR → DEQUEUED | `vb2_core_dqbuf()` | `videobuf2-core.c:1994` |

**`vb2_buffer_done()` 源码**（`videobuf2-core.c:1058`）：

```c
void vb2_buffer_done(struct vb2_buffer *vb, enum vb2_buffer_state state)
{
	struct vb2_queue *q = vb->vb2_queue;
	unsigned long flags;

	/* 只能对 ACTIVE buffer 调用 */
	if (WARN_ON(vb->state != VB2_BUF_STATE_ACTIVE))
		return;
	if (WARN_ON(state != VB2_BUF_STATE_DONE &&
		    state != VB2_BUF_STATE_ERROR &&
		    state != VB2_BUF_STATE_QUEUED))
		state = VB2_BUF_STATE_ERROR;

	if (state != VB2_BUF_STATE_QUEUED)
		__vb2_buf_mem_finish(vb);  /* cache sync */

	spin_lock_irqsave(&q->done_lock, flags);
	if (state == VB2_BUF_STATE_QUEUED) {
		vb->state = VB2_BUF_STATE_QUEUED;
	} else {
		list_add_tail(&vb->done_entry, &q->done_list);
		vb->state = state;
	}
	atomic_dec(&q->owned_by_drv_count);
	spin_unlock_irqrestore(&q->done_lock, flags);

	if (state != VB2_BUF_STATE_QUEUED)
		wake_up(&q->done_wq);  /* 唤醒 dqbuf / poll */
}
EXPORT_SYMBOL_GPL(vb2_buffer_done);
```

**面试考点**：
- 驱动 ISR / 中断底半部调用 `vb2_buffer_done()` 时，buffer 必须是 `ACTIVE` 状态。
- 如果驱动发现某个 buffer 需要重新处理（如 deinterlace 的 field repeat），可以传 `VB2_BUF_STATE_QUEUED` 把它直接放回 queued_list，不经过 done_list。
- `wake_up(&q->done_wq)` 是 userspace `poll()` / `select()` / `dqbuf()` 被唤醒的根源。

---

### 1.6 驱动回调 ops 生命周期

**`struct vb2_ops` 定义**（`include/media/videobuf2-core.h`）：

```c
struct vb2_ops {
	int (*queue_setup)(struct vb2_queue *q,
			   unsigned int *num_buffers, unsigned int *num_planes,
			   unsigned int sizes[], struct device *alloc_devs[]);

	void (*wait_prepare)(struct vb2_queue *q);
	void (*wait_finish)(struct vb2_queue *q);

	int (*buf_init)(struct vb2_buffer *vb);
	int (*buf_prepare)(struct vb2_buffer *vb);
	int (*buf_finish)(struct vb2_buffer *vb);
	void (*buf_cleanup)(struct vb2_buffer *vb);

	int (*start_streaming)(struct vb2_queue *q, unsigned int count);
	void (*stop_streaming)(struct vb2_queue *q);

	void (*buf_queue)(struct vb2_buffer *vb);
};
```

**调用时机与源码位置**：

| 回调 | 调用时机 | 源码位置 | 职责 |
|------|----------|----------|------|
| `queue_setup` | `reqbufs` / `create_bufs` 时 | `videobuf2-core.c:816` | 驱动告诉 vb2：需要几个 buffer、几个 plane、每个多大 |
| `buf_init` | 每个 buffer 首次分配后 | `videobuf2-core.c:458` | 驱动初始化 buffer 私有数据（如 DMA 描述符） |
| `buf_prepare` | `qbuf` 时 | `videobuf2-core.c:1135` | 参数校验、cache sync for device |
| `buf_queue` | `qbuf` 且 streaming 已开，或 `streamon` 时 | `videobuf2-core.c:1403` | **最关键**：把 buffer 推入驱动 DMA 队列，buffer 变为 ACTIVE |
| `buf_finish` | `dqbuf` 时 | `videobuf2-core.c:1977` | cache sync for CPU，撤销 buf_prepare 的操作 |
| `buf_cleanup` | `reqbufs(0)` / queue release 时 | `videobuf2-core.c:533` | 释放 buf_init 中分配的资源 |
| `start_streaming` | 条件满足时（见 1.4） | `videobuf2-core.c:1587` | 启动硬件 DMA、配置寄存器 |
| `stop_streaming` | `streamoff` / error 时 | `videobuf2-core.c:2067` | 停止硬件，把所有 ACTIVE buffer 还回 vb2 |

**调用次数平衡**：内核开启了 `CONFIG_VIDEO_ADV_DEBUG` 时，vb2 会统计每个回调的成功调用次数，并在 queue release 时检查是否平衡：
- `buf_init` 次数 == `buf_cleanup` 次数
- `buf_prepare` 次数 == `buf_finish` 次数
- `buf_queue` 次数 == `buf_done` 次数（通过 `vb2_buffer_done()` 间接统计）
- `start_streaming` 次数 == `stop_streaming` 次数

---

## 2. v4l2-dev.c：Video 设备注册与文件操作

**文件定位**：`drivers/media/v4l2-core/v4l2-dev.c`（~1200 行）

### 2.1 v4l2_device_register() — 注册 V4L2 设备容器

**源码位置**：`v4l2-device.c:17`

```c
int v4l2_device_register(struct device *dev, struct v4l2_device *v4l2_dev)
{
	if (v4l2_dev == NULL)
		return -EINVAL;

	INIT_LIST_HEAD(&v4l2_dev->subdevs);	/* 子设备链表头 */
	spin_lock_init(&v4l2_dev->lock);
	v4l2_prio_init(&v4l2_dev->prio);	/* 优先级管理 */
	kref_init(&v4l2_dev->ref);		/* 引用计数 */
	get_device(dev);
	v4l2_dev->dev = dev;

	/* 自动生成名字 */
	if (!v4l2_dev->name[0])
		snprintf(v4l2_dev->name, sizeof(v4l2_dev->name), "%s %s",
			 dev->driver->name, dev_name(dev));

	/* 把 v4l2_dev 挂在 dev->driver_data */
	if (!dev_get_drvdata(dev))
		dev_set_drvdata(dev, v4l2_dev);
	return 0;
}
EXPORT_SYMBOL_GPL(v4l2_device_register);
```

**源码走读要点**：

1. **`v4l2_device` 不是 `video_device`**：`v4l2_device` 是聚合容器，一个物理 camera 模块对应一个；`video_device` 是用户可见的 `/dev/videoX` 节点，一个 `v4l2_device` 可以挂多个 `video_device`（如 capture + output）。
2. **`subdevs` 链表**：所有 `v4l2_subdev`（sensor、CSI、ISP）通过 `v4l2_device_register_subdev()` 挂到这个链表上。
3. **`kref` 引用计数**：`video_device` 持有对 `v4l2_device` 的引用，`video_unregister_device()` 时通过 `v4l2_device_put()` 递减。

### 2.2 v4l2_device_unregister() — 反向清理

**源码位置**：`v4l2-device.c:88`

```c
void v4l2_device_unregister(struct v4l2_device *v4l2_dev)
{
	struct v4l2_subdev *sd, *next;

	if (v4l2_dev == NULL || !v4l2_dev->name[0])
		return;
	v4l2_device_disconnect(v4l2_dev);

	/* 遍历并注销所有子设备 */
	list_for_each_entry_safe(sd, next, &v4l2_dev->subdevs, list) {
		v4l2_device_unregister_subdev(sd);
		if (sd->flags & V4L2_SUBDEV_FL_IS_I2C)
			v4l2_i2c_subdev_unregister(sd);
		else if (sd->flags & V4L2_SUBDEV_FL_IS_SPI)
			v4l2_spi_subdev_unregister(sd);
	}
	/* 标记为已注销 */
	v4l2_dev->name[0] = '\0';
}
EXPORT_SYMBOL_GPL(v4l2_device_unregister);
```

---

### 2.3 video_register_device() — 创建 /dev/videoX

**源码位置**：`v4l2-dev.c:808`（`__video_register_device`）

```c
int __video_register_device(struct video_device *vdev,
			    enum vfl_devnode_type type,
			    int nr, int warn_if_nr_in_use,
			    struct module *owner)
{
	int i = 0, ret;
	int minor_offset = 0;
	int minor_cnt = VIDEO_NUM_DEVICES;
	const char *name_base;

	/* release callback 必须存在 */
	if (WARN_ON(!vdev->release))
		return -EINVAL;
	/* 必须绑定到 v4l2_device */
	if (WARN_ON(!vdev->v4l2_dev))
		return -EINVAL;
	/* device_caps 必须设置 */
	if (WARN_ON(type != VFL_TYPE_SUBDEV && !vdev->device_caps))
		return -EINVAL;

	/* Part 1: 确定设备节点类型 */
	switch (type) {
	case VFL_TYPE_VIDEO:
		name_base = "video"; break;
	case VFL_TYPE_SUBDEV:
		name_base = "v4l-subdev"; break;
	case VFL_TYPE_SDR:
		name_base = "swradio"; break;
	/* ... */
	}

	/* Part 2: 分配 minor 号与设备节点号 */
	mutex_lock(&videodev_lock);
	nr = devnode_find(vdev, nr == -1 ? 0 : nr, minor_cnt);
	/* ... */
	vdev->minor = i + minor_offset;
	vdev->num = nr;
	video_devices[vdev->minor] = vdev;
	mutex_unlock(&videodev_lock);

	/* Part 3: 注册字符设备 */
	vdev->cdev = cdev_alloc();
	vdev->cdev->ops = &v4l2_fops;		/* 统一的 file_operations */
	vdev->cdev->owner = owner;
	ret = cdev_add(vdev->cdev, MKDEV(VIDEO_MAJOR, vdev->minor), 1);

	/* Part 4: 注册 sysfs 设备 */
	vdev->dev.class = &video_class;
	vdev->dev.devt = MKDEV(VIDEO_MAJOR, vdev->minor);
	dev_set_name(&vdev->dev, "%s%d", name_base, vdev->num);
	ret = device_register(&vdev->dev);
	vdev->dev.release = v4l2_device_release;

	/* Part 5: 注册 Media Controller entity */
	ret = video_register_media_controller(vdev);

	/* Part 6: 标记为已注册 */
	set_bit(V4L2_FL_REGISTERED, &vdev->flags);
	return 0;

/* 出错清理 */
cleanup:
	/* ... */
	return ret;
}
EXPORT_SYMBOL(__video_register_device);
```

**源码走读要点**：

1. **第 818 行**：`vdev->release` 必须存在。这是 `video_device` 的析构函数，通常由驱动提供，负责释放 `video_device_alloc()` 分配的内存。
2. **第 866 行**：`video_devices[vdev->minor] = vdev`。`video_devdata(file)` 通过 `iminor(file_inode(file))` 索引这个全局数组，快速找到对应的 `video_device`。
3. **第 882 行**：`cdev->ops = &v4l2_fops`。所有 V4L2 设备共享同一套 `file_operations`（`v4l2_read`/`write`/`ioctl`/`mmap`/`open`/`release`），它们通过 `video_devdata()` 路由到具体驱动的 `vdev->fops`。
4. **第 895 行**：`video_register_media_controller()` 在 Media Controller 框架中注册 entity，建立 `/dev/videoX` 与 pipeline 的拓扑连接。

### 2.4 video_unregister_device() — 注销

**源码位置**：`v4l2-dev.c:930`

```c
void video_unregister_device(struct video_device *vdev)
{
	if (!vdev || !video_is_registered(vdev))
		return;

	mutex_lock(&videodev_lock);
	clear_bit(V4L2_FL_REGISTERED, &vdev->flags);
	mutex_unlock(&videodev_lock);

	/* 唤醒等待事件的 poll / read 进程 */
	if (test_bit(V4L2_FL_USES_V4L2_FH, &vdev->flags))
		v4l2_event_wake_all(vdev);

	/* 触发 device_unregister → v4l2_device_release → cdev_del */
	device_unregister(&vdev->dev);
}
EXPORT_SYMBOL(video_unregister_device);
```

**关键机制**：`video_unregister_device` 并不立即释放内存，而是通过 `device_unregister()` 递减 `struct device` 的引用计数。当最后一个 `file->release()` 返回后，`v4l2_device_release()` 被调用，执行 `cdev_del()` 和最终的 `vdev->release(vdev)`。

---

## 3. v4l2-subdev.c：子设备抽象与 Pipeline 回调

**文件定位**：`drivers/media/v4l2-core/v4l2-subdev.c`（~1100 行）

### 3.1 v4l2_subdev_init() — 初始化子设备

**源码位置**：`v4l2-subdev.c:1067`

```c
void v4l2_subdev_init(struct v4l2_subdev *sd, const struct v4l2_subdev_ops *ops)
{
	INIT_LIST_HEAD(&sd->list);
	BUG_ON(!ops);
	sd->ops = ops;
	sd->v4l2_dev = NULL;
	sd->flags = 0;
	sd->name[0] = '\0';
	sd->grp_id = 0;
	sd->dev_priv = NULL;
	sd->host_priv = NULL;
#if defined(CONFIG_MEDIA_CONTROLLER)
	sd->entity.name = sd->name;
	sd->entity.obj_type = MEDIA_ENTITY_TYPE_V4L2_SUBDEV;
	sd->entity.function = MEDIA_ENT_F_V4L2_SUBDEV_UNKNOWN;
#endif
}
EXPORT_SYMBOL(v4l2_subdev_init);
```

**源码走读要点**：

1. **`ops` 必须非 NULL**：`v4l2_subdev_ops` 分组定义了子设备的能力（core / tuner / audio / video / vbi / ir / sensor / pad 等）。
2. **`host_priv` 与 `dev_priv`**：
   - `dev_priv`：子设备驱动私有数据（如 sensor 驱动的 `struct imx219`）
   - `host_priv`：主控制器私有数据（如 CSI 接收器驱动持有的 sensor 指针）
3. **Media Controller 集成**：`sd->entity` 在 `v4l2_device_register_subdev()` 时注册到 media device，成为 pipeline 拓扑中的一个节点。

### 3.2 v4l2_subdev_call() — 调用子设备回调

**定义位置**：`include/media/v4l2-subdev.h:1399`

```c
#define v4l2_subdev_call(sd, o, f, args...)				\
({										\
	struct v4l2_subdev *__sd = (sd);				\
	int __result;								\
	if (!__sd)								\
		__result = -ENODEV;						\
	else if (!(__sd->ops->o && __sd->ops->o->f))				\
		__result = -ENOIOCTLCMD;					\
	else if (v4l2_subdev_call_wrappers.o &&				\
		 v4l2_subdev_call_wrappers.o->f)				\
		__result = v4l2_subdev_call_wrappers.o->f(			\
							__sd, ##args);		\
	else									\
		__result = __sd->ops->o->f(__sd, ##args);			\
	__result;								\
})
```

**源码走读要点**：

1. **三级 fallback 策略**：
   - `sd == NULL` → `-ENODEV`
   - `ops->o->f == NULL` → `-ENOIOCTLCMD`（表示该操作未实现）
   - `v4l2_subdev_call_wrappers.o->f != NULL` → 调用 wrapper（带 state 锁管理）
   - 否则 → 直接调用驱动的原始回调
2. **`v4l2_subdev_call_wrappers`**（`v4l2-subdev.c:382`）：为 pad ops 提供了自动获取/释放 `v4l2_subdev_state` 的 wrapper。这是内核为了支持 `TRY_FMT`（不修改硬件，只在 try state 中模拟）与 `ACTIVE_FMT`（修改硬件）而引入的抽象。
3. **典型调用场景**：
   ```c
   /* 在 video 节点驱动中配置 sensor 格式 */
   v4l2_subdev_call(sensor_sd, pad, set_fmt, NULL, &format);
   /* 展开后调用 sensor 驱动的 .pad->set_fmt() */
   ```

### 3.3 v4l2_subdev_link_validate() — Link 格式验证

**源码位置**：`v4l2-subdev.c:932`

```c
int v4l2_subdev_link_validate(struct media_link *link)
{
	struct v4l2_subdev *sink;
	struct v4l2_subdev_format sink_fmt, source_fmt;
	int rval;

	/* 获取 source pad 的当前格式 */
	rval = v4l2_subdev_link_validate_get_format(
				link->source, &source_fmt);
	if (rval < 0)
		return 0;

	/* 获取 sink pad 的当前格式 */
	rval = v4l2_subdev_link_validate_get_format(
				link->sink, &sink_fmt);
	if (rval < 0)
		return 0;

	sink = media_entity_to_v4l2_subdev(link->sink->entity);

	/* 优先调用 sink 驱动的自定义 link_validate */
	rval = v4l2_subdev_call(sink, pad, link_validate, link,
				&source_fmt, &sink_fmt);
	if (rval != -ENOIOCTLCMD)
		return rval;

	/* 驱动未实现，使用默认验证 */
	return v4l2_subdev_link_validate_default(
			sink, link, &source_fmt, &sink_fmt);
}
EXPORT_SYMBOL_GPL(v4l2_subdev_link_validate);
```

**`v4l2_subdev_link_validate_default()`**（`v4l2-subdev.c:855`）：

```c
int v4l2_subdev_link_validate_default(struct v4l2_subdev *sd,
				      struct media_link *link,
				      struct v4l2_subdev_format *source_fmt,
				      struct v4l2_subdev_format *sink_fmt)
{
	bool pass = true;

	if (source_fmt->format.width != sink_fmt->format.width) {
		pass = false;
	}
	if (source_fmt->format.height != sink_fmt->format.height) {
		pass = false;
	}
	if (source_fmt->format.code != sink_fmt->format.code) {
		pass = false;
	}
	if (source_fmt->format.field != sink_fmt->format.field &&
	    sink_fmt->format.field != V4L2_FIELD_NONE) {
		pass = false;
	}
	return pass ? 0 : -EPIPE;
}
```

**源码走读要点**：

1. **调用时机**：在 Media Controller 的 `media_pipeline_start()` 时，遍历 pipeline 中所有 link，调用 `link_validate()`。这确保了 source → sink 之间的格式一致性。
2. **验证维度**：默认验证检查 width、height、mbus_code（如 `MEDIA_BUS_FMT_SRGGB10_1X10`）、field order 是否匹配。
3. **`-EPIPE` 的含义**：不是真正的"管道破裂"，而是 V4L2 中表示"格式不匹配导致 link 无法启用"的惯用错误码。
4. **自定义验证**：如果 sink 子设备有特殊要求（如 ISP 要求输入必须是 10bit RAW 且 width 对齐到 16 像素），可以覆盖 `pad->link_validate` 实现额外检查。

---

## 4. v4l2-ioctl.h / v4l2-ioctl.c：ioctl 分发机制

### 4.1 v4l2_ioctl_ops 结构体

**定义位置**：`include/media/v4l2-ioctl.h`（~400 行结构体定义）

```c
struct v4l2_ioctl_ops {
	/* VIDIOC_QUERYCAP */
	int (*vidioc_querycap)(struct file *file, void *fh,
			       struct v4l2_capability *cap);

	/* VIDIOC_ENUM_FMT */
	int (*vidioc_enum_fmt_vid_cap)(struct file *file, void *fh,
				       struct v4l2_fmtdesc *f);
	/* ... 覆盖 capture / output / overlay / SDR / meta 所有类型 ... */

	/* VIDIOC_G_FMT / S_FMT / TRY_FMT */
	int (*vidioc_g_fmt_vid_cap)(struct file *file, void *fh,
				    struct v4l2_format *f);
	int (*vidioc_s_fmt_vid_cap)(struct file *file, void *fh,
				    struct v4l2_format *f);
	int (*vidioc_try_fmt_vid_cap)(struct file *file, void *fh,
				      struct v4l2_format *f);
	/* ... 多平面版本 _mplane ... */

	/* Buffer 管理 */
	int (*vidioc_reqbufs)(struct file *file, void *fh,
			      struct v4l2_requestbuffers *b);
	int (*vidioc_querybuf)(struct file *file, void *fh,
			       struct v4l2_buffer *b);
	int (*vidioc_qbuf)(struct file *file, void *fh,
			   struct v4l2_buffer *b);
	int (*vidioc_dqbuf)(struct file *file, void *fh,
			    struct v4l2_buffer *b);
	int (*vidioc_create_bufs)(struct file *file, void *fh,
				  struct v4l2_create_buffers *b);
	int (*vidioc_prepare_buf)(struct file *file, void *fh,
				  struct v4l2_buffer *b);
	int (*vidioc_expbuf)(struct file *file, void *fh,
			     struct v4l2_exportbuffer *p);

	/* Streaming */
	int (*vidioc_streamon)(struct file *file, void *fh,
			       enum v4l2_buf_type i);
	int (*vidioc_streamoff)(struct file *file, void *fh,
				enum v4l2_buf_type i);

	/* 控制 */
	int (*vidioc_g_ctrl)(struct file *file, void *fh,
			     struct v4l2_control *a);
	int (*vidioc_s_ctrl)(struct file *file, void *fh,
			     struct v4l2_control *a);
	/* ... ext_ctrls, queryctrl, querymenu ... */

	/* 输入/输出选择 */
	int (*vidioc_enum_input)(struct file *file, void *fh,
				 struct v4l2_input *inp);
	int (*vidioc_g_input)(struct file *file, void *fh, unsigned int *i);
	int (*vidioc_s_input)(struct file *file, void *fh, unsigned int i);

	/* 标准/Parm/Tuner/DV ... */
	int (*vidioc_g_parm)(struct file *file, void *fh,
			     struct v4l2_streamparm *a);
	int (*vidioc_s_parm)(struct file *file, void *fh,
			     struct v4l2_streamparm *a);

	/* 默认 fallback */
	int (*vidioc_default)(struct file *file, void *fh, bool use_prio,
			      unsigned int cmd, void *arg);
};
```

**设计意图**：`v4l2_ioctl_ops` 把每个 ioctl 映射到一个类型安全的函数指针。与直接一个 `ioctl()` 函数内 switch-case 所有 cmd 相比，这种设计的优势：
- 编译期类型检查（参数类型明确）
- `determine_valid_ioctls()` 可以静态分析哪些 ioctl 被实现，生成 bitmap 加速运行时判断
- 驱动只需实现自己支持的子集，未实现的保持 NULL

---

### 4.2 ioctl 分发机制：从入口到回调

#### 4.2.1 入口层：video_ioctl2()

**源码位置**：`v4l2-ioctl.c:3428`

```c
long video_ioctl2(struct file *file,
		unsigned int cmd, unsigned long arg)
{
	return video_usercopy(file, cmd, arg, __video_do_ioctl);
}
EXPORT_SYMBOL(video_ioctl2);
```

`video_usercopy()` 负责：
1. 根据 `cmd` 的 `_IOC_SIZE` 分配内核 buffer
2. 若 `cmd` 有 `_IOC_WRITE`，`copy_from_user()` 把参数拷贝进内核
3. 调用 `__video_do_ioctl(file, cmd, 内核参数指针)`
4. 若 `cmd` 有 `_IOC_READ`，`copy_to_user()` 把结果拷贝回用户空间
5. 处理多平面时 `planes` 数组的二级拷贝（`check_array_args`）

#### 4.2.2 分发层：__video_do_ioctl()

**源码位置**：`v4l2-ioctl.c:2965`

```c
static long __video_do_ioctl(struct file *file,
			     unsigned int cmd, void *arg)
{
	struct video_device *vfd = video_devdata(file);
	const struct v4l2_ioctl_ops *ops = vfd->ioctl_ops;
	struct v4l2_fh *vfh = NULL;
	long ret = -ENOTTY;

	if (ops == NULL)
		return ret;

	if (test_bit(V4L2_FL_USES_V4L2_FH, &vfd->flags))
		vfh = file->private_data;

	/* streamon/off 需要与 request queue 互斥 */
	if (v4l2_device_supports_requests(vfd->v4l2_dev) &&
	    (cmd == VIDIOC_STREAMON || cmd == VIDIOC_STREAMOFF)) {
		req_queue_lock = &vfd->v4l2_dev->mdev->req_queue_mutex;
		mutex_lock_interruptible(req_queue_lock);
	}

	/* 获取 driver 提供的序列化锁 */
	lock = v4l2_ioctl_get_lock(vfd, vfh, cmd, arg);
	mutex_lock_interruptible(lock);

	/* 设备是否已注销？ */
	if (!video_is_registered(vfd)) {
		ret = -ENODEV;
		goto unlock;
	}

	/* 查表 */
	if (v4l2_is_known_ioctl(cmd)) {
		info = &v4l2_ioctls[_IOC_NR(cmd)];

		/* 检查该 ioctl 是否被驱动实现 */
		if (!test_bit(_IOC_NR(cmd), vfd->valid_ioctls) &&
		    !((info->flags & INFO_FL_CTRL) && vfh && vfh->ctrl_handler))
			goto done;

		/* 优先级检查 */
		if (vfh && (info->flags & INFO_FL_PRIO)) {
			ret = v4l2_prio_check(vfd->prio, vfh->prio);
			if (ret)
				goto done;
		}
	} else {
		/* 未知 ioctl，走 vidioc_default */
		default_info.ioctl = cmd;
		default_info.flags = 0;
		info = &default_info;
	}

	/* 调用处理函数 */
	if (info != &default_info) {
		ret = info->func(ops, file, fh, arg);
	} else if (!ops->vidioc_default) {
		ret = -ENOTTY;
	} else {
		ret = ops->vidioc_default(file, fh, ... , cmd, arg);
	}

unlock:
	if (lock)
		mutex_unlock(lock);
	if (req_queue_lock)
		mutex_unlock(req_queue_lock);
	return ret;
}
```

#### 4.2.3 查表层：v4l2_ioctls[]

**源码位置**：`v4l2-ioctl.c:2818`

```c
static const struct v4l2_ioctl_info v4l2_ioctls[] = {
	IOCTL_INFO(VIDIOC_QUERYCAP, v4l_querycap, v4l_print_querycap, 0),
	IOCTL_INFO(VIDIOC_ENUM_FMT, v4l_enum_fmt, v4l_print_fmtdesc, 0),
	IOCTL_INFO(VIDIOC_G_FMT, v4l_g_fmt, v4l_print_format, 0),
	IOCTL_INFO(VIDIOC_S_FMT, v4l_s_fmt, v4l_print_format, INFO_FL_PRIO),
	IOCTL_INFO(VIDIOC_REQBUFS, v4l_reqbufs, v4l_print_requestbuffers,
		   INFO_FL_PRIO | INFO_FL_QUEUE),
	IOCTL_INFO(VIDIOC_QUERYBUF, v4l_querybuf, v4l_print_buffer,
		   INFO_FL_QUEUE | INFO_FL_CLEAR(v4l2_buffer, length)),
	IOCTL_INFO(VIDIOC_QBUF, v4l_qbuf, v4l_print_buffer, INFO_FL_QUEUE),
	IOCTL_INFO(VIDIOC_DQBUF, v4l_dqbuf, v4l_print_buffer, INFO_FL_QUEUE),
	IOCTL_INFO(VIDIOC_STREAMON, v4l_streamon, v4l_print_buftype,
		   INFO_FL_PRIO | INFO_FL_QUEUE),
	IOCTL_INFO(VIDIOC_STREAMOFF, v4l_streamoff, v4l_print_buftype,
		   INFO_FL_PRIO | INFO_FL_QUEUE),
	/* ... 更多条目 ... */
};
```

**`IOCTL_INFO` 宏展开**：
```c
#define IOCTL_INFO(cmd, func, debug, flags) {
	.ioctl = cmd,
	.func = (v4l2_ioctl_func)func,
	.debug = debug,
	.name = #cmd,
	.flags = flags,
}
```

**核心 ioctl 映射表**：

| Userspace ioctl | v4l2_ioctls[] 条目 | 处理函数 | 驱动回调 |
|-----------------|-------------------|----------|----------|
| `VIDIOC_QUERYCAP` | `IOCTL_INFO(VIDIOC_QUERYCAP, v4l_querycap, ...)` | `v4l_querycap()` | `ops->vidioc_querycap()` |
| `VIDIOC_G_FMT` | `IOCTL_INFO(VIDIOC_G_FMT, v4l_g_fmt, ...)` | `v4l_g_fmt()` | `ops->vidioc_g_fmt_vid_cap()` 等 |
| `VIDIOC_S_FMT` | `IOCTL_INFO(VIDIOC_S_FMT, v4l_s_fmt, ...)` | `v4l_s_fmt()` | `ops->vidioc_s_fmt_vid_cap()` 等 |
| `VIDIOC_REQBUFS` | `IOCTL_INFO(VIDIOC_REQBUFS, v4l_reqbufs, ...)` | `v4l_reqbufs()` | `ops->vidioc_reqbufs()` |
| `VIDIOC_QBUF` | `IOCTL_INFO(VIDIOC_QBUF, v4l_qbuf, ...)` | `v4l_qbuf()` | `ops->vidioc_qbuf()` |
| `VIDIOC_DQBUF` | `IOCTL_INFO(VIDIOC_DQBUF, v4l_dqbuf, ...)` | `v4l_dqbuf()` | `ops->vidioc_dqbuf()` |
| `VIDIOC_STREAMON` | `IOCTL_INFO(VIDIOC_STREAMON, v4l_streamon, ...)` | `v4l_streamon()` | `ops->vidioc_streamon()` |
| `VIDIOC_STREAMOFF` | `IOCTL_INFO(VIDIOC_STREAMOFF, v4l_streamoff, ...)` | `v4l_streamoff()` | `ops->vidioc_streamoff()` |

**以 `v4l_reqbufs()` 为例看调用链**：

```c
static int v4l_reqbufs(const struct v4l2_ioctl_ops *ops,
		       struct file *file, void *fh, void *arg)
{
	struct v4l2_requestbuffers *p = arg;
	int ret = check_fmt(file, p->type);

	if (ret)
		return ret;
	CLEAR_AFTER_FIELD(p, flags);
	return ops->vidioc_reqbufs(file, fh, p);
}
```

这里只是做 format 类型校验，最终调用驱动注册的 `vidioc_reqbufs`。对于使用 vb2 的驱动，这个回调通常是 `vb2_ioctl_reqbufs()`。

---

## 5. 完整调用链汇总

### 5.1 从 `open("/dev/video0")` 到驱动 open()

```
sys_open()
  → do_sys_open()
    → chrdev_open()                    [fs/char_dev.c]
      → cdev->ops->open() = v4l2_open   [v4l2-dev.c]
        → video_devdata(filp)           [通过 iminor 查 video_devices[]]
        → video_get(vdev)               [增加引用计数]
        → vdev->fops->open(filp)        [驱动自定义 open]
```

### 5.2 从 `ioctl(VIDIOC_STREAMON)` 到硬件 DMA 启动

```
sys_ioctl()
  → do_vfs_ioctl()
    → v4l2_ioctl() = v4l2_fops.unlocked_ioctl
      → video_devdata(filp)
      → vdev->fops->unlocked_ioctl()    [通常是 video_ioctl2]
        → video_ioctl2()                [v4l2-ioctl.c:3428]
          → video_usercopy()
            → __video_do_ioctl()
              → v4l2_is_known_ioctl(VIDIOC_STREAMON)
                → v4l2_ioctls[_IOC_NR(VIDIOC_STREAMON)]
                  → v4l_streamon()
                    → ops->vidioc_streamon()
                      → vb2_ioctl_streamon()    [videobuf2-v4l2.c]
                        → vb2_streamon()
                          → vb2_core_streamon() [videobuf2-core.c:2130]
                            → vb2_start_streaming()
                              → list_for_each_entry(queued_list)
                                → __enqueue_in_driver()
                                  → call_vb_qop(buf_queue) → driver
                              → call_qop(start_streaming) → driver
                                → driver 配置寄存器、启动 DMA
```

### 5.3 从 DMA 完成到 userspace 拿到 buffer

```
硬件中断（DMA 完成）
  → driver ISR / threaded IRQ
    → vb2_buffer_done(vb, VB2_BUF_STATE_DONE)  [videobuf2-core.c:1058]
      → __vb2_buf_mem_finish()                   [cache sync]
      → list_add_tail(&vb->done_entry, &q->done_list)
      → atomic_dec(&q->owned_by_drv_count)
      → wake_up(&q->done_wq)                       [唤醒 poll/dqbuf]

userspace: ioctl(VIDIOC_DQBUF)
  → ... __video_do_ioctl() ...
    → v4l_dqbuf()
      → ops->vidioc_dqbuf()
        → vb2_ioctl_dqbuf()
          → vb2_dqbuf()
            → vb2_core_dqbuf()                     [videobuf2-core.c:1967]
              → __vb2_get_done_vb()                  [从 done_list 取]
              → call_vb_qop(buf_finish)              [cache sync for CPU]
              → __vb2_dqbuf()                        [回到 DEQUEUED]
              → copy_to_user(v4l2_buffer)            [填充 timestamp/bytesused]
```

---

## 6. 面试高频问题与源码级答案

### Q1：`VIDIOC_REQBUFS` 申请 buffer 失败后，再次申请需要做哪些清理？

**源码答案**：`vb2_core_reqbufs()` 开头会检查 `q->num_buffers && memory != q->memory`，自动调用 `__vb2_queue_cancel()` + `__vb2_queue_free()` 释放已有 buffer。但如果 `memory` 相同，不会自动释放——驱动需要自行处理或确保用户先 `REQBUFS(count=0)`。

### Q2：`streamon` 后 `qbuf` 第一个 buffer，驱动为什么能立刻收到 `buf_queue`？

**源码答案**：`vb2_core_qbuf()` 第 1743 行检查 `if (q->start_streaming_called)`，若 streaming 已启动则立即 `__enqueue_in_driver()` → `buf_queue`。`start_streaming_called` 在 `vb2_start_streaming()` 成功返回后置 1。

### Q3：`dqbuf` 阻塞时，什么事件会唤醒它？

**源码答案**：`vb2_buffer_done()` 第 1096 行 `wake_up(&q->done_wq)`。ISR 完成 DMA 后把 buffer 加入 `done_list` 并唤醒。`__vb2_get_done_vb()` 在 `done_list` 为空时调用 `wait_event_interruptible(q->done_wq, !list_empty(&q->done_list))`。

### Q4：驱动 `start_streaming()` 返回错误，buffer 去哪了？

**源码答案**：`vb2_start_streaming()` 第 1599 行检查 `atomic_read(&q->owned_by_drv_count)`，若驱动未正确回收 ACTIVE buffer，vb2 强制对每个 `ACTIVE` buffer 调用 `vb2_buffer_done(vb, VB2_BUF_STATE_QUEUED)` 退回 queued_list。但驱动应该自己在 `start_streaming` 失败时主动归还。

### Q5：为什么 `video_ioctl2` 的参数要先 `copy_from_user` 再分发？

**源码答案**：`video_usercopy()` 做了一层隔离：
- 统一处理 `copy_from_user`/`copy_to_user`
- 处理多平面 `planes` 数组的二级拷贝（`check_array_args`）
- `CLEAR_AFTER_FIELD` 清零用户未填充的字段（防止信息泄漏）
- 这样 `__video_do_ioctl` 和下游所有回调都只操作内核 buffer，无需关心用户地址空间。

### Q6：`v4l2_subdev_call()` 返回 `-ENOIOCTLCMD` 是什么意思？

**源码答案**：表示该 subdev 的 `ops` 中未实现对应回调。这是设计意图上的"无操作"，调用者通常会忽略或 fallback 到默认行为。例如 `v4l2_subdev_link_validate()` 第 950 行检查 `rval != -ENOIOCTLCMD`，若是则 fallback 到 `v4l2_subdev_link_validate_default()`。

### Q7：`video_register_device` 和 `v4l2_device_register` 的区别？

**源码答案**：
- `v4l2_device_register()` 注册的是**逻辑容器**，管理 subdevs 链表、优先级、引用计数。不创建用户节点。
- `video_register_device()` 注册的是**用户可见节点** `/dev/videoX`，创建 `cdev`、注册 sysfs、挂入 `video_devices[]` 全局数组。每个 `video_device` 必须绑定一个 `v4l2_device`。

---

## 7. 下章预告

**Part 2b：Media Controller 与 Pipeline 拓扑**
- `media_device_register()` / `media_entity`
- `media_create_pad_link()` — pad-to-pad link 创建
- `media_pipeline_start()` / `media_pipeline_stop()` — stream 时 pipeline 启用
- `v4l2_subdev_link_validate()` 的完整链路
- RK3588 Camera 子系统的 entity 拓扑实例（sensor → CSI → ISP → SCALER → video）

---

> **文档信息**
> - 作者：dev Agent（OpenClaw）
> - 版本：Part 2a，与 Part 1（基础理论）衔接
> - 源码引用：基于 Linux 6.x 内核 `drivers/media/v4l2-core/` 与 `drivers/media/common/videobuf2/`
> - 审阅建议：结合 `drivers/media/i2c/imx219.c`（Sensor 驱动）与 `drivers/media/platform/rockchip/rkisp1/`（ISP 驱动）做交叉验证

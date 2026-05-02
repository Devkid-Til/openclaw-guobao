# Linux 嵌入式 Camera 面试指南 — Part 3a：面试题库（Q1~Q5）

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：建立从面试问题 → 源码级满分回答 → 追问深挖的完整闭环
> **深度要求**：回答需精确到内核函数、结构体字段、宏展开、寄存器行为；首次出现的结构体给出完整定义
> **源码基线**：Linux 6.x 内核 `drivers/media/v4l2-core/`、`drivers/media/common/videobuf2/`

---

## Q1. V4L2 buffer 管理机制

### 面试问题

"请你详细讲一下 V4L2 的 buffer 管理机制。用户空间通过 `mmap` 拿到 buffer 后，内核侧是怎么管理这块内存的生命周期的？另外 videobuf2 支持的三种内存模式有什么区别，各适合什么场景？"

### 满分回答

V4L2 的 buffer 管理由 **videobuf2（VB2）** 子系统统一负责，核心文件是 `drivers/media/common/videobuf2/videobuf2-core.c`。整个生命周期可以拆成三条线：**队列初始化** → **内存分配** → **状态机流转**。

#### 1. 三种内存模式对比

内核通过 `enum v4l2_memory` 区分三种模型，定义在 `include/uapi/linux/videodev2.h`：

```c
enum v4l2_memory {
    V4L2_MEMORY_MMAP    = 1,
    V4L2_MEMORY_USERPTR = 2,
    V4L2_MEMORY_OVERLAY = 3,   /* 已废弃 */
    V4L2_MEMORY_DMABUF  = 4,
};
```

VB2 内部通过 `struct vb2_mem_ops` 抽象 allocator 行为（`include/media/videobuf2-core.h`）：

```c
struct vb2_mem_ops {
    void    *(*alloc)(struct vb2_queue *q, unsigned long *size);
    void    (*put)(void *buf_priv);
    ...
    void    *(*attach_dmabuf)(struct vb2_queue *q,
                              struct device *dev,
                              struct dma_buf *dbuf,
                              unsigned long size);
    void    *(*get_userptr)(struct vb2_queue *q,
                            unsigned long vaddr,
                            unsigned long size);
    ...
};
```

| 模式 | 分配者 | 内存物理连续性 | 零拷贝能力 | 典型场景 |
|------|--------|--------------|-----------|---------|
| **MMAP** | 内核（`vb2_dma_contig_memops` 或 `vb2_vmalloc_memops`） | 可选连续（dma-contig） | 用户空间直接 mmap | 单进程采集，最常用 |
| **USERPTR** | 用户空间 `malloc/mmap` 后传入虚拟地址 | 不保证 | 需 `get_user_pages` 钉住 | 多进程共享、与 GPU 纹理交互 |
| **DMABUF** | 外部 dma-buf exporter（DRM/GEM、ION 等） | 由 exporter 决定 | 完全零拷贝，跨设备共享 fd | RK3588 NPU/DRM/V4L2 pipeline |

RK3588 ISP 驱动中通常使用 `vb2_dma_contig_memops`（`drivers/media/common/videobuf2/videobuf2-dma-contig.c`），因为 CIF/ISP 硬件 DMA 需要物理连续内存。

#### 2. 从 `vb2_queue_init()` → `vb2_reqbufs()` → `mmap()` 的完整链路

**Step 1 — 队列初始化**

驱动在 `probe()` 中调用 `vb2_queue_init()`：

```c
// drivers/media/common/videobuf2/videobuf2-core.c
int vb2_queue_init(struct vb2_queue *q)
{
    ...
    INIT_LIST_HEAD(&q->queued_list);
    INIT_LIST_HEAD(&q->done_list);
    INIT_LIST_HEAD(&q->async_list);
    q->memory = V4L2_MEMORY_MMAP;   /* 默认，可被 reqbufs 覆盖 */
    ...
    return vb2_core_queue_init(q);
}
```

关键结构体 `struct vb2_queue`（首次出现，完整定义）：

```c
// include/media/videobuf2-core.h
struct vb2_queue {
    enum v4l2_buf_type      type;
    unsigned int            io_modes;       /* 支持的 memory 位图 */
    unsigned int            num_buffers;      /* 当前分配的 buffer 数 */
    struct vb2_buffer       *bufs[VIDEO_MAX_FRAME];
    const struct vb2_ops    *ops;           /* 驱动回调：queue_setup/start_streaming */
    const struct vb2_mem_ops *mem_ops;      /* 内存分配器 */
    struct device           *dev;            /* 用于 dma-mapping */

    /* 链表 */
    struct list_head        queued_list;     /* 已 QBUF，待硬件处理 */
    struct list_head        done_list;       /* 硬件完成，待 DQBUF */
    ...

    /* streaming 状态 */
    unsigned int            streaming:1;
    unsigned int            start_streaming_called:1;
    ...
};
```

**Step 2 — 请求 buffer**

用户空间 `ioctl(fd, VIDIOC_REQBUFS, &req)` 进入内核：

```c
// drivers/media/common/videobuf2/videobuf2-v4l2.c
int vb2_ioctl_reqbufs(struct file *file, void *priv,
                      struct v4l2_requestbuffers *p)
{
    struct video_device *vdev = video_devdata(file);
    struct vb2_queue *q = vdev->queue;
    return vb2_core_reqbufs(q, p->memory, &p->count);
}
```

`vb2_core_reqbufs()` 的执行逻辑：
1. 若 `q->num_buffers == 0`，调用 `ops->queue_setup()` 让驱动决定 `num_buffers`、`plane_sizes`；
2. 循环调用 `__vb2_queue_alloc()` → `vb2_mem_ops->alloc()` 分配物理内存；
3. 对每块 buffer 调用 `ops->buf_init()` 做驱动级初始化；
4. 为每块 buffer 分配 `v4l2_buffer` 句柄，建立 `file->private_data` 映射。

**Step 3 — 用户空间 mmap**

用户空间对每个 buffer 索引调用 `mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, offset)`。

内核路径：

```c
// drivers/media/v4l2-core/v4l2-dev.c
static const struct file_operations v4l2_fops = {
    ...
    .mmap = v4l2_mmap,
    ...
};

// drivers/media/common/videobuf2/videobuf2-v4l2.c
int vb2_fop_mmap(struct file *file, struct vm_area_struct *vma)
{
    struct video_device *vdev = video_devdata(file);
    return vb2_mmap(vdev->queue, vma);
}

// drivers/media/common/videobuf2/videobuf2-core.c
int vb2_mmap(struct vb2_queue *q, struct vm_area_struct *vma)
{
    struct vb2_buffer *vb = vb2_get_buffer(q, pb->buffer);
    return vb->mem_ops->mmap(vb->planes[plane].mem_priv, vma);
}
```

对于 `vb2_dma_contig_memops`，最终会调用 `dma_mmap_attrs()` 或 `remap_pfn_range()`，把物理连续的 DMA 地址映射到用户进程页表。此时用户拿到的虚拟地址与内核 DMA 地址指向**同一块物理内存**。

#### 3. Buffer 状态机

状态定义在 `include/media/videobuf2-core.h`：

```c
enum vb2_buffer_state {
    VB2_BUF_STATE_DEQUEUED,      /* 空闲，归用户空间 */
    VB2_BUF_STATE_PREPARING,      /* 正在 prepare（内核 6.x  transient 态） */
    VB2_BUF_STATE_QUEUED,         /* 已在 queued_list，等硬件 */
    VB2_BUF_STATE_ACTIVE,         /* 硬件正在读写 */
    VB2_BUF_STATE_DONE,           /* 硬件完成，在 done_list */
    VB2_BUF_STATE_ERROR,          /* 硬件出错 */
};
```

完整状态流转：

```
VIDIOC_REQBUFS/CREATE_BUFS
         │
         ▼
┌─────────────────┐
│  DEQUEUED       │  ← 用户空间通过 mmap 拿到指针，可读写
│  (空闲)         │
└─────────────────┘
         │ ioctl VIDIOC_QBUF
         │   vb2_core_qbuf()
         │   → __buf_prepare() → buf_prepare callback
         ▼
┌─────────────────┐
│  PREPARING      │  ← 内存已 pin（get_user_pages 或 dma_map），
│  (准备就绪)     │    准备推入硬件队列
└─────────────────┘
         │
         ▼
┌─────────────────┐
│  QUEUED         │  ← 进入 q->queued_list
│  (排队)         │    驱动通常在 start_streaming 时把 queued buffer
└─────────────────┘    批量提交给 DMA 描述符 / CSI-2 接收器
         │ start_streaming → buf_queue callback → DMA submit
         ▼
┌─────────────────┐
│  ACTIVE         │  ← DMA 正在填充，或 CSI-2 正在接收
│  (硬件占用)     │    此时用户空间不可访问（除非使用 cache-coherent 且同步）
└─────────────────┘
         │ 帧结束中断 / DMA complete
         ▼
┌─────────────────┐
├─────────────────┤
│  DONE           │  ← 进入 q->done_list，唤醒 poll/select
│  (完成)         │    用户空间 VIDIOC_DQBUF 把它拿回
└─────────────────┘
         │ ioctl VIDIOC_DQBUF
         ▼
         回到 DEQUEUED
```

关键调用点：
- **QBUF**：`vb2_core_qbuf()` → `__buf_prepare()` → `ops->buf_queue()`（此时 buffer 进入 `queued_list`）。
- **Streamon**：`vb2_start_streaming()` → `ops->start_streaming()`，驱动在此把 `queued_list` 中的 buffer 一次性或逐个挂到硬件 DMA ring。
- **中断**：`vb2_buffer_done()` → 状态设为 `DONE` 并加入 `done_list`，唤醒用户空间 `poll()`。
- **DQBUF**：`vb2_core_dqbuf()` 从 `done_list` 取出，状态回归 `DEQUEUED`。

---

### 追问 1："你刚才提到 DMABUF 模式适合 RK3588 NPU 零拷贝，能画一下 dma-buf 在这个场景下的引用关系吗？ exporter 和 importer 分别是哪个模块？"

#### 追问回答

在 RK3588 的 NPU → ISP → DRM 显示通路中，典型的 dma-buf 流转如下：

```
+------------+      dma_buf_export      +------------+
|  DRM/GEM   |  ---------------------->  |  dmabuf fd |
|  (exporter)|      attach  +  map       |  (userspace|
+------------+                           |   通过 ANB  |
     ^                                   |   或 dmaheap|
     | import                            +------------+
     |                                        │
+----+----+                                   │ mmap / dup fd
|  ISP    | <---------------------------------+
| importer|  vb2_expbuf() 导出 fd，或
| (V4L2)  |  用户空间把 fd 通过 VIDIOC_QBUF(DMABUF)
+---------+  传回 V4L2 作为 USERPTR 的变体
```

- **Exporter**：通常是 `drm_gem_object`（DRM 子系统）或 `dma_heap`（Android ION 的继任者）。它通过 `dma_buf_export()` 创建 `struct dma_buf`，并绑定 `struct dma_buf_ops`（`attach`、`detach`、`map_dma_buf`、`unmap_dma_buf`）。
- **Importer**：V4L2 驱动调用 `vb2_dma_buf_ops` 中的 `attach_dmabuf()` → `dma_buf_attach()` → `dma_buf_map_attachment()`，拿到用于硬件 DMA 的物理连续 `sg_table` 或 `dma_addr_t`。

代码级关键点：

```c
// drivers/media/common/videobuf2/videobuf2-dma-contig.c
static void *vb2_dc_attach_dmabuf(struct vb2_queue *q,
                                  struct device *dev,
                                  struct dma_buf *dbuf,
                                  unsigned long size)
{
    struct vb2_dc_buf *buf;
    ...
    buf->db_attach = dma_buf_attach(dbuf, dev);
    ...
    buf->dma_sgt = dma_buf_map_attachment(buf->db_attach, DMA_BIDIRECTIONAL);
    buf->dma_addr = sg_dma_address(buf->dma_sgt->sgl);
    ...
}
```

这里 `dma_addr_t` 就是 ISP DMA 实际要写入的物理地址。Exporter 负责物理页的生命周期，Importer 只负责 attach/map，不分配页。真正零拷贝的核心在于：**同一块物理页只由 Exporter 分配一次，V4L2 和 DRM 各自建立 IOMMU/SMMU 映射，CPU 通过 mmap 访问同一页表映射后的虚拟地址。**

---

### 追问 2："如果驱动使用 MMAP + dma-contig，用户空间写完 buffer 后调用 QBUF，内核要不要做 cache flush？不做会有什么后果？"

#### 追问回答

**要做 cache 同步，否则 DMA 读到的可能是 cache 里的旧数据（stale data）。**

具体位置在 `__buf_prepare()` → `vb2_dc_prepare()`（dma-contig memops）：

```c
// drivers/media/common/videobuf2/videobuf2-dma-contig.c
static int vb2_dc_prepare(void *buf_priv)
{
    struct vb2_dc_buf *buf = buf_priv;
    ...
    if (!buf->coherent)  /* 非 cache-coherent 区域 */
        dma_sync_sgtable_for_device(buf->dev, buf->dma_sgt,
                                    DMA_TO_DEVICE);
    ...
}
```

- 若平台支持 **Device Cache Coherency**（如 ARM CCI/CMN，或页表标记为 Normal Shareable），`dma_map_sg()` 时已经由 IOMMU/SMMU 维护一致性，`buf->coherent` 为 true，无需软件 flush。
- 若平台 **不支持硬件一致性**（多数嵌入式 SoC 的 DMA 域与 CPU cache 不一致），必须显式调用 `dma_sync_sgtable_for_device()`（flush cache to RAM）或 `dma_sync_sgtable_for_cpu()`（invalidate cache from RAM）。

**不做 flush 的后果**：
1. V4L2 Output 场景（用户写数据，DMA 读去送显/编码）：DMA 读到的 RAM 数据是 cache 未写回的旧版本，画面撕裂或出现旧帧。
2. V4L2 Capture 场景（DMA 写，用户读）：用户空间读到 cache 里的随机值，图像充满噪点。

RK3588 的 CIF/ISP 驱动在 `buf_queue` 或 `start_streaming` 中通常会通过 `dma_sync_sgtable_for_device()` 确保一致性。

---

### 追问 3："VB2 的 `start_streaming` 回调要求至少有多少块 buffer 已经在 `queued_list` 里？如果用户只 QBUF 了 1 块就 streamon，你的驱动应该怎么处理？"

#### 追问回答

VB2 核心并不强制要求最小 buffer 数量，它只保证把 `q->queued_list` 里已有的 buffer 传给驱动。`start_streaming` 的第二个参数就是 `atomic_read(&q->queued_count)`——当前已排队数量。

```c
// drivers/media/common/videobuf2/videobuf2-core.c
static int vb2_start_streaming(struct vb2_queue *q)
{
    ...
    ret = call_qop(q, start_streaming, q, atomic_read(&q->queued_count));
    ...
}
```

**驱动侧的正确做法**：
- 大多数 CSI-2 / ISP 驱动要求 **至少 2 块 buffer**（ping-pong），因为硬件采用 double-buffering：一块 DMA 正在填充，另一块已填好的等待用户取走。若只有 1 块，帧结束中断到来时新帧无处存放，必须 drop。
- RK3588 `rkcif_stream.c` 中的 `start_streaming` 检查 `vb2_get_buffer(q, 0)` 等，本质上需要 `min_buffers_needed` 已在 `queue_setup` 中协商好。用户只 QBUF 1 块时，驱动可以：
  1. **直接返回 `-ENOBUFS`**，强制用户分配足够 buffer；
  2. **启动硬件但 drop 帧**，直到 `queued_count >= 2`，体验差，不推荐；
  3. **在 `queue_setup` 里设置 `*num_buffers = max(*num_buffers, 2)`**，从源头保证最小数量。

RK3588 驱动实际采用方案 3 的变种：在 `queue_setup` 中根据 `dev->stream_mode` 要求 `min_buffers_needed = 3`，这样 REQBUFS 时内核就拒绝过小请求。

---

## Q2. VIDIOC_STREAMON 后内核发生了什么？

### 面试问题

"用户空间调用 `ioctl(fd, VIDIOC_STREAMON, &type)` 后，内核从 `ioctl` 入口到最终硬件 DMA 启动，经历了哪些函数？请把调用链上的关键节点和每个节点做的核心事情讲清楚，最好给出源码片段。"

### 满分回答

调用链很长，但可以分成 **V4L2 层 → VB2 适配层 → VB2 核心层 → 驱动回调层** 四层。以下是逐节点展开。

#### 节点 1：`video_ioctl2()` — ioctl 总入口

文件：`drivers/media/v4l2-core/v4l2-ioctl.c`

```c
static long video_ioctl2(struct file *file,
                         unsigned int cmd, unsigned long arg)
{
    return video_usercopy(file, cmd, arg, __video_do_ioctl);
}
```

`video_usercopy()` 负责把用户空间的参数拷贝到内核栈，然后调用 `__video_do_ioctl()`。这是所有 V4L2 字符设备（`/dev/videoX`）的公共入口。

#### 节点 2：`__video_do_ioctl()` — 命令分发

```c
static int __video_do_ioctl(struct file *file, unsigned int cmd, void *arg)
{
    struct video_device *vdev = video_devdata(file);
    const struct v4l2_ioctl_ops *ops = vdev->ioctl_ops;
    ...
    /* 查表：根据 cmd 的 _IOC_NR 找到处理函数 */
    return v4l2_ioctls[_IOC_NR(cmd)](file, vdev, cmd, arg);
}
```

`v4l2_ioctls[]` 是一张全局函数指针表，定义在同文件：

```c
static const struct v4l2_ioctl_info v4l2_ioctls[] = {
    ...
    IOCTL_INFO(VIDIOC_STREAMON, v4l2_streamon, v4l2_readwrite_print),
    ...
};
```

宏 `IOCTL_INFO` 展开后填充 `.func`、`.debug`、`.flags`，确保 `VIDIOC_STREAMON` 走 `v4l2_streamon()`。

#### 节点 3：`v4l2_streamon()` — V4L2 层权限检查

```c
static int v4l2_streamon(struct file *file, void *priv,
                         enum v4l2_buf_type i)
{
    struct video_device *vdev = video_devdata(file);
    ...
    /* 检查该 video_device 是否已注册 queue */
    if (!vdev->queue)
        return -EINVAL;
    ...
    return vb2_ioctl_streamon(file, priv, i);
}
```

这里做的核心事情只有两件：
1. 确认 `vdev->queue` 非空（即驱动已调用 `vb2_queue_init()`）；
2. 把请求转发给 VB2 适配层。

#### 节点 4：`vb2_ioctl_streamon()` — VB2 适配层

文件：`drivers/media/common/videobuf2/videobuf2-v4l2.c`

```c
int vb2_ioctl_streamon(struct file *file, void *priv,
                       enum v4l2_buf_type i)
{
    struct video_device *vdev = video_devdata(file);
    struct vb2_queue *q = vdev->queue;
    return vb2_streamon(q, i);
}
```

这一层是 V4L2 与 VB2 核心的胶水，几乎无逻辑，只是透传。它的存在意义在于：让非 V4L2 子系统（如 V4L2-m2m）也能复用 `vb2_streamon()` 而不用直接耦合 `video_device`。

#### 节点 5：`vb2_streamon()` — VB2 核心状态与并发控制

文件：`drivers/media/common/videobuf2/videobuf2-core.c`

```c
int vb2_streamon(struct vb2_queue *q, enum v4l2_buf_type type)
{
    ...
    if (q->streaming) {
        ret = -EBUSY;
        goto unlock;
    }
    ...
    ret = vb2_start_streaming(q);
    if (ret)
        __vb2_queue_cancel(q);
    ...
}
```

核心动作：
- 检查 `q->streaming` 防止重复 streamon；
- 调用 `vb2_start_streaming()`；
- 若失败，执行 `__vb2_queue_cancel()` 把已排队的 buffer 全部回滚到 `DEQUEUED`，并给用户空间返回错误。

#### 节点 6：`vb2_start_streaming()` — 驱动回调触发

```c
static int vb2_start_streaming(struct vb2_queue *q)
{
    struct vb2_buffer *vb;
    int ret;
    ...
    /*
     * 把 queued_list 里所有 buffer 的状态从 QUEUED 切到 ACTIVE，
     * 表示它们已交给硬件。
     */
    list_for_each_entry(vb, &q->queued_list, queued_entry) {
        vb->state = VB2_BUF_STATE_ACTIVE;
    }

    /* 调用驱动注册的 start_streaming */
    ret = call_qop(q, start_streaming, q, atomic_read(&q->queued_count));
    ...
    if (ret) {
        /* 回滚：把所有 ACTIVE buffer 重新标记为 QUEUED */
        list_for_each_entry(vb, &q->queued_list, queued_entry)
            vb->state = VB2_BUF_STATE_QUEUED;
    } else {
        q->streaming = 1;
        q->start_streaming_called = 1;
    }
    return ret;
}
```

宏 `call_qop` 定义：

```c
#define call_qop(q, op, args...)                    \
    (((q)->ops->op) ? ((q)->ops->op(args)) : 0)
```

此时控制权彻底交给驱动。对于 RK3588，这个 `start_streaming` 就是 `rkcif_start_streaming()` 或 `rkisp1_start_streaming()`。

#### 节点 7：驱动 `start_streaming()` callback — 硬件 DMA 启动

以 RK3588 CIF 为例（`drivers/media/platform/rockchip/rkcif/rkcif-stream.c`）：

```c
static int rkcif_start_streaming(struct vb2_queue *queue,
                                  unsigned int count)
{
    struct rkcif_stream *stream = queue->drv_priv;
    ...
    /* 1. 使能 MIPI D-PHY 时钟与 Lane */
    rkcif_mipi_dphy_enable(stream);

    /* 2. 配置 DMA 描述符，把 queued_list 中 buffer 的 dma_addr 写入 CSI 接收器 */
    rkcif_setup_dma_stream(stream);

    /* 3. 向 sensor 子设备发送 s_stream(1) */
    v4l2_subdev_call(stream->sensor_sd, video, s_stream, 1);

    /* 4. 写寄存器 CIF_CTRL 或 DVP_CTRL 的 enable bit */
    writel(CIF_CTRL_ENABLE, stream->cif_dev->base_addr + CIF_CTRL);
    ...
}
```

从 `ioctl()` 到寄存器 `writel`，完整调用链：

```
ioctl(fd, VIDIOC_STREAMON)
    └── video_ioctl2()
            └── __video_do_ioctl()
                    └── v4l2_streamon()
                            └── vb2_ioctl_streamon()
                                    └── vb2_streamon()
                                            └── vb2_start_streaming()
                                                    └── call_qop(start_streaming)
                                                            └── rkcif_start_streaming()
                                                                    ├── rkcif_mipi_dphy_enable()
                                                                    ├── rkcif_setup_dma_stream()
                                                                    ├── v4l2_subdev_call(s_stream, 1)
                                                                    └── writel(CIF_CTRL_ENABLE, ...)
```

---

### 追问 1："如果 `start_streaming` 回调里向 sensor 发 `s_stream(1)` 失败了，VB2 核心会怎么处理已经切到 ACTIVE 状态的 buffer？用户空间的 buffer 还能 DQBUF 回来吗？"

#### 追问回答

**会全部回滚。**

看 `vb2_start_streaming()` 的错误处理分支：

```c
// drivers/media/common/videobuf2/videobuf2-core.c
static int vb2_start_streaming(struct vb2_queue *q)
{
    ...
    ret = call_qop(q, start_streaming, ...);
    if (ret) {
        /* 回滚所有 ACTIVE → QUEUED */
        list_for_each_entry(vb, &q->queued_list, queued_entry)
            vb->state = VB2_BUF_STATE_QUEUED;

        /* 更高层：vb2_streamon 调用 __vb2_queue_cancel */
    }
}
```

`vb2_streamon()` 在 `vb2_start_streaming` 失败后调用 `__vb2_queue_cancel()`：

```c
static void __vb2_queue_cancel(struct vb2_queue *q)
{
    struct vb2_buffer *vb;
    ...
    /* 强制把所有 buffer 从各种链表摘除，状态改回 DEQUEUED */
    list_for_each_entry(vb, &q->queued_list, queued_entry)
        vb2_buffer_done(vb, VB2_BUF_STATE_ERROR);
    ...
}
```

最终效果是：
1. 所有 buffer 回到 `DEQUEUED`；
2. 如果用户空间正在 `poll()` 或 `DQBUF`，会收到 `-EPIPE` 或 `-EINVAL`；
3. 用户空间需要重新 `QBUF` 再 `STREAMON`。

**关键点**：驱动的 `start_streaming` 必须保证“要么全成功、要么全回滚”，不能留下已使能的 DMA 或已上电的 sensor 半吊子状态。RK 驱动里通常在 `rkcif_start_streaming` 末尾用 `goto err` 统一关闭已开启的资源。

---

### 追问 2："`__video_do_ioctl` 里为什么要用 `video_devdata(file)` 而不是直接用 `file->private_data`？`video_device` 和 `v4l2_device` 是什么关系？"

#### 追问回答

`video_devdata(file)` 是 V4L2 封装的一层安全宏：

```c
// include/media/v4l2-dev.h
static inline struct video_device *video_devdata(struct file *file)
{
    return video_device(file->private_data);
}

static inline struct video_device *video_device(void *dev)
{
    struct video_device *vdev = dev;
    ...
    return vdev;
}
```

`file->private_data` 指向的是 `struct video_device *`，而 `video_device` 里通过 `struct v4l2_device *v4l2_dev` 指针与 V4L2 核心关联：

```c
// include/media/v4l2-dev.h
struct video_device {
    ...
    struct v4l2_device *v4l2_dev;   /* 指向所属 v4l2_device */
    const struct v4l2_file_operations *fops;
    const struct v4l2_ioctl_ops *ioctl_ops;
    struct vb2_queue *queue;        /* 指向本设备的 VB2 队列 */
    ...
};
```

关系图：

```
struct v4l2_device              struct video_device
    │                                  │
    │  v4l2_dev                        │  queue
    ▼                                  ▼
┌──────────┐                    ┌──────────┐
│  ISP/CIF │  1 : N             │ /dev/video0  ← 用户空间看到的节点
│  控制器  │<------------------│ /dev/video1  ← 不同 stream / pad
└──────────┘                    └──────────┘
       │
       │ subdevs 链表
       ▼
┌──────────┐
│ v4l2_subdev (Sensor)
└──────────┘
```

- `v4l2_device` 是逻辑设备，代表一个完整的 camera host（如 RK3588 ISP 控制器）；
- `video_device` 是用户空间设备节点，一个 `v4l2_device` 下面可以挂多个 `video_device`（如 capture0、capture1、selfpath、mainpath）；
- `video_devdata(file)` 的作用就是从 `file` 反查 `video_device`，进而拿到 `queue` 和 `ioctl_ops`。

---

### 追问 3："`v4l2_ioctls[]` 这张表有多大？如果我想加一个新的自定义 ioctl，比如 `VIDIOC_MY_IOCTL`，能不能直接改这张表？正确的做法是什么？"

#### 追问回答

`v4l2_ioctls[]` 定义在 `v4l2-ioctl.c`，大小约 100+ 项，覆盖所有标准 V4L2 ioctl。

**不能直接改这张表**，因为它是内核编译期常量，且改了会破坏 ABI。正确做法：

1. **优先用 `v4l2_ioctl_ops` 的 `vidioc_default`**：
   驱动在自己的 `video_device.ioctl_ops` 里提供 `.vidioc_default` 回调，对于未在标准表中找到的 cmd，内核会调用它。

```c
static const struct v4l2_ioctl_ops my_ioctl_ops = {
    .vidioc_querycap = my_querycap,
    ...
    .vidioc_default = my_default_ioctl,   /* 兜底 */
};
```

2. **或者使用 `VIDIOC_PRIVATE_BASE`**：
   V4L2 预留了 `VIDIOC_PRIVATE_BASE` 开始的 ioctl 号给驱动私有扩展，这些不走 `v4l2_ioctls[]`，而是由 `__video_do_ioctl` 的 `default` 分支处理。

```c
#define VIDIOC_MY_IOCTL _IOWR('V', BASE_VIDIOC_PRIVATE + 0, struct my_param)
```

3. **最推荐的做法**：如果只是想传额外参数给硬件，用 **V4L2 Control（v4l2_control / v4l2_ext_controls）**。Controls 通过 `v4l2_ctrl_handler` 动态注册，不需要改 ioctl 表，完美兼容 `v4l2-ctl` 和 GStreamer。

---

## Q3. v4l2_subdev 与 v4l2_device 的关系

### 面试问题

"V4L2 里 `v4l2_subdev` 和 `v4l2_device` 是什么关系？sensor 驱动从 `v4l2_subdev_init()` 到最终异步绑定到主机控制器，经历了哪些函数？还有，请把 `v4l2_subdev_call()` 这个宏展开给我看看，它到底是怎么做到按 ops 类型分发的？"

### 满分回答

#### 1. 关系：v4l2_device 是 "母公司"，v4l2_subdev 是 "子公司"

```c
// include/media/v4l2-device.h
struct v4l2_device {
    struct device *dev;                  /* 指向 platform_device.dev */
    struct list_head subdevs;            /* 链表头：所有已绑定的 subdev */
    ...
    void (*notify)(struct v4l2_subdev *sd,
                   unsigned int notification, void *arg);
};
```

```c
// include/media/v4l2-subdev.h
struct v4l2_subdev {
    struct list_head list;               /* 挂到 v4l2_device.subdevs */
    struct v4l2_device *v4l2_dev;        /* 反向指针，指向母公司 */
    const struct v4l2_subdev_ops *ops;   /* 操作集：core/pad/video/sensor */
    struct v4l2_subdev_entity entity;    /* Media Controller entity */
    u16 grp_id;                          /* 组 ID，用于批量调用 */
    ...
};
```

一个 `v4l2_device`（如 RK3588 ISP 控制器）通过 `subdevs` 链表管理 N 个 `v4l2_subdev`（如 Sensor、Lens、Flash、ISP 内部模块）。

#### 2. subdev 注册与异步绑定完整流程

**Step 1 — Sensor 驱动 probe**

```c
// drivers/media/i2c/imx219.c (示例)
static int imx219_probe(struct i2c_client *client)
{
    struct imx219 *priv;
    struct v4l2_subdev *sd;
    ...
    sd = &priv->sd;
    v4l2_subdev_init(sd, &imx219_subdev_ops);
    sd->flags |= V4L2_SUBDEV_FL_HAS_DEVNODE;
    sd->entity.function = MEDIA_ENT_F_CAM_SENSOR;
    ...
    v4l2_async_register_subdev(sd);
    ...
}
```

**`v4l2_subdev_init()`** 源码：

```c
// drivers/media/v4l2-core/v4l2-subdev.c
void v4l2_subdev_init(struct v4l2_subdev *sd,
                      const struct v4l2_subdev_ops *ops)
{
    memset(sd, 0, sizeof(*sd));
    sd->ops = ops;
    INIT_LIST_HEAD(&sd->list);
    ...
}
```

只做三件事：清零、`ops` 赋值、初始化链表。

**Step 2 — 异步注册**

```c
// drivers/media/v4l2-core/v4l2-async.c
int v4l2_async_register_subdev(struct v4l2_subdev *sd)
{
    struct v4l2_async_subdev *asd;
    ...
    asd = kzalloc(sizeof(*asd), GFP_KERNEL);
    asd->match.type = V4L2_ASYNC_MATCH_FWNODE;
    asd->match.fwnode = dev_fwnode(sd->dev);
    asd->sd = sd;
    ...
    list_add_tail(&asd->list, &asd_list);   /* 加入全局 asd_list */
    ...
    v4l2_async_try_all_subdevs();            /* 尝试匹配所有 notifier */
}
```

`asd_list` 是全局异步子设备等待队列。另一边，主机控制器（如 `rkisp1`）在 probe 时创建 `v4l2_async_notifier`，并把期望的 fwnode（设备树里的 `remote-endpoint`）注册进去：

```c
// drivers/media/platform/rockchip/rkisp1/rkisp1.c
static int rkisp1_probe(struct platform_device *pdev)
{
    ...
    v4l2_async_notifier_init(&rkisp1->notifier);
    v4l2_async_notifier_add_fwnode_subdev(&rkisp1->notifier,
                                          remote, &rkisp1_subdev_ops);
    v4l2_async_subdev_notifier_register(&rkisp1->v4l2_dev,
                                        &rkisp1->notifier);
    ...
}
```

**Step 3 — 匹配与绑定**

当 `v4l2_async_try_all_subdevs()` 发现某个 `asd->match.fwnode` 与 `notifier` 中的某一项匹配时，调用 notifier 的 `bound` 回调：

```c
static int rkisp1_subdev_bound(struct v4l2_async_notifier *notifier,
                               struct v4l2_subdev *subdev,
                               struct v4l2_async_subdev *asd)
{
    struct rkisp1_device *rkisp1 = ...;
    ...
    rkisp1->sensor = subdev;
    v4l2_device_register_subdev(&rkisp1->v4l2_dev, subdev);
    ...
}
```

`v4l2_device_register_subdev()` 把 `sd->list` 挂到 `v4l2_dev->subdevs` 链表，并设置 `sd->v4l2_dev = v4l2_dev`。至此绑定完成。

#### 3. `v4l2_subdev_call()` 宏展开

定义在 `include/media/v4l2-subdev.h`：

```c
#define v4l2_subdev_call(sd, o, f, args...)                    \
    (!(sd) ? -ENODEV : (((sd)->ops->o && (sd)->ops->o->f) ?    \
        (sd)->ops->o->f((sd) , ##args) : -ENOIOCTLCMD))
```

**逐层拆解**：

| 层级 | 表达式 | 含义 |
|------|--------|------|
| 空指针检查 | `!(sd) ? -ENODEV` | subdev 未初始化时返回无设备 |
| ops 存在检查 | `(sd)->ops->o` | 检查该 subdev 是否注册了 `o` 类 ops（如 `video`、`pad`） |
| 函数存在检查 | `(sd)->ops->o->f` | 检查具体函数指针非空（如 `s_stream`） |
| 调用 | `(sd)->ops->o->f((sd), ##args)` | 通过函数指针调用，第一个参数永远是 `sd` 自身 |
| 无命令 | `-ENOIOCTLCMD` | 该 ops 类别或函数未实现，返回不支持 |

一次典型调用的展开：

```c
v4l2_subdev_call(sensor_sd, video, s_stream, 1);
```

预处理后变成：

```c
(!(sensor_sd) ? -ENODEV :
    (((sensor_sd)->ops->video && (sensor_sd)->ops->video->s_stream) ?
        (sensor_sd)->ops->video->s_stream((sensor_sd), 1)
        : -ENOIOCTLCMD))
```

#### 4. ops 调用机制 — 以 `video` 和 `pad` 为例

`struct v4l2_subdev_ops` 完整定义（首次出现）：

```c
// include/media/v4l2-subdev.h
struct v4l2_subdev_ops {
    const struct v4l2_subdev_core_ops   *core;
    const struct v4l2_subdev_tuner_ops  *tuner;
    const struct v4l2_subdev_audio_ops  *audio;
    const struct v4l2_subdev_video_ops  *video;
    const struct v4l2_subdev_vbi_ops   *vbi;
    const struct v4l2_subdev_ir_ops    *ir;
    const struct v4l2_subdev_sensor_ops *sensor;
    const struct v4l2_subdev_pad_ops   *pad;
};
```

**video ops**（控制数据流开关）：

```c
struct v4l2_subdev_video_ops {
    int (*s_stream)(struct v4l2_subdev *sd, int enable);
    ...
};
```

**pad ops**（格式协商，Media Controller pipeline 核心）：

```c
struct v4l2_subdev_pad_ops {
    int (*enum_mbus_code)(struct v4l2_subdev *sd,
                          struct v4l2_subdev_state *state,
                          struct v4l2_subdev_mbus_code_enum *code);
    int (*get_fmt)(struct v4l2_subdev *sd,
                   struct v4l2_subdev_state *state,
                   struct v4l2_subdev_format *format);
    int (*set_fmt)(struct v4l2_subdev *sd,
                   struct v4l2_subdev_state *state,
                   struct v4l2_subdev_format *format);
    int (*link_validate)(struct v4l2_subdev *sd,
                         struct media_link *link,
                         struct v4l2_subdev_format *source_fmt,
                         struct v4l2_subdev_format *sink_fmt);
    ...
};
```

Host 驱动在 `set_fmt` 后调用 `v4l2_subdev_link_validate()`，它会遍历 pipeline 上所有 link，检查 source pad 与 sink pad 的 width/height/code 是否一致，防止格式错配导致 DMA 越界或画面花屏。

---

### 追问 1："如果主机控制器支持两个 sensor 接口（MIPI + DVP），有两个 `v4l2_subdev`，调用 `v4l2_device_call_all()` 和 `v4l2_subdev_call()` 有什么区别？"

#### 追问回答

```c
// include/media/v4l2-device.h
#define v4l2_device_call_all(v4l2_dev, grpid, o, f, args...)    \
({                                                                  \
    struct v4l2_subdev *__sd;                                       \
    long __result = -ENODEV;                                        \
    list_for_each_entry(__sd, &(v4l2_dev)->subdevs, list) {       \
        if (grpid && __sd->grp_id != grpid)                         \
            continue;                                               \
        if (!(__sd)->ops->o || !(__sd)->ops->o->f)                  \
            continue;                                               \
        __result = (__sd)->ops->o->f(__sd , ##args);               \
        if (__result && __result != -ENOIOCTLCMD)                   \
            break;                                                  \
    }                                                               \
    __result;                                                       \
})
```

- **`v4l2_subdev_call(sd, ...)`**：单播，精确调用某一个 subdev（如只让当前 pipeline 上的 sensor 启动）。
- **`v4l2_device_call_all(v4l2_dev, ...)`**：组播，遍历 `v4l2_dev->subdevs` 链表，对所有 `grp_id` 匹配的 subdev 执行同一操作。

典型场景：
- 双路采集时，只 streamon 其中一路，用 `v4l2_subdev_call(stream->sensor_sd, video, s_stream, 1)`；
- 系统休眠时要把所有 sensor、ISP、flash 同时断电，用 `v4l2_device_call_all(&rkisp1->v4l2_dev, 0, core, s_power, 0)`。

注意 `v4l2_device_call_all` 遇到第一个 **非 -ENOIOCTLCMD 的错误** 就会 `break`，所以返回值是最先出错的那个 subdev 的错误码。

---

### 追问 2："`v4l2_subdev_link_validate()` 一般在什么时候被调用？如果 sensor 输出 RAW10 但 ISP 端 pad 配成了 RAW8，内核会在哪一步报错？"

#### 追问回答

`v4l2_subdev_link_validate()` 通常在两个时机触发：

1. **`media_pipeline_start()`**：用户空间 `ioctl(media_fd, MEDIA_IOC_SETUP_LINK)` 或 `VIDIOC_STREAMON` 时，Media Controller 框架调用 `v4l2_pipeline_link_validate()` 遍历整条 pipeline，对每个 link 调用 source/sink pad 的 `link_validate`。
2. **`set_fmt` 时**：某些驱动显式在 `pad_ops->set_fmt` 里调用 `v4l2_subdev_link_validate()` 提前检查。

错误链路：

```
VIDIOC_STREAMON
    └── vb2_ioctl_streamon()
            └── vb2_streamon()
                    └── start_streaming callback
                            └── media_pipeline_start()
                                    └── v4l2_pipeline_link_validate()
                                            └── v4l2_subdev_link_validate()
                                                    └── rkisp1_csi_link_validate()
```

在 `rkisp1_csi_link_validate()`（`drivers/media/platform/rockchip/rkisp1/rkisp1-csi.c`）中：

```c
static int rkisp1_csi_link_validate(struct v4l2_subdev *sd,
                                     struct media_link *link,
                                     struct v4l2_subdev_format *source_fmt,
                                     struct v4l2_subdev_format *sink_fmt)
{
    ...
    if (source_fmt->format.code != sink_fmt->format.code)
        return -EPIPE;   /* 或 -EINVAL，格式不匹配 */
    ...
}
```

若 sensor 发 `0x2B`（RAW10，mbus code 为 `MEDIA_BUS_FMT_SRGGB10_1X10`），而 ISP sink pad 期望 `MEDIA_BUS_FMT_SRGGB8_1X8`，`link_validate` 返回 `-EPIPE`，最终 `VIDIOC_STREAMON` 失败，用户空间拿到 `-EPIPE`。

---

### 追问 3："`v4l2_subdev` 的 `entity` 和 Media Controller 里的 `media_entity` 是什么关系？设备树里 `remote-endpoint` 是怎么映射到 `media_pad` 的？"

#### 追问回答

```c
// include/media/v4l2-subdev.h
struct v4l2_subdev {
    ...
    struct media_entity entity;          /* Media Controller entity */
    ...
};
```

`v4l2_subdev.entity` 就是 `struct media_entity`（定义在 `include/media/media-entity.h`），初始化时通过 `media_entity_pads_init()` 分配 pad 数组：

```c
int media_entity_pads_init(struct media_entity *entity, u16 num_pads,
                           struct media_pad *pads);
```

`media_pad` 结构体：

```c
struct media_pad {
    struct media_entity *entity;     /* 指向所属 entity */
    u16 index;                       /* pad 编号 */
    unsigned long flags;             /* MEDIA_PAD_FL_SINK / SOURCE */
    ...
};
```

设备树 `remote-endpoint` 的映射发生在 `v4l2_fwnode_endpoint_parse()`：

```c
// drivers/media/v4l2-core/v4l2-fwnode.c
int v4l2_fwnode_endpoint_parse(struct fwnode_handle *fwnode,
                               struct v4l2_fwnode_endpoint *vep)
{
    ...
    fwnode_property_read_u32(fwnode, "remote-endpoint", &port);
    ...
}
```

但 `remote-endpoint` 本身不是直接映射 pad，而是描述 **graph** 连接。驱动在 `probe` 中解析设备树的 `ports` 节点，把每个 port 下多个 endpoint 注册为 `media_pad`：

```
devices-tree:
  rkcif: cif@... {
      ports {
          port@0 {
              reg = <0>;
              endpoint@0 {
                  remote-endpoint = <&imx219_out>;
              };
          };
      };
  };
```

驱动代码：

```c
// rkcif-dev.c
rkcif->pads[RKCIF_PAD_SINK].flags = MEDIA_PAD_FL_SINK;
rkcif->pads[RKCIF_PAD_SRC].flags = MEDIA_PAD_FL_SOURCE;
media_entity_pads_init(&rkcif->sd.entity, RKCIF_NUM_PADS, rkcif->pads);
```

`v4l2_async_notifier` 匹配成功后，Media Controller 框架自动在 `media_device` 中创建 `media_link`，连接两个 pad：

```c
media_create_pad_link(&sensor->entity, 0,   /* sensor source pad 0 */
                        &host->entity, 0,    /* host sink pad 0 */
                        MEDIA_LNK_FL_ENABLED);
```

用户空间 `media-ctl -p` 看到的拓扑，就是这一组 `media_entity`、`media_pad`、`media_link` 的图结构。

---

## Q4. MIPI CSI-2 数据包结构

### 面试问题

"MIPI CSI-2 在物理层传输时，数据包长什么样？Frame Start、Line Start、Pixel Data 分别是哪种包？短包和长包的结构差异在哪？如果 sensor 输出 RAW10，Data Type 是多少？"

### 满分回答

MIPI CSI-2 协议定义在 **MIPI Alliance Specification for Camera Serial Interface 2 (CSI-2)**。数据在 Lane 上以 **字节流** 形式传输，协议层分为 **Short Packet** 和 **Long Packet**。

#### 1. 通用包结构

**Long Packet（像素数据行）：**

```
+--------+--------+--------+--------+-------------+--------+--------+
| Data   | Word Count      | ECC    | Payload ... | CRC             |
| ID     | (16-bit, WC)    | (8-bit)| (WC bytes)  | (16-bit)        |
| 1 byte | 2 bytes         | 1 byte |             | 2 bytes           |
+--------+--------+--------+--------+-------------+--------+--------+
      Packet Header (4 bytes)          Payload        Packet Footer
```

- **Data ID (DI)**：`{VC[1:0], DT[5:0]}`，高 2 位是 Virtual Channel，低 6 位是 Data Type。
- **Word Count**： payload 字节数，最大 65535。
- **ECC**：纠正 header（DI + WC）单 bit 错、检测 2 bit 错。
- **CRC**：CRC-16 覆盖整个 payload，Receiver 用它能检测传输错。

**Short Packet（帧/行同步）：**

```
+--------+--------+--------+--------+
| Data   | Short Packet  | ECC    |
| ID     | Data (16-bit) | (8-bit)|
| 1 byte | 2 bytes       | 1 byte |
+--------+--------+--------+--------+
      Packet Header (3 bytes)  + ECC
```

- 无 payload，无 CRC；
- 16-bit Data Field 对 Frame Start/End 表示 **Frame Number**，对 Line Start/End 表示 **Line Number**。

#### 2. 同步类 Data Type 编码

| Data Type (Hex) | 名称 | 包类型 | 说明 |
|----------------|------|--------|------|
| `0x00` | Frame Start (FS) | Short | 帧起始，Data Field = Frame Number |
| `0x01` | Frame End (FE)   | Short | 帧结束，Data Field = Frame Number |
| `0x02` | Line Start (LS)  | Short | 行起始（可选，通常省略） |
| `0x03` | Line End (LE)    | Short | 行结束（可选，通常省略） |

**实际项目中，大多数 sensor 省略 Line Start/End，只用 Frame Start + Frame End + 每行一个 Long Packet。** 这样可以减少协议开销，提高有效带宽。

#### 3. 像素类 Data Type 编码（常用）

| Data Type (Hex) | 格式 | 每像素 bit | 每像素字节 |
|----------------|------|-----------|-----------|
| `0x2A` | RAW8  | 8  | 1 |
| `0x2B` | RAW10 | 10 | 1.25（4 像素 5 字节打包） |
| `0x2C` | RAW12 | 12 | 1.5（2 像素 3 字节打包） |
| `0x2D` | RAW14 | 14 | 1.75 |
| `0x1E` | YUV422 8-bit | 16 | 2 |
| `0x18` | RGB666 | 18 | 2.25 |
| `0x1A` | RGB888 | 24 | 3 |

**RAW10 的具体打包方式**：

4 个像素（每个 10bit）共 40bit，打包成 5 字节：

```
Pixel[0] bits[9:2]  → Byte 0
Pixel[1] bits[9:2]  → Byte 1
Pixel[2] bits[9:2]  → Byte 2
Pixel[3] bits[9:2]  → Byte 3
Pixel[0] bits[1:0] |
Pixel[1] bits[1:0] | → Byte 4
Pixel[2] bits[1:0] |
Pixel[3] bits[1:0] |
```

即 **4 像素占用 5 字节**，每行 WC = width * 5 / 4。CSI-2 Receiver（如 RK3588 CIF）在解包时必须按此格式还原为 16bit/pixel（低 10bit 有效，高 6bit 补 0 或保持）。

#### 4. 一帧的典型包序列

```
[FS Short Packet]  DT=0x00, FrameNum=N
    |
    ▼
[Line 1 Long Packet]  DT=0x2B, WC = width * 5 / 4  (RAW10)
    |
    ▼
[Line 2 Long Packet]  DT=0x2B
    |
   ...
    |
    ▼
[Line H Long Packet]  DT=0x2B
    |
    ▼
[FE Short Packet]  DT=0x01, FrameNum=N
```

**关于 Virtual Channel**：若总线上挂了两颗 sensor（通过 MIPI 切换器或双 lane group），可用 VC=0 和 VC=1 区分。RK3588 CIF 控制器内部有 VC 滤波器，只接收配置好的 VC。

---

### 追问 1："CSI-2 的 ECC 能纠正 header 多少 bit 错误？如果 payload CRC 校验失败，Receiver 通常会怎么做？"

#### 追问回答

**ECC**：单 bit 纠错，双 bit 检错。它只覆盖 Packet Header 的 3 字节（DI + WC 低字节 + WC 高字节 = 24 bit），通过 6 位 ECC 实现汉明码保护。

公式上，ECC 能纠正所有单 bit 翻转，检测到所有双 bit 翻转，但对 3 bit 及以上翻转可能漏检。MIPI 协议要求 Receiver 在检测到不可纠正的 header 错误时丢弃整个包。

**CRC-16 失败时的行为**：

1. **PHY 层**：D-PHY 本身有 8b/10b（或 128b/132b for C-PHY）编码和 lane deskew，能过滤大部分电气误码。
2. **Protocol 层**：若 CRC 校验失败，Receiver（RK3588 CIF）会在 **帧结束中断** 中标记该帧为 `VB2_BUF_STATE_ERROR`，并把错误统计写入寄存器 `CIF_ERR_STAT` 或 `MIPI_INTSTAT` 的 `crc_err_cnt`。
3. **驱动层**：`rkcif` 中断处理函数检测到 CRC 错误后，调用 `vb2_buffer_done(vb, VB2_BUF_STATE_ERROR)`，用户空间 `DQBUF` 时 `v4l2_buffer.flags` 会被置上 `V4L2_BUF_FLAG_ERROR`。
4. **用户层**：应用层通常选择丢弃该帧，避免编码/显示花屏。

---

### 追问 2："如果一行图像的像素不是 4 的倍数，RAW10 的 5 字节打包该怎么处理剩余像素？"

#### 追问回答

CSI-2 协议规定 **每行的 Word Count 必须是字节对齐的**，因此：

- 若宽度为 `W`，RAW10 总 bit 数 = `W * 10`。
- 必须满足 `W * 10 % 8 == 0`，即 `W % 4 == 0`。
- 若 sensor 原生输出宽度不是 4 的倍数（如某些分辨率下），sensor 内部会 **填充 dummy 像素**（通常重复最后一个有效像素或补 0），使 `W'` 为 4 的倍数。

Host 端（RK3588 ISP）在 `SRL`（Scaler）或 `Crop` 模块中裁剪掉这些 dummy 像素，最终 `v4l2_format` 返回给用户的宽度仍是原始有效宽度。

从驱动角度，`rkcif` 不关心内部像素打包，它只按 `WC` 字节数做 DMA。DMA 完成后，`rkisp1` 的 `crop` entity 负责在 Media Controller 链路里把裁剪参数写到 `ISP_CROP_X/Y/W/H` 寄存器。

---

### 追问 3："C-PHY 与 D-PHY 在数据包层有什么区别？RK3588 支持 C-PHY 吗？"

#### 追问回答

| 特性 | D-PHY | C-PHY |
|------|-------|-------|
| 线数 / Lane | 2 根（Dp/Dn）+ 1 根时钟 | 3 根（A/B/C），无时钟 Lane |
| 编码 | 8b/10b（1.0/1.1）或无（2.0） | 128b/132b + 三相位编码 |
| 带宽效率 | ~80%（8b/10b 开销） | ~96% |
| 最大速率 | ~2.5 Gbps/lane（v1.2） | ~2.5 Gsym/s → 等效 ~5.7 Gbps |
| 同步 | 依赖 Clock Lane DDR | 内嵌时钟于数据 symbol |
| Packet 层 | 完全相同（FS/FE/RAW10 等） | 完全相同 |

**C-PHY 在 Packet 层与 D-PHY 完全一致**，差异只在物理编码和电气层。CSI-2 协议把物理层抽象掉，软件驱动（V4L2 / VB2）完全不感知 D-PHY 还是 C-PHY。

**RK3588 不支持 C-PHY**，它只有 MIPI D-PHY v1.2（4 Lane，每 Lane 最高 2.5Gbps）。RK3588S 部分型号支持 D-PHY v2.0 的 Alternate Low-Power Mode（ALP），但也不是 C-PHY。

---

## Q5. D-PHY LP/HS 模式切换时序

### 面试问题

"MIPI D-PHY 的 Data Lane 从低功耗模式切换到高速模式时，波形是怎么变化的？为什么要先经过 LP-11、LP-00、HS-0 才能进入 HS 传输？Clock Lane 和 Data Lane 的时序差异在哪？"

### 满分回答

#### 1. LP 与 HS 的基本概念

D-PHY 每个 Lane 有两根差分线（Dp、Dn），工作于两种电气模式：

- **LP（Low Power）模式**：单端信号，电压 1.2V / 0V，速率 < 10 Mbps，用于控制、同步、进入/退出 HS。
- **HS（High Speed）模式**：差分信号，电压摆幅 200mV，速率数百 Mbps ~ 几 Gbps，用于传输像素数据。

二者本质区别在于 **驱动器结构**：LP 用单端 CMOS 驱动器，HS 用差分电流源驱动器。切换时需要先关一个、再开一个，中间存在死区时间。

#### 2. Data Lane 的完整切换波形

从 Stop State 到开始发送 HS 数据的完整序列：

```
电压
 │
1.2V ─┐      ┌──────────────────────────────
      │      │                               ╲  HS differential
      │      │                                ╲  (200mV swing,
      │      │                                 ╲   DDR data)
  0V  ─┘      │                                  ╲
      │  LP-11 │ LP-01 │ LP-00 │ HS-0 │   HS Data   │ LP-11
      │ (Stop) │(HS-   │(Bridge│      │             │(Stop)
      │        │ Rqst) │       │      │             │
      └────────┴───────┴───────┴──────┴─────────────┴───────► t
                │       │       │      │
                ▼       ▼       ▼      ▼
              T_LPX   T_HS_   T_HS_   T_HS_
                      PREPARE ZERO    TRAIL
```

各阶段详解：

| 阶段 | 状态 | Dp | Dn | 说明 |
|------|------|----|----|------|
| Stop | LP-11 | 1 | 1 | 空闲态，两个单端驱动都输出高 |
| HS-Request | LP-01 | 0 | 1 | Dp 拉低，Dn 保持高，表示请求进入 HS |
| Bridge | LP-00 | 0 | 0 | 两根线都拉低，单端驱动关闭，线路由终端电阻拉向中间电平 |
| HS-0 | HS differential 0 | Dp < Dn | | 差分驱动器使能，输出逻辑 0 |
| HS Data | HS 差分跳变 | 交替 | | DDR：时钟内嵌于数据翻转 |

> **注**：面试中若只要求简化版本（LP-11 → LP-00 → HS-0 → HS），可先说简化版，再补充 `LP-01` 是 D-PHY 标准规定的 HS-Request 态，不能被省略。完整协议状态机必须包含 `LP-01`。

关键时序参数（MIPI D-PHY spec v1.2）：

- **T_LPX**：LP-11 持续时间，最小 50ns；
- **T_HS_PREPARE**：LP-00 持续时间，最小 40ns + 4*UI，最大 85ns + 6*UI；
- **T_HS_ZERO**：HS-0 持续时间（差分驱动已使能但还没发同步序列），最小 105ns + 6*UI；
- **T_HS_TRAIL**：HS 结束后发 Trail 位的时间，最小 60ns + 4*UI；
- **T_HS_EXIT**：从 HS 回到 LP-11 的退出时间，最小 100ns。

#### 3. 为什么要这样设计？

1. **LP 用于控制，HS 用于高速数据**：
   - LP 下单端驱动简单、功耗低，适合长时间空闲；
   - HS 下差分电流源功耗高，但抗干扰强、速率高，适合突发大数据量传输。

2. **LP-00 Bridge 是电气安全切换点**：
   - 单端驱动关断、差分驱动未开的间隙，线路靠 100Ω 终端电阻稳定到共模电平（~200mV），防止差分驱动器上电时产生 glitch。

3. **HS-0 同步头（SYNC）**：
   - 进入 HS 后，必须先发送固定序列 `0xB8`（即 0001_1100 经过 8b/10b 编码后的 sync 字），让 Receiver 的 CDR（Clock Data Recovery）锁定数据边沿。`T_HS_ZERO` 就是为了保证 Receiver 有足够时间完成 CDR 锁定。

#### 4. Clock Lane 与 Data Lane 的时序差异

| 维度 | Clock Lane | Data Lane |
|------|-----------|-----------|
| **HS 进入** | Host 先进入，持续发送 DDR 时钟 | 在 Clock Lane 稳定后，按行/帧需要再进入 |
| **退出时机** | 帧间通常保持 HS（Continuous Clock Mode）或进入 LP（Non-Continuous） | 每行结束就退出到 LP-11（除非用 Continuous Data，极少见） |
| **LP-11 占比** | 若用 Continuous Clock，几乎不回到 LP-11，功耗较高 | 每帧/每行都回 LP-11，功耗低 |
| **T_HS_ZERO 要求** | 更长，因为 Receiver 所有 Data Lane 共用该时钟，必须先稳定 | 相对较短 |
| **SYNC 序列** | 不需要 8b/10b SYNC，时钟本身就是方波 | 每进一次 HS 都要发 SYNC 序列 |

RK3588 的 MIPI 控制器通常配置为 **Continuous Clock Mode**（Clock Lane 一直跑在 HS），这样每帧第一行不需要重新等待 CDR 锁定，降低行首噪声风险。Data Lane 则每帧结束后回到 LP-11，下帧 FS 时再重新进入 HS。

---

### 追问 1："如果 Data Lane 的 T_HS_PREPARE 太短，Receiver 没来得及完成电气切换，会出现什么现象？驱动里怎么调这个参数？"

#### 追问回答

**现象**：
- Receiver CDR 无法锁定，导致 **帧丢失** 或 **整帧数据错误**；
- RK3588 CIF 的 `MIPI_INTSTAT` 寄存器会报 `err_id`（Data ID 错）或 `err_ecc`，因为前几个 byte 被噪声污染；
- 用户空间表现为 `DQBUF` 得到的帧全是 `VB2_BUF_STATE_ERROR`，`dmesg` 中 `rkcif` 打印大量 `crc error` 或 `fifo overflow`。

**调节方式**：

D-PHY 时序参数在设备树或驱动寄存器中配置。RK3588 的 D-PHY 控制寄存器位于 `drivers/media/platform/rockchip/rkcif/rkcif-mipi.c`（或 PHY 独立驱动中）：

```c
/* 伪代码示意：RK D-PHY 寄存器 */
#define DPHY_TIMING1    0x00
#define DPHY_TIMING2    0x04

/* T_HS_PREPARE 由 TIMING1 的 bit[5:0] 控制，步进单位为 ns/UI */
writel(PREPARE_VAL << 0 | ZERO_VAL << 8, base + DPHY_TIMING1);
```

具体数值需满足 MIPI spec 范围：

```
40ns + 4*UI ≤ T_HS_PREPARE ≤ 85ns + 6*UI
```

其中 `UI = 1 / BitRate`。例如 1.5Gbps/lane 时，`UI ≈ 0.667ns`，则：
- 下限 ≈ 40 + 2.67 = 42.67ns
- 上限 ≈ 85 + 4.0 = 89ns

若驱动设得太短（如 30ns），就违反 spec，必须调大。RK 原厂 BSP 通常会给一组保守默认值，但在移植新 sensor 时，如果 sensor 的 `T_HS_EXIT` 较长，可能需要同步增大 Host 侧的 `T_CLK_MISS` 和 `T_HS_PREPARE` 容限。

---

### 追问 2："Clock Lane 的 Continuous Mode 和 Non-Continuous Mode 是怎么在寄存器里配置的？RK3588 CIF 接收器支持两种模式吗？"

#### 追问回答

MIPI D-PHY 的 Clock Lane 模式由 **sensor 端决定**，Receiver（Host）只能被动适应。

- **Continuous Clock**：sensor 的 clock lane 在帧间不退出 HS，一直发 DDR 时钟。Host 侧 CDR 持续锁定， jitter 小，但功耗高。
- **Non-Continuous Clock**：每帧结束 clock lane 回到 LP-11，下帧前重新进入 HS。功耗低，但每帧开头需要重新 SYNC。

RK3588 CIF/ISP 的 D-PHY 接收器 **两种都支持**，通过解析 clock lane 的 LP/HS 状态自动切换，无需 Host 软件显式配置。但部分早期 RK3568 BSP 中有一个 `continuous_clk` 的 device tree 属性，用于告知 CIF 控制器是否预期 clock lane 一直在线，从而优化 `T_CLK_MISS` 超时阈值。

寄存器层面（以 `rkcif` 为例）：

```c
// drivers/media/platform/rockchip/rkcif/rkcif-mipi.c
u32 val = readl(base + CIF_CSI_DPHY_CTRL);

/* 使能 clock lane 检测 */
val |= CIF_DPHY_CLK_ENABLE;

/* 如果是 non-continuous，需要打开 clk_miss 检测 */
val |= CIF_DPHY_CLK_MISS_DET;

writel(val, base + CIF_CSI_DPHY_CTRL);
```

注意：**驱动不应该强制改变 sensor 的 clock 模式**，而是通过 `v4l2_subdev_call(sensor, video, s_stream, 1)` 让 sensor 按自己默认配置输出，Host 只负责解析。

---

### 追问 3："RK3588 的 CIF 接收器支持 MIPI CSI-2 的 Virtual Channel，如果两颗 sensor 共用同一组 D-PHY（通过 MIPI 开关），CIF 怎么区分 VC0 和 VC1？驱动里需要做什么？"

#### 追问回答

RK3588 CIF 控制器内部有 **VC 滤波寄存器** `CIF_CSI_ID0` / `CIF_CSI_ID1`：

```c
// drivers/media/platform/rockchip/rkcif/rkcif-capture-mipi.c
/* 配置只接收 VC=0 且 DT=RAW10 的包 */
writel(0x00 << 6 | 0x2B, base + CIF_CSI_ID0);
/* 配置只接收 VC=1 且 DT=RAW10 的包 */
writel(0x01 << 6 | 0x2B, base + CIF_CSI_ID1);
```

CSI-2 的 Data ID 格式：`DI[7:6] = VC`，`DI[5:0] = DT`。CIF 接收器比对 `CIF_CSI_IDx` 寄存器，不匹配的包直接丢弃。

**驱动需要做的事**：

1. **Media Controller link 配置**：
   两颗 sensor 对应两个 `v4l2_subdev`，分别注册到 `media_device`。`rkcif` 有两个 `video_device`（如 `/dev/video0`、`/dev/video1`），各自绑定到不同 VC 的 DMA 通道。

2. **DMA 通道分离**：
   RK3588 CIF 支持双通道（channel 0 / channel 1），每通道独立 `start_streaming` 和 `vb2_queue`。驱动在 `queue_setup` 中根据 `vdev->id` 选择对应 VC 寄存器。

3. **MIPI 开关控制（如有）**：
   某些底板用 GPIO 控制的 MIPI 开关（如 TS3A5017）做物理切换。此时驱动需要在 `s_stream` 时通过 `gpio_set_value()` 选通对应 sensor，并把另一路的 CIF 通道关闭，避免总线冲突。

4. **时序约束**：
   两颗 sensor **不能同时输出 HS 数据**，因为 D-PHY 总线是共享介质。必须分时复用：sensor A streamon → capture → streamoff → switch → sensor B streamon。若需要真正同步双目，应接两组独立 D-PHY（RK3588 有两组 MIPI CSI-2 接口：CSI2_DPHY0 和 CSI2_DPHY1）。

---

> **本篇完**。Part 3b（Q6~Q10）将覆盖：Media Controller 拓扑遍历、设备树解析与 async notifier、IRQ 下半部与帧中断处理、V4L2 Control 框架、调试工具链（v4l2-ctl / media-ctl / yavta）。

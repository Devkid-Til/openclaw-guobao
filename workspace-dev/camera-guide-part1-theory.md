# Linux 嵌入式 Camera 面试指南 — Part 1：基础理论体系

> **面向读者**：Suhppi（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从内核源码级理解 Camera 子系统，建立从硬件到用户的完整知识图谱
> **深度要求**：不仅讲"是什么"，更讲"为什么"和"内核怎么实现"

---

## 1. Camera 子系统概述

### 1.1 Linux 多媒体架构全景图

Linux 内核中的 Camera 相关子系统并非孤立存在，而是嵌入在一个由 **V4L2**、**Media Controller**、**ALSA** 共同构成的多媒体框架中。理解它们之间的关系，是掌握 Camera 驱动的第一步。

```
┌─────────────────────────────────────────────────────────────┐
│                     Userspace                               │
│  ┌─────────┐  ┌─────────────┐  ┌───────────────────────┐  │
│  │ v4l2-ctl│  │ GStreamer   │  │ libcamera / RK MPP    │  │
│  │ (debug) │  │ (pipeline)  │  │ (production)          │  │
│  └────┬────┘  └──────┬──────┘  └───────────┬───────────┘  │
├───────┼──────────────┼─────────────────────┼──────────────┤
│       │              │                     │              │
│  ┌────▼────┐   ┌────▼────┐          ┌────▼────┐         │
│  │ V4L2    │   │ ALSA    │          │ V4L2    │         │
│  │ /dev/videoX │ /dev/snd/pcm │      │ /dev/videoX+1      │
│  │ (capture)   │ (audio in)   │      │ (output/overlay)   │
│  └────┬────┘   └─────────┘          └────────┘          │
├───────┼──────────────────────────────────────────────────┤
│       │              Kernel Space                       │
│  ┌────▼────────────────────────────────────────────┐   │
│  │           Media Controller Framework             │   │
│  │  (media device: /dev/media0, topology, pads)    │   │
│  └────┬────────────────────────────────────────────┘   │
│       │                                                │
│  ┌────▼────┐  ┌────────┐  ┌────────┐  ┌────────────┐  │
│  │ V4L2    │  │ V4L2   │  │ V4L2   │  │ Video      │  │
│  │ Subdev  │  │ M2M    │  │ Video  │  │ Decoder/   │  │
│  │ (sensor)│  │ (ISP)  │  │ Node   │  │ Encoder    │  │
│  │         │  │        │  │        │  │ (stateful) │  │
│  └────┬────┘  └───┬────┘  └────┬───┘  └─────┬──────┘  │
│       │           │            │            │         │
│  ┌────▼───────────▼────────────▼────────────▼──────┐  │
│  │              VB2 (Video Buffer 2)                 │  │
│  │  (mmap / userptr / dma-buf memory allocators)     │  │
│  └──────────────────────────────────────────────────┘  │
├─────────────────────────────────────────────────────────┤
│       │           Hardware Abstraction                │
│  ┌────▼────┐  ┌────────┐  ┌────────┐  ┌────────────┐ │
│  │ MIPI    │  │ D-PHY  │  │ ISP    │  │ I2C/SPI    │ │
│  │ CSI-2   │  │ (lane) │  │ (HW)   │  │ (control)  │ │
│  │ rx ctrl │  │        │  │        │  │            │ │
│  └────┬────┘  └────────┘  └────┬───┘  └────────────┘ │
├───────┼───────────────────────┼─────────────────────┤
│       │         SoC 内部总线  │                     │
│  ┌────▼───────────────────────▼──────────────────┐  │
│  │              RK3588 内部互联                     │  │
│  │  AXI / AHB / APB → DMA → DDR / SRAM            │  │
│  └────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────┘
```

**核心关系：**
- **V4L2 (Video for Linux 2)**：用户空间与内核 Camera 驱动的标准接口层。提供 `ioctl` 命令集、buffer 管理、格式协商。
- **Media Controller**：描述视频数据通路的拓扑结构（entity → pad → link），使能 **pipeline 动态配置**。现代 SoC 的 Camera 子系统（如 RK3588）必须依赖它来描述复杂的 ISP 路由。
- **V4L2 Subdev**：代表 pipeline 中的每个独立硬件模块（sensor、CSI 接收器、ISP、Scaler），通过 `v4l2_subdev_ops` 注册各自的配置/流控回调。

### 1.2 Camera Pipeline 各模块职责

#### Sensor（图像传感器）

图像传感器是 Camera pipeline 的**起点**，负责光电转换。

- **光电转换**：像素阵列（Pixel Array）将光子转换为模拟电信号，经 ADC 转为数字信号
- **Bayer RAW 输出**：绝大多数嵌入式 Sensor 输出 **Bayer 格式 RAW 数据**（RGGB/BGGR/GBRG/GRBG）。每个像素仅记录 R/G/B 之一，完整色彩依赖 ISP 做 **Demosaic（去马赛克）**
- **控制接口**：通过 **I2C** 或 **SPI** 寄存器配置曝光时间、增益、分辨率、输出窗口（W/H）、帧率、数据格式
- **数据接口**：通过 **MIPI CSI-2** / **DVP** / **LVDS** 输出图像数据流
- **典型芯片**：Sony IMX219/IMX415、OmniVision OV5647/OV8858、GalaxyCore GC2093

> **源码级关联**：
> Sensor 驱动在 Linux 中注册为 `v4l2_subdev`，核心结构 `struct v4l2_subdev` 通过 `v4l2_i2c_subdev_init()` 与 I2C 设备绑定。

#### CSI / D-PHY（物理层）

**CSI-2 (Camera Serial Interface 2)** 是 MIPI Alliance 定义的高速串行传输协议。

- **D-PHY**：CSI-2 的物理层实现，采用 **差分信号对（lane）** 传输
  - **LP (Low Power) 模式**：单端信号，10 Mbps，用于控制和初始化
  - **HS (High Speed) 模式**：差分信号，每 lane 可达 1.5 Gbps（D-PHY v1.2）或 2.5 Gbps（D-PHY v2.1）
- **Lane 配置**：支持 1/2/4 lane，lane 数越多，带宽越高
- **时钟关系**：CLK lane 由 Sensor 提供，与 DATA lane 存在固定相位关系，确保接收端正确采样

#### ISP（图像信号处理器）

ISP 是 Camera 画质的核心，负责将 Bayer RAW 转换为可用的 YUV/RGB 图像。

**ISP 典型处理流程：**

```
Bayer RAW Input
      │
      ▼
┌─────────────┐
│ Black Level │  减去暗电流偏移
│ Subtraction │
└──────┬──────┘
       ▼
┌─────────────┐
│   LSC       │  Lens Shading Correction（镜头阴影校正）
│ ( shading ) │  补偿光学系统边缘失光
└──────┬──────┘
       ▼
┌─────────────┐
│  Demosaic   │  去马赛克（Bayer → RGB）
│ (CFA Interp)│  常用算法：双线性插值、边缘导向、ML 辅助
└──────┬──────┘
       ▼
┌─────────────┐
│    AWB      │  Auto White Balance（自动白平衡）
│ (Gain R/G/B)│  校正色温导致的偏色
└──────┬──────┘
       ▼
┌─────────────┐
│    AE       │  Auto Exposure（自动曝光）
│ (统计/控制) │  基于直方图/亮度统计反馈调节 Sensor 曝光参数
└──────┬──────┘
       ▼
┌─────────────┐
│    AF       │  Auto Focus（自动对焦）
│ (反差/相位) │  检测图像清晰度峰值
└──────┬──────┘
       ▼
┌─────────────┐
│    NR       │  Noise Reduction（降噪）
│ (2D/3D NR)  │  空域/时域滤波，抑制 Sensor 热噪声
└──────┬──────┘
       ▼
┌─────────────┐
│   Gamma     │  Gamma 校正（线性亮度 → 感知亮度）
│ Correction  │
└──────┬──────┘
       ▼
┌─────────────┐
│   Color     │  Color Space Conversion（色彩空间转换）
│   Matrix    │  RGB → YUV / YCbCr
└──────┬──────┘
       ▼
┌─────────────┐
│   Output    │  YUV422 / YUV420 / RGB888
└─────────────┘
```

**关键 ISP 算法详解：**

| 模块 | 功能 | 面试常考点 |
|------|------|-----------|
| **Demosaic** | Bayer → RGB 插值 | 邻域插值 vs 边缘感知插值的伪色/锯齿问题 |
| **AWB** | 自动白平衡 | 灰世界假设、色温估计、增益计算 |
| **AE** | 自动曝光 | 直方图统计、曝光曲线、与 Sensor 的反馈环路 |
| **AF** | 自动对焦 | 反差检测 AF (CDAF)、相位检测 AF (PDAF) |
| **NR** | 降噪 | 2D NR（空域）、3D NR（时域/运动自适应） |
| **HDR** | 高动态范围 | 长短曝光合成、色调映射 (Tone Mapping) |
| **LSC** | 镜头阴影校正 | 中心亮边缘暗的光学特性补偿 |

#### V4L2（内核抽象层）

V4L2 是 Linux 内核为用户空间提供的**标准视频捕获/输出接口**。

- **设备节点**：`/dev/videoX`（视频节点）、`/dev/v4l-subdevX`（子设备）、`/dev/mediaX`（媒体控制器）
- **核心机制**：
  - `ioctl` 接口：设备发现、格式协商、buffer 分配、流控
  - `vb2_queue`：buffer 队列管理（分配、入队、出队、同步）
  - `v4l2_subdev`：pipeline 中各硬件模块的统一抽象
- **内存管理**：支持 **MMAP**、**USERPTR**、**DMA-BUF** 三种 buffer 模式

#### Userspace（应用层）

- **v4l2-ctl**：V4L2 官方调试工具，用于查询能力、设置格式、抓帧、流控
- **GStreamer**：多媒体框架，通过 `v4l2src` element 接入 V4L2 设备，构建完整 pipeline
- **libcamera**：现代 Camera 栈（Android/Raspberry Pi），抽象了复杂的 pipeline 配置
- **RK MPP (Media Process Platform)**：瑞芯微专有框架，封装了 V4L2 和 ISP 的复杂操作，提供 MPI 接口给上层

### 1.3 数据流转与接口边界

```
[Sensor] --MIPI CSI-2--> [CSI RX] --AXI--> [ISP] --AXI--> [DDR]
   │                                                    │
   │ I2C                                               │ V4L2
   ▼                                                    ▼
[Sens Regs]                                        [App Buffer]
   │
   │ v4l2_subdev_call(.s_stream)
   ▼
[Media Controller] --枚举 pipeline---> [v4l2-ctl/GStreamer]
```

**接口边界说明：**
1. **Sensor ↔ SoC**：MIPI CSI-2（数据）+ I2C（控制）
2. **CSI RX ↔ ISP**：SoC 内部 AXI 总线（DMA 传输）
3. **ISP ↔ DDR**：DMA 写入内存（通过 vb2_queue 管理的 buffer）
4. **Kernel ↔ Userspace**：V4L2 `ioctl` 接口 + `mmap()` 内存映射

---

## 2. V4L2 深入解析

### 2.1 V4L2 核心数据结构（源码级）

#### `struct v4l2_device`

```c
// include/media/v4l2-device.h
/*
 * v4l2_device - 主设备结构，代表一个 V4L2 设备实例
 * 通常是驱动中最高层级的结构，管理 subdev、notify 回调
 */
struct v4l2_device {
    struct device *dev;                    /* 指向父 struct device（通常为 platform_device.dev） */
#if defined(CONFIG_MEDIA_CONTROLLER)
    struct media_device *mdev;             /* 指向关联的 media_device，用于 Media Controller */
#endif
    struct list_head subdevs;              /* 挂接所有 v4l2_subdev 的链表头 */
    spinlock_t lock;                       /* 保护 subdevs 链表的自旋锁 */
    char name[V4L2_DEVICE_NAME_SIZE];      /* 设备名称，通常为 "rkisp-vir0" 等形式 */
    void (*notify)(struct v4l2_subdev *sd, /* 子设备通知父设备的回调 */
                   unsigned int notification, void *arg);
    struct v4l2_ctrl_handler *ctrl_handler; /* 关联的 control handler */
};
```

**生命周期：**
```c
int v4l2_device_register(struct device *dev, struct v4l2_device *v4l2_dev);
void v4l2_device_unregister(struct v4l2_device *v4l2_dev);
```

在 RK3588 的 `rk_isp` 驱动中，`v4l2_device` 作为 ISP 控制器的顶层结构，所有 sensor subdev、ISP subdev 都挂接在其 `subdevs` 链表上。

#### `struct video_device`

```c
// include/media/v4l2-dev.h
/*
 * video_device - 创建 /dev/videoX 节点的核心结构
 * 包含 file_operations、ioctl 回调、vb2_queue 指针等
 */
struct video_device {
#if defined(CONFIG_MEDIA_CONTROLLER)
    struct media_entity entity;            /* Media Controller 实体 */
    struct media_intf_devnode *intf_devnode; /* 媒体接口设备节点 */
    struct media_pipeline pipe;           /* pipeline 状态 */
#endif
    const struct v4l2_file_operations *fops; /* 文件操作：open/release/read/poll/mmap */
    struct device dev;                     /* 字符设备内核结构 */
    struct cdev *cdev;                     /* 字符设备 */
    struct v4l2_device *v4l2_dev;          /* 指向所属的 v4l2_device */
    const struct v4l2_ioctl_ops *ioctl_ops; /* ioctl 命令分发表 */
    const struct vb2_queue *queue;         /* 指向 Video Buffer 2 队列 */
    char name[32];                         /* 设备名称 */
    enum vfl_devnode_type vfl_type;        /* 类型：VFL_TYPE_GRABBER(视频)/VBI/RADIO/... */
    enum vfl_dir vfl_dir;                /* 方向：VFL_DIR_RX(捕获)/TX(输出)/M2M */
    int minor;                             /* 次设备号 */
    u16 num;                               /* 设备编号（/dev/video[num]） */
    /* ... */
};
```

**注册流程：**
```c
/* 初始化 video_device */
struct video_device *vdev = video_device_alloc();
vdev->fops = &my_fops;
vdev->ioctl_ops = &my_ioctl_ops;
vdev->v4l2_dev = &my_v4l2_dev;
vdev->queue = &my_vb2_queue;
strlcpy(vdev->name, "rkisp_mainpath", sizeof(vdev->name));

/* 注册设备节点 */
int video_register_device(struct video_device *vdev,
                          enum vfl_devnode_type type,  /* VFL_TYPE_GRABBER */
                          int nr);                     /* -1 = auto alloc */
```

#### `struct vb2_queue`

```c
// include/media/videobuf2-core.h
/*
 * vb2_queue - Video Buffer 2 队列管理核心
 * 负责 buffer 分配、状态机管理、内存类型协商
 */
struct vb2_queue {
    enum v4l2_buf_type type;               /* 类型：V4L2_BUF_TYPE_VIDEO_CAPTURE */
    enum v4l2_memory memory;               /* 内存模式：MMAP/USERPTR/DMABUF */
    struct vb2_buffer *bufs[VB2_MAX_FRAME]; /* buffer 指针数组 */
    unsigned int num_buffers;            /* 当前分配的 buffer 数量 */
    struct mutex *lock;                    /* 驱动提供的锁 */
    const struct vb2_ops *ops;            /* 驱动回调：queue_setup/buf_init/start_streaming */
    const struct vb2_mem_ops *mem_ops;   /* 内存分配器：vb2_dma_contig_memops 等 */
    void *drv_priv;                        /* 驱动私有数据 */
    /* ... 状态机、序列计数、时间戳等 ... */
};
```

**核心回调 `struct vb2_ops`：**
```c
struct vb2_ops {
    int (*queue_setup)(struct vb2_queue *q, unsigned int *num_buffers,
                       unsigned int *num_planes, unsigned int sizes[],
                       struct device *alloc_devs[]);
    /* 驱动确认/修改 buffer 数量、plane 数量、大小 */

    int (*buf_init)(struct vb2_buffer *vb);
    /* 每个 buffer 首次分配时调用 */

    int (*buf_prepare)(struct vb2_buffer *vb);
    /* buffer 入队前准备（缓存同步等） */

    int (*start_streaming)(struct vb2_queue *q, unsigned int count);
    /* 首个 buffer 入队后启动硬件流 */

    void (*stop_streaming)(struct vb2_queue *q);
    /* 停止硬件流，释放所有 buffer */

    void (*buf_queue)(struct vb2_buffer *vb);
    /* buffer 从用户入队到驱动 */
};
```

#### `struct v4l2_buffer`

```c
// include/uapi/linux/videodev2.h
/*
 * v4l2_buffer - 用户空间与内核交换 buffer 信息的结构
 * 通过 VIDIOC_QBUF / VIDIOC_DQBUF ioctl 传递
 */
struct v4l2_buffer {
    __u32 index;                           /* buffer 序号 */
    __u32 type;                            /* V4L2_BUF_TYPE_VIDEO_CAPTURE */
    __u32 bytesused;                       /* 实际写入的字节数 */
    __u32 flags;                           /* 状态标志：V4L2_BUF_FLAG_DONE */
    __u32 field;                           /* 扫描方式：V4L2_FIELD_NONE/INTERLACED */
    struct timeval timestamp;              /* 捕获时间戳 */
    struct v4l2_timecode timecode;         /* 时间码 */
    __u32 sequence;                        /* 帧序列号 */
    __u32 memory;                          /* V4L2_MEMORY_MMAP/USERPTR/DMABUF */
    union {
        __u32 offset;                      /* MMAP 模式：内核分配的偏移 */
        unsigned long userptr;           /* USERPTR 模式：用户提供的地址 */
        struct v4l2_plane *planes;       /* 多 plane（如 YUV420） */
        int fd;                            /* DMABUF 模式：文件描述符 */
    } m;
    __u32 length;                          /* buffer 大小 */
    __u32 reserved2;
    __u32 reserved;
};
```

#### `struct v4l2_format`

```c
// include/uapi/linux/videodev2.h
/*
 * v4l2_format - 像素格式与分辨率描述
 * VIDIOC_G_FMT: 获取当前格式
 * VIDIOC_S_FMT: 设置格式（驱动可能调整参数至最接近支持值）
 * VIDIOC_TRY_FMT: 验证格式但不应用
 */
struct v4l2_format {
    __u32 type;                            /* V4L2_BUF_TYPE_VIDEO_CAPTURE */
    union {
        struct v4l2_pix_format pix;       /* 单 plane 格式（packed） */
        struct v4l2_pix_format_mplane pix_mp; /* 多 plane 格式（如 NV12） */
        struct v4l2_window win;           /* overlay */
        struct v4l2_vbi_format vbi;       /* VBI */
        struct v4l2_sliced_vbi_format sliced;
        struct v4l2_sdr_format sdr;       /* SDR */
        struct v4l2_meta_format meta;    /* 元数据 */
        __u8 raw_data[200];               /* 预留 */
    } fmt;
};

/* pix 结构核心字段 */
struct v4l2_pix_format {
    __u32 width;                           /* 图像宽度 */
    __u32 height;                          /* 图像高度 */
    __u32 pixelformat;                     /* 四字符码：V4L2_PIX_FMT_YUYV / V4L2_PIX_FMT_NV12 / ... */
    __u32 field;                           /* V4L2_FIELD_NONE */
    __u32 bytesperline;                    /* 每行字节数（stride，可能含 padding） */
    __u32 sizeimage;                       /* 图像总字节数 */
    __u32 colorspace;                      /* V4L2_COLORSPACE_SRGB / REC709 / ... */
    /* ... */
};
```

### 2.2 V4L2 接口规范

#### ioctl 命令分类

| ioctl | 功能 | 面试常考点 |
|-------|------|-----------|
| `VIDIOC_QUERYCAP` | 查询设备能力 | 检查 `capabilities` 的 `V4L2_CAP_VIDEO_CAPTURE` / `V4L2_CAP_STREAMING` |
| `VIDIOC_ENUM_FMT` | 枚举支持的像素格式 | `type` 字段对应 capture/output |
| `VIDIOC_G_FMT` | 获取当前格式 | 返回值可能不等于设置值（驱动调整） |
| `VIDIOC_S_FMT` | 设置格式 | **副作用**：会隐式重置 crop/composer，可能清除 buffer |
| `VIDIOC_REQBUFS` | 申请 buffer | `count=0` 用于释放；返回实际分配数量 |
| `VIDIOC_QUERYBUF` | 查询 buffer 信息 | MMAP 模式下获取 offset，用于 `mmap()` |
| `VIDIOC_QBUF` | buffer 入队 | 标记 buffer 为可用，可填充数据 |
| `VIDIOC_DQBUF` | buffer 出队 | 等待并取出已填充的 buffer |
| `VIDIOC_STREAMON` | 启动视频流 | 此后驱动开始向 buffer 写入帧 |
| `VIDIOC_STREAMOFF` | 停止视频流 | 停止硬件，清空 buffer 队列 |
| `VIDIOC_G_CTRL/S_CTRL` | 获取/设置控制项 | 曝光、增益、白平衡等 |
| `VIDIOC_QUERYCTRL` | 查询 control 信息 | min/max/default/step |
| `VIDIOC_SUBDEV_S_FMT` | 设置 subdev 格式 | Media Controller pipeline 中配置各节点分辨率 |

**典型用户空间抓帧代码骨架：**

```c
int fd = open("/dev/video0", O_RDWR | O_NONBLOCK);

/* 1. 查询能力 */
struct v4l2_capability cap;
ioctl(fd, VIDIOC_QUERYCAP, &cap);
assert(cap.capabilities & V4L2_CAP_VIDEO_CAPTURE);
assert(cap.capabilities & V4L2_CAP_STREAMING);

/* 2. 设置格式 */
struct v4l2_format fmt = {
    .type = V4L2_BUF_TYPE_VIDEO_CAPTURE,
    .fmt.pix = {
        .width = 1920,
        .height = 1080,
        .pixelformat = V4L2_PIX_FMT_YUYV,
        .field = V4L2_FIELD_NONE,
    }
};
ioctl(fd, VIDIOC_S_FMT, &fmt);

/* 3. 申请 buffer */
struct v4l2_requestbuffers req = {
    .count = 4,
    .type = V4L2_BUF_TYPE_VIDEO_CAPTURE,
    .memory = V4L2_MEMORY_MMAP,
};
ioctl(fd, VIDIOC_REQBUFS, &req);

/* 4. MMAP 映射 */
void *buffers[4];
for (int i = 0; i < req.count; i++) {
    struct v4l2_buffer buf = {
        .type = V4L2_BUF_TYPE_VIDEO_CAPTURE,
        .memory = V4L2_MEMORY_MMAP,
        .index = i,
    };
    ioctl(fd, VIDIOC_QUERYBUF, &buf);
    buffers[i] = mmap(NULL, buf.length, PROT_READ, MAP_SHARED, fd, buf.m.offset);
    ioctl(fd, VIDIOC_QBUF, &buf);  /* 入队 */
}

/* 5. 启动流 */
enum v4l2_buf_type type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
ioctl(fd, VIDIOC_STREAMON, &type);

/* 6. 抓帧循环 */
fd_set fds;
while (running) {
    FD_ZERO(&fds);
    FD_SET(fd, &fds);
    select(fd + 1, &fds, NULL, NULL, NULL);  /* 等待可读 */

    struct v4l2_buffer buf = {
        .type = V4L2_BUF_TYPE_VIDEO_CAPTURE,
        .memory = V4L2_MEMORY_MMAP,
    };
    ioctl(fd, VIDIOC_DQBUF, &buf);            /* 出队：获取已填充帧 */
    process_frame(buffers[buf.index], buf.bytesused);
    ioctl(fd, VIDIOC_QBUF, &buf);             /* 重新入队 */
}

/* 7. 停止 */
ioctl(fd, VIDIOC_STREAMOFF, &type);
```

#### Buffer 管理三种模式对比

| 模式 | 内存归属 | 零拷贝 | 适用场景 | 面试要点 |
|------|---------|--------|----------|----------|
| **MMAP** | 内核分配，用户映射 | 否（有一次映射） | 通用、调试 | `mmap()` 后 `MAP_SHARED`；内核用 `vb2_dma_contig_memops` 或 `vb2_vmalloc_memops` 分配 |
| **USERPTR** | 用户分配，告知内核 | 否（内核需验证/拷贝） | 特殊内存 | 用户 `malloc()` / 来自其他模块的 buffer；内核检查物理连续性 |
| **DMA-BUF** | 外部分配，fd 传递 | **是** | 生产环境、零拷贝 | 基于文件描述符共享，跨驱动复用 buffer；DRM/Gralloc/GStreamer 常用 |

**MMAP 详细机制：**

```
Userspace                    Kernel                     Hardware
   │                           │                           │
   │  open("/dev/video0")      │                           │
   ├──────────────────────────>│                           │
   │                           │  video_open()             │
   │                           │  vb2_queue_init()         │
   │                           │                           │
   │  VIDIOC_REQBUFS           │                           │
   ├──────────────────────────>│                           │
   │                           │  vb2_core_reqbufs()       │
   │                           │  mem_ops->alloc() ────────>│  DMA contiguous
   │                           │  (e.g. dma_alloc_coherent)│  memory
   │                           │                           │
   │  VIDIOC_QUERYBUF          │                           │
   ├──────────────────────────>│                           │
   │  <─ buf.m.offset          │                           │
   │                           │                           │
   │  mmap(fd, offset)         │                           │
   ├──────────────────────────>│                           │
   │  <─ user_va               │  v4l2_mmap()              │
   │                           │  vb2_mmap()               │
   │                           │  remap_pfn_range()        │
   │                           │  (建立页表映射)            │
   │                           │                           │
   │  VIDIOC_STREAMON          │                           │
   ├──────────────────────────>│                           │
   │                           │  vb2_start_streaming()    │
   │                           │  ops->start_streaming()   │
   │                           │  启动 DMA                 │
   │                           │                           │
   │  select()/poll()          │                           │
   ├──────────────────────────>│                           │
   │  <─ readable              │  vb2_poll()               │
   │                           │  DMA complete IRQ         │
   │                           │  vb2_buffer_done()        │
   │                           │  wake_up()                │
   │                           │                           │
   │  VIDIOC_DQBUF             │                           │
   ├──────────────────────────>│                           │
   │  <─ filled buffer index   │  返回 vb 索引             │
   │                           │                           │
   │  read(user_va)            │  (直接访问，无拷贝)       │
   ├──────────────────────────>│  页表命中                 │
   │                           │                           │
```

#### 多路复用 select/poll/epoll 在 V4L2 中的应用

V4L2 设备节点支持标准的多路复用接口，这是**非阻塞抓帧**的核心。

```c
/* 驱动侧：vb2_poll */
unsigned int vb2_poll(struct vb2_queue *q, struct file *file, poll_table *wait)
{
    /* 注册等待队列到 poll_table */
    poll_wait(file, &q->done_wq, wait);

    if (!list_empty(&q->done_list))
        return POLLIN | POLLRDNORM;  /* 有完成的 buffer */

    return 0;
}
```

**为什么用 select/poll/epoll 而非轮询？**
- 轮询（`read` 非阻塞循环）浪费 CPU，且无法处理多设备
- `select/poll` 让内核在 buffer 完成时唤醒进程，**事件驱动**
- `epoll` 在大规模 fd 场景下效率更高，V4L2 fd 同样适用

**注意点**：`VIDIOC_DQBUF` 默认是**阻塞**的（若 `O_NONBLOCK` 未设置），但建议配合 `select()` 使用，以支持同时等待多个设备或超时处理。

### 2.3 V4L2 驱动注册流程（函数调用链）

以下是一个典型 Camera 驱动（如 RK3588 ISP）的注册序列：

```
platform_driver_register(&rk_isp_driver)
    │
    ▼
rk_isp_probe(struct platform_device *pdev)
    │
    ├──▶ v4l2_device_register(&pdev->dev, &isp->v4l2_dev)
    │       │
    │       ├── 初始化 v4l2_dev->name, dev, subdevs 链表
    │       └── 若 CONFIG_MEDIA_CONTROLLER，绑定 media_device
    │
    ├──▶ media_device_init(&isp->media_dev, &pdev->dev)
    │       └── 初始化 media controller 框架
    │
    ├──▶ 创建 video_device 并注册
    │       │
    │       ├── video_device_alloc()
    │       ├── vdev->fops = &rk_isp_fops
    │       ├── vdev->ioctl_ops = &rk_isp_ioctl_ops
    │       ├── vdev->v4l2_dev = &isp->v4l2_dev
    │       ├── vb2_queue_init(&vdev->queue)  ← 见下文
    │       └── video_register_device(vdev, VFL_TYPE_GRABBER, -1)
    │               └── 注册字符设备 /dev/videoX
    │
    ├──▶ 初始化并注册 subdev（sensor、csi、isp 等）
    │       │
    │       ├── v4l2_subdev_init(sd, &sensor_subdev_ops)
    │       ├── sd->owner = THIS_MODULE
    │       ├── sd->dev = &client->dev  (I2C client)
    │       ├── v4l2_set_subdevdata(sd, priv)
    │       └── v4l2_device_register_subdev(&isp->v4l2_dev, sd)
    │               └── 将 sd 加入 v4l2_dev->subdevs 链表
    │
    └──▶ media_device_register(&isp->media_dev)
            └── 注册 /dev/media0
```

**`vb2_queue_init` 详细流程：**

```c
int vb2_queue_init(struct vb2_queue *q)
{
    /* 验证必要字段 */
    if (WARN_ON(!q->ops) || WARN_ON(!q->mem_ops))
        return -EINVAL;

    INIT_LIST_HEAD(&q->queued_list);   /* 已入队 buffer */
    INIT_LIST_HEAD(&q->done_list);    /* 已完成 buffer */
    init_waitqueue_head(&q->done_wq); /* 等待队列，用于 poll */

    /* 内存分配器选择（以 dma-contig 为例） */
    q->mem_ops = &vb2_dma_contig_memops;
    /* 提供：alloc / put / get_userptr / put_userptr / prepare / finish */

    /* 初始化 buffer 数组 */
    memset(q->bufs, 0, sizeof(q->bufs));

    return 0;
}
```

---

## 3. MIPI CSI-2 协议层

### 3.1 MIPI Alliance 协议栈分层

MIPI CSI-2 是 MIPI Alliance 定义的**移动设备 Camera 接口标准**，采用分层架构：

```
┌─────────────────────────────────────────┐
│  Application Layer (数据类型定义)       │
│  0x1E = YUV422_8b, 0x2B = RAW10, ...   │
├─────────────────────────────────────────┤
│  CSI-2 Protocol Layer (短包/长包)        │
│  帧同步/行同步/数据包                   │
├─────────────────────────────────────────┤
│  Low Level Protocol (LLP)               │
│  字节打包、SoT/EoT 序列                 │
├─────────────────────────────────────────┤
│  Lane Management Layer                  │
│  多 lane 分配与合并                     │
├─────────────────────────────────────────┤
│  PHY Layer (D-PHY / C-PHY)              │
│  物理信号、时钟、电气特性               │
└─────────────────────────────────────────┘
```

#### 物理层 D-PHY

D-PHY 是 MIPI CSI-2 最常用的物理层，采用 **1 对时钟 + 1~4 对数据 lane** 的差分结构。

**工作模式：**

| 模式 | 信号方式 | 速率 | 用途 |
|------|---------|------|------|
| **Control Mode (LP)** | 单端信号（LP-DT/LP-CK） | < 10 Mbps | 初始化、配置、低功耗待机 |
| **High Speed (HS)** | 差分信号 | 80 Mbps ~ 1.5 Gbps/lane (v1.2) | 图像数据传输 |
| **Escape Mode** | 单端，特定序列 | < 10 Mbps | LPDT（低功耗数据传输）、ULPS（超低功耗状态）、Trigger |

**HS 进入时序（关键面试点）：**

```
CLK lane:  LP-11 ──► LP-00 ──► HS-0  ──► HS-►►►►►  (持续 HS 差分)
                ▲       ▲       ▲        ▲
                │       │       │        └── 发送 HS 数据
                │       │       └── HS 准备（差分 0）
                │       └── 请求进入 HS
                └── LP 空闲状态（单端高）

DATA lane: LP-11 ──► LP-00 ──► HS-0  ──► HS-►►►►►
                （与 CLK 类似，但 DATA 可在 CLK 已 HS 后进入）
```

**关键信号电平（面试常考）：**
- LP-11：LP-DP = 1, LP-DN = 1（单端高电平，空闲态）
- LP-00：LP-DP = 0, LP-DN = 0（单端低电平，进入 HS 请求）
- HS-0：差分 D+ = 0, D- = 1（差分 0，准备态）
- HS-1：差分 D+ = 1, D- = 0（差分 1，数据传输）

#### 协议层 CSI-2

CSI-2 数据以**包（Packet）**为单位传输，分为**短包（Short Packet）**和**长包（Long Packet）**。

**长包结构：**

```
┌──────────┬──────────┬─────────┬──────────┬─────────┬──────────┐
│  Data ID │ WC[15:0] │  ECC    │ Payload  │  CRC    │ Packet  │
│  (1B)    │  (2B)    │  (1B)   │(WC bytes)│  (2B)   │ Footer  │
│          │          │         │          │         │         │
│ DataType │ 数据长度 │ 纠错码  │ 像素数据 │ 校验码  │ (EoT)   │
│ + VC     │          │         │          │         │         │
└──────────┴──────────┴─────────┴──────────┴─────────┴──────────┘
         ▲          ▲          ▲          ▲          ▲
         │          │          │          │          │
      SoT (HS)      │          │          │          EoT (HS)
                    │          │          │
              Header (protected by ECC)   │
                                          │
                                    Payload (protected by CRC)
```

**短包结构（4 字节，无 payload）：**

```
┌──────────┬──────────┬──────────┬──────────┐
│  Data ID │  WC[7:0] │ WC[15:8] │   ECC    │
│  (1B)    │  (1B)    │  (1B)    │  (1B)    │
└──────────┴──────────┴──────────┴──────────┘
```

短包用于**帧同步**和**行同步**，其 Data Type 决定含义：

| Data Type (Hex) | 含义 | 用途 |
|----------------|------|------|
| 0x00 | Frame Start (FS) | 标记一帧开始 |
| 0x01 | Frame End (FE) | 标记一帧结束 |
| 0x02 | Line Start (LS) | 标记一行开始 |
| 0x03 | Line End (LE) | 标记一行结束 |
| 0x0A | Generic Short Packet | 通用短包 |

### 3.2 数据类型定义

CSI-2 规范定义了丰富的数据类型编码（Data ID 的低 6 位）：

| Data Type | 值 (Hex) | 格式 | 说明 |
|-----------|---------|------|------|
| YUV422 8-bit | 0x1E | YUV422 | 每像素 2 字节（Y0, U, Y1, V） |
| RGB888 | 0x24 | RGB24 | 每像素 3 字节 |
| RAW8 | 0x2A | Bayer RAW | 每像素 1 字节 |
| RAW10 | 0x2B | Bayer RAW | 10 bit，4 像素 = 5 字节打包 |
| RAW12 | 0x2C | Bayer RAW | 12 bit，2 像素 = 3 字节打包 |
| RAW14 | 0x2D | Bayer RAW | 14 bit，4 像素 = 7 字节打包 |
| User Defined 1 | 0x30 | 自定义 | 嵌入式数据 |

**RAW10 打包格式（关键面试点）：**

```
4 个像素（P0, P1, P2, P3），每个 10 bit，共 40 bit = 5 字节

字节 0: P0[9:2]
字节 1: P1[9:2]
字节 2: P2[9:2]
字节 3: P3[9:2]
字节 4: {P3[1:0], P2[1:0], P1[1:0], P0[1:0]}  ← 低 2 位打包
```

### 3.3 Lane 配置与带宽计算

**Lane 配置：**
- **1-lane**：低速 Sensor（< 150 MPixel/s）
- **2-lane**：主流 1080p/2K Sensor
- **4-lane**：4K/8K 高分辨率、高帧率 Sensor

**带宽计算公式：**

```
所需带宽 = 分辨率宽 × 分辨率高 × 帧率 × 每像素 bit 数 × (1 + 开销)

实际可用带宽 = lane数 × 每lane数据率 × 编码效率

其中：
- 编码效率 ≈ 80%（考虑 8b/10b 编码、包头开销、消隐期）
- D-PHY v1.2 每 lane 最高 1.5 Gbps
- D-PHY v2.1 每 lane 最高 2.5 Gbps
```

**示例计算（IMX415 4K@30fps RAW10）：**

```
分辨率：3840 × 2160
帧率：30 fps
格式：RAW10（10 bit/像素）

未压缩数据率 = 3840 × 2160 × 30 × 10 = 2.488 Gbps

考虑编码效率 80%：
所需 PHY 带宽 = 2.488 / 0.8 = 3.11 Gbps

D-PHY v1.2 4-lane 最大带宽 = 4 × 1.5 = 6 Gbps ✓（满足）
2-lane 最大带宽 = 2 × 1.5 = 3 Gbps（接近极限，不稳定）
```

**面试常见问题**：为什么 4K Sensor 通常用 4-lane？因为 2-lane 在 D-PHY v1.2 下带宽接近极限，且未考虑消隐期（H-blanking/V-blanking）和协议开销。

### 3.4 数据包结构详解

**一帧图像的 CSI-2 传输序列：**

```
LP-11 (Idle)
   │
   ▼
HS Mode Enter
   │
   ├──► Short Packet: Frame Start (FS)  [DT=0x00, VC=0]
   │
   ├──► Short Packet: Line Start (LS)   [DT=0x02, VC=0, WC=行号]
   │
   ├──► Long Packet: Pixel Data         [DT=0x2B (RAW10), WC=数据长度]
   │       Payload: 整行 Bayer RAW 数据
   │
   ├──► Short Packet: Line End (LE)     [DT=0x03, VC=0, WC=行号]
   │
   ├──► (重复 LS → Data → LE 共 height 次)
   │
   ├──► Short Packet: Frame End (FE)    [DT=0x01, VC=0]
   │
   ▼
HS Mode Exit → LP-11 (Idle)
```

### 3.5 D-PHY 时序深入

**CLK lane 与 DATA lane 相位关系：**

- CLK lane 在 **LP-11 → LP-00 → HS-0** 序列后，持续输出差分时钟
- DATA lane 可在 CLK 已稳定于 HS 模式后，独立进入 HS 模式
- 接收端（SoC CSI RX）使用 CLK 的边沿采样 DATA
- **DDR (Double Data Rate)**：数据在 CLK 的**上升沿和下降沿**都被采样，因此：
  ```
  实际数据率 = CLK 频率 × 2 × lane数
  ```

**Escape Mode 详解：**

Escape Mode 是 DATA lane 在 LP 状态下的特殊操作模式，通过特定序列进入：

```
进入序列：LP-11 → LP-10 → LP-00 → LP-01 → LP-00
           │     │      │      │      │
           │     │      │      │      └── Escape Mode 激活
           │     │      │      └── 关键状态
           │     │      └── 准备
           │     └── 过渡
           └── 起始
```

Escape Mode 下的命令：

| 命令 | 编码 | 功能 |
|------|------|------|
| **LPDT** | 0x87 | 低功耗数据传输（用单端信号传少量数据） |
| **ULPS** | 0x78 | 超低功耗状态（lane 进入高阻，功耗最低） |
| **Trigger** | 0x01~0x04 | 触发事件，唤醒接收端 |

---

## 4. RK3588 平台 Camera 架构

### 4.1 Rockchip ISP/VICAP 架构概览

RK3588 是瑞芯微旗舰 SoC，其 Camera 子系统由 **VICAP (Video Input CAPture)** 和 **ISP (Image Signal Processor)** 两大模块构成，支持灵活的 **BYPASS / ISP 处理** 两种数据通路。

```
                    RK3588 Camera Subsystem
┌─────────────────────────────────────────────────────────────┐
│                                                             │
│  MIPI CSI-2 × 4 组独立接口（每组 4-lane）                    │
│  ┌─────────┐  ┌─────────┐  ┌─────────┐  ┌─────────┐        │
│  │ CSI-2   │  │ CSI-2   │  │ CSI-2   │  │ CSI-2   │        │
│  │ RX #0   │  │ RX #1   │  │ RX #2   │  │ RX #3   │        │
│  └───┬─────┘  └────┬────┘  └────┬────┘  └────┬────┘        │
│      │             │            │            │              │
│      └─────────────┴────────────┴────────────┘              │
│                        │                                     │
│                        ▼                                     │
│              ┌─────────────────┐                            │
│              │   VICAP (CIF)   │                            │
│              │  Camera InterFace│                            │
│              │                 │                            │
│              │  • 接收 MIPI 数据 │                            │
│              │  • 解包 CSI-2 长包│                           │
│              │  • 行缓冲/帧缓冲 │                            │
│              │  • 写入 DDR    │                            │
│              └────────┬────────┘                            │
│                       │                                      │
│           ┌───────────┴───────────┐                          │
│           │                       │                          │
│           ▼                       ▼                          │
│    ┌─────────────┐      ┌─────────────┐                     │
│    │ BYPASS 模式  │      │ ISP 模式    │                     │
│    │             │      │             │                     │
│    │ MIPI → CIF  │      │ MIPI → CIF  │                     │
│    │      ↓      │      │      ↓      │                     │
│    │    DMA      │      │    ISP      │                     │
│    │      ↓      │      │      ↓      │                     │
│    │  /dev/video │      │    DMA      │                     │
│    │  (RAW/YUV)  │      │      ↓      │                     │
│    │             │      │  /dev/video │                     │
│    │ 低延迟调试   │      │  (YUV/RGB)  │                     │
│    │ 抓原始数据   │      │             │                     │
│    │             │      │ 高画质输出   │                     │
│    └─────────────┘      └─────────────┘                     │
│                                                             │
│  ISP 内部：8K 处理能力，多管线并行                            │
│  ┌─────────────────────────────────────────┐               │
│  │ HDR | 3DNR | AWB | AE | AF | LSC | Gamma │               │
│  └─────────────────────────────────────────┘               │
│                                                             │
└─────────────────────────────────────────────────────────────┘
```

### 4.2 RK3588 MIPI CSI 控制器

RK3588 集成 **4 组独立的 MIPI CSI-2 D-PHY RX**，每组特性：

| 特性 | 规格 |
|------|------|
| Lane 数 | 每组 4-lane（可配置 1/2/4） |
| D-PHY 版本 | v1.2（支持 HS 1.5 Gbps/lane） |
| 带宽 | 4-lane × 1.5 Gbps = 6 Gbps/组 |
| 总带宽 | 4 组 × 6 Gbps = 24 Gbps（理论） |
| 支持接口 | MIPI CSI-2（主要）、DVP（兼容旧 Sensor） |
| 数据类型 | RAW8/10/12, YUV422, RGB888 |

**CIF (Camera Interface) 模块职责：**

CIF 是 MIPI CSI RX 与 SoC 内部总线之间的**桥接模块**：

1. **接收与解析**：从 D-PHY 接收串行数据，恢复字节边界，解析 CSI-2 短包/长包
2. **虚拟通道解复用**：CSI-2 支持最多 4 个虚拟通道（VC=0~3），CIF 按 VC 分离数据流
3. **数据格式转换**：RAW10/12 → 对齐到 16 bit；YUV422 → 分离 Y/UV plane
4. **DMA 写入**：通过 AXI 总线将数据写入 DDR，支持 **line buffer** 或 **frame buffer** 模式
5. **中断生成**：帧完成中断、行完成中断、错误中断（CRC 错、ECC 错、FIFO 溢出）

### 4.3 数据通路详解

#### 通路 A：BYPASS 模式

```
[Sensor MIPI] ──► [CSI-2 RX] ──► [CIF] ──► [AXI DMA] ──► [DDR Buffer]
                                              │
                                              ▼
                                        [/dev/videoX (V4L2 node)]
```

**适用场景：**
- 调试 Sensor 输出，验证 MIPI 信号完整性
- 抓取原始 Bayer RAW 数据，供离线 ISP 调试
- 应用自带 ISP 算法（如 NVIDIA GPU 做后期处理）
- 低延迟场景（跳过 ISP 处理延迟）

**特点：**
- 数据格式通常为 **RAW8/10/12**（Bayer）
- 无自动曝光、白平衡、降噪等处理
- V4L2 设备节点直接暴露 CIF 输出

#### 通路 B：ISP 处理模式（主要工作模式）

```
[Sensor MIPI] ──► [CSI-2 RX] ──► [CIF] ──► [ISP] ──► [AXI DMA] ──► [DDR Buffer]
                                                        │
                                                        ▼
                                                  [/dev/videoX (V4L2 node)]
                                                           (YUV420/YUYV/RGB)
```

**处理流程：**

1. CIF 接收 MIPI 数据，写入 ISP 输入缓冲区（通常为 SRAM 或 DDR 中的 ring buffer）
2. ISP 以**行（line）**或**帧（frame）**为单位读取 RAW 数据
3. ISP 内部流水线依次执行：
   - **BLC (Black Level Correction)**：减去 Sensor 暗电流偏移
   - **LSC**：补偿镜头边缘失光
   - **HDR Merge**：若支持 HDR，合并长短曝光帧
   - **Demosaic**：Bayer → RGB
   - **AWB**：统计白点，计算 R/G/B 增益
   - **AE**：统计亮度，反馈 Sensor 曝光参数
   - **AF**：统计高频能量，输出对焦值
   - **NR**：2D/3D 降噪
   - **Gamma / CCM / CSC**：色彩校正与空间转换
4. ISP 输出 YUV/RGB 数据，通过 DMA 写入 DDR
5. V4L2 设备节点将 buffer 交付用户空间

### 4.4 ISP 子模块详解

RK3588 的 ISP 是**自研 8K ISP**，支持高达 8000×6000 分辨率处理。

#### HDR (High Dynamic Range)

```
长曝光帧 ──┐
           ├──► [ISP HDR Merge] ──► 合成高动态范围图像
短曝光帧 ──┘           │
                      ▼
                [Tone Mapping]
                      │
                      ▼
                压缩至 8/10 bit 显示范围
```

**面试要点：**
- **长短曝光**：通常长曝光捕获暗部细节，短曝光保留亮部细节
- **合成算法**：运动检测 + 加权融合，避免鬼影（ghosting）
- **Tone Mapping**：全局（曲线压缩）vs 局部（保持局部对比度）

#### 3DNR (3D Noise Reduction)

```
当前帧 ──► [空域滤波] ──┐
                        ├──► [时域滤波] ──► 输出
参考帧 ──► [运动检测] ──┘         │
                                 ▼
                          运动区域：仅空域 NR
                          静止区域：时空域联合 NR
```

**面试要点：**
- **2D NR**：仅当前帧，空域滤波（双边滤波、高斯），可能损失细节
- **3D NR**：利用前后帧时间相关性，时域滤波更强降噪效果
- **运动自适应**：运动区域减少时域滤波，避免拖影
- **RK3588 3DNR**：支持多参考帧，基于运动向量（Motion Vector）的精准对齐

#### AWB (Auto White Balance)

```
[Sensor RAW] ──► [AWB 统计窗口] ──► 计算各区域 R/G/B 均值
                                          │
                                          ▼
                                    [灰世界假设 / 白点检测]
                                          │
                                          ▼
                                    [色温估计] ──► [R/G/B 增益计算]
                                          │
                                          ▼
                                    应用增益至图像
```

**面试要点：**
- **灰世界假设**：假设场景平均反射率为灰色（R=G=B），简单但不准确
- **白点检测**：识别实际白点（高亮且 R≈G≈B 区域），更准确
- **色温**：低色温（暖黄，如白炽灯 2700K）→ 需增加蓝增益
- **增益限制**：避免极端场景下色彩失真，需钳位

#### AE (Auto Exposure)

```
[Sensor RAW / YUV] ──► [亮度统计] ──► 计算平均亮度 / 直方图
                                          │
                                          ▼
                                    [目标亮度比较]
                                          │
                                          ▼
                                    [曝光曲线查表] ──► [新曝光参数]
                                          │                  │
                                          │                  ▼
                                          │            [I2C 写入 Sensor]
                                          ▼
                                    反馈调节（收敛算法）
```

**面试要点：**
- **曝光参数**：曝光时间（line time）+ 模拟增益（analog gain）+ 数字增益（digital gain）
- **曝光曲线**：模拟增益优先（低噪）→ 曝光时间 → 数字增益（最后手段）
- **收敛速度**：太快易闪烁，太慢响应迟钝，通常用 PID 控制
- **防闪烁**：50Hz/60Hz 交流光源，曝光时间需为 10ms/8.33ms 整数倍

#### LSC (Lens Shading Correction)

```
中心区域：增益 = 1.0
边缘区域：增益 > 1.0（补偿光学失光）

LSC 增益表（通常 17×13 网格，双线性插值到全图）：
┌─────────┬─────────┬─────────┐
│  1.00   │  1.05   │  1.12   │
├─────────┼─────────┼─────────┤
│  1.05   │  1.08   │  1.15   │
├─────────┼─────────┼─────────┤
│  1.12   │  1.15   │  1.25   │
└─────────┴─────────┴─────────┘
```

**面试要点：**
- **失光原因**：光学镜头边缘入射角大，透光率低于中心（cos⁴θ 定律）
- **补偿方式**：网格化增益表，双线性插值到每个像素
- **校准方法**：均匀光源下拍摄，反算各位置增益系数
- **存储位置**：通常烧录在 EEPROM 或与 Sensor 寄存器一起配置

### 4.5 RK3588 驱动架构（V4L2 + Media Controller）

```
Kernel Space:
┌────────────────────────────────────────────────────────────┐
│  V4L2 Layer                                                │
│  ┌─────────────┐  ┌─────────────┐  ┌─────────────────┐   │
│  │ /dev/video0 │  │ /dev/video1 │  │ /dev/media0     │   │
│  │ (mainpath)  │  │ (selfpath)  │  │ (topology)      │   │
│  └──────┬──────┘  └──────┬──────┘  └─────────────────┘   │
│         │                │                                 │
│         └────────────────┘                                 │
│                   │                                        │
│              rkisp-v4l2                                    │
│                   │                                        │
│  ┌────────────────┴────────────────┐                       │
│  │         Media Controller        │                       │
│  │  entity: sensor → csi → isp → video                      │
│  │  pad: 0 (sink) / 1 (source) per entity                   │
│  │  link: 建立数据通路方向                                   │
│  └────────────────┬────────────────┘                       │
│                   │                                        │
│  ┌────────────────┴────────────────┐                       │
│  │         V4L2 Subdev             │                       │
│  │  sensor_subdev | csi_subdev | isp_subdev                  │
│  │  ops: pad/s_stream/s_power/g_fmt/s_fmt                   │
│  └─────────────────────────────────┘                       │
│                   │                                        │
│  ┌────────────────┴────────────────┐                       │
│  │           VB2                   │                       │
│  │  queue: rkisp_vb2_ops          │                       │
│  │  mem_ops: vb2_dma_contig_memops │                       │
│  └─────────────────────────────────┘                       │
│                   │                                        │
│  ┌────────────────┴────────────────┐                       │
│  │        Platform Drivers         │                       │
│  │  rk_isp_driver | rk_cif_driver | sensor_i2c_driver       │
│  └─────────────────────────────────┘                       │
└────────────────────────────────────────────────────────────┘
```

**Media Controller 拓扑配置示例：**

```bash
# 查询 media 拓扑
media-ctl -d /dev/media0 -p

# 典型输出：
- entity 1: sensor (pad0: source)
  -> "imx415 1-001a"
- entity 2: csi (pad0: sink, pad1: source)
  -> "rockchip-mipi-csi2"
- entity 3: isp (pad0: sink, pad1: source)
  -> "rkisp-isp-subdev"
- entity 4: video (pad0: sink)
  -> "rkisp_mainpath"

# 配置链路
media-ctl -d /dev/media0 -l '"imx415 1-001a":0 -> "rockchip-mipi-csi2":0 [1]'
media-ctl -d /dev/media0 -l '"rockchip-mipi-csi2":1 -> "rkisp-isp-subdev":0 [1]'
media-ctl -d /dev/media0 -l '"rkisp-isp-subdev":1 -> "rkisp_mainpath":0 [1]'

# 配置格式
media-ctl -d /dev/media0 -V '"imx415 1-001a":0 [fmt:SRGGB10/3840x2160]'
media-ctl -d /dev/media0 -V '"rkisp-isp-subdev":0 [fmt:SRGGB10/3840x2160]'
media-ctl -d /dev/media0 -V '"rkisp-isp-subdev":1 [fmt:YUYV8_2X8/3840x2160]'
```

### 4.6 RK3588 Camera 调试工具链

| 工具/命令 | 用途 | 示例 |
|-----------|------|------|
| `v4l2-ctl` | 查询/设置 V4L2 设备 | `v4l2-ctl -d /dev/video0 --all` |
| `media-ctl` | 配置 Media Controller 拓扑 | `media-ctl -d /dev/media0 -p` |
| `yavta` | 抓帧到文件 | `yavta -c10 -f YUYV -s 1920x1080 /dev/video0` |
| `gst-launch-1.0` | GStreamer pipeline | `gst-launch-1.0 v4l2src ! ...` |
| `rkisp_demo` | RK ISP 示例程序 | 瑞芯微 SDK 自带 |
| `dmesg` | 查看内核日志 | `dmesg | grep -i rkisp` |
| `cat /sys/kernel/debug/mmc*/...` | 调试接口 | 部分驱动暴露 debugfs |

---

## 5. 面试核心问题速查

### 5.1 必知必会（基础）

1. **V4L2 中 `VIDIOC_S_FMT` 和 `VIDIOC_G_FMT` 的区别？**
   - G_FMT：查询当前生效的格式（驱动可能调整过）
   - S_FMT：请求设置格式，驱动可能返回最接近的支持值

2. **MMAP 和 DMA-BUF 的本质区别？**
   - MMAP：内核分配物理连续内存，用户 `mmap()` 映射，有一次映射开销
   - DMA-BUF：外部分配（如 DRM/Gralloc），通过 fd 共享，**真正零拷贝**

3. **MIPI CSI-2 长包和短包的区别？**
   - 长包：带 payload（像素数据），有 ECC 保护 header，CRC 保护 payload
   - 短包：4 字节无 payload，用于帧/行同步

4. **D-PHY 的 LP 模式和 HS 模式切换时序？**
   - LP-11 → LP-00 → HS-0 → 进入 HS 差分传输
   - CLK lane 先进入 HS，DATA lane 随后

### 5.2 进阶深挖（中高级）

1. **vb2_queue 的状态机如何流转？**
   - `VB2_BUF_STATE_DEQUEUED` → `VB2_BUF_STATE_PREPARING` → `VB2_BUF_STATE_QUEUED` → `VB2_BUF_STATE_ACTIVE` → `VB2_BUF_STATE_DONE` → 回到 `DEQUEUED`

2. **为什么 Media Controller 是现代 SoC 的必需品？**
   - 传统 V4L2 假设简单 capture 模型；现代 ISP pipeline 有多个独立 subdev（sensor → csi → isp → scaler），需要描述拓扑、配置链路、独立启停各模块

3. **RK3588 的 BYPASS 模式和 ISP 模式如何选择？**
   - BYPASS：低延迟、调试用、外部 ISP/GPU 处理
   - ISP 模式：量产用，需要 AE/AWB/HDR/NR 等画质增强

4. **HDR 长短曝光合成的难点？**
   - 运动场景下的**鬼影（ghosting）**：需运动检测和区域融合
   - 不同曝光帧的时间对齐：需精确控制 Sensor 出帧时序

5. **3DNR 如何避免运动拖影？**
   - 运动检测（Motion Detection）：划分运动/静止区域
   - 运动区域：仅使用空域 NR（当前帧）
   - 静止区域：使用时域 NR（多帧平均）

### 5.3 源码级问题（资深）

1. **`v4l2_device_register()` 和 `video_register_device()` 的调用顺序？谁先谁后？**
   - 先 `v4l2_device_register()`（初始化顶层结构）
   - 后 `video_register_device()`（`vdev->v4l2_dev` 需指向已初始化的 v4l2_device）

2. **`vb2_queue_init()` 时 `mem_ops` 如何选择？**
   - 物理连续：`vb2_dma_contig_memops`（用于 DMA 设备，如 RK3588）
   - 虚拟连续：`vb2_vmalloc_memops`（用于无 DMA 需求）
   - 用户指针：`vb2_dma_sg_memops`（scatter-gather）

3. **MIPI CSI-2 的虚拟通道（VC）有什么作用？**
   - 单条物理 MIPI 总线上复用多个虚拟数据流（如双 Camera 或数据+元数据）
   - Data ID 的高 2 位为 VC（0~3），接收端按 VC 分离

4. **ISP 的 AE 算法如何与 Sensor 驱动交互？**
   - AE 统计模块计算当前帧亮度 → AE 算法计算目标曝光参数 → 通过 `v4l2_ctrl`（V4L2_CID_EXPOSURE / V4L2_CID_GAIN）→ Sensor subdev 的 `.s_ctrl()` → I2C 写入 Sensor 寄存器 → 下一帧生效

---

## 附录：关键结构体速查表

| 结构体 | 定义文件 | 作用 | 面试频率 |
|--------|---------|------|----------|
| `struct v4l2_device` | `media/v4l2-device.h` | V4L2 顶层设备 | ⭐⭐⭐⭐⭐ |
| `struct video_device` | `media/v4l2-dev.h` | /dev/videoX 节点 | ⭐⭐⭐⭐⭐ |
| `struct v4l2_subdev` | `media/v4l2-subdev.h` | Pipeline 子设备 | ⭐⭐⭐⭐⭐ |
| `struct vb2_queue` | `media/videobuf2-core.h` | Buffer 队列 | ⭐⭐⭐⭐⭐ |
| `struct vb2_buffer` | `media/videobuf2-core.h` | 单个 buffer | ⭐⭐⭐⭐ |
| `struct v4l2_buffer` | `uapi/linux/videodev2.h` | UAPI buffer 信息 | ⭐⭐⭐⭐⭐ |
| `struct v4l2_format` | `uapi/linux/videodev2.h` | 像素格式/分辨率 | ⭐⭐⭐⭐⭐ |
| `struct v4l2_pix_format` | `uapi/linux/videodev2.h` | 单 plane 格式 | ⭐⭐⭐⭐ |
| `struct media_device` | `media/media-device.h` | Media Controller | ⭐⭐⭐⭐ |
| `struct media_entity` | `media/media-entity.h` | 拓扑实体 | ⭐⭐⭐⭐ |

---

## 附录：关键 ioctl 速查表

| ioctl | 请求/响应结构 | 功能 | 状态 |
|-------|-------------|------|------|
| `VIDIOC_QUERYCAP` | `struct v4l2_capability` | 查询设备能力 | 必须 |
| `VIDIOC_G_FMT` | `struct v4l2_format` | 获取格式 | 必须 |
| `VIDIOC_S_FMT` | `struct v4l2_format` | 设置格式 | 必须 |
| `VIDIOC_REQBUFS` | `struct v4l2_requestbuffers` | 申请 buffer | 必须 |
| `VIDIOC_QUERYBUF` | `struct v4l2_buffer` | 查询 buffer | MMAP 必须 |
| `VIDIOC_QBUF` | `struct v4l2_buffer` | 入队 | 必须 |
| `VIDIOC_DQBUF` | `struct v4l2_buffer` | 出队 | 必须 |
| `VIDIOC_STREAMON` | `enum v4l2_buf_type` | 启动流 | 必须 |
| `VIDIOC_STREAMOFF` | `enum v4l2_buf_type` | 停止流 | 必须 |
| `VIDIOC_S_CTRL` | `struct v4l2_control` | 设置控制 | 常用 |
| `VIDIOC_G_CTRL` | `struct v4l2_control` | 获取控制 | 常用 |
| `VIDIOC_QUERYCTRL` | `struct v4l2_queryctrl` | 查询控制信息 | 常用 |
| `VIDIOC_ENUM_FMT` | `struct v4l2_fmtdesc` | 枚举格式 | 常用 |
| `VIDIOC_SUBDEV_S_FMT` | `struct v4l2_subdev_format` | 设置 subdev 格式 | Media Ctrl |
| `VIDIOC_SUBDEV_G_FMT` | `struct v4l2_subdev_format` | 获取 subdev 格式 | Media Ctrl |

---

> **文档版本**：Part 1 - 基础理论体系
> **适用平台**：通用 Linux V4L2 + RK3588 专项
> **建议后续**：Part 2 驱动源码分析（RK3588 ISP 驱动 + Sensor 驱动实例）

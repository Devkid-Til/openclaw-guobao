# Linux 嵌入式 Camera 面试指南 — Part 3c：面试题库（Q11~Q14）

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：建立从面试问题 → 源码级满分回答 → 追问深挖的完整闭环
> **深度要求**：回答需精确到内核函数、结构体字段、宏展开、寄存器行为；首次出现的结构体给出完整定义
> **源码基线**：Linux 6.x 内核 `drivers/media/platform/rockchip/rkisp1/`、`drivers/media/platform/rockchip/rkcif/`、`drivers/media/v4l2-core/`

---

## Q11. entity / pad / link 模型详解

### 面试问题

"V4L2 的 Media Controller 框架用 entity、pad、link 三个概念来抽象硬件拓扑。请你画一下这个模型，然后说明从 sensor 到 video node 的一条典型链路中，每个 entity 有几个 pad、link 是怎么建立的，最后说一下 `media_create_pad_link()` 内部做了哪些事情。"

### 满分回答

#### 1. 三要素模型

```
┌─────────────┐         ┌─────────────┐         ┌─────────────┐
│  Sensor     │         │    ISP      │         │ Video Node  │
│  (Entity)   │         │  (Entity)   │         │  (Entity)   │
│             │         │             │         │             │
│  [Pad 0]────┼────────►[Pad 0]      │         │  [Pad 0]    │
│   (Source)  │  Link   │  (Sink)     │         │  (Source)   │
│             │         │             │         │             │
│             │         │  [Pad 1]────┼────────►[Pad 0]      │
│             │         │   (Source)  │  Link   │   (Sink)    │
│             │         │             │         │             │
└─────────────┘         └─────────────┘         └─────────────┘
```

- **Entity**：一个硬件模块或软件抽象（sensor、ISP、resizer、video node）。
- **Pad**：Entity 上的端口，分 `MEDIA_PAD_FL_SINK`（输入）和 `MEDIA_PAD_FL_SOURCE`（输出）。
- **Link**：连接两个 Pad 的有向边，从 Source Pad 指向 Sink Pad。

#### 2. 核心结构体定义

```c
// include/media/media-entity.h

struct media_pad {
    struct media_entity *entity;        /* 所属 entity */
    u16 index;                          /* pad 在 entity 内的索引 */
    unsigned long flags;                /* MEDIA_PAD_FL_SINK / SOURCE */
};

struct media_link {
    struct media_pad *source;           /* 源 pad（必须是 SOURCE） */
    struct media_pad *sink;             /* 目标 pad（必须是 SINK） */
    struct media_link *reverse;         /* 反向 link（用于双向图） */
    unsigned long flags;                /* MEDIA_LNK_FL_ENABLED / IMMUTABLE */
};

struct media_entity {
    struct list_head list;              /* 挂到 media_device.entities */
    struct media_graph graph;           /* 拓扑遍历用的图结构 */
    u32 id;                             /* 全局唯一 ID（高 16 bit 为 type） */
    const char *name;
    u16 num_pads;                       /* pad 总数 */
    u16 num_links;                      /* link 总数 */
    struct media_pad *pads;             /* pad 数组 */
    struct media_link *links;           /* link 数组 */
    const struct media_entity_ops *ops; /* entity 操作集 */
    ...
};
```

#### 3. 典型链路中的 entity 与 pad

以 RKISP1 为例：

| Entity | Pad 数量 | Pad 方向 | 说明 |
|--------|---------|---------|------|
| `imx219` (sensor) | 1 | Pad 0: SOURCE | 输出 Bayer RAW |
| `rkisp1_csi` | 2 | Pad 0: SINK, Pad 1: SOURCE | CSI-2 接收，转并行 |
| `rkisp1_isp` | 多个 | Pad 0: SINK (from CSI), Pad 1: SOURCE (to resizer) | 主 ISP |
| `rkisp1_resizer_main` | 2 | Pad 0: SINK, Pad 1: SOURCE | 缩放/裁剪 |
| `rkisp1_mainpath` (video) | 1 | Pad 0: SINK | 输出到用户空间 |

完整链路：
```
imx219[0:SRC] → [0:SINK]rkisp1_csi[1:SRC] → [0:SINK]rkisp1_isp[1:SRC] → [0:SINK]rkisp1_resizer[1:SRC] → [0:SINK]rkisp1_mainpath
```

#### 4. `media_create_pad_link()` 流程

```c
// drivers/media/media-entity.c
int media_create_pad_link(struct media_entity *source, u16 source_pad,
                          struct media_entity *sink, u16 sink_pad,
                          u32 flags)
{
    struct media_link *link;

    // 1. 参数校验
    if (source_pad >= source->num_pads || sink_pad >= sink->num_pads)
        return -EINVAL;

    // 2. 方向校验：source_pad 必须是 SOURCE，sink_pad 必须是 SINK
    if (!(source->pads[source_pad].flags & MEDIA_PAD_FL_SOURCE))
        return -EINVAL;
    if (!(sink->pads[sink_pad].flags & MEDIA_PAD_FL_SINK))
        return -EINVAL;

    // 3. 分配 link 结构
    link = kzalloc(sizeof(*link), GFP_KERNEL);
    if (!link)
        return -ENOMEM;

    // 4. 填充 link
    link->source = &source->pads[source_pad];
    link->sink = &sink->pads[sink_pad];
    link->flags = flags;

    // 5. 挂到 source 和 sink 的 links 数组
    //    实际实现中会动态扩容 links 数组
    INIT_LIST_HEAD(&link->list);
    list_add_tail(&link->list, &source->links);
    list_add_tail(&link->list, &sink->links);

    // 6. 更新计数
    source->num_links++;
    sink->num_links++;

    return 0;
}
```

**激活流程**：
1. 驱动在 probe 时调用 `media_create_pad_link()` 创建所有静态 link（标记 `MEDIA_LNK_FL_IMMUTABLE`）。
2. 用户空间通过 `media-ctl` 或 `ioctl MEDIA_IOC_SETUP_LINK` 设置 `MEDIA_LNK_FL_ENABLED` 激活链路。
3. 激活时调用 `media_entity_pipeline_start()` 进行拓扑验证：检查是否有环、是否所有 entity 都能组成完整 pipeline。

#### 5. 拓扑验证与 /dev/mediaX

```c
// drivers/media/media-device.c
int media_device_register(struct media_device *mdev)
{
    // 1. 分配字符设备号
    int ret = alloc_chrdev_region(&mdev->devnode, 0, 1, "media");
    
    // 2. 创建 device
    mdev->devnode.dev = device_create(media_class, mdev->dev,
                                      mdev->devnode, mdev,
                                      "media%d", mdev->devnode.minor);
    
    // 3. 注册 cdev
    cdev_init(&mdev->cdev, &media_device_fops);
    cdev_add(&mdev->cdev, mdev->devnode, 1);

    // 4. 此时用户空间可以通过 /dev/media0 访问拓扑
    //    调用 MEDIA_IOC_G_TOPOLOGY 获取 entity/pad/link 信息
}
```

---

### 追问 1："如果我想在运行时动态添加一条 link，比如把 resizer 的输出同时接到两个 video node，内核支持吗？需要注意什么？"

#### 追问回答

**支持，但有约束**。

V4L2 允许一个 Source Pad 连接到多个 Sink Pad（**一对多**），这是 **fan-out** 场景。但一个 Sink Pad 只能连接一个 Source Pad（**一对一**）。

```c
// 示例：ISP 的 source pad 同时接到 mainpath 和 selfpath
media_create_pad_link(&isp->sd.entity, 1,   /* ISP pad 1: SOURCE */
                      &mainpath->vdev.entity, 0,
                      MEDIA_LNK_FL_ENABLED);

media_create_pad_link(&isp->sd.entity, 1,   /* 同一个 source pad */
                      &selfpath->vdev.entity, 0,
                      MEDIA_LNK_FL_ENABLED);  /* 可以同时使能 */
```

**注意事项**：
1. **格式兼容性**：两个 sink 必须支持相同的输出格式，或者 ISP 需要配置为兼容格式。
2. **数据流同步**：如果两个 video node 的 buffer 队列深度不同，可能导致 ISP 阻塞。
3. **原子操作**：动态修改 link 必须通过 `MEDIA_IOC_SETUP_LINK`，内核会调用 `media_entity_pipeline_start()` 重新验证拓扑。

---

### 追问 2："`media_entity_pipeline_start()` 是怎么检测拓扑环路的？"

#### 追问回答

**DFS（深度优先搜索）+ 访问标记**。

```c
// drivers/media/media-entity.c
static int media_entity_pipeline_start(struct media_entity *entity,
                                       struct media_pipeline *pipe)
{
    struct media_graph *graph = &entity->graph;
    struct media_pad *pad;
    int ret;

    // 1. 初始化图遍历
    media_graph_walk_start(graph, entity->pads);

    // 2. DFS 遍历所有可达 entity
    while ((pad = media_graph_walk_next(graph))) {
        struct media_entity *entity = pad->entity;

        // 3. 检查是否已经在当前 pipeline 中（环路检测）
        if (entity->pipe && entity->pipe != pipe)
            return -EBUSY;  /* 已被其他 pipeline 占用 */

        if (entity->pipe == pipe)
            continue;       /* 已访问过，跳过 */

        // 4. 标记为当前 pipeline
        entity->pipe = pipe;

        // 5. 调用 entity 的 link_validate（如果有）
        if (entity->ops && entity->ops->link_validate) {
            ret = entity->ops->link_validate(pad);
            if (ret)
                return ret;
        }
    }

    return 0;
}
```

**环路检测原理**：
- 每个 entity 被访问时标记 `entity->pipe = pipe`。
- 如果 DFS 过程中再次遇到 `entity->pipe == pipe` 的 entity，说明存在环路。
- 但内核的 media graph 实际上是有向无环图（DAG），因为硬件拓扑本身不可能有环。环路检测主要是防御性编程，防止驱动错误配置。

---

### 追问 3："用户空间怎么通过 /dev/media0 获取当前拓扑？写出核心 ioctl 和结构体。"

#### 追问回答

```c
// include/uapi/linux/media.h

struct media_entity_desc {
    __u32 id;
    char name[32];
    __u32 type;                    /* MEDIA_ENT_T_V4L2_SUBDEV / MEDIA_ENT_T_DEVNODE_V4L */
    __u32 pads;
    __u32 links;
    ...
};

struct media_link_desc {
    struct media_pad_desc source;
    struct media_pad_desc sink;
    __u32 flags;
};

struct media_topology {
    __u64 num_entities;
    __u64 num_links;
    struct media_entity_desc __user *entities;
    struct media_link_desc __user *links;
};

// ioctl 命令
#define MEDIA_IOC_G_TOPOLOGY  _IOWR('M', 0x01, struct media_topology)
#define MEDIA_IOC_SETUP_LINK  _IOWR('M', 0x02, struct media_link_desc)
```

**用户空间使用示例**：
```bash
# 查看拓扑
media-ctl -d /dev/media0 -p

# 等价于手动 ioctl：
# 1. open("/dev/media0")
# 2. ioctl(fd, MEDIA_IOC_G_TOPOLOGY, &topology)
# 3. 遍历 topology.entities 和 topology.links
```

**内核处理**：
```c
// drivers/media/media-devnode.c
static long media_device_ioctl(struct file *filp, unsigned int cmd,
                               unsigned long arg)
{
    struct media_device *mdev = video_drvdata(filp);

    switch (cmd) {
    case MEDIA_IOC_G_TOPOLOGY:
        return media_device_get_topology(mdev, arg);
    case MEDIA_IOC_SETUP_LINK:
        return media_device_setup_link(mdev, arg);
    ...
    }
}
```

---

## Q12. 格式协商调用链

### 面试问题

"用户空间通过 `VIDIOC_S_FMT` 设置 video node 为 NV12 1920x1080，但这个格式最终要经过 video node → resizer → ISP → CSI → sensor 一路传递。请你描述这条格式协商链的完整调用过程，每一步的内核函数是什么，如果 sensor 不支持这个格式，错误是怎么传回用户空间的？"

### 满分回答

#### 1. 调用链总览

```
用户空间
    │ VIDIOC_S_FMT(NV12 1920x1080)
    ▼
v4l2_ioctl()
    │
    ▼
video node: rkisp1_mainpath
    │ vdev->ioctl_ops->vidioc_s_fmt()
    ▼
rkisp1_cap_s_fmt()  [drivers/media/platform/rockchip/rkisp1/rkisp1-capture.c]
    │
    ├──► 1. 检查 video node 是否支持 NV12
    │
    ├──► 2. 调用 resizer 的 set_fmt
    │       v4l2_subdev_call(resizer, pad, set_fmt, &fmt)
    │           ▼
    │       rkisp1_resizer_set_fmt()  [rkisp1-resizer.c]
    │           │
    │           ├──► 调整宽高（根据缩放比例限制）
    │           │
    │           └──► 调用 ISP 的 set_fmt
    │                   v4l2_subdev_call(isp, pad, set_fmt, &fmt)
    │                       ▼
    │                   rkisp1_isp_set_fmt()  [rkisp1-isp.c]
    │                       │
    │                       ├──► 检查 ISP 输入格式限制
    │                       │
    │                       └──► 调用 CSI 的 set_fmt
    │                               v4l2_subdev_call(csi, pad, set_fmt, &fmt)
    │                                   ▼
    │                               rkisp1_csi_set_fmt()  [rkisp1-csi.c]
    │                                   │
    │                                   └──► 调用 sensor 的 set_fmt
    │                                           v4l2_subdev_call(sensor, pad, set_fmt, &fmt)
    │                                               ▼
    │                                           imx219_set_fmt()  [imx219.c]
    │                                               │
    │                                               ├──► 查找 imx219_fmts[] 匹配 NV12
    │                                               │       ❌ 不支持！返回 -EINVAL
    │                                               │
    │                                           ◄───┘
    │                               ◄─── -EINVAL
    │                   ◄─── -EINVAL
    │       ◄─── -EINVAL
    │
    ◄─── -EINVAL 传回用户空间
```

#### 2. 核心函数：`v4l2_subdev_call()`

```c
// include/media/v4l2-subdev.h

#define v4l2_subdev_call(sd, o, f, args...)                   \
    (!(sd) ? -ENODEV :                                          \
     ((sd)->ops->o && (sd)->ops->o->f ?                        \
      (sd)->ops->o->f((sd), ##args) : -ENOIOCTLCMD))

// 展开后等价于：
if (!sd)
    return -ENODEV;
if (sd->ops->pad && sd->ops->pad->set_fmt)
    return sd->ops->pad->set_fmt(sd, state, fmt);
else
    return -ENOIOCTLCMD;
```

#### 3. 每一步的具体实现

**Step 1: video node 层**
```c
// drivers/media/platform/rockchip/rkisp1/rkisp1-capture.c
static int rkisp1_cap_s_fmt(struct file *file, void *priv,
                            struct v4l2_format *f)
{
    struct rkisp1_capture *cap = video_drvdata(file);
    struct v4l2_subdev_format sd_fmt;
    int ret;

    // 1. 检查 pixel format 是否在 cap->pix_fmt_list 中
    if (!rkisp1_cap_is_fmt_supported(cap, f->fmt.pix.pixelformat))
        return -EINVAL;

    // 2. 构造 subdev format
    sd_fmt.which = V4L2_SUBDEV_FORMAT_ACTIVE;
    sd_fmt.pad = RKISP1_ISP_PAD_SOURCE_VIDEO;  /* 从 ISP 输出端开始 */
    sd_fmt.format = f->fmt.pix;

    // 3. 向下传递
    ret = v4l2_subdev_call_state_active(cap->rkisp1->isp.sd, pad, set_fmt,
                                        &sd_fmt);
    if (ret)
        return ret;  /* ❌ 如果 sensor 不支持，这里返回 -EINVAL */

    // 4. 保存到 video node 的 format
    cap->pix = f->fmt.pix;

    return 0;
}
```

**Step 2: resizer 层**
```c
// drivers/media/platform/rockchip/rkisp1/rkisp1-resizer.c
static int rkisp1_resizer_set_fmt(struct v4l2_subdev *sd,
                                  struct v4l2_subdev_state *state,
                                  struct v4l2_subdev_format *fmt)
{
    struct rkisp1_resizer *rsz = to_rkisp1_resizer(sd);
    struct v4l2_subdev_format format = *fmt;
    int ret;

    // 1. 限制缩放比例（比如最大 8x）
    format.format.width = clamp(format.format.width,
                                rsz->sink_fmt.width / 8,
                                rsz->sink_fmt.width);

    // 2. 向下传递到 ISP
    ret = v4l2_subdev_call_state_active(rsz->rkisp1->isp.sd,
                                        pad, set_fmt, &format);
    if (ret)
        return ret;

    // 3. 保存 resizer 自己的 format
    rsz->sink_fmt = format.format;

    return 0;
}
```

**Step 3: ISP 层**
```c
// drivers/media/platform/rockchip/rkisp1/rkisp1-isp.c
static int rkisp1_isp_set_fmt(struct v4l2_subdev *sd,
                              struct v4l2_subdev_state *state,
                              struct v4l2_subdev_format *fmt)
{
    struct rkisp1_isp *isp = to_rkisp1_isp(sd);
    struct v4l2_subdev_format format = *fmt;
    int ret;

    // 1. ISP 输入必须是 Bayer RAW，不支持 NV12
    //    但这里接收的是 ISP 输出端的格式请求
    //    所以继续向下传递，让 sensor 决定

    // 2. 向下传递到 CSI
    ret = v4l2_subdev_call_state_active(isp->rkisp1->csi.sd,
                                        pad, set_fmt, &format);
    if (ret)
        return ret;

    return 0;
}
```

**Step 4: sensor 层**
```c
// drivers/media/i2c/imx219.c
static int imx219_set_fmt(struct v4l2_subdev *sd,
                          struct v4l2_subdev_state *state,
                          struct v4l2_subdev_format *fmt)
{
    struct imx219 *imx219 = to_imx219(sd);
    const struct imx219_mode *mode;
    int ret;

    // 1. 查找支持的格式
    mode = v4l2_find_nearest_size(imx219->modes, imx219->num_modes,
                                  width, height,
                                  fmt->format.width, fmt->format.height);

    // 2. 检查 pixel format
    if (fmt->format.code != MEDIA_BUS_FMT_SRGGB10_1X10)
        return -EINVAL;  /* ❌ IMX219 只输出 RAW10，不支持 NV12 */

    // 3. 设置 sensor 的 output format
    fmt->format = mode->format;

    return 0;
}
```

#### 4. 错误传播机制

```
错误码传递链：

imx219_set_fmt()        → -EINVAL
    ↑
rkisp1_csi_set_fmt()    → return -EINVAL (直接透传)
    ↑
rkisp1_isp_set_fmt()    → return -EINVAL
    ↑
rkisp1_resizer_set_fmt() → return -EINVAL
    ↑
rkisp1_cap_s_fmt()      → return -EINVAL
    ↑
v4l2_ioctl()            → return -EINVAL 到用户空间
    ↑
VIDIOC_S_FMT            → errno = EINVAL
```

**关键**：每一层都不吞掉错误码，直接 `return ret;` 向上透传。这是 V4L2 驱动的标准做法。

#### 5. 失败回退机制

如果 sensor 不支持请求格式，用户空间收到 `-EINVAL` 后通常有两种策略：

**策略 A：枚举 sensor 支持格式，重新尝试**
```c
// 用户空间代码
struct v4l2_subdev_mbus_code_enum code = {0};
while (ioctl(sd_fd, VIDIOC_SUBDEV_ENUM_MBUS_CODE, &code) == 0) {
    if (code.code == MEDIA_BUS_FMT_SRGGB10_1X10) {
        // sensor 支持 RAW10，但用户请求 NV12
        // 需要让 ISP 做格式转换
        fmt.fmt.pix.pixelformat = V4L2_PIX_FMT_NV12;
        // 但 sensor 端设置为 RAW10
        break;
    }
    code.index++;
}
```

**策略 B：分层格式协商**
- Sensor 端固定输出 RAW10（不可协商）。
- ISP 输入端接收 RAW10，输出端根据用户请求输出 NV12/YUYV 等。
- Video node 的格式与 ISP 输出端对齐。

这是实际驱动中的做法：sensor 的 format 是固定的，ISP 负责转换。

---

### 追问 1："你刚才提到 `v4l2_subdev_call_state_active`，这个宏和普通的 `v4l2_subdev_call` 有什么区别？"

#### 追问回答

```c
// include/media/v4l2-subdev.h

// 旧接口（无状态管理）：
#define v4l2_subdev_call(sd, o, f, args...)              \
    ((sd)->ops->o && (sd)->ops->o->f ?                   \
     (sd)->ops->o->f((sd), ##args) : -ENOIOCTLCMD)

// 新接口（带 v4l2_subdev_state）：
#define v4l2_subdev_call_state_active(sd, o, f, args...) \
    v4l2_subdev_call(sd, o, f,                           \
        v4l2_subdev_get_unlocked_active_state(sd), ##args)
```

**区别**：
1. `v4l2_subdev_call` 直接调用 subdev 的 ops，不管理状态。
2. `v4l2_subdev_call_state_active` 会先获取 subdev 的 **active state**（当前生效的格式配置），再调用 ops。

**state 的作用**：
- 内核 5.x 后引入 `v4l2_subdev_state` 来统一管理 subdev 的 pad 格式。
- 避免每个驱动自己维护 `struct v4l2_mbus_framefmt sink_fmt` 等私有字段。
- 支持 **try fmt**（预览格式效果，不实际生效）和 **active fmt**（实际生效的格式）。

```c
struct v4l2_subdev_state {
    struct v4l2_subdev_pad_config *pads;  /* 每个 pad 的格式 */
    struct media_pipeline *pipe;
    ...
};
```

---

### 追问 2："如果 sensor 支持多种分辨率，但用户请求的分辨率不在支持列表中，驱动应该怎么处理？"

#### 追问回答

**标准做法：找最接近的支持分辨率**。

```c
// drivers/media/i2c/imx219.c
static int imx219_set_fmt(struct v4l2_subdev *sd,
                          struct v4l2_subdev_state *state,
                          struct v4l2_subdev_format *fmt)
{
    struct imx219 *imx219 = to_imx219(sd);
    const struct imx219_mode *mode;

    // 使用内核辅助函数：找最接近的宽高
    mode = v4l2_find_nearest_size(imx219->modes,
                                  imx219->num_modes,
                                  struct imx219_mode,
                                  width, height,
                                  fmt->format.width,
                                  fmt->format.height);

    // 更新 fmt 为实际支持的分辨率
    fmt->format.width = mode->width;
    fmt->format.height = mode->height;

    // 返回 0（成功），但 fmt 已被修改
    // 上层驱动应该检查返回的 fmt 是否与请求一致
    return 0;
}
```

**上层处理**：
```c
// rkisp1_cap_s_fmt()
ret = v4l2_subdev_call_state_active(cap->rkisp1->isp.sd, pad, set_fmt, &sd_fmt);
if (ret)
    return ret;

// 检查实际返回的格式是否与请求一致
if (sd_fmt.format.width != requested_width ||
    sd_fmt.format.height != requested_height) {
    // 驱动可以选择：
    // A. 接受最接近的分辨率（大多数驱动的做法）
    // B. 返回 -EINVAL（严格匹配）
}
```

---

### 追问 3："`VIDIOC_S_FMT` 和 `VIDIOC_TRY_FMT` 有什么区别？驱动层面分别走到哪个函数？"

#### 追问回答

| 特性 | VIDIOC_S_FMT | VIDIOC_TRY_FMT |
|------|-------------|----------------|
| 作用 | 设置并生效格式 | 仅预览格式效果 |
| 是否修改硬件 | 是 | 否 |
| 调用链 | `vidioc_s_fmt` → `set_fmt` | `vidioc_try_fmt` → `try_fmt` |
| 返回值 | 实际生效的格式 | 驱动会输出的格式 |

**驱动实现**：
```c
// rkisp1-capture.c
static int rkisp1_cap_try_fmt(struct file *file, void *priv,
                              struct v4l2_format *f)
{
    struct rkisp1_capture *cap = video_drvdata(file);

    // 仅检查格式是否支持，不调用 subdev 的 set_fmt
    if (!rkisp1_cap_is_fmt_supported(cap, f->fmt.pix.pixelformat))
        return -EINVAL;

    // 调整宽高对齐（如 16 字节对齐）
    f->fmt.pix.width = ALIGN(f->fmt.pix.width, 16);
    f->fmt.pix.height = ALIGN(f->fmt.pix.height, 2);

    return 0;
}

static int rkisp1_cap_s_fmt(struct file *file, void *priv,
                            struct v4l2_format *f)
{
    int ret;

    // 先 try
    ret = rkisp1_cap_try_fmt(file, priv, f);
    if (ret)
        return ret;

    // 再实际设置（调用 subdev 链）
    ret = v4l2_subdev_call_state_active(..., set_fmt, ...);
    ...
}
```

---

## Q13. IMX219 初始化序列

### 面试问题

"请你描述 IMX219 从 power on 到开始输出图像的完整寄存器配置流程。包括上电时序、软 reset、模式选择、曝光和 gain 的初始值设置，最后写哪个寄存器启动 streaming。如果有对应的内核代码，请指出函数名和关键代码片段。"

### 满分回答

#### 1. 完整初始化流程图

```
Power On
    │
    ├──► 1. 供电时序：AVDD 2.8V → DVDD 1.2V → DOVDD 1.8V
    │       （间隔 > 10us）
    │
    ├──► 2. 拉低 XCLR（reset），等待 > 10us
    │
    ├──► 3. 拉高 XCLR，等待 > 10us（sensor 退出 reset）
    │
    ├──► 4. 读取 Chip ID（寄存器 0x0000）确认通信
    │
    ├──► 5. 软 reset：写 0x0103 = 0x01
    │       等待 > 10us
    │
    ├──► 6. 加载初始化寄存器表（imx219_init_tab）
    │       - 时钟配置（PLL）
    │       - MIPI 接口配置
    │       - 输出格式（RAW10）
    │       - 分辨率（如 3280x2464）
    │
    ├──► 7. 设置曝光和 gain 初始值
    │       - 曝光：0x015A/0x015B
    │       - Analog Gain：0x0157
    │       - Digital Gain：0x0158/0x0159
    │
    └──► 8. 启动 streaming：写 0x0100 = 0x01
```

#### 2. 内核代码：`imx219_power_on()` 和 `imx219_start_streaming()`

```c
// drivers/media/i2c/imx219.c

// 上电时序
static int imx219_power_on(struct device *dev)
{
    struct v4l2_subdev *sd = dev_get_drvdata(dev);
    struct imx219 *imx219 = to_imx219(sd);
    int ret;

    // 1. 使能 AVDD（模拟供电，通常 2.8V）
    ret = regulator_enable(imx219->supplies[IMX219_AVDD].supply);
    if (ret)
        return ret;
    usleep_range(100, 200);  /* 等待稳定 */

    // 2. 使能 DVDD（数字核心，1.2V）
    ret = regulator_enable(imx219->supplies[IMX219_DVDD].supply);
    if (ret)
        goto err_avdd;
    usleep_range(100, 200);

    // 3. 使能 DOVDD（IO 供电，1.8V）
    ret = regulator_enable(imx219->supplies[IMX219_DOVDD].supply);
    if (ret)
        goto err_dvdd;
    usleep_range(1000, 2000);  /* 等待 > 10us */

    // 4. 提供时钟（通常 24MHz）
    ret = clk_prepare_enable(imx219->xclk);
    if (ret)
        goto err_dovdd;
    usleep_range(1000, 2000);

    // 5. 释放 reset（XCLR 拉高）
    gpiod_set_value_cansleep(imx219->reset_gpio, 0);
    usleep_range(1000, 2000);

    return 0;

err_dovdd:
    regulator_disable(imx219->supplies[IMX219_DVDD].supply);
err_dvdd:
    regulator_disable(imx219->supplies[IMX219_AVDD].supply);
err_avdd:
    return ret;
}
```

#### 3. 寄存器配置表

```c
// drivers/media/i2c/imx219.c

// 初始化寄存器表（部分关键寄存器）
static const struct imx219_reg imx219_init_tab[] = {
    /* 软 reset */
    {0x0103, 0x01},  /* SW_RESET：写 1 触发软复位 */

    /* 时钟/PLL 配置（24MHz input → 必要的内部时钟） */
    {0x0305, 0x04},  /* PLL1 pre-divider */
    {0x0307, 0x64},  /* PLL1 multiplier */
    {0x030D, 0x04},  /* PLL2 pre-divider */
    {0x030F, 0x01},  /* PLL2 multiplier */

    /* MIPI 配置 */
    {0x0114, 0x01},  /* CSI-2 lane 数：0x01 = 2-lane */
    {0x0128, 0x00},  /* MIPI global timing */
    {0x012A, 0x18},  /* MIPI UI 设置 */
    {0x012B, 0x00},

    /* 输出格式：RAW10 */
    {0x018C, 0x0A},  /* CSI-2 data type：0x0A = RAW10 */
    {0x018D, 0x0A},

    /* 分辨率：3280x2464（full resolution） */
    {0x0160, 0x0A},  /* frame length lines [15:8] */
    {0x0161, 0x87},  /* frame length lines [7:0]：2695 */
    {0x0162, 0x0D},  /* line length pixels [15:8] */
    {0x0163, 0x78},  /* line length pixels [7:0]：3448 */

    /* 图像大小 */
    {0x0164, 0x00},  /* x_addr_start [11:8] */
    {0x0165, 0x00},  /* x_addr_start [7:0] */
    {0x0166, 0x0C},  /* x_addr_end [11:8] */
    {0x0167, 0xCF},  /* x_addr_end [7:0]：3279 */
    {0x0168, 0x00},  /* y_addr_start [11:8] */
    {0x0169, 0x00},  /* y_addr_start [7:0] */
    {0x016A, 0x09},  /* y_addr_end [11:8] */
    {0x016B, 0x9F},  /* y_addr_end [7:0]：2463 */

    /* 输出大小 */
    {0x016C, 0x0C},  /* x_output_size [11:8] */
    {0x016D, 0xD0},  /* x_output_size [7:0]：3280 */
    {0x016E, 0x09},  /* y_output_size [11:8] */
    {0x016F, 0xA0},  /* y_output_size [7:0]：2464 */

    /* Binning 模式：不 binning（full resolution） */
    {0x0174, 0x00},  /* x_binning */
    {0x0175, 0x00},  /* y_binning */

    /* 积分时间（曝光）初始值 */
    {0x015A, 0x02},  /* coarse_integration_time [15:8] */
    {0x015B, 0x71},  /* coarse_integration_time [7:0]：625 */

    /* Gain 初始值 */
    {0x0157, 0x00},  /* analog_gain：0 = 0dB */
    {0x0158, 0x01},  /* digital_gain [12:8] */
    {0x0159, 0x00},  /* digital_gain [7:0]：256 = 0dB */

    {IMX219_REG_STOP, 0},
};
```

#### 4. 启动 streaming

```c
// drivers/media/i2c/imx219.c

static int imx219_start_streaming(struct imx219 *imx219)
{
    int ret;

    // 1. 加载初始化寄存器表
    ret = imx219_write_regs(imx219, imx219_init_tab);
    if (ret)
        return ret;

    // 2. 应用当前选中的模式（分辨率/帧率）
    ret = imx219_write_regs(imx219, imx219->mode->reg_list);
    if (ret)
        return ret;

    // 3. 应用当前的 exposure / gain（用户可能通过 V4L2 control 修改过）
    ret = __v4l2_ctrl_handler_setup(&imx219->ctrl_handler);
    if (ret)
        return ret;

    // 4. 启动 streaming：写 0x0100 = 0x01
    ret = imx219_write_reg(imx219, IMX219_REG_MODE_SELECT,
                           IMX219_REG_VALUE_08BIT,
                           IMX219_MODE_STREAMING);
    if (ret)
        return ret;

    return 0;
}

// 关键寄存器定义
#define IMX219_REG_MODE_SELECT      0x0100
#define IMX219_MODE_STANDBY         0x00
#define IMX219_MODE_STREAMING       0x01
```

#### 5. 停止 streaming

```c
static int imx219_stop_streaming(struct imx219 *imx219)
{
    int ret;

    // 写 0x0100 = 0x00，进入 standby
    ret = imx219_write_reg(imx219, IMX219_REG_MODE_SELECT,
                           IMX219_REG_VALUE_08BIT,
                           IMX219_MODE_STANDBY);
    if (ret)
        return ret;

    // 等待一帧时间确保 sensor 停止输出
    msleep(100);

    return 0;
}
```

---

### 追问 1："IMX219 的 PLL 配置中，0x0305=0x04, 0x0307=0x64 是什么意思？算出输出时钟频率。"

#### 追问回答

**PLL1 配置解析**：

```
输入时钟：24MHz（XCLR 后的主时钟）

0x0305 = 0x04：pre-divider = 4
0x0307 = 0x64：multiplier = 100

PLL1 输出 = 24MHz × 100 / 4 = 600MHz
```

**用途**：600MHz 是 IMX219 内部数字逻辑的时钟，再经过内部分频产生：
- ADC 采样时钟
- MIPI 字节时钟（byte clock）
- 行/帧计数器时钟

**MIPI 线速率计算**：
```
MIPI 线速率 = (分辨率 × 帧率 × bit depth) / lane 数 / 编码效率
            = (3280 × 2464 × 30 × 10) / 2 / 0.8
            ≈ 1.51 Gbps/lane
```

PLL1 的 600MHz 经过内部分频后，产生约 150MHz 的 byte clock（8b/10b 编码前），对应线速率 1.5Gbps。

---

### 追问 2："如果初始化序列中某一步写寄存器失败（I2C 返回 -EREMOTEIO），驱动应该怎么处理？"

#### 追问回答

**标准做法：立即停止初始化，回退到安全状态**。

```c
static int imx219_write_regs(struct imx219 *imx219,
                             const struct imx219_reg *regs)
{
    int ret;

    for (; regs->address != IMX219_REG_STOP; regs++) {
        ret = imx219_write_reg(imx219, regs->address,
                               IMX219_REG_VALUE_08BIT,
                               regs->val);
        if (ret) {
            dev_err(imx219->dev,
                    "Failed to write reg 0x%04x = 0x%02x: %d\n",
                    regs->address, regs->val, ret);
            
            // 回退：进入 standby，关闭 streaming
            imx219_write_reg(imx219, IMX219_REG_MODE_SELECT,
                             IMX219_REG_VALUE_08BIT,
                             IMX219_MODE_STANDBY);
            
            return ret;  /* 返回错误，阻止 streaming */
        }
    }

    return 0;
}
```

**为什么必须回退**：
1. 部分寄存器写入成功，部分失败 → sensor 处于不确定状态。
2. 如果继续 streaming，可能输出错误数据或损坏图像。
3. 回退到 standby 是最安全的做法，等待用户空间重新尝试。

---

### 追问 3："IMX219 支持软 reset（0x0103）和硬 reset（XCLR 引脚），什么场景下用哪个？"

#### 追问回答

| 场景 | 推荐方式 | 原因 |
|------|---------|------|
| 驱动 probe / 首次上电 | 硬 reset | 确保 sensor 从已知状态启动 |
| 分辨率切换 | 软 reset | 快速恢复，不需要重新上电 |
| 错误恢复（CRC 错误） | 软 reset | 保留供电，仅重置内部逻辑 |
| 系统 suspend/resume | 硬 reset + 重新初始化 | 断电后必须重新配置所有寄存器 |

**软 reset 的注意事项**：
```c
// 软 reset 后必须等待
imx219_write_reg(imx219, 0x0103, IMX219_REG_VALUE_08BIT, 0x01);
usleep_range(10000, 20000);  /* 等待 > 10us */

// 软 reset 不会重置 I2C 地址，但会重置所有功能寄存器
// 必须重新加载初始化表
```

---

## Q14. v4l2_ctrl_handler 注册流程

### 面试问题

"V4L2 的 control 框架是怎么工作的？请你从 `v4l2_ctrl_handler_init()` 开始，描述如何添加一个 exposure  control，怎么把它绑定到 subdev，最后用户空间通过 `VIDIOC_S_CTRL` 修改 exposure 时，内核的完整调用链是什么。"

### 满分回答

#### 1. Control 框架核心结构体

```c
// include/media/v4l2-ctrls.h

struct v4l2_ctrl_handler {
    struct mutex _lock;
    struct list_head ctrls;              /* 所有 control 的链表 */
    struct list_head ctrl_refs;         /* 引用其他 handler 的 control */
    struct v4l2_ctrl_handler *cluster;   /* 关联的 handler（用于复合 control） */
    unsigned int nr_of_buckets;         /* hash 桶数量 */
    struct list_head *buckets;          /* hash 表（按 id 快速查找） */
    bool error;                         /* 初始化时是否有错误 */
};

struct v4l2_ctrl {
    struct list_head node;              /* 挂到 handler->ctrls */
    struct list_head ev_subs;           /* 事件订阅者 */
    struct v4l2_ctrl_handler *handler;  /* 所属 handler */
    struct v4l2_ctrl *cluster[8];      /* 关联 control（如 exposure + gain） */
    unsigned int ncontrols;             /* cluster 中的 control 数量 */
    unsigned int id;                    /* V4L2_CID_xxx */
    const char *name;
    enum v4l2_ctrl_type type;           /* INT32, INT64, MENU, etc. */
    s32 minimum, maximum, default_value;
    u32 step, menu_skip_mask;
    union {
        s32 val;                        /* 当前值（简单类型） */
        s64 val64;
        char *string;
    } cur;
    ...
};
```

#### 2. 初始化与添加 Control

```c
// drivers/media/i2c/imx219.c

static int imx219_init_controls(struct imx219 *imx219)
{
    struct v4l2_ctrl_handler *ctrl_hdlr = &imx219->ctrl_handler;
    struct v4l2_ctrl *ctrl;
    int ret;

    // 1. 初始化 ctrl_handler
    ret = v4l2_ctrl_handler_init(ctrl_hdlr, 8);  /* 预计添加 8 个 control */
    if (ret)
        return ret;

    // 2. 添加 exposure control
    ctrl = v4l2_ctrl_new_std(ctrl_hdlr,              /* handler */
                             &imx219_ctrl_ops,       /* ops（自定义回调） */
                             V4L2_CID_EXPOSURE,      /* control ID */
                             IMX219_EXPOSURE_MIN,    /* minimum */
                             IMX219_EXPOSURE_MAX,    /* maximum */
                             IMX219_EXPOSURE_STEP,   /* step */
                             IMX219_EXPOSURE_DEFAULT); /* default */
    if (ctrl)
        ctrl->flags |= V4L2_CTRL_FLAG_VOLATILE;  /* 硬件自动更新 */

    // 3. 添加 analog gain control
    v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops,
                      V4L2_CID_ANALOGUE_GAIN,
                      IMX219_GAIN_MIN, IMX219_GAIN_MAX,
                      IM4L219_GAIN_STEP, IMX219_GAIN_DEFAULT);

    // 4. 添加 vertical blanking（用于帧率控制）
    v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops,
                      V4L2_CID_VBLANK,
                      IMX219_VBLANK_MIN, IMX219_VBLANK_MAX,
                      1, IMX219_VBLANK_DEFAULT);

    // 5. 检查是否有错误
    if (ctrl_hdlr->error) {
        ret = ctrl_hdlr->error;
        v4l2_ctrl_handler_free(ctrl_hdlr);
        return ret;
    }

    // 6. 绑定到 subdev
    imx219->sd.ctrl_handler = ctrl_hdlr;

    return 0;
}
```

#### 3. Control Ops 定义

```c
// drivers/media/i2c/imx219.c

static const struct v4l2_ctrl_ops imx219_ctrl_ops = {
    .s_ctrl = imx219_set_ctrl,      /* 设置 control */
    .g_volatile_ctrl = imx219_get_volatile_ctrl,  /* 获取易变 control */
};

// 设置 control 的回调
static int imx219_set_ctrl(struct v4l2_ctrl *ctrl)
{
    struct imx219 *imx219 = container_of(ctrl->handler,
                                         struct imx219, ctrl_handler);
    int ret;

    // 必须在 streaming 状态下才能写寄存器
    if (!pm_runtime_get_if_in_use(imx219->dev))
        return 0;  /* 不在 streaming，缓存值，启动时应用 */

    switch (ctrl->id) {
    case V4L2_CID_EXPOSURE:
        ret = imx219_write_reg(imx219, IMX219_REG_EXPOSURE,
                               IMX219_REG_VALUE_16BIT,
                               ctrl->val);
        break;

    case V4L2_CID_ANALOGUE_GAIN:
        ret = imx219_write_reg(imx219, IMX219_REG_ANALOG_GAIN,
                               IMX219_REG_VALUE_08BIT,
                               ctrl->val);
        break;

    case V4L2_CID_VBLANK:
        ret = imx219_write_reg(imx219, IMX219_REG_VTS,
                               IMX219_REG_VALUE_16BIT,
                               ctrl->val + imx219->mode->height);
        break;

    default:
        ret = -EINVAL;
    }

    pm_runtime_put(imx219->dev);

    return ret;
}
```

#### 4. 绑定到 Subdev

```c
// 在 imx219_probe() 中
static int imx219_probe(struct i2c_client *client)
{
    struct imx219 *imx219;
    ...

    // 初始化 control
    ret = imx219_init_controls(imx219);
    if (ret)
        goto err_power_off;

    // subdev 绑定 ctrl_handler
    // 之后用户空间通过 /dev/v4l-subdevX 访问 control
    imx219->sd.ctrl_handler = &imx219->ctrl_handler;

    // 注册 subdev
    ret = v4l2_async_register_subdev_sensor(&imx219->sd);
    ...
}
```

#### 5. 用户空间修改 Control 的调用链

```
用户空间
    │ ioctl(fd, VIDIOC_S_CTRL, &ctrl)
    ▼
v4l2_ioctl()
    │
    ▼
v4l_s_ctrl()  [drivers/media/v4l2-core/v4l2-ctrls.c]
    │
    ├──► 1. 查找 control：v4l2_ctrl_find()
    │       通过 hash 表在 handler->buckets 中查找
    │
    ├──► 2. 权限检查：是否有 V4L2_CTRL_FLAG_READ_ONLY
    │
    ├──► 3. 范围检查：ctrl->minimum <= val <= ctrl->maximum
    │
    ├──► 4. 调用 try_ctrl（如果有）
    │
    ├──► 5. 更新 cur.val
    │       ctrl->cur.val = val;
    │
    └──► 6. 调用 ops->s_ctrl
            ▼
        imx219_set_ctrl()
            │
            ├──► switch(ctrl->id)
            │       case V4L2_CID_EXPOSURE:
            │           imx219_write_reg(IMX219_REG_EXPOSURE, val)
            │           break;
            │
            └──► 返回 0
```

#### 6. `v4l2_ctrl_handler_setup()` 的作用

```c
// 在 streamon 时调用
static int imx219_start_streaming(struct imx219 *imx219)
{
    ...

    // 应用所有已缓存的 control 值到硬件
    ret = __v4l2_ctrl_handler_setup(imx219->sd.ctrl_handler);
    if (ret)
        return ret;

    ...
}
```

**为什么需要 setup()**：
- 用户可能在 sensor 未 streaming 时设置了 exposure。
- `imx219_set_ctrl()` 中检查 `pm_runtime_get_if_in_use()`，不在 streaming 时直接返回 0（不报错，但不写寄存器）。
- `__v4l2_ctrl_handler_setup()` 遍历所有 control，强制调用 `s_ctrl`，确保启动时所有值生效。

---

### 追问 1："`v4l2_ctrl_new_std()` 和 `v4l2_ctrl_new_custom()` 有什么区别？什么场景用 custom？"

#### 追问回答

| 特性 | `v4l2_ctrl_new_std()` | `v4l2_ctrl_new_custom()` |
|------|----------------------|--------------------------|
| 用途 | 创建标准 V4L2 control | 创建驱动私有的 control |
| ID 范围 | `V4L2_CID_BASE` ~ `V4L2_CID_LASTP1` | 驱动自定义（通常从 `V4L2_CID_PRIVATE_BASE` 开始）|
| 内核是否识别 | 是（v4l2-ctl 等工具支持） | 否（需要驱动自己处理） |
| 典型用例 | exposure、gain、white balance | HDR 模式、ISP 特定参数、厂商私有功能 |

**Custom control 示例**：
```c
// 定义私有 control ID
#define V4L2_CID_IMX219_HDR_MODE  (V4L2_CID_PRIVATE_BASE + 0)

// 创建 custom control
static const struct v4l2_ctrl_config imx219_hdr_mode_cfg = {
    .ops = &imx219_ctrl_ops,
    .id = V4L2_CID_IMX219_HDR_MODE,
    .name = "HDR Mode",
    .type = V4L2_CTRL_TYPE_MENU,
    .min = 0,
    .max = 2,  /* Off / 2-frame / 3-frame */
    .def = 0,
    .menu_skip_mask = 0,
    .qmenu = imx219_hdr_mode_menu,
};

// 在 init_controls 中
v4l2_ctrl_new_custom(ctrl_hdlr, &imx219_hdr_mode_cfg, NULL);
```

---

### 追问 2："如果用户同时修改 exposure 和 gain，这两个 control 有依赖关系（总曝光量 = exposure × gain），怎么保证一致性？"

#### 追问回答

**使用 Control Cluster**。

```c
// drivers/media/i2c/imx219.c

static int imx219_init_controls(struct imx219 *imx219)
{
    struct v4l2_ctrl *exposure;
    struct v4l2_ctrl *gain;
    ...

    // 创建 exposure 和 gain
    exposure = v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops,
                                  V4L2_CID_EXPOSURE, ...);
    gain = v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops,
                              V4L2_CID_ANALOGUE_GAIN, ...);

    // 绑定为 cluster：同时生效
    v4l2_ctrl_cluster(2, &exposure);
    // 现在 exposure 和 gain 在同一个 cluster 中
    // 修改其中一个时，另一个也会被原子性处理
}
```

**Cluster 的行为**：
1. 用户修改 cluster 中的任意 control，内核会 **同时调用所有 cluster member 的 s_ctrl**。
2. 驱动在 `s_ctrl` 中通过 `ctrl->cluster[]` 访问其他 member 的值。
3. 保证硬件看到的 exposure 和 gain 是同一帧的，不会出现中间状态。

```c
static int imx219_set_ctrl(struct v4l2_ctrl *ctrl)
{
    struct imx219 *imx219 = container_of(ctrl->handler, ...);
    struct v4l2_ctrl *exposure = ctrl->cluster[0];
    struct v4l2_ctrl *gain = ctrl->cluster[1];

    // 同时获取两个值
    u16 exp_val = exposure->val;
    u8 gain_val = gain->val;

    // 原子性写入（sensor 支持组写时）
    // 或按顺序写入，确保在同一帧生效
    imx219_write_reg(imx219, IMX219_REG_EXPOSURE, ..., exp_val);
    imx219_write_reg(imx219, IMX219_REG_ANALOG_GAIN, ..., gain_val);

    return 0;
}
```

---

### 追问 3："用户空间怎么知道 sensor 支持哪些 control？写出 ioctl 和结构体。"

#### 追问回答

```c
// include/uapi/linux/v4l2-controls.h

struct v4l2_queryctrl {
    __u32 id;               /* V4L2_CID_xxx，或从 V4L2_CID_BASE 开始枚举 */
    __u32 type;             /* V4L2_CTRL_TYPE_INTEGER / MENU / etc. */
    __u8 name[32];          /* 名称，如 "Exposure" */
    __s32 minimum;
    __s32 maximum;
    __s32 step;
    __s32 default_value;
    __u32 flags;            /* V4L2_CTRL_FLAG_DISABLED / READ_ONLY / VOLATILE */
    __u32 reserved[2];
};

// ioctl
#define VIDIOC_QUERYCTRL     _IOWR('V', 36, struct v4l2_queryctrl)
#define VIDIOC_QUERYMENU     _IOWR('V', 37, struct v4l2_querymenu)  /* 用于 MENU 类型 */
```

**枚举方式**：
```c
// 用户空间代码
struct v4l2_queryctrl qctrl = {0};

// 从 V4L2_CID_BASE 开始枚举
for (qctrl.id = V4L2_CID_BASE; 
     ioctl(fd, VIDIOC_QUERYCTRL, &qctrl) == 0;
     qctrl.id++) {
    if (qctrl.flags & V4L2_CTRL_FLAG_DISABLED)
        continue;
    
    printf("Control: %s, ID: 0x%x, Range: %d ~ %d\n",
           qctrl.name, qctrl.id, qctrl.minimum, qctrl.maximum);
}

// 枚举驱动私有 control
for (qctrl.id = V4L2_CID_PRIVATE_BASE;; qctrl.id++) {
    if (ioctl(fd, VIDIOC_QUERYCTRL, &qctrl) != 0)
        break;
    ...
}
```

**内核处理**：
```c
// drivers/media/v4l2-core/v4l2-ctrls.c
int v4l2_queryctrl(struct v4l2_ctrl_handler *hdl, struct v4l2_queryctrl *qc)
{
    struct v4l2_ctrl *ctrl;

    // 通过 hash 表查找 control
    ctrl = v4l2_ctrl_find(hdl, qc->id);
    if (!ctrl)
        return -EINVAL;

    // 填充 queryctrl 结构
    qc->type = ctrl->type;
    strscpy(qc->name, ctrl->name, sizeof(qc->name));
    qc->minimum = ctrl->minimum;
    qc->maximum = ctrl->maximum;
    qc->step = ctrl->step;
    qc->default_value = ctrl->default_value;
    qc->flags = ctrl->flags;

    return 0;
}
```

**现代接口（v4l2-ctl 推荐）**：
```c
// VIDIOC_QUERY_EXT_CTRL - 支持 64bit 和更丰富的信息
struct v4l2_query_ext_ctrl {
    __u32 id;
    __u32 type;
    char name[32];
    __s64 minimum;
    __s64 maximum;
    __u64 step;
    __s64 default_value;
    __u32 flags;
    ...
};
```

---

> **本篇完**。Part 3d 将覆盖：V4L2 Buffer 管理（vb2）、MMAP/USERPTR/DMABUF 模式、Buffer 队列状态机、以及 RK3588 ISP 的 buffer 协商机制。

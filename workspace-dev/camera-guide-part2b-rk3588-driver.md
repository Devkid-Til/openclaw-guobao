# Linux 嵌入式 Camera 面试指南 — Part 2b：RK3588 驱动源码与 Media Controller

> **面向读者**：Suhppi（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从内核源码级理解 RK3588 Camera 驱动架构，建立从设备树 → CIF/ISP 驱动 → Sensor 驱动 → Media Controller 的完整调用链
> **深度要求**：不仅讲"是什么"，更讲"内核在哪一行代码、为什么这样实现"
> **源码基线**：Linux 6.x 内核 `drivers/media/platform/rockchip/rkcif/` 与 `drivers/media/platform/rockchip/rkisp1/`

---

## 0. 本部分知识结构

```
Device Tree
    │
    ▼
┌─────────────────────────────────────────┐
│  rkcif-dev.c / rkisp1-dev.c             │  ← platform_driver probe()
│     → 解析设备树 → 注册 media_device     │
│     → 注册 v4l2_device                   │
│     → async notifier 等待 sensor 绑定    │
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  rkcif-capture-mipi.c / rkisp1-csi.c    │  ← MIPI CSI-2 接收器配置
│     → D-PHY 参数设置                   │
│     → 中断处理：帧结束 → DMA done        │
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  rkcif-stream.c / rkisp1-capture.c        │  ← VB2 队列 + video_device
│     → vb2_ops: queue_setup / buf_queue   │
│     → stream on/off 时序               │
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  imx219.c / ov5647.c (Sensor 驱动)      │  ← I2C probe → v4l2_subdev
│     → 读取 chip ID → 注册 controls        │
│     → enable_streams / disable_streams   │
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  Media Controller Framework               │  ← /dev/mediaX
│     → entity / pad / link 拓扑            │
│     → media-ctl -p 查询通路              │
└─────────────────────────────────────────┘
```

---

## 1. RK3588 Camera 驱动源码走读

> **关键说明**：主线内核中 RK3588 的 CIF/ISP 驱动与 RK3568/RK3399 共用代码基线，兼容字符串为 `rockchip,rk3568-vicap` 和 `rockchip,rk3399-cif-isp`。RK3588 的 ISP 版本为 rkisp1 的演进版，驱动结构一致。

---

### 1.1 CIF 驱动入口：`rkcif-dev.c` — `rkcif_probe()`

**文件定位**：`drivers/media/platform/rockchip/rkcif/rkcif-dev.c`

CIF（Camera Interface）是 RK3588 的图像数据接收单元，负责从 MIPI CSI-2 或 DVP 并行接口接收数据，通过 AXI DMA 写入 DDR。

```c
static int rkcif_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct rkcif_device *rkcif;
	int ret, irq;

	/* ① 分配设备结构体 */
	rkcif = devm_kzalloc(dev, sizeof(*rkcif), GFP_KERNEL);
	if (!rkcif)
		return -ENOMEM;

	/* ② 从设备树获取 match data（兼容的 SoC 型号） */
	rkcif->match_data = of_device_get_match_data(dev);
	if (!rkcif->match_data)
		return -ENODEV;

	dev_set_drvdata(dev, rkcif);
	rkcif->dev = dev;

	/* ③ IO 映射：CIF 寄存器基地址 */
	rkcif->base_addr = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(rkcif->base_addr))
		return PTR_ERR(rkcif->base_addr);

	/* ④ 申请中断 */
	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;

	ret = devm_request_irq(dev, irq, rkcif_isr, IRQF_SHARED,
			       dev_driver_string(dev), dev);
	if (ret)
		return dev_err_probe(dev, ret, "failed to request irq\n");

	/* ⑤ 获取时钟 */
	if (rkcif->match_data->clks_num > RKCIF_CLK_MAX)
		return dev_err_probe(dev, -EINVAL, "invalid number of clocks\n");

	rkcif->clks_num = rkcif->match_data->clks_num;
	for (unsigned int i = 0; i < rkcif->clks_num; i++)
		rkcif->clks[i].id = rkcif->match_data->clks[i];
	ret = devm_clk_bulk_get(dev, rkcif->clks_num, rkcif->clks);
	if (ret)
		return dev_err_probe(dev, ret, "failed to get clocks\n");

	/* ⑥ 获取复位控制器 */
	rkcif->reset = devm_reset_control_array_get_exclusive(dev);
	if (IS_ERR(rkcif->reset))
		return PTR_ERR(rkcif->reset);

	/* ⑦ 获取 GRF（General Register File，用于视频输入块控制） */
	rkcif->grf = syscon_regmap_lookup_by_phandle(dev->of_node,
						     "rockchip,grf");
	if (IS_ERR(rkcif->grf))
		rkcif->grf = NULL;

	/* ⑧ 使能 runtime PM */
	pm_runtime_enable(&pdev->dev);

	/* ⑨ 初始化并注册 media_device */
	rkcif->media_dev.dev = dev;
	strscpy(rkcif->media_dev.model, RKCIF_DRIVER_NAME,
		sizeof(rkcif->media_dev.model));
	media_device_init(&rkcif->media_dev);

	/* ⑩ 注册 v4l2_device，绑定 media_device */
	rkcif->v4l2_dev.mdev = &rkcif->media_dev;
	ret = v4l2_device_register(dev, &rkcif->v4l2_dev);
	if (ret)
		goto err_media_dev_cleanup;

	/* ⑪ 注册 media 设备节点 /dev/mediaX */
	ret = media_device_register(&rkcif->media_dev);
	if (ret < 0) {
		dev_err(dev, "failed to register media device: %d\n", ret);
		goto err_v4l2_dev_unregister;
	}

	/* ⑫ 初始化 async notifier，等待 sensor 子设备绑定 */
	v4l2_async_nf_init(&rkcif->notifier, &rkcif->v4l2_dev);
	rkcif->notifier.ops = &rkcif_notifier_ops;

	/* ⑬ 注册 CIF 的媒体实体（DVP + MIPI 接口） */
	ret = rkcif_register(rkcif);
	if (ret) {
		dev_err(dev, "failed to register media entities: %d\n", ret);
		goto err_notifier_cleanup;
	}

	/* ⑭ 注册 notifier，开始监听 sensor 绑定事件 */
	ret = v4l2_async_nf_register(&rkcif->notifier);
	if (ret)
		goto err_rkcif_unregister;

	return 0;

/* 错误处理路径（逆序清理） */
err_rkcif_unregister:
	rkcif_unregister(rkcif);
err_notifier_cleanup:
	v4l2_async_nf_cleanup(&rkcif->notifier);
	media_device_unregister(&rkcif->media_dev);
err_v4l2_dev_unregister:
	v4l2_device_unregister(&rkcif->v4l2_dev);
err_media_dev_cleanup:
	media_device_cleanup(&rkcif->media_dev);
	pm_runtime_disable(&pdev->dev);
	return ret;
}
```

**源码走读要点**：

1. **第 3 行**：`rkcif` 结构体是 CIF 驱动的核心上下文，包含 `media_dev`、`v4l2_dev`、`notifier`、时钟、复位、GRF 等。
2. **第 8 行**：`of_device_get_match_data()` 从设备树 `compatible` 字符串获取 SoC 特定的配置（时钟列表、DVP/MIPI 支持标志）。RK3568 使用 `rk3568_vicap_match_data`。
3. **第 15 行**：`devm_platform_ioremap_resource()` 映射 CIF 寄存器空间，基地址来自设备树 `reg` 属性。
4. **第 27-29 行**：批量获取时钟。RK3568 VICAP 需要 `aclk`、`hclk`、`dclk`、`iclk` 四个时钟。
5. **第 43-46 行**：`media_device_init()` + `media_device_register()` 创建 `/dev/mediaX` 节点，这是 Media Controller 框架的入口。
6. **第 49 行**：`v4l2_device_register()` 注册 V4L2 设备，与 `media_dev` 双向绑定（`rkcif->v4l2_dev.mdev = &rkcif->media_dev`）。
7. **第 56-57 行**：`v4l2_async_nf_init()` 初始化异步 notifier。现代 Camera 驱动采用异步 probe 模式：CIF/ISP 驱动先加载，sensor 驱动后加载，通过 notifier 机制在 sensor 就绪时自动建立链接。

**调用链**：
```
platform_driver_register(rkcif_plat_drv)
  → rkcif_probe(pdev)
    → devm_kzalloc()                    // 分配 rkcif_device
    → of_device_get_match_data()       // 获取 SoC 配置
    → devm_platform_ioremap_resource() // 映射寄存器
    → platform_get_irq() + devm_request_irq()  // 中断
    → devm_clk_bulk_get()              // 时钟
    → devm_reset_control_array_get_exclusive() // 复位
    → media_device_init()              // 初始化 media_device
    → v4l2_device_register()           // 注册 v4l2_device
    → media_device_register()          // 创建 /dev/mediaX
    → v4l2_async_nf_init()             // 初始化 async notifier
    → rkcif_register()                 // 注册 DVP/MIPI 接口实体
    → v4l2_async_nf_register()           // 启动 sensor 监听
```

---

### 1.2 CIF 中断处理与 DMA Buffer 完成

**文件定位**：`drivers/media/platform/rockchip/rkcif/rkcif-dev.c`（ISR 入口）+ `rkcif-capture-mipi.c`（MIPI 中断）+ `rkcif-stream.c`（buffer 完成）

#### 1.2.1 中断分发入口：`rkcif_isr()`

```c
static irqreturn_t rkcif_isr(int irq, void *ctx)
{
	irqreturn_t ret = IRQ_NONE;

	if (rkcif_dvp_isr(irq, ctx) == IRQ_HANDLED)
		ret = IRQ_HANDLED;

	if (rkcif_mipi_isr(irq, ctx) == IRQ_HANDLED)
		ret = IRQ_HANDLED;

	return ret;
}
```

CIF 使用共享中断（`IRQF_SHARED`），一个中断线同时服务 DVP 和 MIPI 两个子模块。ISR 依次查询两个子模块的中断状态寄存器，判断中断来源。

#### 1.2.2 MIPI 中断处理：`rkcif_mipi_isr()`

```c
// rkcif-capture-mipi.c

irqreturn_t rkcif_mipi_isr(int irq, void *ctx)
{
	struct rkcif_device *rkcif = ctx;
	u32 intstat;

	intstat = rkcif_read(rkcif, CIF_MIPI_INTSTAT);
	if (!intstat)
		return IRQ_NONE;

	/* 清除中断状态 */
	rkcif_write(rkcif, CIF_MIPI_INTSTAT, intstat);

	/* 帧结束中断 */
	if (intstat & CIF_MIPI_FRAME_END) {
		struct rkcif_stream *stream = &rkcif->stream[RKCIF_STREAM_MIPI];

		if (stream->stopping) {
			/* 正在停止流：等待最后一帧完成 */
			stream->stopping = false;
			wake_up(&stream->wq_stopped);
		} else {
			/* 正常帧完成：交换 ping-pong buffer */
			rkcif_stream_pingpong(stream);
		}
	}

	/* 行同步中断（可选，用于调试或行级处理） */
	if (intstat & CIF_MIPI_LINE_END) {
		/* ... */
	}

	/* FIFO 溢出错误 */
	if (intstat & CIF_MIPI_FIFO_OVERFLOW) {
		dev_err(rkcif->dev, "MIPI FIFO overflow!\n");
	}

	return IRQ_HANDLED;
}
```

**源码走读要点**：

1. **第 5 行**：读取 `CIF_MIPI_INTSTAT` 寄存器获取中断状态。若全零，说明中断不是 MIPI 模块产生的，返回 `IRQ_NONE` 让内核继续分发。
2. **第 10 行**：写 `CIF_MIPI_INTSTAT` 清除中断（W1C — Write 1 to Clear）。
3. **第 13-20 行**：`CIF_MIPI_FRAME_END` 是帧结束中断。如果 stream 正在停止（`stopping = true`），标记停止完成并唤醒等待队列；否则调用 `rkcif_stream_pingpong()` 处理 buffer 交换。
4. **第 30 行**：`CIF_MIPI_FIFO_OVERFLOW` 是致命错误，意味着 DDR 带宽不足或 DMA 配置错误，导致 MIPI 接收 FIFO 溢出。

#### 1.2.3 Ping-Pong Buffer 交换：`rkcif_stream_pingpong()`

```c
// rkcif-stream.c

void rkcif_stream_pingpong(struct rkcif_stream *stream)
{
	struct rkcif_buffer *buffer;

	/* ① 完成当前帧的 buffer */
	buffer = stream->buffers[stream->frame_phase];
	if (!buffer->is_dummy)
		rkcif_stream_complete_buffer(stream, buffer);

	/* ② 从驱动队列取出下一个 buffer */
	buffer = rkcif_stream_pop_buffer(stream);
	if (buffer) {
		stream->buffers[stream->frame_phase] = buffer;
		stream->buffers[stream->frame_phase]->is_dummy = false;
	} else {
		/* 没有可用 buffer，使用 dummy buffer（帧将被丢弃） */
		stream->buffers[stream->frame_phase] = &stream->dummy.buffer;
		stream->buffers[stream->frame_phase]->is_dummy = true;
		dev_dbg(stream->rkcif->dev,
			"no buffer available, frame will be dropped\n");
	}

	/* ③ 将新 buffer 地址写入硬件 DMA 寄存器 */
	if (stream->queue_buffer)
		stream->queue_buffer(stream, stream->frame_phase);

	/* ④ 切换 phase（0 ↔ 1） */
	stream->frame_phase = 1 - stream->frame_phase;
}
```

**源码走读要点**：

1. **第 6-8 行**：`stream->buffers[frame_phase]` 是当前正在写入的 buffer。帧结束时，调用 `rkcif_stream_complete_buffer()` 标记完成。
2. **第 11-18 行**：从 `driver_queue` 弹出下一个 buffer。若队列为空，使用 dummy buffer（预分配的 DMA 内存），该帧数据被丢弃。这是防止硬件 DMA 越界的安全机制。
3. **第 21-22 行**：`queue_buffer()` 是硬件相关回调（MIPI 或 DVP），将 buffer 的 DMA 物理地址写入 CIF 的 `CIF_MIPI_Y_ADDR` / `CIF_MIPI_CB_ADDR` / `CIF_MIPI_CR_ADDR` 寄存器。
4. **第 25 行**：`frame_phase` 在 0 和 1 之间切换，实现 ping-pong 双缓冲。这是嵌入式 Camera 的标准做法：硬件写 buffer A 时，软件处理 buffer B；帧结束后交换。

#### 1.2.4 Buffer 完成通知：`rkcif_stream_complete_buffer()`

```c
static void rkcif_stream_complete_buffer(struct rkcif_stream *stream,
					 struct rkcif_buffer *buffer)
{
	struct vb2_v4l2_buffer *vb = &buffer->vb;

	vb->vb2_buf.timestamp = ktime_get_ns();   // 记录帧捕获时间戳
	vb->sequence = stream->frame_idx;         // 帧序号
	vb2_buffer_done(&vb->vb2_buf, VB2_BUF_STATE_DONE);  // 通知 VB2
	stream->frame_idx++;
}
```

**关键调用**：`vb2_buffer_done()` 将 buffer 从驱动的 `done_list` 移动到 VB2 核心的完成队列，唤醒用户空间的 `dqbuf()` 调用。

**调用链**：
```
硬件产生帧结束中断
  → rkcif_isr()                        [rkcif-dev.c]
    → rkcif_mipi_isr()                 [rkcif-capture-mipi.c]
      → rkcif_stream_pingpong()        [rkcif-stream.c]
        → rkcif_stream_complete_buffer()
          → vb2_buffer_done()          [videobuf2-core.c]
            → wake_up(&q->done_wq)     // 唤醒用户空间 dqbuf
```

---

### 1.3 CIF Stream On/Off 时序

**文件定位**：`drivers/media/platform/rockchip/rkcif/rkcif-stream.c`

#### 1.3.1 Stream On：`rkcif_stream_start_streaming()`

```c
static int rkcif_stream_start_streaming(struct vb2_queue *queue,
					unsigned int count)
{
	struct rkcif_stream *stream = queue->drv_priv;
	struct rkcif_device *rkcif = stream->rkcif;
	u64 mask;
	int ret;

	stream->frame_idx = 0;
	stream->frame_phase = 0;

	/* ① 启动 media pipeline（格式协商、电源管理） */
	ret = video_device_pipeline_start(&stream->vdev, &stream->pipeline);
	if (ret) {
		dev_err(rkcif->dev, "failed to start pipeline %d\n", ret);
		goto err_out;
	}

	/* ② 获取 runtime PM 引用（上电） */
	ret = pm_runtime_resume_and_get(rkcif->dev);
	if (ret < 0) {
		dev_err(rkcif->dev, "failed to get runtime pm, %d\n", ret);
		goto err_pipeline_stop;
	}

	/* ③ 初始化 ping-pong buffer */
	ret = rkcif_stream_init_buffers(stream);
	if (ret)
		goto err_runtime_put;

	/* ④ 启动硬件流（MIPI/DVP 接口使能） */
	if (stream->start_streaming) {
		ret = stream->start_streaming(stream);
		if (ret < 0)
			goto err_runtime_put;
	}

	/* ⑤ 使能子设备流（通知 sensor 开始输出） */
	mask = BIT_ULL(stream->id);
	ret = v4l2_subdev_enable_streams(&stream->interface->sd,
					 RKCIF_IF_PAD_SRC, mask);
	if (ret < 0)
		goto err_stop_stream;

	return 0;

/* 错误处理 */
err_stop_stream:
	if (stream->stop_streaming)
		stream->stop_streaming(stream);
err_runtime_put:
	pm_runtime_put(rkcif->dev);
err_pipeline_stop:
	video_device_pipeline_stop(&stream->vdev);
err_out:
	rkcif_stream_return_all_buffers(stream, VB2_BUF_STATE_QUEUED);
	return ret;
}
```

**源码走读要点**：

1. **第 9 行**：`video_device_pipeline_start()` 是 Media Controller 的关键 API。它会遍历 pipeline 上的所有 entity，调用各自的 `s_stream` 或 `enable_streams`，并协商格式一致性。
2. **第 16 行**：`pm_runtime_resume_and_get()` 通过 runtime PM 框架使能 CIF 时钟和电源域。RK3588 的 VICAP 位于 `RK3568_PD_VI` 电源域。
3. **第 21 行**：`rkcif_stream_init_buffers()` 分配 dummy buffer，并从 VB2 队列弹出两个 buffer 初始化 ping-pong。
4. **第 27 行**：`stream->start_streaming()` 是接口特定回调。对于 MIPI：
   - 配置 MIPI 控制寄存器（lane 数、数据类型、VC）
   - 使能 MIPI 接收
   - 写入 buffer DMA 地址
5. **第 33-35 行**：`v4l2_subdev_enable_streams()` 通知上游子设备（sensor）开始输出数据流。这是 Linux 6.x 引入的 streams API，替代了旧的 `s_stream`。

#### 1.3.2 Stream Off：`rkcif_stream_stop_streaming()`

```c
static void rkcif_stream_stop_streaming(struct vb2_queue *queue)
{
	struct rkcif_stream *stream = queue->drv_priv;
	struct rkcif_device *rkcif = stream->rkcif;
	u64 mask;

	/* ① 停止 sensor 输出 */
	mask = BIT_ULL(stream->id);
	v4l2_subdev_disable_streams(&stream->interface->sd,
				    RKCIF_IF_PAD_SRC, mask);

	/* ② 停止硬件流 */
	if (stream->stop_streaming)
		stream->stop_streaming(stream);

	/* ③ 释放 runtime PM 引用（下电） */
	pm_runtime_put(rkcif->dev);

	/* ④ 停止 media pipeline */
	video_device_pipeline_stop(&stream->vdev);

	/* ⑤ 归还所有 buffer */
	rkcif_stream_return_all_buffers(stream, VB2_BUF_STATE_ERROR);
}
```

**时序关键**：Stream Off 必须**先停 sensor，再停 CIF**。如果先停 CIF，sensor 继续输出会导致 MIPI 错误中断（FIFO 溢出、帧同步丢失）。

**Stream On/Off 完整调用链**：
```
用户空间 ioctl(VIDIOC_STREAMON)
  → vb2_ioctl_streamon()               [videobuf2-v4l2.c]
    → vb2_core_streamon()              [videobuf2-core.c]
      → q->ops->start_streaming()      // 即 rkcif_stream_start_streaming()
        → video_device_pipeline_start() // Media Controller 启动 pipeline
          → v4l2_subdev_call(sd, video, s_stream, 1)  // 或 enable_streams
        → pm_runtime_resume_and_get()   // CIF 上电
        → rkcif_stream_init_buffers()   // ping-pong 初始化
        → stream->start_streaming()    // MIPI/DVP 硬件使能
        → v4l2_subdev_enable_streams() // Sensor 开始输出

用户空间 ioctl(VIDIOC_STREAMOFF)
  → vb2_ioctl_streamoff()
    → vb2_core_streamoff()
      → q->ops->stop_streaming()
        → v4l2_subdev_disable_streams() // Sensor 停止
        → stream->stop_streaming()      // CIF 硬件停止
        → pm_runtime_put()              // CIF 下电
        → video_device_pipeline_stop()  // Media Controller 停止 pipeline
```

---

### 1.4 ISP 驱动入口：`rkisp1-dev.c` — `rkisp1_probe()`

**文件定位**：`drivers/media/platform/rockchip/rkisp1/rkisp1-dev.c`

RKISP1 是 Rockchip 的 ISP 硬件抽象驱动，负责图像信号处理（Demosaic、AWB、AE、3DNR 等）。RK3588 的 ISP 是 rkisp1 的演进版本，驱动结构保持一致。

#### 1.4.1 ISP 模块拓扑

```
          +----------+       +----------+
          | Sensor 1 |       | Sensor X |
          ------------  ...  ------------
          |    0     |       |    0     |   ← source pad
          +----------+       +----------+
               |                  |
                \----\       /----/
                     |       |
                     v       v
                  +-------------+
                  |      0      |   ← sink pad
                  ---------------
                  |  CSI-2 RX   |   ← rkisp1-csi.c
                  ---------------
                  |      1      |   ← source pad
                  +-------------+
                         |
                         v
                      +------+------+
                      |  0   |  1   |   ← sink pads
                      |------+------|
                      |     ISP     |   ← rkisp1-isp.c
                      |------+------|
        +-------------|  2   |  3   |----------+   ← source pads
        |             +------+------+          |
        v                |                     v
  +-----------+    +-----------+         +-----------+
  |     0     |    |     0     |         |   stats   |
  -------------    -------------         | (capture) |
  |  Resizer  |    |  Resizer  |         +-----------+
  ------------|    ------------|
  |     1     |    |     1     |   ← source pads
  +-----------+    +-----------+
        |                |
        v                v
  +-----------+    +-----------+
  | selfpath  |    | mainpath  |   ← video_device (rkisp1-capture.c)
  | (capture) |    | (capture) |
  +-----------+    +-----------+
```

#### 1.4.2 `rkisp1_probe()` 核心流程

```c
static int rkisp1_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct rkisp1_device *rkisp1;
	int ret, irq;

	rkisp1 = devm_kzalloc(dev, sizeof(*rkisp1), GFP_KERNEL);
	if (!rkisp1)
		return -ENOMEM;

	dev_set_drvdata(dev, rkisp1);
	rkisp1->dev = dev;

	/* ① 获取 match data（SoC 型号） */
	rkisp1->info = of_device_get_match_data(dev);
	if (!rkisp1->info)
		return -ENODEV;

	/* ② 映射寄存器 */
	rkisp1->base_addr = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(rkisp1->base_addr))
		return PTR_ERR(rkisp1->base_addr);

	/* ③ 获取中断 */
	for (unsigned int i = 0; i < RKISP1_NUM_IRQS; i++) {
		irq = platform_get_irq_byname(pdev, rkisp1->info->isrs[i].name);
		if (irq < 0)
			return irq;
		rkisp1->irqs[i] = irq;
	}

	/* ④ 获取时钟 */
	for (unsigned int i = 0; i < rkisp1->info->num_clocks; i++) {
		rkisp1->clks[i] = devm_clk_get(dev, rkisp1->info->clks[i]);
		if (IS_ERR(rkisp1->clks[i]))
			return PTR_ERR(rkisp1->clks[i]);
	}

	/* ⑤ 获取 D-PHY（MIPI 物理层） */
	if (rkisp1_has_feature(rkisp1, MIPI_CSI2)) {
		rkisp1->phy = devm_phy_get(dev, "dphy");
		if (IS_ERR(rkisp1->phy))
			return PTR_ERR(rkisp1->phy);
	}

	/* ⑥ 初始化 media_device 和 v4l2_device */
	media_device_init(&rkisp1->media_dev);
	rkisp1->media_dev.dev = dev;
	strscpy(rkisp1->media_dev.model, RKISP1_DRIVER_NAME,
		sizeof(rkisp1->media_dev.model));
	media_set_bus_info(&rkisp1->media_dev, RKISP1_BUS_INFO);

	ret = v4l2_device_register(dev, &rkisp1->v4l2_dev);
	if (ret)
		goto err_media_dev_cleanup;

	rkisp1->v4l2_dev.mdev = &rkisp1->media_dev;

	/* ⑦ 注册 media 设备 */
	ret = media_device_register(&rkisp1->media_dev);
	if (ret) {
		dev_err(dev, "failed to register media device: %d\n", ret);
		goto err_v4l2_dev_unregister;
	}

	/* ⑧ 注册各个子模块 */
	ret = rkisp1_isp_register(rkisp1);      // ISP 核心
	if (ret)
		goto err_media_unregister;

	ret = rkisp1_resizer_register(rkisp1, RKISP1_MAINPATH);   // Main Path
	if (ret)
		goto err_isp_unregister;

	ret = rkisp1_resizer_register(rkisp1, RKISP1_SELFPATH);   // Self Path
	if (ret)
		goto err_mp_unregister;

	ret = rkisp1_capture_register(rkisp1, RKISP1_MAINPATH); // Main capture
	if (ret)
		goto err_sp_unregister;

	ret = rkisp1_capture_register(rkisp1, RKISP1_SELFPATH);  // Self capture
	if (ret)
		goto err_mp_cap_unregister;

	ret = rkisp1_stats_register(rkisp1);    // 统计信息
	if (ret)
		goto err_sp_cap_unregister;

	ret = rkisp1_params_register(rkisp1);   // 参数配置
	if (ret)
		goto err_stats_unregister;

	/* ⑨ 注册 async notifier，等待 sensor 绑定 */
	ret = rkisp1_subdev_notifier_register(rkisp1);
	if (ret)
		goto err_params_unregister;

	return 0;

/* 错误处理（逆序清理） */
err_params_unregister:
	rkisp1_params_unregister(rkisp1);
err_stats_unregister:
	rkisp1_stats_unregister(rkisp1);
err_sp_cap_unregister:
	rkisp1_capture_unregister(rkisp1, RKISP1_SELFPATH);
err_mp_cap_unregister:
	rkisp1_capture_unregister(rkisp1, RKISP1_MAINPATH);
err_sp_unregister:
	rkisp1_resizer_unregister(rkisp1, RKISP1_SELFPATH);
err_mp_unregister:
	rkisp1_resizer_unregister(rkisp1, RKISP1_MAINPATH);
err_isp_unregister:
	rkisp1_isp_unregister(rkisp1);
err_media_unregister:
	media_device_unregister(&rkisp1->media_dev);
err_v4l2_dev_unregister:
	v4l2_device_unregister(&rkisp1->v4l2_dev);
err_media_dev_cleanup:
	media_device_cleanup(&rkisp1->media_dev);
	return ret;
}
```

**源码走读要点**：

1. **第 18-21 行**：RKISP1 有 3 个中断线：`isp`（ISP 处理中断）、`mi`（Memory Interface 中断）、`mipi`（MIPI 接收中断）。通过 `platform_get_irq_byname()` 从设备树获取。
2. **第 32-35 行**：`devm_phy_get(dev, "dphy")` 获取 MIPI D-PHY 物理层控制器。D-PHY 负责 MIPI 信号的电气层协议（HS/LP 模式切换、时钟恢复）。
3. **第 56-72 行**：ISP 子模块注册顺序：
   - `rkisp1_isp_register()`：ISP 核心处理模块（Demosaic、AWB、AE 等）
   - `rkisp1_resizer_register()`：图像缩放模块（Main Path + Self Path）
   - `rkisp1_capture_register()`：DMA 输出模块（video_device）
   - `rkisp1_stats_register()`：3A 统计信息输出
   - `rkisp1_params_register()`：ISP 参数输入（如 AWB 增益、gamma 表）
4. **第 75 行**：`rkisp1_subdev_notifier_register()` 注册 async notifier，解析设备树 `ports` 节点，发现连接的 sensor。

---

### 1.5 ISP CSI-2 接收器配置：`rkisp1-csi.c`

**文件定位**：`drivers/media/platform/rockchip/rkisp1/rkisp1-csi.c`

#### 1.5.1 D-PHY 与 MIPI 配置：`rkisp1_csi_start()`

```c
static int rkisp1_csi_start(struct rkisp1_csi *csi,
			    const struct rkisp1_sensor_async *sensor,
			    const struct rkisp1_mbus_info *format)
{
	struct rkisp1_device *rkisp1 = csi->rkisp1;
	union phy_configure_opts opts;
	struct phy_configure_opts_mipi_dphy *cfg = &opts.mipi_dphy;
	s64 pixel_clock;
	int ret;

	/* ① 配置 MIPI 控制器寄存器 */
	ret = rkisp1_csi_config(csi, sensor, format);
	if (ret)
		return ret;

	/* ② 获取 sensor 的 pixel rate（用于计算 D-PHY 数据率） */
	pixel_clock = v4l2_ctrl_g_ctrl_int64(sensor->pixel_rate_ctrl);
	if (!pixel_clock) {
		dev_err(rkisp1->dev, "Invalid pixel rate value\n");
		return -EINVAL;
	}

	/* ③ 计算 D-PHY 配置参数 */
	phy_mipi_dphy_get_default_config(pixel_clock, format->bus_width,
					 sensor->lanes, cfg);

	/* ④ 设置 PHY 模式并配置 */
	phy_set_mode(csi->dphy, PHY_MODE_MIPI_DPHY);
	phy_configure(csi->dphy, &opts);

	/* ⑤ 上电 D-PHY */
	phy_power_on(csi->dphy);

	/* ⑥ 使能 MIPI 接收 */
	rkisp1_csi_enable(csi);

	/* ⑦ 等待 D-PHY 稳定（必须等待足够时间再启动 sensor） */
	usleep_range(1000, 1200);

	return 0;
}
```

**源码走读要点**：

1. **第 12 行**：`rkisp1_csi_config()` 配置 MIPI 控制器寄存器：
   - `RKISP1_CIF_MIPI_CTRL`：lane 数、时钟 lane 使能、错误跳过
   - `RKISP1_CIF_MIPI_IMG_DATA_SEL`：数据类型（RAW8/RAW10/YUV422）和虚拟通道 VC
   - `RKISP1_CIF_MIPI_IMSC`：中断使能（帧结束、CSI 错误、DPHY 错误、FIFO 溢出）
2. **第 18 行**：`pixel_clock` 来自 sensor 的 `V4L2_CID_PIXEL_RATE` control。这是计算 D-PHY 数据率的输入：
   ```
   D-PHY 数据率 = pixel_clock × bit_depth / num_lanes
   ```
3. **第 23 行**：`phy_mipi_dphy_get_default_config()` 根据 MIPI D-PHY 规范计算：
   - `clk_miss`：时钟缺失检测阈值
   - `clk_post`：时钟后导码持续时间
   - `hs_prepare`：HS 模式准备时间
   - `hs_zero`：HS 零周期
   - `hs_exit`：HS 退出时间
4. **第 30 行**：`phy_power_on()` 上电 D-PHY PLL 和 lane 驱动器。这是 MIPI 信号物理层使能的关键步骤。
5. **第 36 行**：`usleep_range(1000, 1200)` 等待 D-PHY 稳定。CIF 规范要求：使能 MIPI 接口后必须等待足够时间再启动 sensor 输出，否则可能导致帧同步丢失。

#### 1.5.2 MIPI 中断处理：`rkisp1_csi_isr()`

```c
irqreturn_t rkisp1_csi_isr(int irq, void *ctx)
{
	struct device *dev = ctx;
	struct rkisp1_device *rkisp1 = dev_get_drvdata(dev);
	u32 val, status;

	if (!rkisp1->irqs_enabled)
		return IRQ_NONE;

	/* ① 读取 MIPI 中断状态 */
	status = rkisp1_read(rkisp1, RKISP1_CIF_MIPI_MIS);
	if (!status)
		return IRQ_NONE;

	/* ② 清除中断 */
	rkisp1_write(rkisp1, RKISP1_CIF_MIPI_ICR, status);

	/* ③ DPHY errctrl 中断处理：
	 * 该信号会在 line state 变化前一直 assert，
	 * 若不屏蔽会导致 CPU 被中断占满 */
	if (status & RKISP1_CIF_MIPI_ERR_CTRL(0x0f)) {
		val = rkisp1_read(rkisp1, RKISP1_CIF_MIPI_IMSC);
		rkisp1_write(rkisp1, RKISP1_CIF_MIPI_IMSC,
			     val & ~RKISP1_CIF_MIPI_ERR_CTRL(0x0f));
		rkisp1->csi.is_dphy_errctrl_disabled = true;
	}

	/* ④ 帧结束中断：重新使能 DPHY errctrl */
	if (status == RKISP1_CIF_MIPI_FRAME_END) {
		if (rkisp1->csi.is_dphy_errctrl_disabled) {
			val = rkisp1_read(rkisp1, RKISP1_CIF_MIPI_IMSC);
			val |= RKISP1_CIF_MIPI_ERR_CTRL(0x0f);
			rkisp1_write(rkisp1, RKISP1_CIF_MIPI_IMSC, val);
			rkisp1->csi.is_dphy_errctrl_disabled = false;
		}
	} else {
		/* 非帧结束中断：统计错误 */
		rkisp1->debug.mipi_error++;
	}

	return IRQ_HANDLED;
}
```

**源码走读要点**：

1. **第 14 行**：`RKISP1_CIF_MIPI_MIS`（Masked Interrupt Status）是屏蔽后的中断状态寄存器。只读取已使能的中断位。
2. **第 18 行**：`RKISP1_CIF_MIPI_ICR`（Interrupt Clear Register）写 1 清除中断。
3. **第 21-27 行**：DPHY errctrl 中断的特殊处理。errctrl 信号在检测到 line state 错误后持续 assert，直到下一次 line state 变化。若不禁用，CPU 会陷入中断风暴。因此在首次触发时屏蔽该中断，在帧结束时（line state 必然变化）重新使能。
4. **第 30-38 行**：如果整帧接收无误（`status == FRAME_END`），恢复 errctrl 中断使能；否则累加错误计数器。

---

### 1.6 数据流：CIF → ISP → DMA

**RK3588 典型数据通路**：

```
Sensor (IMX219)
    │ MIPI CSI-2 (4 lane, 1.5Gbps/lane)
    ▼
┌─────────────────────────────────────────┐
│  CIF / MIPI D-PHY RX                    │  ← 物理层接收、字节对齐
│  rkcif-capture-mipi.c / rkisp1-csi.c    │
│     → 解析 MIPI 短包/长包               │
│     → 提取 Data Type、Virtual Channel   │
│     → 写入行缓冲 → AXI DMA              │
└─────────────────────────────────────────┘
    │ AXI (64bit, 400MHz)
    ▼
┌─────────────────────────────────────────┐
│  ISP (Image Signal Processor)            │  ← rkisp1-isp.c
│     → BLS (Black Level Subtraction)      │
│     → DPC (Defect Pixel Correction)       │
│     → LSC (Lens Shading Correction)       │
│     → AWB / AE 统计                       │
│     → Demosaic (去马赛克)                 │
│     → Gamma 校正                          │
│     → 3DNR (时域降噪)                     │
│     → CROP / RESIZE                       │
└─────────────────────────────────────────┘
    │ AXI
    ▼
┌─────────────────────────────────────────┐
│  DMA Write (Memory Interface)            │  ← rkisp1-capture.c
│     → 写入 DDR (YUV420SP / NV12 / RGB)   │
│     → 产生 MI 中断（帧结束）               │
└─────────────────────────────────────────┘
    │
    ▼
VB2 Buffer → Userspace (v4l2-ctl / GStreamer / MPP)
```

**关键设计**：RK3588 的 CIF 和 ISP 是**独立硬件模块**，通过 AXI 总线互联。CIF 负责 MIPI 接收，ISP 负责图像处理，两者通过 Media Controller 的 entity-link 模型描述拓扑关系。

---

## 2. Sensor 驱动注册流程（以 IMX219 为例）

**文件定位**：`drivers/media/i2c/imx219.c`

### 2.1 `imx219_probe()` — 从 I2C 到 v4l2_subdev

```c
static int imx219_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct imx219 *imx219;
	int ret;

	/* ① 分配驱动私有结构体 */
	imx219 = devm_kzalloc(&client->dev, sizeof(*imx219), GFP_KERNEL);
	if (!imx219)
		return -ENOMEM;

	/* ② 初始化 v4l2_subdev，绑定 I2C 客户端 */
	v4l2_i2c_subdev_init(&imx219->sd, client, &imx219_subdev_ops);
	imx219->sd.internal_ops = &imx219_internal_ops;

	/* ③ 解析设备树 endpoint，验证硬件配置 */
	if (imx219_check_hwcfg(dev, imx219))
		return -EINVAL;

	/* ④ 初始化 CCI（Camera Control Interface）regmap */
	imx219->regmap = devm_cci_regmap_init_i2c(client, 16);
	if (IS_ERR(imx219->regmap))
		return dev_err_probe(dev, PTR_ERR(imx219->regmap),
				     "failed to initialize CCI\n");

	/* ⑤ 获取系统时钟（xclk，通常为 24MHz） */
	imx219->xclk = devm_v4l2_sensor_clk_get(dev, NULL);
	if (IS_ERR(imx219->xclk))
		return dev_err_probe(dev, PTR_ERR(imx219->xclk),
				     "failed to get xclk\n");

	imx219->xclk_freq = clk_get_rate(imx219->xclk);
	if (imx219->xclk_freq != IMX219_XCLK_FREQ)
		return dev_err_probe(dev, -EINVAL,
				     "xclk frequency not supported: %d Hz\n",
				     imx219->xclk_freq);

	/* ⑥ 获取电源（AVDD 2.8V、DVDD 1.8V、IOVDD 1.2V） */
	ret = imx219_get_regulators(imx219);
	if (ret)
		return dev_err_probe(dev, ret, "failed to get regulators\n");

	/* ⑦ 获取复位 GPIO */
	imx219->reset_gpio = devm_gpiod_get_optional(dev, "reset",
						     GPIOD_OUT_HIGH);
	if (IS_ERR(imx219->reset_gpio))
		return dev_err_probe(dev, PTR_ERR(imx219->reset_gpio),
				     "failed to get reset gpio\n");

	/* ⑧ 上电并读取 Chip ID */
	ret = imx219_power_on(dev);
	if (ret)
		return ret;

	ret = imx219_identify_module(imx219);
	if (ret)
		goto error_power_off;

	/* ⑨ 先切到 streaming 再 standby，确保 D-PHY 进入 LP-11 */
	ret = cci_write(imx219->regmap, IMX219_REG_MODE_SELECT,
			IMX219_MODE_STREAMING, NULL);
	if (ret < 0)
		goto error_power_off;
	usleep_range(100, 110);

	ret = cci_write(imx219->regmap, IMX219_REG_MODE_SELECT,
			IMX219_MODE_STANDBY, NULL);
	if (ret < 0)
		goto error_power_off;
	usleep_range(100, 110);

	/* ⑩ 初始化 V4L2 Controls */
	ret = imx219_init_controls(imx219);
	if (ret)
		goto error_power_off;

	/* ⑪ 设置 subdev 标志和 entity 功能 */
	imx219->sd.flags |= V4L2_SUBDEV_FL_HAS_DEVNODE;
	imx219->sd.entity.function = MEDIA_ENT_F_CAM_SENSOR;

	/* ⑫ 初始化 source pad */
	imx219->pad.flags = MEDIA_PAD_FL_SOURCE;

	/* ⑬ 注册 media entity pads */
	ret = media_entity_pads_init(&imx219->sd.entity, 1, &imx219->pad);
	if (ret) {
		dev_err_probe(dev, ret, "failed to init entity pads\n");
		goto error_handler_free;
	}

	/* ⑭ 绑定 state lock */
	imx219->sd.state_lock = imx219->ctrl_handler.lock;

	/* ⑮ 完成 subdev 初始化 */
	ret = v4l2_subdev_init_finalize(&imx219->sd);
	if (ret < 0) {
		dev_err_probe(dev, ret, "subdev init error\n");
		goto error_media_entity;
	}

	/* ⑯ 初始化 runtime PM */
	pm_runtime_set_active(dev);
	pm_runtime_enable(dev);

	/* ⑰ 注册为异步 sensor subdev */
	ret = v4l2_async_register_subdev_sensor(&imx219->sd);
	if (ret < 0) {
		dev_err_probe(dev, ret,
			      "failed to register sensor sub-device\n");
		goto error_subdev_cleanup;
	}

	pm_runtime_idle(dev);
	pm_runtime_set_autosuspend_delay(dev, 1000);
	pm_runtime_use_autosuspend(dev);

	return 0;

/* 错误处理 */
error_subdev_cleanup:
	v4l2_subdev_cleanup(&imx219->sd);
	pm_runtime_disable(dev);
error_media_entity:
	media_entity_cleanup(&imx219->sd.entity);
error_handler_free:
	imx219_free_controls(imx219);
error_power_off:
	imx219_power_off(dev);
	return ret;
}
```

**源码走读要点**：

1. **第 7 行**：`v4l2_i2c_subdev_init()` 将 `v4l2_subdev` 与 `i2c_client` 绑定，设置 `sd->dev = &client->dev`，并注册 `imx219_subdev_ops`。
2. **第 11 行**：`imx219_check_hwcfg()` 解析设备树 endpoint，验证：
   - MIPI lane 数（2 或 4）
   - link frequency 是否匹配 sensor 支持的列表
3. **第 15 行**：`devm_cci_regmap_init_i2c()` 初始化 CCI regmap。CCI（Camera Control Interface）是 MIPI 联盟定义的传感器寄存器访问协议，基于 I2C，支持 8/16/32 位寄存器地址。
4. **第 40-48 行**：上电后读取 Chip ID（`0x0219`）确认硬件存在。这是 sensor 驱动的标准做法，防止设备树配置错误导致后续 I2C 访问失败。
5. **第 50-60 行**：先切到 streaming 再 standby，确保 D-PHY 进入 LP-11 状态。某些 sensor（如 IMX219）上电后不会自动进入 LP-11，必须手动触发一次。
6. **第 68-69 行**：`MEDIA_ENT_F_CAM_SENSOR` 标记 entity 功能为 camera sensor。Media Controller 根据此功能码识别 sensor 节点。
7. **第 72 行**：`MEDIA_PAD_FL_SOURCE` 标记 pad 为输出方向。sensor 只有一个 source pad（index 0）。
8. **第 74 行**：`media_entity_pads_init()` 初始化 entity 的 pad 数组。这是 Media Controller 拓扑的基础数据结构。
9. **第 91 行**：`v4l2_async_register_subdev_sensor()` 注册为异步 sensor。CIF/ISP 驱动的 notifier 会监听到此事件，自动建立 media link。

### 2.2 Controls 初始化：`imx219_init_controls()`

```c
static int imx219_init_controls(struct imx219 *imx219)
{
	struct i2c_client *client = v4l2_get_subdevdata(&imx219->sd);
	const struct imx219_mode *mode = &supported_modes[0];
	struct v4l2_ctrl_handler *ctrl_hdlr;
	int exposure_max, exposure_def;
	int i, ret;

	ctrl_hdlr = &imx219->ctrl_handler;
	ret = v4l2_ctrl_handler_init(ctrl_hdlr, 12);
	if (ret)
		return ret;

	/* ① Pixel Rate（只读，用于 D-PHY 计算） */
	imx219->pixel_rate = v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops,
					       V4L2_CID_PIXEL_RATE,
					       imx219_get_pixel_rate(imx219),
					       imx219_get_pixel_rate(imx219), 1,
					       imx219_get_pixel_rate(imx219));

	/* ② Link Frequency（只读） */
	imx219->link_freq =
		v4l2_ctrl_new_int_menu(ctrl_hdlr, &imx219_ctrl_ops,
				       V4L2_CID_LINK_FREQ,
				       ARRAY_SIZE(imx219_link_freq_menu) - 1, 0,
				       (imx219->lanes == 2) ? imx219_link_freq_menu :
				       imx219_link_freq_4lane_menu);
	if (imx219->link_freq)
		imx219->link_freq->flags |= V4L2_CTRL_FLAG_READ_ONLY;

	/* ③ Vertical Blanking（影响帧率） */
	imx219->vblank = v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops,
					 V4L2_CID_VBLANK, IMX219_VBLANK_MIN,
					 IMX219_FLL_MAX - mode->height, 1,
					 mode->fll_def - mode->height);

	/* ④ Horizontal Blanking */
	imx219->hblank = v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops,
					 V4L2_CID_HBLANK,
					 IMX219_LLP_MIN - mode->width,
					 IMX219_LLP_MAX - mode->width, 1,
					 IMX219_LLP_MIN - mode->width);

	/* ⑤ Exposure（曝光时间，以行为单位） */
	exposure_max = mode->fll_def - IMX219_EXPOSURE_OFFSET;
	exposure_def = (exposure_max < IMX219_EXPOSURE_DEFAULT) ?
			exposure_max : IMX219_EXPOSURE_DEFAULT;
	imx219->exposure = v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops,
					     V4L2_CID_EXPOSURE,
					     IMX219_EXPOSURE_MIN, exposure_max,
					     IMX219_EXPOSURE_STEP, exposure_def);

	/* ⑥ Analog Gain */
	v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops, V4L2_CID_ANALOGUE_GAIN,
			  IMX219_ANA_GAIN_MIN, IMX219_ANA_GAIN_MAX,
			  IMX219_ANA_GAIN_STEP, IMX219_ANA_GAIN_DEFAULT);

	/* ⑦ Digital Gain */
	v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops, V4L2_CID_DIGITAL_GAIN,
			  IMX219_DGTL_GAIN_MIN, IMX219_DGTL_GAIN_MAX,
			  IMX219_DGTL_GAIN_STEP, IMX219_DGTL_GAIN_DEFAULT);

	/* ⑧ Horizontal Flip */
	imx219->hflip = v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops,
					  V4L2_CID_HFLIP, 0, 1, 1, 0);
	if (imx219->hflip)
		imx219->hflip->flags |= V4L2_CTRL_FLAG_MODIFY_LAYOUT;

	/* ⑨ Vertical Flip */
	imx219->vflip = v4l2_ctrl_new_std(ctrl_hdlr, &imx219_ctrl_ops,
					  V4L2_CID_VFLIP, 0, 1, 1, 0);
	if (imx219->vflip)
		imx219->vflip->flags |= V4L2_CTRL_FLAG_MODIFY_LAYOUT;

	/* ⑩ Test Pattern */
	v4l2_ctrl_new_std_menu_items(ctrl_hdlr, &imx219_ctrl_ops,
				     V4L2_CID_TEST_PATTERN,
				     ARRAY_SIZE(imx219_test_pattern_menu) - 1,
				     0, 0, imx219_test_pattern_menu);

	/* ... */

	imx219->sd.ctrl_handler = ctrl_hdlr;
	return 0;
}
```

**源码走读要点**：

1. **第 8 行**：`v4l2_ctrl_handler_init(ctrl_hdlr, 12)` 预分配 12 个 control 槽位。Control handler 是 V4L2 控件的容器，统一管理 exposure、gain、blanking 等参数。
2. **第 12-16 行**：`V4L2_CID_PIXEL_RATE` 是只读 control，表示 sensor 的像素时钟频率。ISP 驱动通过 `v4l2_ctrl_g_ctrl_int64()` 读取此值计算 D-PHY 配置。
3. **第 19-25 行**：`V4L2_CID_LINK_FREQ` 是 MIPI 链路频率。2-lane 模式为 456MHz，4-lane 模式为 364MHz。
4. **第 28-31 行**：`V4L2_CID_VBLANK`（垂直消隐）决定帧率：
   ```
   FPS = pixel_clock / (line_length × frame_length)
   frame_length = height + vblank
   ```
5. **第 40-44 行**：`V4L2_CID_EXPOSURE` 以行为单位。最大曝光时间受 frame_length 限制（`exposure_max = fll - 4`）。
6. **第 53-54 行**：`V4L2_CTRL_FLAG_MODIFY_LAYOUT` 标记 hflip/vflip 会改变图像布局（Bayer 顺序翻转）。设置此标志后，V4L2 框架会在 flip 变化时重新协商格式。

### 2.3 Stream 控制：`imx219_enable_streams()` / `imx219_disable_streams()`

```c
static int imx219_enable_streams(struct v4l2_subdev *sd,
				 struct v4l2_subdev_state *state, u32 pad,
				 u64 streams_mask)
{
	struct imx219 *imx219 = to_imx219(sd);
	struct i2c_client *client = v4l2_get_subdevdata(&imx219->sd);
	int ret;

	/* ① 获取 runtime PM 引用 */
	ret = pm_runtime_resume_and_get(&client->dev);
	if (ret < 0)
		return ret;

	/* ② 写入通用初始化寄存器 */
	ret = cci_multi_reg_write(imx219->regmap, imx219_common_regs,
				  ARRAY_SIZE(imx219_common_regs), NULL);
	if (ret)
		goto err_rpm_put;

	/* ③ 配置 lane 模式（2 lane / 4 lane） */
	ret = imx219_configure_lanes(imx219);
	if (ret)
		goto err_rpm_put;

	/* ④ 应用格式和裁剪设置 */
	ret = imx219_set_framefmt(imx219, state);
	if (ret)
		goto err_rpm_put;

	/* ⑤ 应用用户设置的 controls */
	ret = __v4l2_ctrl_handler_setup(imx219->sd.ctrl_handler);
	if (ret)
		goto err_rpm_put;

	/* ⑥ 启动 streaming */
	ret = cci_write(imx219->regmap, IMX219_REG_MODE_SELECT,
			IMX219_MODE_STREAMING, NULL);
	if (ret)
		goto err_rpm_put;

	/* ⑦ streaming 期间禁止修改 flip */
	__v4l2_ctrl_grab(imx219->vflip, true);
	__v4l2_ctrl_grab(imx219->hflip, true);

	return 0;

err_rpm_put:
	pm_runtime_put_autosuspend(&client->dev);
	return ret;
}

static int imx219_disable_streams(struct v4l2_subdev *sd,
				  struct v4l2_subdev_state *state, u32 pad,
				  u64 streams_mask)
{
	struct imx219 *imx219 = to_imx219(sd);
	struct i2c_client *client = v4l2_get_subdevdata(&imx219->sd);
	int ret;

	/* 进入 standby */
	ret = cci_write(imx219->regmap, IMX219_REG_MODE_SELECT,
			IMX219_MODE_STANDBY, NULL);

	/* 解除 flip 锁定 */
	__v4l2_ctrl_grab(imx219->vflip, false);
	__v4l2_ctrl_grab(imx219->hflip, false);

	pm_runtime_put_autosuspend(&client->dev);
	return ret;
}
```

**源码走读要点**：

1. **第 10-12 行**：`cci_multi_reg_write()` 批量写入初始化寄存器。`imx219_common_regs` 数组包含 sensor 的基础配置（PLL、时钟分频、未公开寄存器）。
2. **第 15 行**：`imx219_configure_lanes()` 根据 `imx219->lanes` 选择 2-lane 或 4-lane 的 PLL 配置表。
3. **第 18 行**：`imx219_set_framefmt()` 写入分辨率、裁剪、binning、CSI 数据格式寄存器。
4. **第 21 行**：`__v4l2_ctrl_handler_setup()` 将所有 controls 的当前值写入 sensor 寄存器。这是 control 框架与硬件的同步点。
5. **第 24-26 行**：写 `0x0100` 寄存器为 `0x01` 启动 streaming。这是 sensor 的标准流控寄存器。
6. **第 29-30 行**：`__v4l2_ctrl_grab()` 锁定 flip control。streaming 期间修改 Bayer 顺序会导致图像色彩异常，因此必须禁止。

---

## 3. Media Controller 框架

### 3.1 核心数据结构

**文件定位**：`include/media/media-device.h`、`include/media/media-entity.h`

```c
/* media_device — 代表一个多媒体设备 */
struct media_device {
	struct device *dev;                    // 关联的 Linux 设备
	char model[32];                        // 设备模型名
	char bus_info[32];                     // 总线信息
	u32 hw_revision;
	u32 driver_version;

	struct list_head entities;             // 所有 entity 的链表
	struct list_head pads;                 // 所有 pad 的链表
	struct list_head links;                // 所有 link 的链表

	struct media_graph pm_count_walk;      // 电源管理遍历图

	/* 字符设备 /dev/mediaX */
	struct media_devnode devnode;
};

/* media_entity — 代表一个硬件/软件模块 */
struct media_entity {
	struct list_head list;                 // 加入 media_device 链表
	struct media_device *graph_obj.mdev;   // 所属 media_device

	u32 id;                                // 唯一 ID
	char name[MEDIA_ENTITY_MAX_LEN];       // 实体名
	u32 function;                          // 功能码（如 MEDIA_ENT_F_CAM_SENSOR）
	u32 flags;

	struct media_pad *pads;                // pad 数组
	unsigned int num_pads;                 // pad 数量

	struct list_head links;                // 关联的 link 链表
	u16 num_links;                         // link 数量
	u16 num_backlinks;                     // 反向 link 数量

	/* 迭代/遍历辅助 */
	struct media_pipeline *pipe;
};

/* media_pad — 输入/输出端口 */
struct media_pad {
	struct media_entity *entity;           // 所属 entity
	u16 index;                             // pad 索引
	unsigned long flags;                   // MEDIA_PAD_FL_SINK / SOURCE
};

/* media_link — 连接两个 pad */
struct media_link {
	struct list_head list;                 // 加入 entity 链表
	struct list_head reverse;              // 反向链表

	struct media_pad *source;              // 源 pad（输出）
	struct media_pad *sink;                //  sink pad（输入）

	u32 flags;                             // MEDIA_LNK_FL_ENABLED / IMMUTABLE
};
```

**关键概念**：
- **Entity**：代表一个功能模块，如 sensor、CSI-2 RX、ISP、resizer、video node。
- **Pad**：entity 的端口。`MEDIA_PAD_FL_SINK` 表示输入，`MEDIA_PAD_FL_SOURCE` 表示输出。
- **Link**：连接 source pad 和 sink pad。`MEDIA_LNK_FL_ENABLED` 表示链路已使能（数据可通过）。
- **Pipeline**：从 source entity 到 sink entity 的 enabled link 路径。`media_pipeline_start()` 会遍历整条 pipeline，确保格式一致、电源就绪。

### 3.2 Pipeline 建立：`media_create_pad_link()`

**文件定位**：`drivers/media/v4l2-core/v4l2-mc.c`（辅助函数）

```c
/* CIF 驱动中建立 sensor → interface 的 link */
static int rkcif_notifier_bound(struct v4l2_async_notifier *notifier,
				struct v4l2_subdev *sd,
				struct v4l2_async_connection *asd)
{
	struct rkcif_device *rkcif =
		container_of(notifier, struct rkcif_device, notifier);
	struct rkcif_remote *remote =
		container_of(asd, struct rkcif_remote, async_conn);
	struct media_pad *sink_pad =
		&remote->interface->pads[RKCIF_IF_PAD_SINK];
	int ret;

	/* 创建从 sensor source pad 到 CIF interface sink pad 的 link */
	ret = v4l2_create_fwnode_links_to_pad(sd, sink_pad,
					      MEDIA_LNK_FL_ENABLED);
	if (ret) {
		dev_err(rkcif->dev, "failed to link source pad of %s\n",
			sd->name);
		return ret;
	}

	remote->sd = sd;
	return 0;
}
```

**源码走读要点**：

1. **第 12-14 行**：`v4l2_create_fwnode_links_to_pad()` 是 V4L2 框架提供的辅助函数。它根据设备树的 `remote-endpoint` 关系，自动创建 sensor 的 source pad 到目标 sink pad 的 link。
2. **第 13 行**：`MEDIA_LNK_FL_ENABLED` 表示链路默认使能。对于只有一个 sensor 的系统，链路直接使能；对于多 sensor 系统，可能需要用户空间通过 `media-ctl` 动态切换。

### 3.3 ISP Pipeline 建立：`rkisp1_subdev_notifier_bound()`

```c
static int rkisp1_subdev_notifier_bound(struct v4l2_async_notifier *notifier,
					struct v4l2_subdev *sd,
					struct v4l2_async_connection *asc)
{
	struct rkisp1_device *rkisp1 =
		container_of(notifier, struct rkisp1_device, notifier);
	struct rkisp1_sensor_async *s_asd =
		container_of(asc, struct rkisp1_sensor_async, asd);
	int source_pad;
	int ret;

	s_asd->sd = sd;

	/* ① 找到 sensor 的 source pad */
	source_pad = media_entity_get_fwnode_pad(&sd->entity, s_asd->source_ep,
						 MEDIA_PAD_FL_SOURCE);
	if (source_pad < 0) {
		dev_err(rkisp1->dev, "failed to find source pad for %s\n",
			sd->name);
		return source_pad;
	}

	/* ② Port 0 是 MIPI CSI-2，通过 CSI 子模块连接 */
	if (s_asd->port == 0)
		return rkisp1_csi_link_sensor(rkisp1, sd, s_asd, source_pad);

	/* ③ Port 1 是并行接口，直接连到 ISP */
	ret = media_create_pad_link(&sd->entity, source_pad,
				    &rkisp1->isp.sd.entity,
				    RKISP1_ISP_PAD_SINK_VIDEO,
				    !s_asd->index ? MEDIA_LNK_FL_ENABLED : 0);
	if (ret) {
		dev_err(rkisp1->dev, "failed to link source pad of %s\n",
			sd->name);
		return ret;
	}

	return 0;
}
```

**源码走读要点**：

1. **第 10-14 行**：`media_entity_get_fwnode_pad()` 根据 fwnode（设备树 endpoint）找到对应的 source pad。这是处理多 pad sensor（如同时输出 RGB 和 IR）的通用方法。
2. **第 17 行**：Port 0 是 MIPI CSI-2 接口，数据先经过 `rkisp1-csi.c` 的 CSI 接收器，再进入 ISP。因此链路为：sensor → CSI RX → ISP。
3. **第 20-23 行**：Port 1 是并行/BT656 接口，数据直接进入 ISP，不经过 CSI RX。
4. **第 22 行**：`!s_asd->index ? MEDIA_LNK_FL_ENABLED : 0` — 只有第一个 sensor 默认使能链路。多 camera 系统需要通过 `media-ctl` 切换 active link。

### 3.4 格式协商：`v4l2_subdev_call(sd, pad, set_fmt, &fmt)`

```c
/* ISP 驱动中配置 CSI 的格式 */
static int rkisp1_csi_set_fmt(struct v4l2_subdev *sd,
			      struct v4l2_subdev_state *state,
			      struct v4l2_subdev_format *format)
{
	struct rkisp1_csi *csi = to_rkisp1_csi(sd);
	struct v4l2_mbus_framefmt *sink_fmt, *src_fmt;

	/* sink pad 格式由 sensor 决定 */
	if (format->pad == RKISP1_CSI_PAD_SINK) {
		/* 验证并保存 sink 格式 */
		sink_fmt = v4l2_subdev_state_get_format(state, format->pad);
		*sink_fmt = format->format;

		/* 传播到 source pad */
		src_fmt = v4l2_subdev_state_get_format(state, RKISP1_CSI_PAD_SRC);
		*src_fmt = *sink_fmt;
	} else {
		/* source pad 格式必须匹配 sink */
		sink_fmt = v4l2_subdev_state_get_format(state, RKISP1_CSI_PAD_SINK);
		format->format = *sink_fmt;
	}

	return 0;
}
```

**格式协商调用链**：
```
用户空间 ioctl(VIDIOC_S_FMT)
  → vb2_ioctl_s_fmt()                [videobuf2-v4l2.c]
    → v4l2_subdev_call(sd, pad, set_fmt, &fmt)  // 从 video node 向 sensor 传播
      → rkisp1_capture_set_fmt()     [rkisp1-capture.c]  // 配置 capture 格式
        → v4l2_subdev_call(&resizer->sd, pad, set_fmt, &fmt)  // 传播到 resizer
          → v4l2_subdev_call(&isp->sd, pad, set_fmt, &fmt)    // 传播到 ISP
            → v4l2_subdev_call(&csi->sd, pad, set_fmt, &fmt)  // 传播到 CSI
              → v4l2_subdev_call(&sensor->sd, pad, set_fmt, &fmt)  // 传播到 sensor
                → imx219_set_pad_format()  [imx219.c]
                  → 验证并调整格式 → 写入 sensor 寄存器
```

**关键机制**：格式从用户空间的 video node 向下游传播，经过 resizer → ISP → CSI → sensor。每个子设备可以：
- **验证**：拒绝不支持的格式（返回 `-EINVAL`）
- **调整**：将请求格式修改为最接近的支持格式（如分辨率对齐、Bayer 顺序调整）
- **传播**：将最终确定的格式继续向下游传递

### 3.5 拓扑查询：`media-ctl` 工具

```bash
# 查看 media 设备列表
$ ls /dev/media*
/dev/media0  /dev/media1

# 打印完整拓扑
$ media-ctl -d /dev/media0 --print-topology

# 典型输出（RKISP1）：
Media controller API version 6.8.0
Media device information
------------------------
driver          rkisp1
model           rkisp1
serial          
bus info        platform:rkisp1
hw revision     0x0
driver version  6.8.0
Device topology
- entity 1: rkisp1_isp (2 pads, 4 links)
            type V4L2 subdev subtype Unknown
            device node name /dev/v4l-subdev0
	pad0: Sink
		[fmt:SRGGB10_1X10/3280x2464 field:none]
		<- "imx219 8-0010":0 [ENABLED,IMMUTABLE]
	pad1: Sink
		<- "rkisp1_params":0 [ENABLED,IMMUTABLE]
	pad2: Source
		[fmt:YUYV8_2X8/3280x2464 field:none]
		-> "rkisp1_resizer_mainpath":0 [ENABLED]
		-> "rkisp1_resizer_selfpath":0 []
	pad3: Source
		-> "rkisp1_stats":0 [ENABLED,IMMUTABLE]

- entity 2: imx219 8-0010 (1 pad, 1 link)
            type V4L2 subdev subtype Sensor
            device node name /dev/v4l-subdev1
	pad0: Source
		[fmt:SRGGB10_1X10/3280x2464 field:none]
		-> "rkisp1_isp":0 [ENABLED,IMMUTABLE]

- entity 3: rkisp1_csi (2 pads, 2 links)
            type V4L2 subdev subtype Unknown
            device node name /dev/v4l-subdev2
	pad0: Sink
		<- "imx219 8-0010":0 [ENABLED]
	pad1: Source
		-> "rkisp1_isp":0 [ENABLED]

- entity 4: rkisp1_resizer_mainpath (2 pads, 2 links)
            type V4L2 subdev subtype Unknown
            device node name /dev/v4l-subdev3
	pad0: Sink
		<- "rkisp1_isp":2 [ENABLED]
	pad1: Source
		-> "rkisp1_mainpath":0 [ENABLED]

- entity 5: rkisp1_mainpath (1 pad, 1 link)
            type Node subtype V4L Video
            device node name /dev/video0
	pad0: Sink
		<- "rkisp1_resizer_mainpath":1 [ENABLED]

# 设置格式（从 sensor 到 video node 全链路）
$ media-ctl -d /dev/media0 --set-v4l2 '"imx219 8-0010":0[fmt:SRGGB10_1X10/1920x1080]'

# 查看 entity 格式
$ media-ctl -d /dev/media0 --get-v4l2 '"rkisp1_isp":0'
```

**关键命令解析**：
- `-p` / `--print-topology`：打印 entity/pad/link 拓扑，是调试 Camera pipeline 的首选工具。
- `--set-v4l2`：设置某个 pad 的格式，框架会自动向上下游传播。
- `[ENABLED]`：link 已使能，数据可以通过。
- `[IMMUTABLE]`：link 不可修改，通常用于内部固定连接（如 ISP → stats）。

---

## 4. 设备树绑定

### 4.1 CIF 设备树：`rockchip,rk3568-vicap.yaml`

**文件定位**：`Documentation/devicetree/bindings/media/rockchip,rk3568-vicap.yaml`

```yaml
# 关键属性解析
vicap: video-capture@fdfe0000 {
    compatible = "rockchip,rk3568-vicap";    # 驱动匹配字符串
    reg = <0x0 0xfdfe0000 0x0 0x200>;       # CIF 寄存器基地址 + 大小
    interrupts = <GIC_SPI 146 IRQ_TYPE_LEVEL_HIGH>;  # 中断号
    
    clocks = <&cru ACLK_VICAP>,             # AXI 时钟
             <&cru HCLK_VICAP>,             # AHB 时钟
             <&cru DCLK_VICAP>,             # 像素时钟
             <&cru ICLK_VICAP_G>;           # 接口时钟
    clock-names = "aclk", "hclk", "dclk", "iclk";
    
    iommus = <&vicap_mmu>;                   # IOMMU，用于 DMA 地址转换
    power-domains = <&power RK3568_PD_VI>;   # 电源域
    resets = <&cru SRST_A_VICAP>,            # 复位信号
             <&cru SRST_H_VICAP>,
             <&cru SRST_D_VICAP>,
             <&cru SRST_P_VICAP>,
             <&cru SRST_I_VICAP>;
    reset-names = "arst", "hrst", "drst", "prst", "irst";
    
    rockchip,grf = <&grf>;                   # GRF 寄存器（用于视频输入控制）

    ports {
        #address-cells = <1>;
        #size-cells = <0>;

        port@0 {                             # DVP 并行接口
            reg = <0>;
            vicap_dvp_input: endpoint {
                bus-type = <MEDIA_BUS_TYPE_BT656>;
                bus-width = <16>;
                remote-endpoint = <&it6801_output>;
            };
        };

        port@1 {                             # MIPI CSI-2 接口
            reg = <1>;
            vicap_mipi_input: endpoint {
                remote-endpoint = <&csi_output>;
            };
        };
    };
};
```

### 4.2 ISP 设备树：`rockchip-isp1.yaml`

```yaml
isp0: isp0@ff910000 {
    compatible = "rockchip,rk3399-cif-isp";   # RK3588 使用兼容的 rk3399 驱动
    reg = <0x0 0xff910000 0x0 0x4000>;       # ISP 寄存器基地址
    interrupts = <GIC_SPI 43 IRQ_TYPE_LEVEL_HIGH 0>;
    
    clocks = <&cru SCLK_ISP0>,               # ISP 处理时钟
             <&cru ACLK_ISP0_WRAPPER>,      # AXI 包装时钟
             <&cru HCLK_ISP0_WRAPPER>;       # AHB 包装时钟
    clock-names = "isp", "aclk", "hclk";
    
    iommus = <&isp0_mmu>;                     # IOMMU
    phys = <&dphy>;                           # MIPI D-PHY 引用
    phy-names = "dphy";
    power-domains = <&power RK3399_PD_ISP0>;  # 电源域

    ports {
        #address-cells = <1>;
        #size-cells = <0>;

        port@0 {                              # MIPI CSI-2 端口
            reg = <0>;
            #address-cells = <1>;
            #size-cells = <0>;

            mipi_in_wcam: endpoint@0 {
                reg = <0>;
                remote-endpoint = <&wcam_out>;
                data-lanes = <1 2>;           # 使用 lane 1 和 2
            };

            mipi_in_ucam: endpoint@1 {
                reg = <1>;
                remote-endpoint = <&ucam_out>;
                data-lanes = <1>;              # 使用 1 条 lane
            };
        };
    };
};
```

### 4.3 Sensor 设备树（IMX219）

```
&i2c7 {
    wcam: camera@36 {
        compatible = "sony,imx219";
        reg = <0x36>;                          # I2C 地址
        clocks = <&cru SCLK_TESTCLKOUT1>;      # 外部时钟（24MHz）

        port {
            wcam_out: endpoint {
                remote-endpoint = <&mipi_in_wcam>;
                data-lanes = <1 2>;           # 2 lane MIPI
                clock-lanes = <0>;             # lane 0 是时钟
                link-frequencies = /bits/ 64 <456000000>;
            };
        };
    };
};
```

**关键属性解析**：
- `data-lanes = <1 2>`：使用 MIPI 数据 lane 1 和 2（lane 0 是时钟 lane）。
- `link-frequencies`：MIPI 链路频率，单位 Hz。2-lane IMX219 为 456MHz。
- `remote-endpoint`：指向 CIF/ISP 的 endpoint，建立设备树级别的连接关系。驱动解析此属性创建 Media Controller link。

---

## 5. 面试高频问题与源码级答案

### Q1：CIF 驱动的 probe 流程是什么？Media Controller 何时注册？

**答**：

```
rkcif_probe()
  → 分配 rkcif_device
  → ioremap 寄存器、request_irq、clk_bulk_get、reset_control_get
  → media_device_init()        // 初始化 media_dev
  → v4l2_device_register()     // v4l2_dev.mdev = &media_dev
  → media_device_register()    // 创建 /dev/mediaX
  → v4l2_async_nf_init()       // 初始化 async notifier
  → rkcif_register()           // 注册 DVP/MIPI 接口 entity
  → v4l2_async_nf_register()   // 启动 sensor 监听
```

Media Controller 在 `media_device_register()` 时创建 `/dev/mediaX`，但此时 pipeline 尚未建立（sensor 还未 probe）。完整的拓扑在 async notifier 的 `bound` 回调中建立。

### Q2：MIPI 中断处理中为什么要屏蔽 DPHY errctrl？

**答**：

```c
// rkisp1-csi.c: rkisp1_csi_isr()
if (status & RKISP1_CIF_MIPI_ERR_CTRL(0x0f)) {
    val = rkisp1_read(rkisp1, RKISP1_CIF_MIPI_IMSC);
    rkisp1_write(rkisp1, RKISP1_CIF_MIPI_IMSC,
                 val & ~RKISP1_CIF_MIPI_ERR_CTRL(0x0f));
    rkisp1->csi.is_dphy_errctrl_disabled = true;
}
```

DPHY errctrl 信号在检测到 line state 错误后会**持续 assert**，直到下一次 line state 变化。如果不屏蔽，CPU 会陷入中断风暴（中断处理完后立即再次触发）。因此在首次触发时屏蔽该中断，在**帧结束中断**时（line state 必然变化）重新使能。

### Q3：Sensor 驱动如何与 CIF/ISP 驱动建立连接？

**答**：通过 **V4L2 Async 框架** + **Media Controller**：

1. CIF/ISP 驱动 `probe()` 时注册 `v4l2_async_notifier`，解析设备树 `ports` 节点发现 remote endpoint。
2. Sensor 驱动 `probe()` 时调用 `v4l2_async_register_subdev_sensor()`，向 async 框架注册自己。
3. Async 框架匹配到对应的 notifier，调用 `notifier->ops->bound()`。
4. `bound()` 回调中调用 `media_create_pad_link()` 或 `v4l2_create_fwnode_links_to_pad()` 建立 entity 间的 link。
5. `complete()` 回调中调用 `v4l2_device_register_subdev_nodes()` 注册 `/dev/v4l-subdevX` 节点。

### Q4：Ping-Pong Buffer 机制是什么？为什么需要 dummy buffer？

**答**：

```c
// rkcif-stream.c: rkcif_stream_pingpong()
void rkcif_stream_pingpong(struct rkcif_stream *stream)
{
    // ① 完成当前帧
    buffer = stream->buffers[stream->frame_phase];
    if (!buffer->is_dummy)
        rkcif_stream_complete_buffer(stream, buffer);

    // ② 取下一个 buffer，若为空则用 dummy
    buffer = rkcif_stream_pop_buffer(stream);
    if (buffer) {
        stream->buffers[frame_phase] = buffer;
    } else {
        stream->buffers[frame_phase] = &stream->dummy.buffer;
        stream->buffers[frame_phase]->is_dummy = true;
    }

    // ③ 写入硬件 DMA 地址
    stream->queue_buffer(stream, frame_phase);

    // ④ 切换 phase
    stream->frame_phase = 1 - stream->frame_phase;
}
```

Ping-pong 是双缓冲机制：硬件写 buffer[0] 时软件读 buffer[1]，帧结束后交换。Dummy buffer 是**安全兜底**：当用户空间 `dqbuf` 慢于硬件采集速度时，驱动队列可能为空。此时若不给硬件一个有效 DMA 地址，会导致 CIF 越界写入或 MIPI 错误中断。Dummy buffer 预分配了一块 DMA 内存，用于承接"无人认领"的帧。

### Q5：Stream On 的时序为什么必须是 pipeline → sensor → CIF？Stream Off 为什么相反？

**答**：

**Stream On 时序**（`rkcif_stream_start_streaming`）：
1. `video_device_pipeline_start()` — 协商格式、上电所有 entity
2. `pm_runtime_resume_and_get()` — CIF 时钟/电源使能
3. `rkcif_stream_init_buffers()` — DMA buffer 就绪
4. `stream->start_streaming()` — CIF MIPI 接收器使能
5. `v4l2_subdev_enable_streams()` — **最后启动 sensor**

Sensor 必须最后启动，因为一旦 sensor 输出数据，CIF 必须已经准备好接收（MIPI 配置完成、DMA buffer 就绪）。否则 MIPI 会报同步错误或 FIFO 溢出。

**Stream Off 时序**（`rkcif_stream_stop_streaming`）：
1. `v4l2_subdev_disable_streams()` — **先停 sensor**
2. `stream->stop_streaming()` — 停 CIF
3. `pm_runtime_put()` — CIF 下电
4. `video_device_pipeline_stop()` — 停止 pipeline

Sensor 必须先停，否则 CIF 停止后 sensor 继续输出会导致 MIPI 错误中断（帧同步丢失、FIFO 溢出）。

### Q6：IMX219 的 `vblank`/`hblank` control 如何影响帧率？

**答**：

```
帧率 = pixel_clock / (line_length × frame_length)
line_length = width + hblank
frame_length = height + vblank
```

- `V4L2_CID_VBLANK` 控制垂直消隐行数。增大 vblank 会降低帧率，但增加曝光时间上限。
- `V4L2_CID_HBLANK` 控制水平消隐像素数。通常由 sensor 的最小 line length 决定，用户空间一般不改。
- IMX219 的 `IMX219_FLL_MAX = 0xffff`，因此 vblank 最大为 `65535 - height`。

---

## 6. 调试技巧与工具链

### 6.1 内核调试

```bash
# 查看 CIF/ISP 驱动加载状态
$ dmesg | grep -E "rkcif|rkisp1|imx219"

# 查看 media 拓扑
$ media-ctl -d /dev/media0 --print-topology

# 查看 v4l2 设备信息
$ v4l2-ctl -d /dev/video0 --all

# 查看 subdev 格式
$ v4l2-ctl -d /dev/v4l-subdev0 --get-fmt-video

# 抓帧测试
$ v4l2-ctl -d /dev/video0 --set-fmt-video=width=1920,height=1080,pixelformat=NV12 \
           --stream-mmap --stream-count=10 --stream-to=/tmp/frame.raw

# 查看中断统计
$ cat /proc/interrupts | grep cif
$ cat /proc/interrupts | grep isp
```

### 6.2 寄存器调试

```bash
# 通过 debugfs 查看 CIF 寄存器（若驱动支持）
$ cat /sys/kernel/debug/rkcif/regs

# 通过 devmem 直接读寄存器（调试用，生产环境禁用）
$ devmem 0xfdfe0000 32    # CIF 基地址
$ devmem 0xfdfe0004 32    # MIPI 控制寄存器
```

### 6.3 常见问题排查

| 现象 | 可能原因 | 排查方向 |
|------|---------|---------|
| `/dev/video0` 不存在 | sensor 未绑定 | `dmesg` 查看 async notifier 状态；检查设备树 `remote-endpoint` |
| `VIDIOC_STREAMON` 返回 `-EPIPE` | Pipeline 格式不一致 | `media-ctl -p` 检查各 pad 格式是否匹配 |
| 帧率为 0，无中断 | Sensor 未输出 | 检查 sensor xclk、电源、复位；I2C 读取 `MODE_SELECT` 寄存器 |
| MIPI FIFO 溢出 | DDR 带宽不足 | 检查 `cat /proc/interrupts`；降低分辨率或提高 DDR 频率 |
| 图像色彩异常 | Bayer 顺序错误 | 检查 `V4L2_CID_HFLIP/VFLIP`；确认 `MEDIA_BUS_FMT_*` 匹配 |
| 帧率低于预期 | Vblank 过大 | `v4l2-ctl --get-ctrl=vblank`；减小 vblank 提高帧率 |

---

## 7. 总结

本部分从源码级解析了 RK3588 Camera 驱动的核心机制：

1. **CIF 驱动**（`rkcif-dev.c`）：probe → media_device → v4l2_device → async notifier → 等待 sensor 绑定
2. **MIPI 接收**（`rkcif-capture-mipi.c` / `rkisp1-csi.c`）：D-PHY 配置 → 中断处理 → ping-pong buffer → `vb2_buffer_done()`
3. **Stream 时序**：On = pipeline → CIF → sensor；Off = sensor → CIF → pipeline
4. **Sensor 驱动**（`imx219.c`）：I2C probe → Chip ID → v4l2_subdev → controls → async register
5. **Media Controller**：entity/pad/link 拓扑 → `media_create_pad_link()` → `media-ctl -p` 查询

**面试核心考点**：
- CIF/ISP probe 的注册顺序和错误处理路径
- Ping-pong buffer 的交换逻辑和 dummy buffer 的作用
- MIPI 中断处理的 errctrl 屏蔽机制
- Stream on/off 的时序要求（为什么 sensor 最后启动、最先停止）
- Media Controller 的 entity/pad/link 模型和 pipeline 建立流程
- Sensor controls（vblank/hblank/exposure/gain）与帧率的关系

---

> **下章预告**：Part 3 将覆盖 Camera 调试实战（`v4l2-ctl`、`media-ctl`、GStreamer pipeline、常见问题排查）以及 RK3588 特有的 ISP 调参（AWB/AE 标定、3DNR 配置）。

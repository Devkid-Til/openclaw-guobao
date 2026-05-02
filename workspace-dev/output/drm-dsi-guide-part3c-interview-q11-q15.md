# Linux 嵌入式 DRM + MIPI DSI 面试指南 — Part 3c：面试题库（Q11~Q15）

> 🔮 元一 · 技术面 — 源码级面试指南，覆盖 MIPI DSI 协议、DW Host Controller、Panel 驱动与带宽计算。
> 本文件为 `drm-dsi-guide-plan.md` 中 Part 3c 的交付物，承接 Part 3a（Q1~Q5）与 Part 3b（Q6~Q10）。

---

## Q11. MIPI DSI 与 MIPI CSI-2 的区别是什么？

**面试官**：MIPI 联盟有两套常用的显示/采集协议——DSI 和 CSI-2。你在项目中用过 DSI，那你说说它们的核心差异？协议层、物理层、应用场景分别有什么不同？

**满分回答**：

MIPI DSI（Display Serial Interface）和 MIPI CSI-2（Camera Serial Interface 2）虽然同属 MIPI 联盟，且都基于 D-PHY 物理层，但设计目标完全不同。我从协议层、物理层、应用场景三个维度对比。

**一、协议层差异**

DSI 的核心协议是 **DCS（Display Command Set）**，定义在 MIPI 联盟规范中，对应 Linux 内核中的 `MIPI_DCS_` 系列宏（`include/video/mipi_display.h`）：

```c
#define MIPI_DCS_NOP                        0x00
#define MIPI_DCS_SOFT_RESET                 0x01
#define MIPI_DCS_GET_COMPRESSION_MODE       0x03
#define MIPI_DCS_GET_DISPLAY_ID             0x04
#define MIPI_DCS_GET_RED_CHANNEL            0x06
#define MIPI_DCS_GET_GREEN_CHANNEL          0x07
#define MIPI_DCS_GET_BLUE_CHANNEL           0x08
#define MIPI_DCS_GET_DISPLAY_STATUS         0x09
#define MIPI_DCS_GET_POWER_MODE             0x0a
#define MIPI_DCS_GET_ADDRESS_MODE           0x0b
#define MIPI_DCS_GET_PIXEL_FORMAT           0x0c
#define MIPI_DCS_GET_DISPLAY_MODE           0x0d
#define MIPI_DCS_GET_SIGNAL_MODE            0x0e
#define MIPI_DCS_ENTER_SLEEP_MODE           0x10
#define MIPI_DCS_EXIT_SLEEP_MODE            0x11
#define MIPI_DCS_ENTER_PARTIAL_MODE         0x12
#define MIPI_DCS_ENTER_NORMAL_MODE          0x13
#define MIPI_DCS_GET_DIAGNOSTIC_RESULT      0x0f
#define MIPI_DCS_SET_SCROLL_START           0x37
#define MIPI_DCS_EXIT_IDLE_MODE             0x38
#define MIPI_DCS_ENTER_IDLE_MODE            0x39
#define MIPI_DCS_SET_PIXEL_FORMAT           0x3a
#define MIPI_DCS_WRITE_MEMORY_START         0x2c
#define MIPI_DCS_WRITE_MEMORY_CONTINUE      0x3c
#define MIPI_DCS_SET_TEAR_ON                0x35
#define MIPI_DCS_SET_TEAR_OFF               0x34
#define MIPI_DCS_SET_ADDRESS_MODE           0x36
#define MIPI_DCS_SET_COLUMN_ADDRESS         0x2a
#define MIPI_DCS_SET_PAGE_ADDRESS           0x2b
#define MIPI_DCS_WRITE_DISPLAY_BRIGHTNESS   0x51
#define MIPI_DCS_GET_DISPLAY_BRIGHTNESS     0x52
#define MIPI_DCS_WRITE_CONTROL_DISPLAY      0x53
#define MIPI_DCS_WRITE_POWER_SAVE           0x55
#define MIPI_DCS_SET_CABC_MIN_BRIGHTNESS    0x5e
#define MIPI_DCS_GET_CABC_MIN_BRIGHTNESS    0x5f
```

DCS 命令分为两类：
- **命令模式（Command Mode）**：通过短包发送 DCS 命令（如 `0x01` Soft Reset），panel 内部有 GRAM（Graphic RAM），CPU 通过 DSI 总线写 GRAM，panel 自刷新显示。
- **视频模式（Video Mode）**：panel 无 GRAM，Host 持续以 HS 流发送视频数据，类似 HDMI 的实时扫描。

CSI-2 没有 DCS 概念，它的协议核心是 **短包（Short Packet）** 和 **长包（Long Packet）**，定义在 `drivers/media/v4l2-core/v4l2-fwnode.c` 相关解析中。CSI-2 短包用于同步（Frame Start / Frame End / Line Start / Line End），长包用于传输图像 payload。每个长包包含 Data ID + Word Count + ECC + Payload + CRC。

**二、物理层差异**

两者都基于 MIPI D-PHY，但 DSI 有专用的 **Clock Lane**：

- **DSI**：1 个 Clock Lane + 1/2/4 个 Data Lane。Clock Lane 由 Host 驱动，持续提供 DDR 时钟，Data Lane 在 HS 模式下传输数据，LP 模式下传输控制命令。
- **CSI-2**：同样 1 个 Clock Lane + 1/2/4 个 Data Lane，但 CSI-2 的 Clock Lane 方向固定（由 sensor 驱动），DSI 的 Clock Lane 方向也是固定的（由 Host 驱动）。

关键区别：DSI 支持 **LP（Low Power）模式**，在 LP 模式下 Clock Lane 可以停止，Data Lane 以单端信号传输低速命令（如初始化序列）。CSI-2 也有 LP 模式，但主要用于配置 sensor 寄存器，且 CSI-2 的 LP 传输不是协议核心。

**三、应用场景**

- **DSI**：用于显示输出，连接 LCD/OLED panel。Host（SoC）→ DSI → Panel。
- **CSI-2**：用于摄像头输入，连接 CMOS sensor。Sensor → CSI-2 → Host（SoC）。

**四、时序对比**

DSI 视频模式的时序参数（定义在 `struct drm_display_mode`，`include/drm/drm_modes.h`）：

```c
struct drm_display_mode {
    int clock;          /* pixel clock in kHz */
    int hdisplay;       /* HACT：有效像素 */
    int hsync_start;    /* HSA 开始 */
    int hsync_end;      /* HSA 结束 */
    int htotal;         /* HSA + HBP + HACT + HFP */
    int vdisplay;       /* VACT */
    int vsync_start;    /* VSA 开始 */
    int vsync_end;      /* VSA 结束 */
    int vtotal;         /* VSA + VBP + VACT + VFP */
    ...
};
```

DSI 的 HSA（Horizontal Sync Active）、HBP（Horizontal Back Porch）、HACT（Horizontal Active）、HFP（Horizontal Front Porch）对应视频扫描的消隐期。

CSI-2 的时序同步通过短包实现：
- `Frame Start`（Data ID = 0x00）
- `Frame End`（Data ID = 0x01）
- `Line Start`（Data ID = 0x02）
- `Line End`（Data ID = 0x03）

CSI-2 没有 HSA/HBP/HFP 概念，sensor 按行输出数据，Host 通过 Frame Start/End 短包识别帧边界。

---

**追问 1**：DSI 的 Command Mode 和 Video Mode，什么场景下选 Command Mode？

**追问回答**：

Command Mode 适合**静态画面或低刷新率**场景，比如智能手表、电子书阅读器。因为 panel 内部有 GRAM，Host 只需要在画面变化时写 GRAM，平时可以关闭 DSI 总线进入 LP 模式，功耗极低。

Video Mode 适合**动态视频或高刷新率**场景，比如手机、平板。panel 无 GRAM，Host 必须持续以 60fps 发送视频流，功耗较高，但延迟低、无 GRAM 成本。

RK3588 的 DSI Host 控制器（DW MIPI DSI）主要支持 Video Mode，因为大多数嵌入式 panel 是 Video Mode 的。

---

**追问 2**：CSI-2 的短包和 DSI 的短包格式一样吗？

**追问回答**：

物理层格式一样，都是 D-PHY 的短包格式：1 byte Data ID + 2 byte Word Count/Command + 1 byte ECC。但语义完全不同：

- **DSI 短包**：Data ID 的 bit[5:0] 是 Data Type，如 `0x05` 表示 DCS 短写（无参数），`0x15` 表示 DCS 短写（1 个参数）。
- **CSI-2 短包**：Data ID 的 bit[5:0] 是 Data Type，如 `0x00` Frame Start，`0x01` Frame End，`0x02` Line Start。

DSI 短包的 payload 是 DCS 命令和参数，CSI-2 短包的 payload 是帧/行计数器。

---

**追问 3**：一个 SoC 同时接 DSI panel 和 CSI-2 sensor，D-PHY 的 lane 资源怎么分配？

**追问回答**：

RK3588 的 DSI 和 CSI-2 使用独立的 D-PHY 控制器，物理上分开：
- **DSI0/DSI1**：各 4 lane，连接 MIPI DSI panel。
- **CSI-2**：通常 2 组 D-PHY（如 MIPI_CSI0 / MIPI_CSI1），各 4 lane，连接 camera sensor。

lane 资源不共享，但**时钟域**可能共享 PLL。设备树中需要分别配置 `&dsi` 和 `&csi2` 节点，确保时钟和 reset 资源不冲突。

---

## Q12. DW MIPI DSI Host Controller 的工作原理是什么？

**面试官**：RK3588 上用的是 Synopsys DesignWare（DW）的 MIPI DSI Host IP。你说说 DW MIPI DSI Host 的初始化流程？视频模式有几种？怎么选择？

**满分回答**：

DW MIPI DSI Host Controller 是业界最常用的 DSI Host IP，RK3588、STM32MP1、i.MX8 等 SoC 都在用。Linux 内核中对应的驱动是 `drivers/gpu/drm/rockchip/dw-mipi-dsi-rockchip.c` 和通用的 `drivers/gpu/drm/bridge/synopsys/dw-mipi-dsi.c`。

**一、初始化流程：`dw_mipi_dsi_probe()`**

以 Rockchip 平台为例，`dw_mipi_dsi_rockchip_probe()` 的调用链（`drivers/gpu/drm/rockchip/dw-mipi-dsi-rockchip.c`）：

```c
static int dw_mipi_dsi_rockchip_probe(struct platform_device *pdev)
{
    struct device *dev = &pdev->dev;
    struct dw_mipi_dsi_rockchip *dsi;
    struct resource *res;
    int ret;

    dsi = devm_kzalloc(dev, sizeof(*dsi), GFP_KERNEL);
    if (!dsi)
        return -ENOMEM;

    dsi->dev = dev;
    dsi->base = devm_platform_ioremap_resource(pdev, 0);
    if (IS_ERR(dsi->base))
        return PTR_ERR(dsi->base);

    dsi->pclk = devm_clk_get(dev, "pclk");
    if (IS_ERR(dsi->pclk))
        return PTR_ERR(dsi->pclk);

    dsi->refclk = devm_clk_get(dev, "ref");
    if (IS_ERR(dsi->refclk))
        return PTR_ERR(dsi->refclk);

    dsi->grf = syscon_regmap_lookup_by_phandle(dev->of_node, "rockchip,grf");
    if (IS_ERR(dsi->grf))
        return PTR_ERR(dsi->grf);

    /* 解析设备树：lane 数、视频模式、时钟 */
    ret = dw_mipi_dsi_rockchip_dt_parse(dsi);
    if (ret)
        return ret;

    /* 注册为 DRM bridge */
    dsi->bridge.driver_private = dsi;
    dsi->bridge.funcs = &dw_mipi_dsi_rockchip_bridge_funcs;
    drm_bridge_add(&dsi->bridge);

    /* 注册 DSI Host */
    dsi->dsi_host.ops = &dw_mipi_dsi_host_ops;
    mipi_dsi_host_register(&dsi->dsi_host);

    return 0;
}
```

初始化步骤：
1. **IO 映射**：`devm_platform_ioremap_resource()` 映射 DSI Host 寄存器基地址。
2. **时钟获取**：`pclk`（APB 总线时钟）用于寄存器访问，`refclk`（参考时钟）用于生成 DSI 比特时钟。
3. **GRF 配置**：Rockchip 的 GRF（General Register Files）用于配置 DSI 引脚复用和物理层参数。
4. **设备树解析**：读取 `lanes`、`video-mode`、`clock-frequency` 等属性。
5. **注册 bridge**：DSI Host 作为 DRM bridge，连接 VOP（CRTC）和 Panel。
6. **注册 DSI Host**：`mipi_dsi_host_register()` 注册为 MIPI DSI 总线的 Host，panel 驱动通过 `mipi_dsi_device_register()` 挂接到该 Host。

**二、DSI 视频模式：Burst / Non-Burst / Non-Burst with sync events**

DW MIPI DSI 支持三种视频模式，定义在 `include/video/mipi_display.h`：

```c
#define MIPI_DSI_MODE_VIDEO             BIT(0)  /* Video mode */
#define MIPI_DSI_MODE_VIDEO_BURST       BIT(1)  /* Burst mode */
#define MIPI_DSI_MODE_VIDEO_SYNC_PULSE  BIT(2)  /* Non-Burst with sync pulses */
#define MIPI_DSI_MODE_VIDEO_AUTO_VERT   BIT(3)
#define MIPI_DSI_MODE_VIDEO_HSE         BIT(4)
#define MIPI_DSI_MODE_VIDEO_HFP         BIT(5)
#define MIPI_DSI_MODE_VIDEO_HBP         BIT(6)
#define MIPI_DSI_MODE_VIDEO_HSA         BIT(7)
#define MIPI_DSI_MODE_VSYNC_FLUSH       BIT(8)
#define MIPI_DSI_MODE_NO_EOT_PACKET     BIT(9)
#define MIPI_DSI_MODE_CLOCK_NON_CONTINUOUS BIT(10)
```

三种视频模式的区别：

| 模式 | 特点 | 适用场景 |
|------|------|----------|
| **Burst Mode** | 每行有效数据以最大带宽突发传输，然后进入 LP 模式 | 低功耗、panel 支持 GRAM |
| **Non-Burst with Sync Pulses** | 每行数据以恒定速率传输，HSA/HBP/HFP 以 sync pulse 包发送 | 大多数 panel 的默认模式 |
| **Non-Burst with Sync Events** | 类似 Sync Pulses，但 HSA/HBP/HFP 以 sync event 包发送（更短） | panel 支持 sync events |

**Burst Mode** 下，DSI Host 在一行内以最大比特率把 HACT 数据发完，然后切到 LP 模式等待下一行。这要求 panel 内部有 FIFO 或 GRAM 缓冲整行数据。

**Non-Burst with Sync Pulses** 下，DSI Host 以恒定速率传输，HSA、HBP、HFP 期间发送 sync pulse 包（Data Type = 0x1F/0x2F/0x3F），保持 HS 模式不退出。这是最兼容的模式，大多数 panel 都支持。

**Non-Burst with Sync Events** 下，HSA/HBP/HFP 期间发送 sync event 包（Data Type = 0x11/0x21/0x31），比 sync pulse 包更短，节省带宽。

**三、模式选择**

模式选择取决于 **panel datasheet**：
1. 查看 panel 的 DSI 参数表，确认支持哪些模式（通常标注 `Burst Mode` 或 `Non-Burst Mode`）。
2. 如果 panel 支持 Burst Mode 且追求低功耗，选 Burst。
3. 如果 panel 不支持 Burst，选 Non-Burst with Sync Pulses（最保守）。
4. 如果 panel 支持 Sync Events，可以选 Sync Events 节省带宽。

设备树中通过 `video-mode` 属性配置：

```dts
&dsi {
    status = "okay";
    video-mode = <MIPI_DSI_MODE_VIDEO_SYNC_PULSE>;  /* Non-Burst with sync pulses */
    lanes = <4>;
    ...
};
```

**四、`dw_mipi_dsi_dcs_write_buffer()` 命令发送流程**

Panel 初始化时，驱动通过 `mipi_dsi_dcs_write_buffer()` 发送 DCS 命令（`drivers/gpu/drm/drm_mipi_dsi.c`）：

```c
int mipi_dsi_dcs_write_buffer(struct mipi_dsi_device *dsi,
                              const void *data, size_t len)
{
    struct mipi_dsi_msg msg = {
        .channel = dsi->channel,
        .flags = 0,
        .type = len > 2 ? MIPI_DSI_DCS_LONG_WRITE : MIPI_DSI_DCS_SHORT_WRITE,
        .tx_buf = data,
        .tx_len = len,
    };

    return mipi_dsi_device_transfer(dsi, &msg);
}
```

调用链：
```
mipi_dsi_dcs_write_buffer()
  → mipi_dsi_device_transfer()
    → dsi->host->ops->transfer()  /* dw_mipi_dsi_host_transfer */
      → dw_mipi_dsi_write()
        → 写入 DSI Host 的 CMD 寄存器
          → 切到 LP 模式发送命令
            → 切回 HS 模式（视频模式）
```

DW DSI Host 的命令发送流程：
1. 检查当前模式：如果是 Video Mode，需要暂停视频流或利用 VBLANK 发送命令。
2. 配置 `DSI_CMD_MODE_CFG` 寄存器，设置命令类型（DCS 短写/长写）。
3. 把命令写入 `DSI_GEN_HDR`（短包）或 `DSI_GEN_PLD_DATA`（长包 payload）。
4. 触发发送，等待 `DSI_CMD_PKT_STATUS` 的 `gen_cmd_empty` 位。
5. 发送完成后，如果是 Video Mode，自动恢复视频流。

**五、DSI 寄存器配置：PHY_IF_CFG / VID_MODE_CFG / VID_PKT_SIZE**

DW MIPI DSI 的核心寄存器（定义在 `include/video/dw_mipi_dsi.h` 或驱动头文件中）：

```c
/* PHY Interface Configuration */
#define DSI_PHY_IF_CFG          0xa4
#define PHY_IF_CFG_N_LANES(n)   (((n) - 1) & 0x3)

/* Video Mode Configuration */
#define DSI_VID_MODE_CFG        0x38
#define VID_MODE_CFG_VID_MODE_TYPE_BURST        BIT(0)
#define VID_MODE_CFG_VID_MODE_TYPE_NON_BURST    BIT(1)
#define VID_MODE_CFG_VID_MODE_TYPE_SYNC_EVENTS  BIT(2)

/* Video Packet Size */
#define DSI_VID_PKT_SIZE        0x3c
#define VID_PKT_SIZE(n)         ((n) & 0x3fff)
```

配置示例（Burst Mode，4 lane，1080p）：
```c
/* PHY_IF_CFG: 配置 lane 数 */
dw_mipi_dsi_write(dsi, DSI_PHY_IF_CFG, PHY_IF_CFG_N_LANES(4));

/* VID_MODE_CFG: 配置视频模式 */
dw_mipi_dsi_write(dsi, DSI_VID_MODE_CFG,
                  VID_MODE_CFG_VID_MODE_TYPE_BURST |
                  VID_MODE_CFG_LP_HFP | VID_MODE_CFG_LP_HBP);

/* VID_PKT_SIZE: 配置每行有效像素数 */
dw_mipi_dsi_write(dsi, DSI_VID_PKT_SIZE, VID_PKT_SIZE(1080));
```

---

**追问 1**：DW MIPI DSI Host 的 `refclk` 和 `pclk` 分别是什么作用？比特时钟怎么计算？

**追问回答**：

- **`pclk`**：APB 总线时钟，用于 CPU 访问 DSI Host 内部寄存器。频率通常几十 MHz，与时序无关。
- **`refclk`**：参考时钟，用于 DSI PHY 的 PLL 生成比特时钟（bit clock）。`refclk` 频率和比特时钟的关系由 PHY 的 PLL 分频比决定。

比特时钟计算公式：
```
bit_clock = pixel_clock × bpp / lane_num
```

例如 1080p@60fps RGB888（24bpp），4 lane：
```
pixel_clock = 1920 × 1080 × 60 ≈ 124.4 MHz
bit_clock = 124.4 MHz × 24 / 4 = 746.4 MHz
```

DW DSI PHY 的 PLL 需要从 `refclk`（如 24MHz 晶振）倍频到 746.4MHz。PLL 配置在 `DSI_PHY_TMR_CFG` 和 `DSI_PHY_TMR_RD` 寄存器中设置。

---

**追问 2**：DSI Host 怎么在 Video Mode 下发送 DCS 命令？会不会打断视频流？

**追问回答**：

Video Mode 下发送 DCS 命令有两种方式：

1. **VBLANK 期间发送**：利用垂直消隐期（VSA+VBP+VFP）发送命令。DW DSI Host 的 `DSI_VID_MODE_CFG` 寄存器可以配置 `LP_VSA`、`LP_VBP`、`LP_VFP`，让 DSI 在消隐期进入 LP 模式发送命令，不影响视频流。

2. **强制发送（打断视频流）**：如果命令紧急（如亮度调节），DSI Host 可以暂停视频流，切到 LP 模式发送命令，然后恢复。这会导致短暂画面闪烁，一般不推荐。

大多数 panel 初始化命令在 `panel_prepare()` 阶段发送，此时视频流尚未启动，DSI 处于 LP 模式，直接发送即可。

---

**追问 3**：DSI Host 作为 DRM bridge，它的 `attach()` 和 `enable()` 回调分别做什么？

**追问回答**：

DW MIPI DSI Host 的 bridge 回调（`dw_mipi_dsi_rockchip_bridge_funcs`）：

```c
static const struct drm_bridge_funcs dw_mipi_dsi_rockchip_bridge_funcs = {
    .attach = dw_mipi_dsi_rockchip_bridge_attach,
    .detach = dw_mipi_dsi_rockchip_bridge_detach,
    .mode_valid = dw_mipi_dsi_rockchip_bridge_mode_valid,
    .enable = dw_mipi_dsi_rockchip_bridge_enable,
    .disable = dw_mipi_dsi_rockchip_bridge_disable,
};
```

- **`.attach()`**：DRM core 在绑定 pipeline 时调用。DSI Host 在这里解析 panel 的 mode，计算时钟参数，配置 PHY。
- **`.enable()`**：CRTC 开始扫描输出前调用。DSI Host 在这里初始化 PHY、启动视频流、发送 panel 的初始化命令序列。
- **`.disable()`**：CRTC 停止扫描后调用。DSI Host 关闭视频流、进入 LP 模式、关闭 PHY。

调用链：
```
drm_atomic_commit()
  → drm_atomic_helper_commit_modeset_disables()
  → drm_atomic_helper_commit_modeset_enables()
    → crtc->state->enable ? crtc->funcs->atomic_enable()
      → encoder->funcs->enable()
        → bridge->funcs->enable()  /* DSI Host enable */
```

---

## Q13. DSI Panel 的初始化序列是怎样的？

**面试官**：Panel 上电后不是直接就能显示画面的，需要一段初始化序列。你说说 DSI Panel 从上电到正常显示的完整流程？DCS 命令具体有哪些？

**满分回答**：

DSI Panel 的初始化是显示驱动中最容易出问题的环节之一。完整流程分为**硬件上电**和**软件初始化**两个阶段。

**一、上电时序：reset → power-on → LP 模式发送 init_cmds → HS 视频流**

典型的 panel 上电时序（以 `drivers/gpu/drm/panel/panel-simple.c` 中的通用 panel 为例）：

```
t=0:   拉低 reset GPIO（硬复位）
t=10ms: 拉高 reset GPIO（释放复位）
t=20ms: 开启 AVDD/AVEE 等模拟电源（ regulator_enable() ）
t=30ms: 开启背光电源
       → 进入 LP 模式，发送 init_cmds（DCS 命令序列）
t=50ms: 发送 Sleep Out（0x11）
t=100ms: 发送 Display On（0x29）
       → 切换为 HS 视频流，CRTC 开始扫描输出
```

具体时序因 panel 而异，必须严格遵循 datasheet 的 `Power On Sequence` 图。

**二、DCS 命令详解**

Panel 初始化常用的 DCS 命令（定义在 `include/video/mipi_display.h`）：

```c
#define MIPI_DCS_SOFT_RESET             0x01
#define MIPI_DCS_EXIT_SLEEP_MODE        0x11
#define MIPI_DCS_ENTER_NORMAL_MODE      0x13
#define MIPI_DCS_SET_DISPLAY_ON         0x29
#define MIPI_DCS_SET_DISPLAY_OFF        0x28
#define MIPI_DCS_SET_COLUMN_ADDRESS       0x2a
#define MIPI_DCS_SET_PAGE_ADDRESS         0x2b
#define MIPI_DCS_WRITE_MEMORY_START       0x2c
#define MIPI_DCS_SET_ADDRESS_MODE         0x36
#define MIPI_DCS_SET_PIXEL_FORMAT         0x3a
#define MIPI_DCS_WRITE_DISPLAY_BRIGHTNESS 0x51
```

关键命令解析：

1. **`DCS_SOFT_RESET (0x01)`**
   - 软件复位 panel，恢复默认寄存器值。
   - 发送后需要等待 5ms~10ms（datasheet 规定）。
   - 代码：`mipi_dsi_dcs_soft_reset(dsi)`（`drivers/gpu/drm/drm_mipi_dsi.c`）。

2. **`DCS_SET_ADDRESS_MODE (0x36)`**
   - 设置显示方向、RGB/BGR 顺序、行/列交换。
   - 参数 bit 定义：
     - bit[7] = Page Address Order（0=从上到下，1=从下到上）
     - bit[6] = Column Address Order（0=从左到右，1=从右到左）
     - bit[5] = Page/Column Exchange（0=正常，1=交换）
     - bit[3] = RGB/BGR Order（0=RGB，1=BGR）
     - bit[2] = Display Data Latch Order
   - 例如 `0x00` = 正常方向，RGB 顺序。

3. **`DCS_SET_PIXEL_FORMAT (0x3A)`**
   - 设置像素格式。
   - 参数：
     - `0x77` = 24bpp RGB888
     - `0x66` = 18bpp RGB666
     - `0x55` = 16bpp RGB565
   - 必须与 DSI Host 配置的 bpp 一致，否则颜色异常。

4. **`DCS_SET_COLUMN_ADDRESS (0x2A)` 和 `DCS_SET_PAGE_ADDRESS (0x2B)`**
   - 设置显示窗口的列范围和页范围。
   - 参数：Start[15:8], Start[7:0], End[15:8], End[7:0]。
   - 例如 1080p panel：`0x2A 0x00 0x00 0x07 0x7F`（列 0~1919）。

5. **`DCS_EXIT_SLEEP_MODE (0x11)`**
   - 退出睡眠模式，panel 开始工作。
   - 发送后需要等待 120ms（datasheet 规定）。

6. **`DCS_SET_DISPLAY_ON (0x29)`**
   - 开启显示输出，panel 开始从 GRAM 或 DSI 视频流显示画面。

**三、命令发送方式：LP 模式发送 vs 视频流中嵌入**

- **LP 模式发送**：初始化阶段使用。DSI Host 切到 LP 模式，以单端低速信号发送 DCS 命令。优点是稳定可靠，不受视频流干扰。缺点是速度慢，不适合频繁更新。
- **视频流中嵌入**：运行时使用。在 Video Mode 的 VBLANK 期间，DSI Host 在消隐期插入 DCS 命令包。优点是不打断视频流。缺点是如果消隐期太短，可能发不完长命令。

**四、`panel_prepare()` → `panel_enable()` 调用链**

Panel 驱动的标准回调（`struct drm_panel_funcs`，`include/drm/drm_panel.h`）：

```c
struct drm_panel_funcs {
    int (*disable)(struct drm_panel *panel);
    int (*unprepare)(struct drm_panel *panel);
    int (*prepare)(struct drm_panel *panel);
    int (*enable)(struct drm_panel *panel);
    int (*get_modes)(struct drm_panel *panel,
                     struct drm_connector *connector);
    enum drm_panel_orientation (*get_orientation)(struct drm_panel *panel);
};
```

调用链（`drivers/gpu/drm/drm_panel.c`）：

```c
int drm_panel_prepare(struct drm_panel *panel)
{
    if (panel->funcs && panel->funcs->prepare)
        return panel->funcs->prepare(panel);
    return 0;
}

int drm_panel_enable(struct drm_panel *panel)
{
    if (panel->funcs && panel->funcs->enable)
        return panel->funcs->enable(panel);
    return 0;
}
```

在 DRM atomic commit 中的调用时机：
```
drm_atomic_commit()
  → drm_atomic_helper_commit_modeset_enables()
    → drm_bridge_chain_pre_enable()
      → panel->funcs->prepare()  /* 上电 + 发送 init_cmds */
    → crtc->funcs->atomic_enable()
      → encoder->funcs->enable()
        → drm_bridge_chain_enable()
          → panel->funcs->enable()  /* 开启背光 */
```

典型 `panel_prepare()` 实现（`drivers/gpu/drm/panel/panel-simple.c`）：

```c
static int panel_simple_prepare(struct drm_panel *panel)
{
    struct panel_simple *p = to_panel_simple(panel);
    int ret;

    if (p->prepared)
        return 0;

    /* 开启电源 */
    ret = regulator_enable(p->supply);
    if (ret)
        return ret;

    /* 拉低 reset */
    gpiod_set_value_cansleep(p->reset, 1);
    msleep(10);

    /* 释放 reset */
    gpiod_set_value_cansleep(p->reset, 0);
    msleep(20);

    /* 发送初始化命令序列 */
    if (p->desc->init_cmds) {
        ret = mipi_dsi_dcs_write_buffer(p->dsi, p->desc->init_cmds,
                                        p->desc->init_cmds_len);
        if (ret)
            goto error;
    }

    /* Sleep Out */
    ret = mipi_dsi_dcs_exit_sleep_mode(p->dsi);
    if (ret)
        goto error;
    msleep(120);

    p->prepared = true;
    return 0;

error:
    regulator_disable(p->supply);
    return ret;
}
```

---

**追问 1**：如果 panel 初始化命令发送失败（如某个 DCS 命令无 ACK），怎么排查？

**追问回答**：

排查步骤：
1. **dmesg 看错误码**：`mipi_dsi_device_transfer()` 返回的错误码（如 `-EIO`、`-ETIMEDOUT`）。
2. **检查 DSI Host 状态**：读取 `DSI_CMD_PKT_STATUS` 寄存器，看 `gen_cmd_empty` 和 `gen_pld_w_empty` 位。
3. **用示波器抓波形**：确认 DSI Data Lane 在 LP 模式下是否有信号输出，检查 panel 的 reset 和 power 时序是否正确。
4. **对比 datasheet**：确认命令序列、参数、延时是否完全匹配。很多 panel 对 `Sleep Out` 后的 120ms 延时要求很严格。
5. **降低 DSI 时钟**：有时 panel 的 DSI 接收器在高速时钟下不稳定，降低 `bit_clock` 测试。

---

**追问 2**：`DCS_SET_ADDRESS_MODE (0x36)` 的参数如果设置错误，会出现什么现象？

**追问回答**：

`0x36` 参数错误会导致画面方向或颜色顺序异常：
- **bit[7] 错误**：画面上下翻转（Y 镜像）。
- **bit[6] 错误**：画面左右翻转（X 镜像）。
- **bit[5] 错误**：画面旋转 90 度（行列交换）。
- **bit[3] 错误**：RGB/BGR 反了，红色变蓝色，蓝色变红色。

这些现象通常在 `panel_prepare()` 阶段就能发现，可以通过 `modetest` 输出测试图案（如红绿蓝条纹）验证。

---

**追问 3**：有些 panel 的初始化命令是厂商私有的（非标准 DCS），怎么支持？

**追问回答**：

厂商私有命令通过 **Generic 命令**发送，而非 DCS 命令。DSI 协议支持 Generic 短写（Data Type = 0x13/0x23/0x29）和 Generic 长写（Data Type = 0x29）。

在 panel 驱动中，使用 `mipi_dsi_generic_write()` 发送：
```c
u8 cmd[] = { 0xB9, 0xFF, 0x83, 0x99 };  /* 厂商私有命令 */
mipi_dsi_generic_write(dsi, cmd, sizeof(cmd));
```

设备树中通过 `init-sequence` 属性定义：
```dts
panel@0 {
    compatible = "xxx,xxx";
    init-sequence = [
        39 00 04 B9 FF 83 99   /* Generic long write, 4 bytes */
        15 00 02 36 00          /* DCS short write, 2 bytes */
    ];
};
```

`39` = Generic long write（Data Type 0x29），`15` = DCS short write（Data Type 0x15）。第一个字节是 DSI 数据类型，第二个字节是延时，第三个字节是 payload 长度，后面是命令和参数。

---

## Q14. DSI Panel 的亮度/背光控制是怎么实现的？

**面试官**：Panel 显示正常了，但亮度怎么调？PWM 背光和 DCS 命令调亮度有什么区别？设备树怎么配置？

**满分回答**：

DSI Panel 的亮度控制有两种主流方案：**PWM 背光**和 **DCS 命令调亮度**。很多 panel 同时支持两种，但 PWM 更常见。

**一、PWM 背光：`pwm_backlight` 驱动**

PWM（Pulse Width Modulation）背光是最常见的亮度控制方式。Linux 内核中由 `drivers/video/backlight/pwm_bl.c` 驱动实现。

设备树配置：
```dts
backlight: backlight {
    compatible = "pwm-backlight";
    pwms = <&pwm0 0 5000000 0>;  /* pwm0 channel 0, 5MHz */
    brightness-levels = <0 4 8 16 32 64 128 255>;
    default-brightness-level = <6>;
    enable-gpios = <&gpio0 RK_PB6 GPIO_ACTIVE_HIGH>;
};

&dsi_panel {
    compatible = "xxx,xxx";
    backlight = <&backlight>;
    ...
};
```

`pwm_backlight` 驱动的核心结构体（`include/linux/backlight.h`）：

```c
struct backlight_device {
    struct device dev;
    struct backlight_properties props;
    const struct backlight_ops *ops;
    ...
};

struct backlight_ops {
    unsigned int options;
    int (*update_status)(struct backlight_device *);
    int (*get_brightness)(struct backlight_device *);
    int (*check_fb)(struct backlight_device *, struct fb_info *);
};
```

`pwm_backlight` 的 `update_status()` 实现：

```c
static int pwm_backlight_update_status(struct backlight_device *bl)
{
    struct pwm_bl_data *pb = bl_get_data(bl);
    int brightness = bl->props.brightness;
    struct pwm_state state;

    if (bl->props.power != FB_BLANK_UNBLANK ||
        bl->props.state & BL_CORE_SUSPENDED)
        brightness = 0;

    pwm_get_state(pb->pwm, &state);
    state.duty_cycle = pb->lth_brightness +
        (brightness * (pb->period - pb->lth_brightness) / pb->scale);
    pwm_apply_state(pb->pwm, &state);  /* 应用新的 PWM 占空比 */

    if (pb->enable_gpio) {
        if (brightness > 0)
            gpiod_set_value_cansleep(pb->enable_gpio, 1);
        else
            gpiod_set_value_cansleep(pb->enable_gpio, 0);
    }

    return 0;
}
```

**二、DCS 命令控制亮度：`DCS_WRITE_DISPLAY_BRIGHTNESS`**

部分 panel（尤其是 OLED）支持通过 DCS 命令调节亮度，无需外部 PWM。

```c
#define MIPI_DCS_WRITE_DISPLAY_BRIGHTNESS   0x51

int mipi_dsi_dcs_set_display_brightness(struct mipi_dsi_device *dsi,
                                        u16 brightness)
{
    u8 payload[2] = { brightness >> 8, brightness & 0xff };

    return mipi_dsi_dcs_write(dsi, MIPI_DCS_WRITE_DISPLAY_BRIGHTNESS,
                              payload, sizeof(payload));
}
```

调用场景：
- 用户态修改亮度（如 Android 的 `SettingsProvider`）。
- 内核的 `backlight_device` 框架调用 panel 驱动的 `set_brightness()`。
- panel 驱动内部把亮度值转换为 DCS 命令发送。

**三、设备树：`backlight = <&backlight>`**

Panel 驱动通过 `devm_of_find_backlight()` 获取 backlight 设备：

```c
static int panel_simple_probe(struct mipi_dsi_device *dsi)
{
    struct panel_simple *panel;
    struct device *dev = &dsi->dev;

    panel->backlight = devm_of_find_backlight(dev);
    if (IS_ERR(panel->backlight))
        return PTR_ERR(panel->backlight);

    /* 注册 panel */
    drm_panel_add(&panel->base);
    mipi_dsi_attach(dsi);

    return 0;
}
```

**四、`pwm_apply()` → `backlight_update_status()` 调用链**

用户态修改亮度的完整调用链：

```
/sys/class/backlight/backlight/brightness 写入新值
  → backlight_device_set_brightness()
    → bl->ops->update_status()  /* pwm_backlight_update_status */
      → pwm_apply_state()  /* 配置 PWM 占空比 */
        → pwm_config() → __pwm_config()  /* 写入 PWM 寄存器 */
```

如果是 DCS 命令调亮度：
```
backlight_device_set_brightness()
  → panel->funcs->set_brightness()  /* panel 驱动实现 */
    → mipi_dsi_dcs_set_display_brightness()
      → mipi_dsi_dcs_write(dsi, 0x51, payload, 2)
        → dw_mipi_dsi_host_transfer()  /* DSI Host 发送 */
```

**五、背光闪烁问题排查**

背光闪烁的常见原因：

1. **PWM 频率过低**：人眼对 <100Hz 的闪烁敏感。PWM 频率应 >20kHz（避免音频干扰）或至少 >200Hz。
   - 检查设备树 `pwms` 的周期参数：`5000000` = 5MHz，对应 200Hz。

2. **PWM 占空比跳变**：亮度调节时占空比变化不平滑，导致闪烁。
   - 检查 `brightness-levels` 是否均匀分布。

3. **电源纹波**：背光电源（LED driver）的电流纹波过大。
   - 检查电源滤波电容，用示波器测量 LED 电流。

4. **DSI 视频流干扰**：DSI 高速信号耦合到背光驱动电路。
   - 检查 PCB 布局，DSI 差分对和背光电路是否隔离。

---

**追问 1**：PWM 背光的 `brightness-levels` 数组有什么讲究？线性还是非线性？

**追问回答**：

`brightness-levels` 通常用**非线性（对数或伽马曲线）**分布，因为人眼对亮度的感知是对数型的。

线性分布的问题：
- `brightness-levels = <0 32 64 96 128 160 192 224 255>`
- 从 0→32，亮度增加 32/255 = 12.5%，人眼感知明显。
- 从 224→255，亮度增加 12.2%，人眼几乎感知不到。

推荐的对数分布：
```dts
brightness-levels = <0 1 2 4 8 16 32 64 128 255>;
```

或者按伽马 2.2 曲线计算：
```
level[i] = 255 * pow(i / N, 2.2)
```

Android 的 `config_autoBrightnessLevels` 也使用对数分布，与人眼感知一致。

---

**追问 2**：OLED panel 为什么更适合用 DCS 命令调亮度，而不是 PWM？

**追问回答**：

OLED 是电流驱动型器件，每个像素自发光。PWM 调亮度是通过快速开关像素实现的，低亮度时 PWM 占空比很低，像素频繁开关：
- **低频 PWM 导致闪烁**：人眼敏感，易疲劳。
- **DC 调光（DCS 命令）**：直接降低像素驱动电流，无开关动作，无闪烁。

但 DC 调光也有问题：
- **低亮度色彩不均**：OLED 像素在低电流下发光效率非线性，容易出现"抹布屏"。
- **烧屏风险**：DC 调光不改变像素开关频率，但长时间低亮度可能加速子像素老化。

高端手机采用 **PWM + DC 混合调光**：高亮度用 DC，低亮度用高频 PWM（>1920Hz），兼顾无闪烁和色彩均匀。

---

**追问 3**：`devm_of_find_backlight()` 找不到 backlight 设备，可能是什么原因？

**追问回答**：

排查步骤：
1. **设备树检查**：确认 panel 节点有 `backlight = <&backlight>`，且 backlight 节点 `status = "okay"`。
2. **驱动加载顺序**：`pwm_backlight` 驱动必须在 panel 驱动之前加载。如果 panel 是 built-in，`pwm_bl` 也要 built-in，不能是 module。
3. **PWM 资源冲突**：确认 `pwms` 引用的 PWM 控制器没有被其他设备占用。
4. **GPIO 检查**：如果 backlight 有 `enable-gpios`，确认 GPIO 引脚配置正确，没有被其他驱动占用。
5. **sysfs 确认**：`ls /sys/class/backlight/` 看 backlight 设备是否创建。

---

## Q15. MIPI DSI 的 lane 数和带宽怎么计算？

**面试官**：你配过 DSI 的设备树，lane 数怎么选？1080p@60fps RGB888 需要几条 lane？D-PHY v1.2 最大支持多少带宽？

**满分回答**：

MIPI DSI 的 lane 数和带宽计算是显示驱动调试的基础，必须能现场推导。

**一、核心公式**

DSI 的带宽需求由分辨率和刷新率决定：

```
像素时钟（pixel_clock）= H_total × V_total × refresh_rate
带宽需求（bit_rate）= pixel_clock × bpp
每 lane 数据率 = bit_rate / lane_num
```

其中：
- `H_total = HSA + HBP + HACT + HFP`
- `V_total = VSA + VBP + VACT + VFP`
- `bpp` = bits per pixel（RGB888=24，RGB666=18，RGB565=16）

**二、1080p@60fps RGB888 需要多少 lane？**

以典型 1080p 时序为例（`include/drm/drm_modes.h` 中的 `drm_mode_1920x1080`）：

```
HACT = 1920, HSA = 44, HBP = 148, HFP = 88
VACT = 1080, VSA = 5, VBP = 36, VFP = 4
refresh = 60Hz

H_total = 44 + 148 + 1920 + 88 = 2200
V_total = 5 + 36 + 1080 + 4 = 1125

pixel_clock = 2200 × 1125 × 60 = 148,500,000 Hz = 148.5 MHz
bit_rate = 148.5 MHz × 24 bpp = 3,564 Mbps = 3.564 Gbps
```

MIPI D-PHY v1.2 的每 lane 最大数据率：
- **High Speed 模式**：最大 2.5 Gbps/lane（实际设计通常留 20% 裕量，按 2.0 Gbps 计算）。

所需 lane 数：
```
lane_num = bit_rate / max_rate_per_lane = 3564 / 2000 ≈ 1.78
```

向上取整，**需要 2 lane**。

但实际项目中，1080p panel 通常配 **4 lane**，原因：
1. **时钟裕量**：2 lane 的每 lane 速率 = 3564/2 = 1.782 Gbps，接近 D-PHY v1.2 上限，信号完整性要求高。
2. **EMI 考虑**：4 lane 的每 lane 速率 = 891 Mbps，速率更低，EMI 更好控制。
3. **panel 设计**：大多数 1080p panel 的 DSI 接口就是 4 lane 的，物理上不支持 2 lane。

**三、DSI 和 D-PHY 的关系**

MIPI DSI 是**协议层**，MIPI D-PHY 是**物理层**。关系类似 TCP/IP 中 HTTP 和 Ethernet：

- **DSI**：定义数据包格式（DCS 命令、视频数据、同步包）。
- **D-PHY**：定义电气特性（差分信号、HS/LP 模式、lane 数、时钟）。

D-PHY 版本演进：
| 版本 | 最大速率/lane | 特性 |
|------|---------------|------|
| D-PHY v1.0 | 1.0 Gbps | 早期手机屏 |
| D-PHY v1.1 | 1.5 Gbps | 主流 720p |
| D-PHY v1.2 | 2.5 Gbps | 主流 1080p/2K |
| D-PHY v2.0 | 4.5 Gbps | 4K 屏 |
| D-PHY v3.0 | 6.0 Gbps | 8K 屏 |

RK3588 的 DSI PHY 支持 D-PHY v1.2，最大 2.5 Gbps/lane。

**四、如何根据 panel datasheet 计算所需 lane 数**

Panel datasheet 通常提供以下参数：
1. **分辨率**：如 1920×1080。
2. **刷新率**：如 60Hz。
3. **像素格式**：如 RGB888（24bpp）。
4. **推荐 lane 数**：如 4 lane。
5. **最大比特率**：如 1.0 Gbps/lane（保守设计）。

计算步骤：
1. 从 datasheet 的 `Timing Parameters` 表读取 HSA/HBP/HACT/HFP 和 VSA/VBP/VACT/VFP。
2. 计算 `pixel_clock = (HSA+HBP+HACT+HFP) × (VSA+VBP+VACT+VFP) × refresh`。
3. 计算 `bit_rate = pixel_clock × bpp`。
4. 用 `lane_num = ceil(bit_rate / max_rate_per_lane)`。
5. 对比 datasheet 的推荐 lane 数，确认一致。

**五、设备树中的 lane 配置**

```dts
&dsi {
    status = "okay";
    lanes = <4>;  /* 必须和 panel datasheet 一致 */
    ...
};
```

如果设备树配置的 lane 数和 panel 不匹配：
- **lane 数过多**：DSI Host 会驱动多余的 lane，panel 不接收，浪费功耗，但通常不影响显示。
- **lane 数过少**：带宽不足，画面刷新不完整，出现撕裂或黑屏。

---

**追问 1**：D-PHY 的 HS 模式和 LP 模式，速率差多少？切换延迟多少？

**追问回答**：

- **HS 模式**：差分信号，速率 80Mbps ~ 2.5Gbps（D-PHY v1.2）。Data Lane 和 Clock Lane 都差分传输。
- **LP 模式**：单端信号，速率 10Mbps。Data Lane 用单端信号传输控制命令，Clock Lane 可以停止。

切换延迟：
- **HS → LP**：需要发送 `EOT`（End of Transmission）包，然后驱动 LP-11 状态。典型延迟 100ns~200ns。
- **LP → HS**：需要发送 `LP-11 → LP-00 → LP-01 → HS-0` 序列（HS Request），然后等待 T-CLK-PREPARE 和 T-CLK-ZERO 延时。典型延迟 500ns~1us。

在 Burst Mode 下，每行数据发完后切到 LP 模式，如果行频高（如 1080p@60Hz 行频 67kHz），频繁的 HS/LP 切换会引入额外开销，降低有效带宽。

---

**追问 2**：如果 panel 支持 DSC（Display Stream Compression），带宽怎么算？

**追问回答**：

DSC 是 VESA 的显示压缩标准，压缩比通常为 **3:1**（即 24bpp 压缩到 8bpp）。

带 DSC 的带宽计算：
```
compressed_bpp = 24 / 3 = 8 bpp
bit_rate = 148.5 MHz × 8 = 1188 Mbps
lane_num = 1188 / 2000 ≈ 0.6 → 1 lane 即可
```

实际项目中，DSC 主要用于 4K/8K 面板：
- 4K@60Hz RGB888 无 DSC：需要 `3840×2160×60×24 = 11.9 Gbps`，D-PHY v1.2 的 4 lane 最大 10Gbps，不够。
- 4K@60Hz 带 DSC 3:1：`11.9 / 3 = 3.97 Gbps`，4 lane 轻松满足。

RK3588 的 VOP 和 DSI Host 是否支持 DSC，需要查 TRM（Technical Reference Manual）。RK3588 VOP2 支持 DSC 1.1，但需要 panel 也支持 DSC 解码。

---

**追问 3**：DSI 的 Clock Lane 是单向还是双向？Data Lane 呢？

**追问回答**：

- **Clock Lane**：固定单向，由 DSI Host（SoC）驱动，panel 只接收。Clock Lane 在 HS 模式下持续输出 DDR 时钟，在 LP 模式下可以停止。
- **Data Lane**：理论上双向，但 DSI 的 **Video Mode** 下是单向（Host → Panel）。**Command Mode** 下可以双向，panel 通过 Data Lane 0 返回读数据（如 `DCS_GET_POWER_MODE`）。

DW MIPI DSI Host 支持 BTA（Bus Turn-Around）机制，在 Command Mode 下切换 Data Lane 方向，读取 panel 的状态寄存器。Video Mode 下通常不做 BTA，因为会打断视频流。

---

> 🔮 元一 · 技术面 — Part 3c 完。
> 下接 Part 3d（Q16~Q20）：调试实战（无 /dev/dri/card0、黑屏、花屏、多屏配置、休眠唤醒）。

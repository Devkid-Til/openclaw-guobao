# Linux 嵌入式 DRM + MIPI DSI 面试指南 — Part 3d：面试题库（Q16~Q20）

> 🔮 元一 · 技术面 — 源码级面试指南，覆盖 DRM + MIPI DSI 调试实战与多显示配置。
> 本文件为 `drm-dsi-guide-plan.md` 中 Part 3d 的交付物，承接 Part 3a（Q1~Q5）、Part 3b（Q6~Q10）与 Part 3c（Q11~Q15）。

---

## Q16. 无 /dev/dri/card0 节点怎么排查？

**面试官**：你板子上电后，发现 `/dev/dri/` 目录下没有 `card0` 节点。请给出你的排查思路，从内核日志到设备树，到驱动配置，逐层分析。

**满分回答**：

没有 `/dev/dri/card0` 节点，说明 DRM 设备根本没注册成功。排查路径从内到外四层：内核日志 → 设备树 → 内核配置 → component 绑定。

**第一层：dmesg 看 DRM probe 日志**

先抓内核启动日志，过滤 DRM、rockchip、vop、dsi 关键字：

```bash
dmesg | grep -iE "drm|rockchip|vop|dsi|panel"
```

正常 probe 成功的日志应该包含：

```
[drm] Initialized drm 1.1.0 20060810
rockchip_drm_probe: bind vop
rockchip_drm_probe: bind dsi
rockchip_drm_bind: register crtc
[drm] Initialized rockchip 1.0.0
```

如果完全没有这些日志，说明驱动根本没加载。如果有 `rockchip_drm_probe` 但后面报错，说明 probe 过程中某一步失败了。

关键函数调用链（`drivers/gpu/drm/rockchip/rockchip_drm_drv.c`）：

```c
static int rockchip_drm_probe(struct platform_device *pdev)
{
    struct device *dev = &pdev->dev;
    struct rockchip_drm_private *private;
    struct drm_device *drm_dev;
    int ret;

    drm_dev = drm_dev_alloc(&rockchip_drm_driver, dev);
    if (IS_ERR(drm_dev))
        return PTR_ERR(drm_dev);

    ret = drm_dev_register(drm_dev, 0);  /* 这里注册 /dev/dri/cardX */
    if (ret)
        goto err_free;
    ...
}
```

`drm_dev_register()` 定义在 `drivers/gpu/drm/drm_drv.c`：

```c
int drm_dev_register(struct drm_device *dev, unsigned long flags)
{
    ...
    ret = register_chrdev_region(dev->anon_inode->i_rdev, 1, "drm");
    /* 创建 /dev/dri/cardX */
    ...
}
```

如果 `drm_dev_register()` 失败，通常是因为前面的 `drm_dev_alloc()` 或 component 绑定失败。

**第二层：检查设备树**

确认 `vop`、`dsi`、`panel` 节点是否存在且使能：

```bash
cat /proc/device-tree/soc/vop@.../status  # 应该是 "okay"
cat /proc/device-tree/soc/dsi@.../status  # 应该是 "okay"
cat /proc/device-tree/soc/dsi_panel@.../status  # 应该是 "okay"
```

设备树中关键节点结构（以 RK3588 为例）：

```dts
&vop {
    status = "okay";
    /* VOP 必须有一个 port 节点 */
    ports = <&vop_out>;
};

&vop_out {
    vop_out_dsi: endpoint@1 {
        remote-endpoint = <&dsi_in_vop>;
    };
};

&dsi {
    status = "okay";
    ports {
        dsi_in_vop: endpoint {
            remote-endpoint = <&vop_out_dsi>;
        };
        dsi_out_panel: endpoint {
            remote-endpoint = <&panel_in_dsi>;
        };
    };
};

&dsi_panel {
    status = "okay";
    ports {
        panel_in_dsi: endpoint {
            remote-endpoint = <&dsi_out_panel>;
        };
    };
};
```

常见问题：
- `status = "disabled"` — 节点被禁用
- `remote-endpoint` 指向错误 — 链路断开
- 缺少 `ports` 节点 — DRM driver 无法解析连接关系

**第三层：驱动模块是否编译进内核**

检查内核配置：

```bash
zcat /proc/config.gz | grep CONFIG_DRM_ROCKCHIP
zcat /proc/config.gz | grep CONFIG_DRM_PANEL_
```

必须确保：
- `CONFIG_DRM_ROCKCHIP=y` 或 `=m`
- `CONFIG_DRM_PANEL_XXX=y` 或 `=m`（对应具体 panel 型号）
- `CONFIG_DRM_DW_MIPI_DSI=y` 或 `=m`

如果是 `=m`，检查模块是否加载：

```bash
lsmod | grep -E "rockchip|dsi|panel"
```

**第四层：component 框架绑定是否成功**

Rockchip DRM 使用 component 框架管理多组件绑定（`drivers/base/component.c`）。`rockchip_drm_probe()` 不直接初始化 VOP/DSI，而是注册一个 component master，等待各 component（vop、dsi、panel）注册为 slave 后自动绑定。

关键代码（`drivers/gpu/drm/rockchip/rockchip_drm_drv.c`）：

```c
static struct component_master_ops rockchip_drm_ops = {
    .bind = rockchip_drm_bind,
    .unbind = rockchip_drm_unbind,
};

static int rockchip_drm_probe(struct platform_device *pdev)
{
    ...
    ret = component_master_add_with_match(dev, &rockchip_drm_ops, match);
    ...
}
```

如果某个 component（如 VOP driver）probe 失败，master 的 `bind` 永远不会被调用，`drm_dev_register()` 也就不会执行，自然没有 `card0`。

排查方法：

```bash
dmesg | grep -i "component"
```

看是否有 `component_bind_all` 失败的日志，或某个 component 一直未注册。

**追问 1：如果 dmesg 里看到 `rockchip_drm_bind: failed to find sclk_vop` 这种错误，怎么继续排查？**

**追问回答**：

`sclk_vop` 是 VOP 的时钟源，定义在设备树中：

```dts
&vop {
    clocks = <&cru DCLK_VOP0>, <&cru SCLK_VOP0>;
    clock-names = "dclk_vop", "sclk_vop";
};
```

这个错误说明设备树里 `clocks` 属性缺失或指向了不存在的时钟节点。排查步骤：

1. 检查设备树 `vop` 节点的 `clocks` 属性是否完整
2. 检查 `cru`（Clock Reset Unit）节点是否配置正确
3. 用 `clk_summary` 调试：
   ```bash
   cat /sys/kernel/debug/clk/clk_summary | grep vop
   ```

**追问 2：component 框架下，如果 panel driver 的 probe 比 DRM master 晚，会出现什么问题？**

**追问回答**：

component 框架的设计是 master 等待所有 slave 就绪后才执行 `bind`。如果 panel driver 注册晚，master 会一直处于等待状态，`rockchip_drm_bind()` 不会被调用。

具体表现：`dmesg` 里能看到 `rockchip_drm_probe` 但看不到 `rockchip_drm_bind`，也看不到 `drm_dev_register`。

解决方法：
- 确保 panel driver 编译进内核（`=y`），而不是模块（`=m`）
- 如果是模块，手动 `insmod panel_xxx.ko` 触发注册
- 检查 panel 的 `compatible` 字符串是否和设备树匹配

**追问 3：有没有快速确认 "DRM driver 至少已经尝试加载" 的方法？**

**追问回答**：

看 sysfs 和 debugfs：

```bash
ls /sys/bus/platform/drivers/rockchip_drm/  # 是否有绑定设备
ls /sys/kernel/debug/dri/                   # 是否有目录
```

如果 `/sys/bus/platform/drivers/rockchip_drm/` 下有设备目录，说明 probe 至少执行了。如果 `/sys/kernel/debug/dri/` 为空，说明 `drm_dev_register()` 没成功。

---

## Q17. 有节点但屏幕无显示怎么排查？

**面试官**：`/dev/dri/card0` 已经存在，但屏幕完全黑屏。请给出系统化的排查思路，从硬件到软件，从时序到配置。

**满分回答**：

有节点说明 DRM 设备注册成功，但显示链路中某一步没跑通。排查六层：DSI 配置 → Panel 初始化 → 背光 → CRTC 状态 → 时钟 → 物理链路。

**第一层：检查 DSI lane 数配置**

设备树中 `dsi` 节点的 `lane-count` 必须和 panel 规格一致：

```dts
&dsi {
    dsi,lanes = <4>;  /* 必须是 1/2/4 */
};
```

DW MIPI DSI driver 中读取 lane 数的代码（`drivers/gpu/drm/rockchip/dw-mipi-dsi.c`）：

```c
static int dw_mipi_dsi_probe(struct platform_device *pdev)
{
    struct dw_mipi_dsi *dsi;
    ...
    ret = of_property_read_u32(dev->of_node, "dsi,lanes", &dsi->lanes);
    if (ret || dsi->lanes < 1 || dsi->lanes > 4) {
        dev_err(dev, "invalid lane count: %u\n", dsi->lanes);
        return -EINVAL;
    }
    ...
}
```

lane 数错误不会导致 probe 失败（driver 可能继续），但 DSI 物理层无法正确传输视频数据。

**第二层：检查 panel 初始化序列**

Panel 上电后需要一组 DCS 初始化命令才能进入正常工作模式。检查：

1. **上电时序**：reset → power-on → 延时 → init_cmds
2. **命令内容**：分辨率、pixel format、address mode 等

Panel driver 中的典型流程（`drivers/gpu/drm/panel/panel-xxx.c`）：

```c
static int panel_prepare(struct drm_panel *panel)
{
    struct xxx_panel *priv = to_xxx_panel(panel);
    
    gpiod_set_value(priv->reset_gpio, 1);  /* 拉低 reset */
    usleep_range(1000, 2000);
    gpiod_set_value(priv->reset_gpio, 0);  /* 释放 reset */
    usleep_range(5000, 10000);              /* 等 panel 稳定 */
    
    /* 发送初始化命令序列 */
    for (i = 0; i < priv->init_cmds_len; i++) {
        mipi_dsi_dcs_write_buffer(dsi, cmd->data, cmd->len);
        if (cmd->delay_ms)
            msleep(cmd->delay_ms);
    }
    ...
}
```

排查方法：
- 用逻辑分析仪抓 DSI 数据 lane，看是否有 LP 模式的初始化命令
- 检查 `dmesg` 是否有 `mipi_dsi_dcs_write_buffer` 失败的日志
- 确认 panel 的 `compatible` 字符串匹配正确的 driver

**第三层：检查背光是否开启**

很多 "黑屏" 实际上是 panel 正常工作但背光没开。

背光控制有两种方式：

1. **PWM 背光**：设备树配置 `pwms` 属性
   ```dts
   backlight: backlight {
       compatible = "pwm-backlight";
       pwms = <&pwm0 0 5000000>;
       brightness-levels = <0 4 8 16 32 64 128 255>;
       default-brightness-level = <6>;
   };
   ```

2. **GPIO 背光**：直接控制 GPIO 电平
   ```dts
   panel {
       backlight = <&backlight>;
   };
   ```

检查背光是否开启：

```bash
cat /sys/class/backlight/backlight/brightness
cat /sys/class/backlight/backlight/max_brightness
```

如果 `brightness` 为 0，手动写入测试：

```bash
echo 128 > /sys/class/backlight/backlight/brightness
```

**第四层：modetest 查询 CRTC / connector / encoder 状态**

`modetest` 是 libdrm 提供的调试工具，可以查看 DRM 资源状态：

```bash
modetest -M rockchip
```

输出示例：

```
Connectors:
id	encoder	status		type	size (mm)	modes	encoders
35	0	connected	DSI	0x0		1	36
  modes:
  name refresh (HDMI) hdisp hss hse htot vdisp vss vse vtot)
  1080x1920 60 1080 ...

CRTCs:
id	fb	pos	size
34	0	(0,0)	(1080x1920)
  #0 1080x1920 60.00 1080 ...
```

关键检查点：
- connector `status` 必须是 `connected`，如果是 `disconnected`，说明 panel driver 没正确报告连接状态
- CRTC 必须有 `mode` 配置，如果 `(0,0)` 且 `fb=0`，说明没有设置 mode
- encoder 必须和 connector 绑定

强制设置一个 mode 测试：

```bash
modetest -M rockchip -s 35:1080x1920  # connector id 35，mode 1080x1920
```

**第五层：检查 VOP 时钟和 DSI 时钟**

VOP 需要 `dclk_vop`（像素时钟），DSI 需要 `dphy_ref` 和 `dphy_cfg` 时钟。

检查时钟频率：

```bash
cat /sys/kernel/debug/clk/clk_summary | grep -E "vop|dsi|dphy"
```

`dclk_vop` 的频率必须满足：

```
dclk_vop = htotal × vtotal × refresh_rate
         = (hdisp + hfp + hsync + hbp) × (vdisp + vfp + vsync + vbp) × 60
```

对于 1080p@60Hz：

```
dclk_vop ≈ (1080 + 24 + 4 + 100) × (1920 + 4 + 2 + 10) × 60
         ≈ 1208 × 1936 × 60
         ≈ 140 MHz
```

如果 `dclk_vop` 频率偏差超过 ±5%，会导致时序不匹配，panel 无法锁定。

**第六层：检查物理链路**

硬件层面：
- DSI 差分对是否接反（D0P/D0N、D1P/D1N）
- 时钟 lane 是否连接
- 地线是否稳定
- 排线长度是否超过 DSI 规范（通常 < 20cm）

用万用表测量 panel 的 VCC 和 IOVCC 电压是否符合规格（通常 1.8V/3.3V）。

**追问 1：modetest 显示 connector status 是 `disconnected`，但硬件上 panel 确实插着，问题在哪？**

**追问回答**：

connector status 由 panel driver 的 `get_modes` 或 `detect` 回调决定。DSI panel 通常是固定连接（non-detachable），driver 应该在 probe 时就设置 `connector->status = connector_status_connected`。

检查 panel driver（`drivers/gpu/drm/panel/panel-xxx.c`）：

```c
static int panel_get_modes(struct drm_panel *panel,
                           struct drm_connector *connector)
{
    ...
    connector->status = connector_status_connected;
    ...
}
```

如果 panel driver 没有设置 `connector_status_connected`，DRM core 会默认报告 `disconnected`。

另一个可能是 panel driver 的 `prepare()` 失败，导致 connector 注册时状态异常。看 `dmesg` 是否有 panel probe 错误。

**追问 2：panel 初始化命令发送成功，背光也开了，但屏幕显示纯色（如全红/全绿），可能是什么问题？**

**追问回答**：

纯色输出说明视频数据通路已经通了，但数据内容不对。可能原因：

1. **pixel format 不匹配**：panel 期望 RGB888，但 VOP 输出 RGB666 或 RGB565。检查设备树 `dsi` 节点的 `dsi,format` 和 panel driver 的 `bus_format`。

2. **framebuffer 内容就是纯色**：测试时写入的 pattern 不对。用 `modetest -M rockchip -s 35:1080x1920 -P` 显示测试 pattern。

3. **VOP plane format 不匹配**：检查 `drm_plane_state->pixel_format` 是否和 framebuffer 一致。

**追问 3：如何确认 DSI 的 HS（高速）模式已经正确启动？**

**追问回答**：

DSI 在初始化命令发送完后，会切换到 HS 模式传输视频流。可以通过以下方式确认：

1. **寄存器读取**（如果有 debugfs 接口）：
   ```bash
   cat /sys/kernel/debug/dri/0/state | grep -i "hs\|lp"
   ```

2. **逻辑分析仪**：抓 DSI data lane 的波形，HS 模式下是差分信号（200~800mV），LP 模式下是单端信号（1.2V）。

3. **内核日志**：DW MIPI DSI driver 在切换到 HS 模式时会打印日志（如果开了 `DRM_DEBUG`）：
   ```c
   dev_dbg(dsi->dev, "switching to HS mode\n");
   ```

---

## Q18. 画面花屏/撕裂/颜色异常怎么排查？

**面试官**：屏幕有显示，但画面花屏、撕裂，或者颜色不对（比如偏色、色带）。这种"半通不通"的问题最麻烦，你怎么定位？

**满分回答**：

花屏/撕裂/颜色异常说明视频数据通路基本通了，但时序、格式或数据对齐有问题。排查五层：CRTC 时序 → DSI 时钟 → pixel format → GEM BO 对齐 → VOP 数据通路。

**第一层：检查 CRTC 时序**

CRTC 时序参数必须和 panel 规格书完全匹配。关键参数：

- `HSA`（Horizontal Sync Active）：行同步宽度
- `HBP`（Horizontal Back Porch）：行后肩
- `HACT`（Horizontal Active）：有效像素（即分辨率宽度）
- `HFP`（Horizontal Front Porch）：行前肩
- 垂直方向对应：`VSA`、`VBP`、`VACT`、`VFP`

这些参数定义在 `struct drm_display_mode`（`include/drm/drm_modes.h`）：

```c
struct drm_display_mode {
    int clock;              /* pixel clock in kHz */
    int hdisplay;           /* HACT */
    int hsync_start;        /* HACT + HFP */
    int hsync_end;          /* HACT + HFP + HSA */
    int htotal;             /* HACT + HFP + HSA + HBP */
    int vdisplay;           /* VACT */
    int vsync_start;        /* VACT + VFP */
    int vsync_end;          /* VACT + VFP + VSA */
    int vtotal;             /* VACT + VFP + VSA + VBP */
    ...
};
```

从 panel 规格书提取时序，填入设备树：

```dts
&dsi_panel {
    panel-timing {
        clock-frequency = <140000000>;
        hactive = <1080>;
        hfront-porch = <24>;
        hsync-len = <4>;
        hback-porch = <100>;
        vactive = <1920>;
        vfront-porch = <4>;
        vsync-len = <2>;
        vback-porch = <10>;
    };
};
```

时序错误的表现：
- `htotal` 太小 → 画面右侧有黑边或花屏
- `htotal` 太大 → 画面被压缩，刷新率降低
- `vsync` 参数错 → 画面上下滚动或撕裂

**第二层：检查 DSI 时钟频率（D-PHY 速率）**

DSI 的 D-PHY 时钟必须满足带宽需求。计算公式：

```
BitRate = (hactive × vactive × refresh × bits_per_pixel) / lane_count
DPHY_Clk = BitRate / 2   /* D-PHY DDR 时钟 */
```

对于 1080×1920@60Hz、RGB888（24bpp）、4 lane：

```
BitRate = (1080 × 1920 × 60 × 24) / 4
        = 746,496,000 bps
        ≈ 746 Mbps per lane
DPHY_Clk = 746 / 2 = 373 MHz
```

DW MIPI DSI driver 中配置时钟的代码（`drivers/gpu/drm/rockchip/dw-mipi-dsi.c`）：

```c
static int dw_mipi_dsi_get_lane_mbps(struct dw_mipi_dsi *dsi,
                                     struct drm_display_mode *mode)
{
    u64 lane_mbps;
    
    lane_mbps = (u64)mode->clock * mode->bpp / dsi->lanes;
    /* mode->clock 单位是 kHz，所以这里要换算 */
    ...
}
```

如果 D-PHY 时钟配置过低，带宽不足，会导致画面丢数据（花屏）。如果过高，可能超出 panel 的 spec 范围。

**第三层：检查 pixel format 是否匹配**

VOP、DSI、Panel 三者的 pixel format 必须一致：

| Format | bits_per_pixel | DRM format |
|--------|---------------|------------|
| RGB888 | 24 | DRM_FORMAT_XRGB8888 |
| RGB666 | 18 | DRM_FORMAT_RGB666 |
| RGB565 | 16 | DRM_FORMAT_RGB565 |

检查点：

1. **Panel driver 的 `bus_format`**：
   ```c
   static const u32 panel_bus_formats[] = {
       MEDIA_BUS_FMT_RGB888_1X24,
   };
   ```

2. **DSI driver 的 `dsi,format`**：
   ```dts
   &dsi {
       dsi,format = <MIPI_DSI_FMT_RGB888>;
   };
   ```

3. **VOP plane 的 `pixel_format`**：
   用户态通过 `DRM_IOCTL_MODE_SETPLANE` 设置，内核检查 `drm_plane_state->pixel_format` 是否被 VOP 支持。

格式不匹配的表现：
- RGB888 → RGB666：颜色偏淡，高色阶丢失
- RGB666 → RGB888：颜色偏浓，低色阶有噪点
- RGB565 → RGB888：严重色带，颜色数从 65536 降到 262144

**第四层：检查 GEM BO 的 stride 和 format 对齐**

GEM BO（Buffer Object）的 stride（行间距）必须满足硬件对齐要求。RK3588 VOP 通常要求 stride 按 64 字节对齐。

`drm_gem_dumb_create()` 中计算 stride（`drivers/gpu/drm/drm_gem.c`）：

```c
static int drm_gem_dumb_create(struct drm_file *file,
                               struct drm_device *dev,
                               struct drm_mode_create_dumb *args)
{
    args->pitch = DIV_ROUND_UP(args->width * args->bpp, 8);
    args->pitch = ALIGN(args->pitch, 64);  /* 64 字节对齐 */
    args->size = args->pitch * args->height;
    ...
}
```

如果 stride 不对齐，VOP 读取 framebuffer 时每行末尾会多读或少读字节，导致画面错位（花屏）。

**第五层：检查 VOP 数据通路**

RK3588 VOP 有多个 overlay plane，如果 plane 配置错误（比如两个 plane 重叠但 z-order 不对），会导致画面混叠。

VOP plane 的 z-order 由 `drm_plane_state->zpos` 决定。RK3588 VOP driver 中（`drivers/gpu/drm/rockchip/rockchip_drm_vop.c`）：

```c
static int vop_plane_atomic_check(struct drm_plane *plane,
                                   struct drm_plane_state *state)
{
    ...
    if (state->zpos < 0 || state->zpos >= VOP_MAX_ZPOS)
        return -EINVAL;
    ...
}
```

检查当前 plane 状态：

```bash
cat /sys/kernel/debug/dri/0/state | grep -A5 "plane"
```

**追问 1：画面水平撕裂（上半屏和下半屏内容不匹配）和垂直撕裂有什么区别？根因分别是什么？**

**追问回答**：

**水平撕裂**（tearing，上下错位）：
- 根因：framebuffer 更新和 VOP 扫描不同步
- 具体：应用正在写新一帧，VOP 的 CRTC 扫描到一半，读到新旧混合的数据
- 解决：启用 VSync（垂直同步），等 VBlank 期间再更新 framebuffer

**垂直撕裂**（左右错位）：
- 根因：DSI 或 CRTC 的 `htotal` 参数错误，导致每行像素数不对
- 具体：VOP 每行输出 1080 像素，但 panel 期望 1090，最后 10 像素被截断或错位到下一行
- 解决：核对 `hdisplay`、`hsync_start`、`hsync_end`、`htotal`

DRM 的 atomic commit 机制天然支持 VSync 同步。`drm_atomic_helper_commit()` 中：

```c
static void drm_atomic_helper_commit(struct drm_device *dev,
                                      struct drm_atomic_state *state,
                                      bool nonblock)
{
    ...
    /* 等待 VBlank */
    ret = drm_crtc_vblank_get(crtc);
    ...
    /* 在 VBlank 中断中应用新配置 */
    drm_crtc_commit_arm(commit);
    ...
}
```

**追问 2：颜色异常但画面结构正确，如何快速定位是 VOP、DSI 还是 Panel 的问题？**

**追问回答**：

快速隔离法：

1. **用 modetest 显示纯色 pattern**：
   ```bash
   modetest -M rockchip -s 35:1080x1920 -P  /* 显示红绿蓝测试图 */
   ```
   如果纯色 pattern 也偏色，说明问题在 VOP 之后的链路（DSI 或 Panel）。

2. **检查 framebuffer 内容**：
   从 `/dev/dri/card0` 读出 framebuffer，确认用户态写入的数据是否正确。

3. **对比不同 format**：
   强制 VOP 输出 RGB565，看颜色是否 "正常但色带严重"。如果是，说明 DSI/Panel 的 RGB888 通路有问题。

4. **寄存器 dump**：
   如果 VOP 有 debugfs 寄存器接口，读取 `WIN0_COLOR_KEY`、`WIN0_FMT` 等寄存器，确认 plane format 配置。

**追问 3：RK3588 VOP 支持哪些 pixel format？如果用户态申请了一个不支持的 format，驱动怎么处理？**

**追问回答**：

RK3588 VOP 支持的 format 定义在 `rockchip_drm_vop.c` 的 `vop_plane_formats[]`：

```c
static const uint32_t vop_plane_formats[] = {
    DRM_FORMAT_XRGB8888,
    DRM_FORMAT_ARGB8888,
    DRM_FORMAT_RGB888,
    DRM_FORMAT_BGR888,
    DRM_FORMAT_RGB565,
    DRM_FORMAT_BGR565,
    DRM_FORMAT_NV12,
    DRM_FORMAT_NV16,
    ...
};
```

用户态通过 `DRM_IOCTL_MODE_SETPLANE` 设置 format 时，VOP driver 的 `vop_plane_atomic_check()` 会检查：

```c
static int vop_plane_atomic_check(struct drm_plane *plane,
                                   struct drm_plane_state *state)
{
    ...
    if (!vop_plane_supports_format(plane, state->pixel_format))
        return -EINVAL;
    ...
}
```

如果不支持，ioctl 返回 `-EINVAL`，用户态通常 fallback 到 RGB888 或 XRGB8888。

---

## Q19. 多显示输出（HDMI + DSI 同时工作）如何配置？

**面试官**：RK3588 有 4 个 VOP，现在需要 HDMI 和 MIPI DSI 同时输出（比如 HDMI 接显示器，DSI 接触摸屏）。这个多显示配置涉及哪些关键点？

**满分回答**：

RK3588 多显示配置的核心是 **VOP 资源分配** + **CRTC/Connector 绑定** + **设备树链路配置**。三层缺一不可。

**第一层：RK3588 VOP 资源分配**

RK3588 有 4 个 VOP（VOP0~VOP3），但每个 VOP 能驱动的物理接口有限制：

| VOP | 支持接口 |
|-----|---------|
| VOP0 | HDMI0、MIPI DSI0、DP0、eDP0 |
| VOP1 | HDMI1、MIPI DSI1、DP1、eDP1 |
| VOP2 | HDMI2、DP2 |
| VOP3 | HDMI3、DP3 |

注意：VOP2/VOP3 不支持 MIPI DSI。如果设备树把 DSI 绑定到 VOP2，驱动会报错。

VOP 资源在设备树中通过 `ports` / `remote-endpoint` 分配：

```dts
&vop0 {
    status = "okay";
    ports {
        vop0_out: port {
            vop0_out_hdmi: endpoint@0 {
                remote-endpoint = <&hdmi_in_vop0>;
            };
            vop0_out_dsi: endpoint@1 {
                remote-endpoint = <&dsi_in_vop0>;
            };
        };
    };
};
```

**第二层：drm_crtc 与 drm_connector 的绑定逻辑**

DRM 中，一个 `drm_crtc` 可以连接多个 `drm_encoder`，每个 `drm_encoder` 连接一个 `drm_connector`。但一个 `drm_crtc` 在同一时刻只能驱动一个主显示链路（虽然可以 clone 模式）。

Rockchip DRM driver 中，VOP 注册为 CRTC，DSI/HDMI 注册为 encoder + connector。

绑定流程（`drivers/gpu/drm/rockchip/rockchip_drm_drv.c`）：

```c
static int rockchip_drm_bind(struct device *dev)
{
    struct rockchip_drm_private *private = dev_get_drvdata(dev);
    struct drm_device *drm_dev = private->drm_dev;
    struct drm_crtc *crtc;
    ...
    
    /* 遍历所有 VOP component，注册为 CRTC */
    for_each_available_child_of_node(np, child) {
        crtc = rockchip_drm_register_crtc(drm_dev, child);
        ...
    }
    
    /* 遍历所有 encoder component（DSI/HDMI），绑定到 CRTC */
    list_for_each_entry(encoder, &drm_dev->mode_config.encoder_list, head) {
        ret = drm_encoder_init(drm_dev, encoder, ...);
        ...
    }
    ...
}
```

**第三层：设备树中多 remote-endpoint 配置**

多显示输出的设备树需要为每个显示链路配置独立的 `remote-endpoint`：

```dts
/* HDMI 链路 */
&hdmi {
    status = "okay";
    ports {
        hdmi_in: port {
            hdmi_in_vop0: endpoint {
                remote-endpoint = <&vop0_out_hdmi>;
            };
        };
    };
};

/* DSI 链路 */
&dsi {
    status = "okay";
    ports {
        dsi_in: port {
            dsi_in_vop0: endpoint {
                remote-endpoint = <&vop0_out_dsi>;
            };
        };
        dsi_out: port {
            dsi_out_panel: endpoint {
                remote-endpoint = <&panel_in_dsi>;
            };
        };
    };
};

/* Panel */
&dsi_panel {
    status = "okay";
    ports {
        panel_in: port {
            panel_in_dsi: endpoint {
                remote-endpoint = <&dsi_out_panel>;
            };
        };
    };
};
```

注意：VOP0 同时连接 HDMI 和 DSI，意味着 VOP0 有两个输出 port。VOP driver 需要支持多 port。

**第四层：rockchip_drm_bind() 中多 CRTC 注册**

Rockchip DRM driver 使用 component 框架管理多 CRTC。每个 VOP 是一个独立的 component，master（rockchip_drm_drv）等待所有 VOP 和 encoder 都 probe 成功后，才执行 `bind()`。

多 CRTC 注册的关键代码：

```c
static struct drm_crtc *rockchip_drm_register_crtc(
                                struct drm_device *drm_dev,
                                struct device_node *np)
{
    struct rockchip_drm_private *private = drm_dev->dev_private;
    struct drm_crtc *crtc;
    ...
    
    crtc = devm_kzalloc(drm_dev->dev, sizeof(*crtc), GFP_KERNEL);
    ...
    
    ret = drm_crtc_init_with_planes(drm_dev, crtc, primary_plane,
                                     cursor_plane, &vop_crtc_funcs, NULL);
    ...
    
    private->crtc[private->num_crtcs++] = crtc;
    ...
}
```

**第五层：常见问题**

1. **VOP 资源冲突**：两个显示链路绑定到同一个 VOP，但 VOP 不支持同时输出两种接口。解决：换 VOP 或分时切换。

2. **时钟共享问题**：HDMI 和 DSI 的时钟源可能共享 PLL。同时输出时，PLL 频率需要满足两者中最高的需求。如果 HDMI 要 4K@60（594MHz），DSI 要 1080p@60（140MHz），PLL 必须能同时输出两个频率，或通过分频器生成。

3. **内存带宽**：多显示输出意味着 VOP 要从 DDR 读取多路 framebuffer。RK3588 的 DDR 带宽要足够，否则会出现画面卡顿。

**追问 1：两个 CRTC 能否共享同一个 framebuffer（GEM BO）？有什么限制？**

**追问回答**：

可以共享，通过 `drm_framebuffer` 实现。同一个 `drm_framebuffer` 可以 attach 到多个 `drm_plane`，每个 plane 属于不同的 CRTC。

限制：
1. **格式必须兼容**：两个 VOP 的 plane 必须支持相同的 pixel format
2. **stride 对齐**：两个 VOP 的对齐要求可能不同，取最大公约数
3. **缓存一致性**：如果两个 VOP 的读取缓存策略不同，可能出现画面不一致

代码层面（`drivers/gpu/drm/drm_framebuffer.c`）：

```c
struct drm_framebuffer *drm_framebuffer_lookup(
                                struct drm_device *dev,
                                struct drm_file *file_priv,
                                u32 id)
{
    ...
    fb = idr_find(&file_priv->object_idr, id);
    if (fb)
        drm_framebuffer_reference(fb);
    ...
}
```

**追问 2：RK3588 的 4 个 VOP 中，VOP2 和 VOP3 为什么不支持 DSI？这是硬件限制还是软件限制？**

**追问回答**：

这是 **硬件限制**。RK3588 的 VOP2/VOP3 内部没有 MIPI DSI 的接口逻辑，只有 HDMI/DP 的接口逻辑。

从 TRM（Technical Reference Manual）看，VOP 的输出接口由内部的 `VO_MUX` 模块控制。VOP0/VOP1 的 `VO_MUX` 可以选通 HDMI/DSI/DP/eDP，而 VOP2/VOP3 的 `VO_MUX` 只能选通 HDMI/DP。

软件层面，Rockchip VOP driver 在 probe 时会检查设备树的 `compatible` 和 `ports` 配置，如果尝试把 DSI 绑定到 VOP2，driver 会报错：

```c
if (vop->id >= 2 && of_device_is_compatible(np, "dsi")) {
    dev_err(dev, "VOP%d does not support DSI\n", vop->id);
    return -EINVAL;
}
```

**追问 3：多显示输出时，DRM 的 atomic commit 如何保证两个 CRTC 的配置同时生效？**

**追问回答**：

DRM atomic commit 的核心是 `drm_atomic_state`，它可以包含多个 CRTC、plane、connector 的状态变更。

用户态（如 Wayland compositor）构造一个 `drm_atomic_state`，同时修改两个 CRTC 的 mode 和 plane 的 framebuffer，然后一次 `ioctl(DRM_IOCTL_MODE_ATOMIC)` 提交。

内核中（`drivers/gpu/drm/drm_atomic.c`）：

```c
int drm_atomic_commit(struct drm_atomic_state *state)
{
    ...
    /* 检查所有对象的 atomic_check */
    for_each_crtc_in_state(state, crtc, crtc_state, i) {
        ret = crtc->funcs->atomic_check(crtc, crtc_state);
        if (ret)
            return ret;
    }
    ...
    /* 提交所有配置 */
    ret = drm_atomic_helper_commit(state, false);
    ...
}
```

`drm_atomic_helper_commit()` 会：
1. 先调用所有 driver 的 `.atomic_check()` 验证合法性
2. 等 VBlank 到来时，同时应用所有 CRTC 的配置
3. 如果任一 CRTC 的 `.atomic_check()` 失败，整个 commit 回滚，保证原子性

---

## Q20. DSI Panel 的休眠/唤醒流程

**面试官**：系统进入休眠（suspend）后，DSI panel 怎么关？唤醒（resume）后怎么恢复显示？请详细讲 panel driver 和 DRM framework 的协作流程。

**满分回答**：

DSI Panel 的休眠/唤醒涉及 **panel driver 的 prepare/unprepare/enable/disable** + **DRM driver 的 suspend/resume** + **pm_runtime 电源管理** 三层协作。

**第一层：panel_prepare() / panel_unprepare() 上电/断电时序**

`drm_panel` 子系统定义了标准的 panel 电源管理接口（`include/drm/drm_panel.h`）：

```c
struct drm_panel_funcs {
    int (*disable)(struct drm_panel *panel);
    int (*unprepare)(struct drm_panel *panel);
    int (*prepare)(struct drm_panel *panel);
    int (*enable)(struct drm_panel *panel);
    int (*get_modes)(struct drm_panel *panel,
                     struct drm_connector *connector);
};
```

- `prepare()`：上电时序（reset → power-on → 延时 → 发送 init_cmds）
- `unprepare()`：下电时序（发送 sleep 命令 → 关电源 → 拉低 reset）
- `enable()`：开启背光
- `disable()`：关闭背光

典型 panel driver 的实现（`drivers/gpu/drm/panel/panel-xxx.c`）：

```c
static int panel_prepare(struct drm_panel *panel)
{
    struct xxx_panel *priv = to_xxx_panel(panel);
    
    /* 1. 拉低 reset */
    gpiod_set_value(priv->reset_gpio, 1);
    usleep_range(1000, 2000);
    
    /* 2. 开启电源（AVDD/IOVCC） */
    regulator_enable(priv->supply);
    usleep_range(5000, 10000);
    
    /* 3. 释放 reset */
    gpiod_set_value(priv->reset_gpio, 0);
    usleep_range(10000, 20000);
    
    /* 4. 发送初始化命令 */
    for (i = 0; i < priv->init_cmds_len; i++) {
        mipi_dsi_dcs_write_buffer(dsi, cmd->data, cmd->len);
        if (cmd->delay_ms)
            msleep(cmd->delay_ms);
    }
    
    return 0;
}

static int panel_unprepare(struct drm_panel *panel)
{
    struct xxx_panel *priv = to_xxx_panel(panel);
    
    /* 1. 发送 sleep 命令 */
    mipi_dsi_dcs_write_buffer(dsi, (u8[]){MIPI_DCS_ENTER_SLEEP_MODE}, 1);
    msleep(120);  /* 等 panel 进入 sleep */
    
    /* 2. 拉低 reset */
    gpiod_set_value(priv->reset_gpio, 1);
    usleep_range(1000, 2000);
    
    /* 3. 关闭电源 */
    regulator_disable(priv->supply);
    
    return 0;
}
```

**第二层：panel_enable() / panel_disable() 背光控制**

背光控制通常通过 PWM 或 GPIO 实现：

```c
static int panel_enable(struct drm_panel *panel)
{
    struct xxx_panel *priv = to_xxx_panel(panel);
    
    /* 开启背光 */
    if (priv->backlight)
        backlight_device_set_brightness(priv->backlight, priv->brightness);
    
    return 0;
}

static int panel_disable(struct drm_panel *panel)
{
    struct xxx_panel *priv = to_xxx_panel(panel);
    
    /* 关闭背光 */
    if (priv->backlight)
        backlight_device_set_brightness(priv->backlight, 0);
    
    return 0;
}
```

**第三层：系统休眠时 VOP 和 DSI 的 suspend / resume**

系统休眠时，DRM driver 的 `suspend` 回调被调用。Rockchip DRM driver 中（`drivers/gpu/drm/rockchip/rockchip_drm_drv.c`）：

```c
static int rockchip_drm_suspend(struct device *dev)
{
    struct rockchip_drm_private *private = dev_get_drvdata(dev);
    struct drm_device *drm_dev = private->drm_dev;
    
    /* 1. 通知所有 connector 断开 */
    drm_connector_list_iter_begin(drm_dev, &iter);
    drm_for_each_connector_iter(connector, &iter) {
        if (connector->funcs->early_unregister)
            connector->funcs->early_unregister(connector);
    }
    drm_connector_list_iter_end(&iter);
    
    /* 2. 关闭所有 CRTC */
    drm_for_each_crtc(crtc, drm_dev) {
        struct drm_crtc_state *crtc_state = crtc->state;
        if (crtc_state->active) {
            crtc->funcs->disable(crtc);
        }
    }
    
    /* 3. 关闭 VOP 时钟 */
    rockchip_drm_disable_clk(private);
    
    return 0;
}
```

唤醒时 `resume` 回调：

```c
static int rockchip_drm_resume(struct device *dev)
{
    struct rockchip_drm_private *private = dev_get_drvdata(dev);
    struct drm_device *drm_dev = private->drm_dev;
    
    /* 1. 恢复 VOP 时钟 */
    rockchip_drm_enable_clk(private);
    
    /* 2. 重新启用 CRTC */
    drm_for_each_crtc(crtc, drm_dev) {
        if (crtc->state->active)
            crtc->funcs->atomic_enable(crtc, crtc->state);
    }
    
    /* 3. 通知 connector 重新连接 */
    drm_connector_list_iter_begin(drm_dev, &iter);
    drm_for_each_connector_iter(connector, &iter) {
        if (connector->funcs->late_register)
            connector->funcs->late_register(connector);
    }
    drm_connector_list_iter_end(&iter);
    
    return 0;
}
```

**第四层：pm_runtime 在 DRM 中的应用**

`pm_runtime` 是 Linux 的运行时电源管理框架，DRM driver 可以用它实现按需开关电源。

Rockchip VOP driver 中（`drivers/gpu/drm/rockchip/rockchip_drm_vop.c`）：

```c
static int vop_runtime_suspend(struct device *dev)
{
    struct vop *vop = dev_get_drvdata(dev);
    
    clk_disable_unprepare(vop->hclk);
    clk_disable_unprepare(vop->dclk);
    clk_disable_unprepare(vop->aclk);
    
    return 0;
}

static int vop_runtime_resume(struct device *dev)
{
    struct vop *vop = dev_get_drvdata(dev);
    
    clk_prepare_enable(vop->aclk);
    clk_prepare_enable(vop->dclk);
    clk_prepare_enable(vop->hclk);
    
    return 0;
}

static const struct dev_pm_ops vop_pm_ops = {
    SET_RUNTIME_PM_OPS(vop_runtime_suspend, vop_runtime_resume, NULL)
    SET_SYSTEM_SLEEP_PM_OPS(pm_runtime_force_suspend,
                            pm_runtime_force_resume)
};
```

当 CRTC 没有 active 的 plane 时，`pm_runtime_put()` 自动降低功耗；当有新的 atomic commit 时，`pm_runtime_get_sync()` 自动恢复。

**第五层：唤醒后画面恢复失败的排查**

常见问题：

1. **panel 初始化命令丢失**：休眠时 `unprepare()` 发送了 sleep 命令，唤醒时 `prepare()` 没有重新发送 init_cmds。检查 panel driver 的 `prepare()` 是否完整。

2. **背光未恢复**：`enable()` 没有被调用。检查 DRM atomic commit 是否重新触发了 `enable()`。

3. **VOP 时钟未恢复**：`resume()` 中 `clk_prepare_enable()` 失败。检查时钟树配置。

4. **DSI host 未复位**：DW MIPI DSI 在休眠时需要复位，唤醒时需要重新初始化。检查 `dw_mipi_dsi_suspend()` / `dw_mipi_dsi_resume()`。

排查方法：

```bash
# 休眠前记录状态
cat /sys/kernel/debug/dri/0/state > /tmp/drm_before_suspend

# 唤醒后对比
cat /sys/kernel/debug/dri/0/state > /tmp/drm_after_resume
diff /tmp/drm_before_suspend /tmp/drm_after_resume
```

**追问 1：panel 的 `prepare()` 和 `enable()` 有什么区别？为什么分成两步？**

**追问回答**：

`prepare()` 和 `enable()` 分离是为了支持 **panel 上电但背光不开** 的场景。

典型场景：
- 系统启动时，先 `prepare()` 初始化 panel，等图形系统准备好后再 `enable()` 开背光，避免用户看到花屏
- 休眠唤醒时，`prepare()` 恢复 panel 状态，`enable()` 等用户输入后再开背光

DRM core 的调用顺序（`drivers/gpu/drm/drm_panel.c`）：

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

**追问 2：系统休眠时，DSI host controller（DW MIPI DSI）需要做什么特殊处理？**

**追问回答**：

DW MIPI DSI 在休眠时需要：

1. **停止视频流**：`dw_mipi_dsi_video_mode_disable()`
2. **关闭 D-PHY**：`dw_mipi_dsi_dphy_shutdown()`
3. **关闭时钟**：`clk_disable_unprepare(dsi->dphy_ref_clk)`

唤醒时反向操作：

1. **恢复时钟**：`clk_prepare_enable(dsi->dphy_ref_clk)`
2. **初始化 D-PHY**：`dw_mipi_dsi_dphy_init()`
3. **重新配置视频模式**：`dw_mipi_dsi_video_mode_config()`
4. **启动视频流**：`dw_mipi_dsi_video_mode_enable()`

代码（`drivers/gpu/drm/rockchip/dw-mipi-dsi.c`）：

```c
static int dw_mipi_dsi_suspend(struct device *dev)
{
    struct dw_mipi_dsi *dsi = dev_get_drvdata(dev);
    
    dw_mipi_dsi_video_mode_disable(dsi);
    dw_mipi_dsi_dphy_shutdown(dsi);
    clk_disable_unprepare(dsi->dphy_ref_clk);
    clk_disable_unprepare(dsi->pclk);
    
    return 0;
}

static int dw_mipi_dsi_resume(struct device *dev)
{
    struct dw_mipi_dsi *dsi = dev_get_drvdata(dev);
    
    clk_prepare_enable(dsi->pclk);
    clk_prepare_enable(dsi->dphy_ref_clk);
    dw_mipi_dsi_dphy_init(dsi);
    dw_mipi_dsi_video_mode_config(dsi);
    dw_mipi_dsi_video_mode_enable(dsi);
    
    return 0;
}
```

**追问 3：如果唤醒后画面出现 "闪一下旧画面再刷新" 的现象，根因是什么？怎么解决？**

**追问回答**：

这是 **framebuffer 内容未更新** 导致的。

根因：休眠前 GPU/compositor 写的最后一帧还在 DDR 中，唤醒后 VOP 立即开始扫描这帧旧数据，等 compositor 恢复后才写入新数据。

解决：

1. **休眠前清屏**：在 `rockchip_drm_suspend()` 中，强制把 framebuffer 填黑
   ```c
   memset(fb->vaddr, 0, fb->size);
   ```

2. **唤醒后延迟显示**：`resume()` 中先等 compositor 绘制一帧新内容，再 `enable()` 背光

3. **使用双缓冲**：唤醒时先切换到 blank buffer，等新帧准备好再切换回来

---

> 🔮 元一 · 技术面 — 本文件为 Linux 嵌入式 DRM + MIPI DSI 面试指南 Part 3d（Q16~Q20），覆盖调试实战与多显示配置。完整指南包含 Part 1（基础理论）、Part 2a（DRM 核心源码）、Part 2b（RK3588 VOP + MIPI DSI 驱动源码）、Part 3a（Q1~Q5）、Part 3b（Q6~Q10）、Part 3c（Q11~Q15）与本文件。

# Linux 嵌入式 Camera 面试指南 — Part 4：RK3588 实战链路

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从零开始打通 RK3588 Camera 完整链路 —— 硬件接线 → 设备树配置 → 驱动编译加载 → 应用层验证 → 调试排障
> **深度要求**：所有命令可直接执行，所有配置可直接复制，所有问题有根因分析
> **硬件基线**：正点原子 ATK-RK3588 开发板 + IMX219（2-lane）/ OV5647（2-lane）
> **内核基线**：Linux 6.x + RK3588 SDK 设备树

---

## 0. 本部分知识结构

```
硬件接线确认
    │
    ▼
┌─────────────────────────────────────────┐
│  设备树配置（DTS）                       │
│  i2c1 → sensor → csi2_dphy0 → rkcif   │
│  endpoint / remote-endpoint 连接关系     │
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  驱动编译与加载                          │
│  make dtbs / insmod / dmesg 验证         │
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  应用层验证                              │
│  v4l2-ctl / media-ctl / 抓帧测试        │
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  调试与排障                              │
│  dmesg / i2c / gpio / 性能监控          │
└─────────────────────────────────────────┘
```

---

## 1. 硬件确认

### 1.1 RK3588 开发板 Camera 接口引脚定义

正点原子 ATK-RK3588 开发板提供 **MIPI CSI-2 连接器**，典型引脚定义如下：

```
┌─────────────────────────────────────────────────────────────┐
│                    MIPI CSI-2 连接器（30pin）                │
├─────────┬─────────┬───────────────────────────────────────────┤
│  引脚   │  信号   │  说明                                      │
├─────────┼─────────┼───────────────────────────────────────────┤
│  1, 2   │  3.3V   │  数字电源（DVDD/IOVDD）                    │
│  3, 4   │  2.8V   │  模拟电源（AVDD）                          │
│  5, 6   │  GND    │  地                                        │
│  7, 8   │  D0P    │  MIPI 数据 lane 0 差分对正                 │
│  9, 10  │  D0N    │  MIPI 数据 lane 0 差分对负                 │
│  11, 12 │  D1P    │  MIPI 数据 lane 1 差分对正                 │
│  13, 14 │  D1N    │  MIPI 数据 lane 1 差分对负                 │
│  15, 16 │  CLKP   │  MIPI 时钟差分对正                         │
│  17, 18 │  CLKN   │  MIPI 时钟差分对负                         │
│  19, 20 │  GND    │  地                                        │
│  21     │  SCL    │  I2C 时钟（通常接 i2c1）                   │
│  22     │  SDA    │  I2C 数据                                  │
│  23     │  RESET  │  Sensor 复位 GPIO（GPIO3_C6 等）           │
│  24     │  PWDN   │  Sensor 掉电控制 GPIO（GPIO3_C7 等）       │
│  25     │  MCLK   │  Sensor 主时钟（24MHz，由 RK3588 提供）    │
│  26-30  │  NC/GND │  保留/地                                   │
└─────────┴─────────┴───────────────────────────────────────────┘
```

**关键接线检查清单**：

| 检查项 | 要求 | 常见问题 |
|--------|------|----------|
| MIPI 差分对 | 100Ω 差分阻抗，等长布线（< 5mm 差） | 线长不等导致眼图恶化 |
| I2C 上拉 | 1.8K~4.7KΩ 上拉电阻 | 无上拉导致 I2C 通信失败 |
| MCLK 时钟 | 24MHz，幅度 1.8V/2.8V 视 sensor 要求 | 频率偏差导致 sensor PLL 失锁 |
| 电源时序 | AVDD 先上，DVDD/IOVDD 后上 | 时序错误导致 sensor 不响应 |
| RESET 极性 | 低电平复位，高电平工作 | 极性反了 sensor 一直处于复位 |

### 1.2 Sensor 选型对比

| 参数 | IMX219 | OV5647 | IMX415 | 备注 |
|------|--------|--------|--------|------|
| 分辨率 | 8MP (3280×2464) | 5MP (2592×1944) | 8MP (3864×2192) | 实际常用 1080p/4K |
| MIPI lane | 2/4 | 2 | 2/4 | RK3588 支持 4-lane |
| 数据格式 | RAW10 | RAW10 | RAW10 | ISP 需要 Bayer RAW |
| I2C 地址 | 0x10 | 0x36 | 0x1A | 设备树需匹配 |
| 主时钟 | 24MHz | 25MHz | 24MHz | 需确认 RK3588 能否提供 |
| 驱动位置 | `drivers/media/i2c/imx219.c` | `drivers/media/i2c/ov5647.c` | `drivers/media/i2c/imx415.c` | 主线内核 |
| 兼容性 | Raspberry Pi Cam V2 | Raspberry Pi Cam V1 | 工业模组 | 开发板常见 |

**推荐入门选择**：IMX219（Raspberry Pi Camera V2），驱动成熟、文档齐全、社区支持好。

### 1.3 硬件接线实物图

```
ATK-RK3588 开发板                    IMX219 模组
┌──────────────────┐                ┌──────────────────┐
│                  │                │                  │
│  MIPI CSI-2      │◄────D0P/D0N───►│  MIPI CSI-2 TX   │
│  连接器          │◄────D1P/D1N───►│  (2 lane)        │
│  (30pin)         │◄────CLKP/CLKN──►│                  │
│                  │◄────SCL────────►│  I2C 从设备      │
│                  │◄────SDA────────►│  (addr: 0x10)    │
│                  │◄────RESET──────►│  复位控制        │
│                  │◄────PWDN───────►│  掉电控制        │
│                  │◄────MCLK───────►│  24MHz 时钟输入  │
│                  │◄────3.3V───────►│  数字电源        │
│                  │◄────2.8V───────►│  模拟电源        │
│                  │◄────GND────────►│  地              │
│                  │                │                  │
└──────────────────┘                └──────────────────┘
```

---

## 2. 设备树配置

### 2.1 完整设备树节点示例（IMX219 2-lane）

以下设备树片段基于 **RK3588 SDK 设备树**，可直接复制到 `arch/arm64/boot/dts/rockchip/rk3588-atk.dts` 或对应的板级 dts 中。

```dts
/* arch/arm64/boot/dts/rockchip/rk3588-atk.dts */

/ {
	/* 摄像头相关 GPIO 定义 */
	camera_pwdn_gpio: camera-pwdn-gpio {
		compatible = "regulator-fixed";
		gpio = <&gpio3 RK_PC7 GPIO_ACTIVE_HIGH>;
		pinctrl-names = "default";
		pinctrl-0 = <&camera_pwdn_pin>;
		regulator-name = "camera_pwdn";
		regulator-always-on;
		regulator-boot-on;
		enable-active-high;
	};

	camera_rst_gpio: camera-rst-gpio {
		compatible = "regulator-fixed";
		gpio = <&gpio3 RK_PC6 GPIO_ACTIVE_LOW>;
		pinctrl-names = "default";
		pinctrl-0 = <&camera_rst_pin>;
		regulator-name = "camera_rst";
		regulator-always-on;
		regulator-boot-on;
		enable-active-low;
	};
};

&pinctrl {
	camera {
		camera_pwdn_pin: camera-pwdn-pin {
			rockchip,pins = <3 RK_PC7 RK_FUNC_GPIO &pcfg_pull_none>;
		};

		camera_rst_pin: camera-rst-pin {
			rockchip,pins = <3 RK_PC6 RK_FUNC_GPIO &pcfg_pull_none>;
		};
	};
};

/* I2C1 总线 —— 连接 camera sensor */
&i2c1 {
	status = "okay";
	pinctrl-names = "default";
	pinctrl-0 = <&i2c1m0_xfer>;

	/* IMX219 Camera Sensor */
	imx219: camera-sensor@10 {
		compatible = "sony,imx219";
		reg = <0x10>;                          /* I2C 从地址 */
		status = "okay";

		/* 时钟 */
		clocks = <&cru CLK_MIPI_CAMERAOUT_M0>; /* MCLK 时钟源 */
		clock-names = "xclk";
		assigned-clocks = <&cru CLK_MIPI_CAMERAOUT_M0>;
		assigned-clock-rates = <24000000>;      /* 24MHz */

		/* 电源 */
		avdd-supply = <&vcc2v8_dvp>;           /* 2.8V 模拟电源 */
		dovdd-supply = <&vcc1v8_dvp>;           /* 1.8V IO 电源 */
		dvdd-supply = <&vcc1v2_dvp>;            /* 1.2V 数字电源 */

		/* GPIO 控制 */
		reset-gpios = <&gpio3 RK_PC6 GPIO_ACTIVE_LOW>;
		pwdn-gpios = <&gpio3 RK_PC7 GPIO_ACTIVE_HIGH>;

		/* MIPI 端口定义 */
		port {
			imx219_out: endpoint {
				remote-endpoint = <&dphy0_in>; /* 连接到 CSI2 DPHY0 */
				data-lanes = <1 2>;           /* 使用 lane 1, 2（2-lane 模式） */
				link-frequency = <456000000>; /* 456MHz 每 lane */
			};
		};
	};
};

/* MIPI CSI2 D-PHY0 —— 物理层接收器 */
&csi2_dphy0 {
	status = "okay";

	/* D-PHY 模式 */
	ports {
		#address-cells = <1>;
		#size-cells = <0>;

		/* port@0: 输入端，连接 sensor */
		port@0 {
			reg = <0>;
			#address-cells = <1>;
			#size-cells = <0>;

			dphy0_in: endpoint@0 {
				reg = <0>;
				remote-endpoint = <&imx219_out>; /* 连接 IMX219 */
			};
		};

		/* port@1: 输出端，连接 CIF */
		port@1 {
			reg = <1>;
			#address-cells = <1>;
			#size-cells = <0>;

			dphy0_out: endpoint@0 {
				reg = <0>;
				remote-endpoint = <&cif_mipi_in>; /* 连接 CIF */
			};
		};
	};
};

/* CIF (Camera Interface) —— 图像数据接收 */
&rkcif {
	status = "okay";

	/* CIF 端口 */
	port {
		cif_mipi_in: endpoint {
			remote-endpoint = <&dphy0_out>; /* 连接 D-PHY0 */
			bus-type = <5>;                  /* MIPI CSI-2 */
			data-lanes = <1 2>;              /* 2 lane */
		};
	};
};

/* ISP1 —— 图像信号处理（可选，如需 ISP 处理） */
&rkisp1 {
	status = "okay";

	/* ISP 端口，连接 CIF 输出 */
	port {
		isp_in: endpoint {
			remote-endpoint = <&cif_mipi_out>; /* 连接 CIF 输出 */
		};
	};
};

/* 如需 CIF 输出到 ISP，添加 CIF 输出端口 */
&rkcif {
	/* ... 上述配置 ... */

	/* 添加输出端口到 ISP */
	ports {
		port@1 {
			reg = <1>;
			cif_mipi_out: endpoint {
				remote-endpoint = <&isp_in>;
			};
		};
	};
};
```

### 2.2 设备树节点关系图

```
┌─────────────────────────────────────────────────────────────────────┐
│                         设备树连接拓扑                               │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  ┌──────────────┐                                                   │
│  │   IMX219     │  sony,imx219                                      │
│  │  (sensor)    │  reg = <0x10>                                     │
│  │              │  reset-gpios = <&gpio3 RK_PC6 GPIO_ACTIVE_LOW>   │
│  │              │  pwdn-gpios = <&gpio3 RK_PC7 GPIO_ACTIVE_HIGH>   │
│  │   port       │  clocks = <&cru CLK_MIPI_CAMERAOUT_M0>            │
│  │    │         │  assigned-clock-rates = <24000000>               │
│  └────┼─────────┘                                                   │
│       │ imx219_out                                                  │
│       │ remote-endpoint = <&dphy0_in>                                │
│       │ data-lanes = <1 2>                                           │
│       │ link-frequency = <456000000>                                 │
│       ▼                                                             │
│  ┌──────────────┐                                                   │
│  │ csi2_dphy0   │  MIPI D-PHY 物理层接收器                           │
│  │  (D-PHY RX)  │                                                   │
│  │              │  port@0 (输入): dphy0_in ← imx219_out             │
│  │              │  port@1 (输出): dphy0_out → cif_mipi_in          │
│  └────┼─────────┘                                                   │
│       │ dphy0_out                                                   │
│       │ remote-endpoint = <&cif_mipi_in>                              │
│       ▼                                                             │
│  ┌──────────────┐                                                   │
│  │    rkcif     │  Camera Interface (CIF)                            │
│  │  (接收器)    │  负责 MIPI 数据包解析、DMA 写入 DDR               │
│  │              │  port: cif_mipi_in ← dphy0_out                    │
│  │              │  bus-type = <5> (MIPI CSI-2)                       │
│  │              │  data-lanes = <1 2>                                │
│  └────┼─────────┘                                                   │
│       │                                                             │
│       │ (可选) cif_mipi_out → isp_in                                 │
│       ▼                                                             │
│  ┌──────────────┐                                                   │
│  │   rkisp1     │  ISP 图像信号处理（Demosaic、AWB、AE 等）          │
│  │  (处理器)    │  port: isp_in ← cif_mipi_out                      │
│  └──────────────┘                                                   │
│                                                                     │
└─────────────────────────────────────────────────────────────────────┘
```

### 2.3 关键属性说明

| 属性 | 位置 | 含义 | 示例值 |
|------|------|------|--------|
| `reg` | `&i2c1` 子节点 | I2C 从设备地址 | `<0x10>` (IMX219) |
| `reset-gpios` | sensor 节点 | 复位 GPIO，低电平有效 | `<&gpio3 RK_PC6 GPIO_ACTIVE_LOW>` |
| `pwdn-gpios` | sensor 节点 | 掉电 GPIO，高电平有效 | `<&gpio3 RK_PC7 GPIO_ACTIVE_HIGH>` |
| `clocks` | sensor 节点 | MCLK 时钟源 | `<&cru CLK_MIPI_CAMERAOUT_M0>` |
| `assigned-clock-rates` | sensor 节点 | MCLK 频率 | `<24000000>` (24MHz) |
| `data-lanes` | endpoint | 使用的 MIPI lane | `<1 2>` (lane 1,2) |
| `link-frequency` | endpoint | 每 lane 数据率 | `<456000000>` (456MHz) |
| `remote-endpoint` | endpoint | 连接的对端 endpoint | `<&dphy0_in>` |
| `bus-type` | endpoint | 总线类型 | `<5>` = MIPI CSI-2 |

**MIPI lane 编号规则**：
- `data-lanes = <1 2>` 表示使用 lane 1 和 lane 2（2-lane 模式）
- `data-lanes = <1 2 3 4>` 表示使用 lane 1~4（4-lane 模式）
- lane 编号从 1 开始，不是从 0 开始

**Link Frequency 计算**：
```
IMX219 2-lane 模式：
  有效数据率 = 3280 × 2464 × 30fps × 10bit ≈ 2.42 Gbps
  每 lane 速率 = 2.42 / 2 = 1.21 Gbps
  实际配置 = 456MHz × 2 (DDR) = 912Mbps/lane
  总带宽 = 912 × 2 = 1.824 Gbps > 2.42 Gbps（满足）

IMX219 4-lane 模式：
  每 lane 速率 = 364MHz × 2 = 728Mbps/lane
  总带宽 = 728 × 4 = 2.912 Gbps > 2.42 Gbps（满足）
```

### 2.4 OV5647 设备树差异点

```dts
&i2c1 {
	/* OV5647 替代 IMX219 */
	ov5647: camera-sensor@36 {
		compatible = "ovti,ov5647";
		reg = <0x36>;                          /* I2C 地址不同 */
		status = "okay";

		clocks = <&cru CLK_MIPI_CAMERAOUT_M0>;
		clock-names = "xclk";
		assigned-clocks = <&cru CLK_MIPI_CAMERAOUT_M0>;
		assigned-clock-rates = <25000000>;      /* OV5647 需要 25MHz */

		/* OV5647 无独立 DVDD，通常只有 AVDD + DOVDD */
		avdd-supply = <&vcc2v8_dvp>;
		dovdd-supply = <&vcc1v8_dvp>;
		/* dvdd-supply 不需要 */

		reset-gpios = <&gpio3 RK_PC6 GPIO_ACTIVE_LOW>;
		pwdn-gpios = <&gpio3 RK_PC7 GPIO_ACTIVE_HIGH>;

		port {
			ov5647_out: endpoint {
				remote-endpoint = <&dphy0_in>;
				data-lanes = <1 2>;
				link-frequency = <420000000>; /* OV5647 典型 420MHz */
			};
		};
	};
};
```

---

## 3. 驱动编译与加载

### 3.1 内核配置检查

**步骤 1：确认必要配置已启用**

```bash
# 进入内核源码目录
cd /path/to/rk3588-sdk/kernel

# 检查 CIF 驱动配置
grep CONFIG_VIDEO_ROCKCHIP_CIF .config
# 应输出: CONFIG_VIDEO_ROCKCHIP_CIF=y 或 =m

# 检查 ISP 驱动配置
grep CONFIG_VIDEO_ROCKCHIP_ISP1 .config
# 应输出: CONFIG_VIDEO_ROCKCHIP_ISP1=y 或 =m

# 检查 sensor 驱动配置
grep CONFIG_VIDEO_IMX219 .config
# 应输出: CONFIG_VIDEO_IMX219=y 或 =m

grep CONFIG_VIDEO_OV5647 .config
# 应输出: CONFIG_VIDEO_OV5647=y 或 =m

# 检查 V4L2 和 Media Controller 基础配置
grep CONFIG_VIDEO_V4L2_SUBDEV_API .config
# 应输出: CONFIG_VIDEO_V4L2_SUBDEV_API=y

grep CONFIG_MEDIA_CONTROLLER .config
# 应输出: CONFIG_MEDIA_CONTROLLER=y
```

**步骤 2：如未启用，通过 menuconfig 开启**

```bash
make ARCH=arm64 menuconfig

# 导航路径：
# Device Drivers → Multimedia support → Video capture adapters
#   → Rockchip CIF Camera Interface  → <*> (built-in) 或 <M> (module)
#   → Rockchip ISP1 driver          → <*> 或 <M>
#
# Device Drivers → Multimedia support → I2C Encoders, decoders, sensors and other helper chips
#   → Sony IMX219 sensor support    → <*> 或 <M>
#   → OmniVision OV5647 sensor support → <*> 或 <M>
```

### 3.2 编译命令

```bash
# 设置交叉编译工具链
export CROSS_COMPILE=aarch64-linux-gnu-
export ARCH=arm64

# 编译设备树（修改 dts 后必须执行）
make dtbs -j$(nproc)

# 编译内核模块（如驱动配置为 =m）
make modules -j$(nproc)

# 编译完整内核（如需）
make -j$(nproc)

# 安装模块到目标根文件系统
make modules_install INSTALL_MOD_PATH=/path/to/rootfs

# 复制设备树到 boot 分区
cp arch/arm64/boot/dts/rockchip/rk3588-atk.dtb /path/to/boot/
```

**编译产物检查**：

```bash
# 检查 CIF 驱动是否编译成功
ls drivers/media/platform/rockchip/rkcif/rkcif.ko 2>/dev/null || \
  grep "rkcif" arch/arm64/boot/Image | head -5

# 检查 ISP 驱动
ls drivers/media/platform/rockchip/rkisp1/rkisp1.ko 2>/dev/null || \
  grep "rkisp1" arch/arm64/boot/Image | head -5

# 检查 sensor 驱动
ls drivers/media/i2c/imx219.ko 2>/dev/null || \
  grep "imx219" arch/arm64/boot/Image | head -5
```

### 3.3 模块加载顺序

**如驱动编译为模块（=m），按以下顺序加载**：

```bash
# 步骤 1：加载 CIF 驱动（必须先于 sensor）
insmod /lib/modules/$(uname -r)/kernel/drivers/media/platform/rockchip/rkcif/rkcif.ko
# 或: modprobe rkcif

# 步骤 2：加载 ISP 驱动（如需 ISP 处理）
insmod /lib/modules/$(uname -r)/kernel/drivers/media/platform/rockchip/rkisp1/rkisp1.ko
# 或: modprobe rkisp1

# 步骤 3：加载 sensor 驱动（最后加载，触发 probe）
insmod /lib/modules/$(uname -r)/kernel/drivers/media/i2c/imx219.ko
# 或: modprobe imx219
```

**加载顺序原理**：
```
rkcif.ko     → 注册 platform_driver，创建 /dev/mediaX 框架
rkisp1.ko    → 注册 ISP platform_driver，创建 ISP 实体
imx219.ko    → 注册 i2c_driver，触发 i2c_probe
               → 读取 chip ID，注册 v4l2_subdev
               → 触发 async notifier 绑定
               → 建立 media link: imx219 → dphy0 → cif → (isp)
```

### 3.4 dmesg 验证 Probe 成功

```bash
# 查看内核日志
dmesg | grep -iE "rkcif|rkisp|imx219|ov5647|csi|dphy"
```

**成功的标志输出**：

```
[   12.345678] rkcif rkcif: rkcif_probe() success
[   12.345789] rkcif rkcif: registered /dev/media0
[   12.456789] rkisp1 rkisp1-vir0: rkisp1_probe() success
[   12.456890] rkisp1 rkisp1-vir0: registered /dev/media1
[   12.567890] i2c i2c-1: new_device: Instantiated device imx219 at 0x10
[   12.678901] imx219 1-0010: imx219_probe() started
[   12.678902] imx219 1-0010: chip id: 0219
[   12.789012] imx219 1-0010: imx219_init_controls() success
[   12.789123] imx219 1-0010: registered sensor sub-device
[   12.890123] rkcif rkcif: async notifier bound: imx219 1-0010
[   12.890234] rkcif rkcif: media link established: imx219 → dphy0 → cif
```

**关键检查点**：

| 日志关键词 | 含义 | 失败表现 |
|-----------|------|----------|
| `rkcif_probe() success` | CIF 驱动加载成功 | 无此日志 → 设备树缺失 `&rkcif` 节点 |
| `registered /dev/media0` | Media 设备创建成功 | 无此日志 → Media Controller 未启用 |
| `chip id: 0219` | Sensor I2C 通信正常 | 读取失败 → I2C 地址错误或硬件未连接 |
| `async notifier bound` | Sensor 与 CIF 绑定成功 | 无此日志 → endpoint 连接配置错误 |
| `media link established` | Pipeline 链路完整 | 无此日志 → remote-endpoint 不匹配 |

---

## 4. 应用层验证

### 4.1 设备节点检查

```bash
# 步骤 1：列出所有 video 设备
ls -la /dev/video*
# 预期输出：
# crw-rw---- 1 root video 81, 0 May  2 10:00 /dev/video0
# crw-rw---- 1 root video 81, 1 May  2 10:00 /dev/video1

# 步骤 2：列出所有 media 设备
ls -la /dev/media*
# 预期输出：
# crw-rw---- 1 root video 236, 0 May  2 10:00 /dev/media0
# crw-rw---- 1 root video 236, 1 May  2 10:00 /dev/media1

# 步骤 3：确认设备节点权限
ls -la /sys/class/video4linux/
# 应显示 video0、video1 等链接
```

### 4.2 v4l2-ctl 基础查询

```bash
# 步骤 1：查看设备能力
v4l2-ctl -d /dev/video0 --all

# 预期输出关键信息：
# Driver Info:
# 	Driver name      : rkcif
# 	Card type        : rkcif_mipi
# 	Bus info         : platform:rkcif
# 	Driver version   : 6.1.0
# 	Capabilities     : 0x84201000
# 		Video Capture Multiplanar
# 		Streaming
# 		Extended Pix Format
# 		Device Capabilities
# 	Device Caps      : 0x04201000
# 		Video Capture Multiplanar
# 		Streaming
# 		Extended Pix Format
```

```bash
# 步骤 2：列出支持的格式
v4l2-ctl -d /dev/video0 --list-formats

# 预期输出：
# ioctl: VIDIOC_ENUM_FMT
# 	Type: Video Capture Multiplanar
# 	[0]: 'RG10' (10-bit Bayer RGRG/GBGB)
# 	[1]: 'BG10' (10-bit Bayer BGBG/GRGR)
# 	[2]: 'GB10' (10-bit Bayer GBGB/RGRG)
# 	[3]: 'BA10' (10-bit Bayer GRGR/BGBG)
```

```bash
# 步骤 3：列出所有帧大小和帧率
v4l2-ctl -d /dev/video0 --list-formats-ext

# 预期输出：
# 	[0]: 'RG10' (10-bit Bayer RGRG/GBGB)
# 		Size: Discrete 3280x2464
# 			Interval: Discrete 0.033s (30.000 fps)
# 		Size: Discrete 1920x1080
# 			Interval: Discrete 0.017s (60.000 fps)
# 		Size: Discrete 1640x1232
# 			Interval: Discrete 0.017s (60.000 fps)
```

### 4.3 设置格式并抓取单帧

```bash
# 步骤 1：设置视频格式（1080p, RAW10 Bayer）
v4l2-ctl -d /dev/video0 \
  --set-fmt-video=width=1920,height=1080,pixelformat=RG10

# 验证设置
v4l2-ctl -d /dev/video0 --get-fmt-video

# 步骤 2：抓取一帧到文件（MMAP 模式）
v4l2-ctl -d /dev/video0 \
  --stream-mmap \
  --stream-count=1 \
  --stream-to=frame_1920x1080_RG10.raw

# 步骤 3：检查文件大小
ls -la frame_1920x1080_RG10.raw
# 预期大小：1920 × 1080 × 10bit / 8 = 2,592,000 字节 (约 2.5MB)

# 步骤 4：抓取多帧（3 帧）
v4l2-ctl -d /dev/video0 \
  --stream-mmap \
  --stream-count=3 \
  --stream-to=frames_3x.raw
```

### 4.4 无限抓帧测试（性能验证）

```bash
# 无限抓帧，丢弃数据（测试稳定性）
v4l2-ctl -d /dev/video0 \
  --stream-mmap \
  --stream-count=0 \
  --stream-to=/dev/null

# 按 Ctrl+C 停止

# 带帧率统计的抓帧（部分 v4l2-ctl 版本支持）
v4l2-ctl -d /dev/video0 \
  --stream-mmap \
  --stream-count=100 \
  --stream-to=/dev/null \
  --verbose 2>&1 | grep fps
```

### 4.5 media-ctl 拓扑查询

```bash
# 步骤 1：打印完整拓扑
media-ctl -d /dev/media0 --print-topology

# 预期输出：
# Media controller device /dev/media0 doesn't exist, using /dev/media0
# Topology:
# 	entity 1: rkcif_mipi (2 pads, 2 links)
# 		type: Node subtype: V4L
# 		pad0: Sink
# 			<- "rockchip-mipi-csi2":1 [ENABLED,IMMUTABLE]
# 		pad1: Source
# 			-> "rkisp_mainpath":0 [ENABLED]
# 	entity 2: rockchip-mipi-csi2 (2 pads, 2 links)
# 		...
# 	entity 3: imx219 1-0010 (1 pad, 1 link)
# 		type: V4L subdev subtype: Sensor
# 		pad0: Source
# 			-> "rockchip-mipi-csi2":0 [ENABLED]
```

```bash
# 步骤 2：打印所有 entity 的格式信息
media-ctl -d /dev/media0 --print-dot > topology.dot
# 生成 Graphviz dot 文件，可用 dot 命令转换为图片

dot -Tpng topology.dot -o topology.png
```

### 4.6 media-ctl 格式设置

```bash
# 步骤 1：设置 sensor 输出格式
media-ctl -d /dev/media0 \
  --set-v4l2 '"imx219":0 [fmt:SRGGB10_1X10/1920x1080@1/30]'

# 步骤 2：设置 D-PHY 接收格式
media-ctl -d /dev/media0 \
  --set-v4l2 '"rockchip-mipi-csi2":0 [fmt:SRGGB10_1X10/1920x1080]'

# 步骤 3：设置 CIF 捕获格式
media-ctl -d /dev/media0 \
  --set-v4l2 '"rkcif_mipi":0 [fmt:SRGGB10_1X10/1920x1080]'

# 验证格式一致性
media-ctl -d /dev/media0 --print-topology | grep fmt
```

### 4.7 完整 Pipeline 启动脚本

```bash
#!/bin/bash
# camera_pipeline_start.sh —— RK3588 Camera Pipeline 启动脚本

MEDIA_DEV="/dev/media0"
VIDEO_DEV="/dev/video0"
WIDTH=1920
HEIGHT=1080
FORMAT="SRGGB10_1X10"
FPS=30

echo "=== RK3588 Camera Pipeline 启动 ==="

# 1. 检查设备节点
if [ ! -e "$VIDEO_DEV" ]; then
    echo "错误: $VIDEO_DEV 不存在"
    exit 1
fi

# 2. 设置 sensor 格式
echo "[1/4] 设置 Sensor 格式..."
media-ctl -d "$MEDIA_DEV" \
  --set-v4l2 '"imx219":0 [fmt:'"$FORMAT"'/'"$WIDTH"'x'"$HEIGHT"'@1/'"$FPS"']'

# 3. 设置 pipeline 各节点格式
echo "[2/4] 设置 Pipeline 格式..."
media-ctl -d "$MEDIA_DEV" \
  --set-v4l2 '"rockchip-mipi-csi2":0 [fmt:'"$FORMAT"'/'"$WIDTH"'x'"$HEIGHT"']'
media-ctl -d "$MEDIA_DEV" \
  --set-v4l2 '"rkcif_mipi":0 [fmt:'"$FORMAT"'/'"$WIDTH"'x'"$HEIGHT"']'

# 4. 设置视频设备格式
echo "[3/4] 设置 V4L2 格式..."
v4l2-ctl -d "$VIDEO_DEV" \
  --set-fmt-video=width="$WIDTH",height="$HEIGHT",pixelformat=RG10

# 5. 抓取测试帧
echo "[4/4] 抓取测试帧..."
v4l2-ctl -d "$VIDEO_DEV" \
  --stream-mmap \
  --stream-count=1 \
  --stream-to=/tmp/test_frame.raw

if [ -f /tmp/test_frame.raw ]; then
    SIZE=$(stat -c%s /tmp/test_frame.raw)
    EXPECTED=$((WIDTH * HEIGHT * 10 / 8))
    if [ "$SIZE" -eq "$EXPECTED" ]; then
        echo "成功: 抓取帧大小正确 ($SIZE bytes)"
    else
        echo "警告: 帧大小不匹配 (实际: $SIZE, 预期: $EXPECTED)"
    fi
else
    echo "错误: 抓帧失败"
fi

echo "=== Pipeline 启动完成 ==="
```

---

## 5. 调试命令速查表

### 5.1 内核日志排查

```bash
# 查看 CIF/ISP/Sensor 相关日志
dmesg | grep -iE "rkcif|rkisp|imx219|ov5647|csi|dphy|mipi"

# 实时跟踪日志
journalctl -kf | grep -iE "rkcif|rkisp|imx219"

# 清除旧日志后重新测试
dmesg -C
# ... 执行测试 ...
dmesg | grep -iE "rkcif|rkisp|imx219"
```

### 5.2 I2C 设备检查

```bash
# 扫描 I2C1 总线设备
i2cdetect -y -r 1

# 预期输出（IMX219 地址 0x10）：
#      0  1  2  3  4  5  6  7  8  9  a  b  c  d  e  f
# 00:          -- -- -- -- -- -- -- -- -- -- -- -- --
# 10: 10 -- -- -- -- -- -- -- -- -- -- -- -- -- -- --
# 20: -- -- -- -- -- -- -- -- -- -- -- -- -- -- -- --
# ...

# 读取 IMX219 Chip ID（寄存器 0x0000 = 0x02, 0x0001 = 0x19）
i2cget -y 1 0x10 0x00
# 输出: 0x02
i2cget -y 1 0x10 0x01
# 输出: 0x19

# 批量读取寄存器（需安装 i2c-tools）
i2cdump -y 1 0x10

# 查看 I2C 设备 sysfs
ls /sys/bus/i2c/devices/
# 应显示: 1-0010 (IMX219) 等设备

cat /sys/bus/i2c/devices/1-0010/name
# 输出: imx219
```

### 5.3 GPIO 状态检查

```bash
# 查看 GPIO 状态（需 root）
cat /sys/kernel/debug/gpio

# 预期输出（与 reset/pwdn 相关的 GPIO）：
# gpiochip0: GPIOs 0-31, parent: platform/pinctrl, gpio0:
#  ...
# gpiochip3: GPIOs 96-127, parent: platform/pinctrl, gpio3:
#  gpio-102 (camera_rst          ) out lo    # 复位 GPIO，低电平 = 复位中
#  gpio-103 (camera_pwdn         ) out hi    # 掉电 GPIO，高电平 = 上电

# 手动控制 GPIO 测试（以 GPIO3_C6 = gpio-102 为例）
# 查看 GPIO 编号计算: (bank-1)*32 + pin = (3-1)*32 + 6 = 102

# 导出 GPIO
echo 102 > /sys/class/gpio/export

# 设置为输出
echo out > /sys/class/gpio/gpio102/direction

# 拉低复位（复位 sensor）
echo 0 > /sys/class/gpio/gpio102/value
sleep 0.1
# 拉高释放复位
echo 1 > /sys/class/gpio/gpio102/value

# 取消导出
echo 102 > /sys/class/gpio/unexport
```

### 5.4 时钟检查

```bash
# 查看 MCLK 时钟状态
cat /sys/kernel/debug/clk/clk_summary | grep -i mipi_camera

# 查看具体时钟频率
cat /sys/kernel/debug/clk/clk_summary | grep -iE "camera|mipi|csi"

# 通过 clk 框架查看
cat /sys/kernel/debug/clk/mipi_cameraout_m0/clk_rate
# 应输出: 24000000
```

### 5.5 性能监控

```bash
# CPU 负载监控（抓帧时观察）
top -p $(pgrep -d',' v4l2-ctl)

# DMA 负载监控
cat /sys/kernel/debug/dma_buf/bufinfo

# 内存带宽监控（RK3588 有 PMU）
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq

# 查看中断统计
cat /proc/interrupts | grep -iE "rkcif|rkisp|csi|mipi"

# 查看帧率（通过 v4l2-ctl verbose 模式）
v4l2-ctl -d /dev/video0 --stream-mmap --stream-count=100 --stream-to=/dev/null --verbose 2>&1 | \
  awk '/fps/ {print}'

# 系统整体负载
vmstat 1 10
iostat -x 1 10
```

### 5.6 V4L2 调试信息

```bash
# 查看 V4L2 设备详细信息
v4l2-ctl -d /dev/video0 --all

# 查看 subdev 信息
v4l2-ctl -d /dev/v4l-subdev0 --all 2>/dev/null || \
  v4l2-ctl --list-subdevs

# 查看 buffer 队列状态（需 debugfs）
cat /sys/kernel/debug/v4l2/video0/buffers

# 查看 media 设备实体
media-ctl -d /dev/media0 --print-topology
media-ctl -d /dev/media0 --print-dot
```

---

## 6. 常见问题与解决

### 6.1 /dev/video0 不存在

**现象**：
```bash
ls /dev/video0
# ls: cannot access '/dev/video0': No such file or directory
```

**排查步骤**：

```bash
# 步骤 1：检查设备树是否编译进内核
dmesg | grep -i "rkcif"
# 无输出 → 设备树未正确配置或驱动未编译

# 步骤 2：检查模块是否加载
lsmod | grep -iE "rkcif|rkisp|imx219"
# 无输出 → 模块未加载，执行 modprobe rkcif

# 步骤 3：检查设备树节点状态
cat /proc/device-tree/rkcif/status 2>/dev/null || \
  grep "rkcif" /sys/firmware/devicetree/base/*/status
# 应显示 "okay"

# 步骤 4：检查内核配置
grep CONFIG_VIDEO_ROCKCHIP_CIF /boot/config-$(uname -r)
# 应为 =y 或 =m
```

**根因与解决**：

| 根因 | 检查方法 | 解决 |
|------|----------|------|
| 设备树 `status = "disabled"` | `grep status arch/arm64/boot/dts/rockchip/*.dts` | 改为 `status = "okay"` |
| 驱动未编译 | `grep CONFIG_VIDEO_ROCKCHIP_CIF .config` | 开启配置并重新编译 |
| 模块未加载 | `lsmod \| grep rkcif` | `modprobe rkcif` |
| 依赖模块缺失 | `modprobe --dump-modconfig rkcif` | 加载依赖模块（videobuf2 等） |
| 设备树节点名错误 | 对比 SDK 参考设备树 | 修正 compatible 和节点名 |

### 6.2 有 /dev/video0 但 ioctl 失败

**现象**：
```bash
v4l2-ctl -d /dev/video0 --all
# VIDIOC_QUERYCAP: failed: Input/output error
```

**排查步骤**：

```bash
# 步骤 1：检查 sensor 是否 probe 成功
dmesg | grep -i "imx219"
# 应看到 "chip id: 0219"

# 步骤 2：检查 I2C 通信
i2cdetect -y -r 1
# 应看到 0x10

# 步骤 3：检查 async notifier 是否绑定
dmesg | grep -i "async notifier"
# 应看到 "bound: imx219"

# 步骤 4：检查 media link 是否建立
media-ctl -d /dev/media0 --print-topology
# 应看到 imx219 → dphy0 → cif 链路
```

**根因与解决**：

| 根因 | 检查方法 | 解决 |
|------|----------|------|
| Sensor 未上电 | `cat /sys/kernel/debug/gpio` | 检查电源 GPIO 极性和时序 |
| I2C 地址错误 | `i2cdetect -y 1` | 修正设备树 `reg` 属性 |
| MCLK 未输出 | `cat /sys/kernel/debug/clk/clk_summary` | 检查 clocks 和 assigned-clock-rates |
| endpoint 连接错误 | `media-ctl -p` | 修正 remote-endpoint 指向 |
| sensor 初始化序列失败 | `dmesg \| grep -i "imx219.*error"` | 检查电源稳定后再初始化 |

### 6.3 画面黑屏（无数据输出）

**现象**：抓帧成功但文件全 0 或图像全黑。

**排查步骤**：

```bash
# 步骤 1：确认 sensor 已启动 streaming
dmesg | grep -iE "stream|streaming"
# 应看到 "enable_streams" 成功

# 步骤 2：检查 MIPI lane 配置一致性
# sensor 端:
media-ctl -d /dev/media0 --get-v4l2 '"imx219":0'
# D-PHY 端:
media-ctl -d /dev/media0 --get-v4l2 '"rockchip-mipi-csi2":0'
# 两者格式必须一致

# 步骤 3：检查 MIPI 中断状态
cat /sys/kernel/debug/rkcif/mipi_status 2>/dev/null || \
  dmesg | grep -iE "mipi.*error|fifo.*overflow"

# 步骤 4：测试 sensor test pattern
v4l2-ctl -d /dev/v4l-subdev0 --set-ctrl test_pattern=1 2>/dev/null || \
  v4l2-ctl -d /dev/video0 --set-ctrl test_pattern=1
# 启用 test pattern 后应有彩色条纹输出
```

**根因与解决**：

| 根因 | 检查方法 | 解决 |
|------|----------|------|
| MIPI lane 数不匹配 | 对比 sensor 和 D-PHY 的 data-lanes | 统一为 2-lane 或 4-lane |
| link-frequency 不匹配 | 检查 sensor 和 D-PHY 时钟配置 | 根据分辨率计算正确的 link-freq |
| MIPI 信号质量问题 | 示波器测量 MIPI 眼图 | 检查差分对阻抗、线长、连接器 |
| sensor 未退出 standby | `dmesg \| grep standby` | 检查 reset-gpios 极性 |
| D-PHY 未稳定就启动 sensor | `dmesg \| grep "usleep"` | 增加 D-PHY 稳定等待时间 |
| 曝光时间过短 | `v4l2-ctl --get-ctrl exposure` | 增加 exposure 值 |
| lens 盖未打开 | 目视检查 | 打开 lens 盖 |

### 6.4 帧率低

**现象**：设置 30fps 但实际只有 10fps 或更低。

**排查步骤**：

```bash
# 步骤 1：检查当前帧率
v4l2-ctl -d /dev/video0 --get-fmt-video | grep -i fps

# 步骤 2：检查 VBLANK 设置
v4l2-ctl -d /dev/v4l-subdev0 --get-ctrl vblank 2>/dev/null
# vblank 越大，帧率越低

# 步骤 3：检查曝光时间
v4l2-ctl -d /dev/v4l-subdev0 --get-ctrl exposure 2>/dev/null
# exposure 不能超过 frame_length

# 步骤 4：计算理论帧率
# FPS = pixel_clock / (line_length × frame_length)
# frame_length = height + vblank
```

**根因与解决**：

| 根因 | 检查方法 | 解决 |
|------|----------|------|
| VBLANK 过大 | `v4l2-ctl --get-ctrl vblank` | 减小 vblank（注意最小值限制） |
| 曝光时间限制 | `v4l2-ctl --get-ctrl exposure` | 降低 exposure 或增加 frame_length |
| MIPI 带宽不足 | `link-frequency` 配置 | 提高 link-frequency 或使用更多 lane |
| DDR 带宽瓶颈 | `vmstat` / `iostat` | 优化 DMA 缓冲区大小，减少内存竞争 |
| CPU 处理瓶颈 | `top` | 使用 zero-copy 或硬件加速 |
| 分辨率过高 | `v4l2-ctl --list-formats-ext` | 降低分辨率或开启 binning |

### 6.5 颜色异常（偏色、条纹）

**现象**：图像出现偏色、彩色条纹、网格状伪影。

**排查步骤**：

```bash
# 步骤 1：确认 Bayer 格式
v4l2-ctl -d /dev/video0 --get-fmt-video
# 应显示 RG10/BG10/GB10/GR10 之一

# 步骤 2：检查 flip 设置
v4l2-ctl -d /dev/v4l-subdev0 --get-ctrl hflip 2>/dev/null
v4l2-ctl -d /dev/v4l-subdev0 --get-ctrl vflip 2>/dev/null
# flip 会改变 Bayer 顺序

# 步骤 3：抓取 RAW 帧分析
v4l2-ctl -d /dev/video0 --stream-mmap --stream-count=1 --stream-to=test.raw
# 用 Python 或 MATLAB 解析 Bayer 数据，确认 R/G/B 位置
```

**根因与解决**：

| 根因 | 检查方法 | 解决 |
|------|----------|------|
| Bayer 顺序错误 | 解析 RAW 数据 | 修正设备树或驱动中的 Bayer 配置 |
| H/V Flip 导致 Bayer 翻转 | `v4l2-ctl --get-ctrl hflip` | 关闭 flip 或修正 ISP 配置 |
| ISP 未配置（直出 RAW） | 确认是否需要 ISP | 如需 YUV/RGB，必须启用 ISP |
| Black Level 不正确 | 检查 sensor datasheet | 配置正确的 BLS 值 |
| MIPI 数据类型错误 | `media-ctl --get-v4l2` | 统一为 RAW10 (0x2B) |
| 位深解析错误 | 检查 10bit 打包方式 | 确认是 1X10 还是 1X12 |

### 6.6 问题排查决策树

```
/dev/video0 是否存在?
    ├── 否 → 检查设备树 status / 驱动编译 / 模块加载
    │         → 参考 6.1
    │
    └── 是 → v4l2-ctl --all 是否成功?
              ├── 否 → 检查 sensor probe / I2C / async notifier
              │         → 参考 6.2
              │
              └── 是 → 抓帧是否有数据?
                        ├── 否（文件大小为0）→ 检查 MIPI / D-PHY / streaming
                        │                     → 参考 6.3
                        │
                        └── 是 → 图像是否正常?
                                  ├── 否（黑屏/花屏/偏色）→ 检查 Bayer / flip / ISP
                                  │                         → 参考 6.5
                                  │
                                  └── 是 → 帧率是否达标?
                                            ├── 否 → 检查 VBLANK / 带宽 / DDR
                                            │         → 参考 6.4
                                            │
                                            └── 是 → Camera 链路正常！
```

---

## 7. 附录

### 7.1 常用命令汇总

```bash
# === 设备查询 ===
ls /dev/video* /dev/media*              # 列出视频/media 设备
v4l2-ctl --list-devices                 # 列出所有 V4L2 设备
media-ctl --list-devices                  # 列出所有 media 设备

# === 格式设置 ===
v4l2-ctl -d /dev/video0 --list-formats           # 列出支持格式
v4l2-ctl -d /dev/video0 --list-formats-ext       # 列出格式+尺寸+帧率
v4l2-ctl -d /dev/video0 --get-fmt-video          # 获取当前格式
v4l2-ctl -d /dev/video0 --set-fmt-video=...      # 设置格式

# === 抓帧 ===
v4l2-ctl -d /dev/video0 --stream-mmap --stream-count=1 --stream-to=frame.raw
v4l2-ctl -d /dev/video0 --stream-mmap --stream-count=0 --stream-to=/dev/null

# === Media Controller ===
media-ctl -d /dev/media0 --print-topology        # 打印拓扑
media-ctl -d /dev/media0 --print-dot             # 生成 dot 图
media-ctl -d /dev/media0 --set-v4l2 '...'       # 设置格式

# === 调试 ===
dmesg | grep -iE "rkcif|rkisp|imx219"            # 内核日志
i2cdetect -y -r 1                                # I2C 扫描
cat /sys/kernel/debug/gpio                       # GPIO 状态
cat /sys/kernel/debug/clk/clk_summary            # 时钟状态
v4l2-ctl -d /dev/v4l-subdev0 --get-ctrl ...     # 获取 control
```

### 7.2 关键文件路径

| 文件 | 路径 | 说明 |
|------|------|------|
| CIF 驱动 | `drivers/media/platform/rockchip/rkcif/` | CIF 接收器驱动 |
| ISP 驱动 | `drivers/media/platform/rockchip/rkisp1/` | ISP 处理驱动 |
| IMX219 驱动 | `drivers/media/i2c/imx219.c` | IMX219 sensor 驱动 |
| OV5647 驱动 | `drivers/media/i2c/ov5647.c` | OV5647 sensor 驱动 |
| 设备树 | `arch/arm64/boot/dts/rockchip/rk3588-*.dts` | 板级设备树 |
| V4L2 核心 | `drivers/media/v4l2-core/` | V4L2 框架核心 |
| VB2 核心 | `drivers/media/common/videobuf2/` | 视频缓冲区管理 |
| Media Controller | `drivers/media/mc/` | Media 控制器框架 |

### 7.3 参考资源

- **RK3588 TRM** (Technical Reference Manual)：Chapter 33 Camera Interface
- **MIPI CSI-2 Specification**：v2.0 / v3.0，MIPI Alliance
- **Linux Kernel Documentation**：
  - `Documentation/userspace-api/media/v4l/vidioc-querycap.rst`
  - `Documentation/driver-api/media/v4l2-subdev.rst`
  - `Documentation/driver-api/media/media-controller.rst`
- **正点原子 RK3588 开发指南**：Camera 章节
- **Raspberry Pi Camera Module 文档**：IMX219/OV5647 硬件手册

---

> **本部分结束**。至此，Linux 嵌入式 Camera 面试指南四大部分全部完成：
> - **Part 1**：基础理论体系
> - **Part 2a**：V4L2 核心源码走读
> - **Part 2b**：RK3588 驱动源码与 Media Controller
> - **Part 3a-d**：面试题库 Q1~Q20
> - **Part 4**：RK3588 实战链路（本文）
>
> 仙人可依据面试场景灵活组合：基础概念用 Part 1，源码深度用 Part 2，面试应答用 Part 3，工程落地用 Part 4。

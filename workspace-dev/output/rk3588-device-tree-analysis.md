# RK3588 设备树（Device Tree）结构分析报告

> **平台**: 正点原子 ATK-RK3588  
> **内核分支**: `develop-6.1`（Rockchip 官方内核）  
> **设备树路径**: `arch/arm64/boot/dts/rockchip/`  
> **分析日期**: 2026-05-03  
> **分析者**: dev Agent（元一 🔮）

---

## 目录

1. [设备树文件结构](#1-设备树文件结构)
2. [核心文件层级关系](#2-核心文件层级关系)
3. [CPU 架构配置](#3-cpu-架构配置)
4. [内存与缓存](#4-内存与缓存)
5. [中断控制器 GIC](#5-中断控制器-gic)
6. [时钟系统 CRU](#6-时钟系统-cru)
7. [GPIO 控制器](#7-gpio-控制器)
8. [UART 串口](#8-uart-串口)
9. [I2C 控制器](#9-i2c-控制器)
10. [SPI 控制器](#10-spi-控制器)
11. [MIPI CSI / DSI](#11-mipi-csi--dsi)
12. [显示子系统 VOP / HDMI / DP / eDP](#12-显示子系统)
13. [USB 控制器](#13-usb-控制器)
14. [PCIe 控制器](#14-pcie-控制器)
15. [GMAC 以太网](#15-gmac-以太网)
16. [NPU / GPU / 视频编解码](#16-npu--gpu--视频编解码)
17. [电源域管理](#17-电源域管理)
18. [设备树绑定文档](#18-设备树绑定文档)
19. [驱动开发关键属性速查表](#19-驱动开发关键属性速查表)

---

## 1. 设备树文件结构

`arch/arm64/boot/dts/rockchip/` 目录下 RK3588 相关文件超过 **150 个**，按用途可分为四类：

### 1.1 SoC 核心定义文件

| 文件 | 说明 | 行数(约) |
|------|------|----------|
| `rk3588s.dtsi` | RK3588S 基础 SoC 定义（CPU、总线、大部分外设） | 7843 |
| `rk3588.dtsi` | RK3588 在 RK3588S 基础上追加的高端外设 | 858 |
| `rk3588s-pinctrl.dtsi` | RK3588S 引脚复用完整定义 | ~2500 |
| `rk3588s-pinconf.dtsi` | 引脚电气配置（驱动强度、上下拉等） | ~200 |
| `rk3588-vccio3-pinctrl.dtsi` | VCCIO3 域引脚特殊配置 | ~50 |
| `rk3588-linux.dtsi` | Linux 系统通用配置覆盖 | ~100 |
| `rk3588-android.dtsi` | Android 系统专用配置 | ~120 |

### 1.2 电源管理文件

| 文件 | 说明 |
|------|------|
| `rk3588-rk806-single.dtsi` | RK806 单 PMIC 配置方案 |
| `rk3588-rk806-dual.dtsi` | RK806 双 PMIC 配置方案 |

### 1.3 EVB 开发板文件

| 文件 | 说明 |
|------|------|
| `rk3588-evb.dtsi` | EVB 开发板公共基础设施 |
| `rk3588-evb1-lp4.dtsi` | EVB1 + LPDDR4 公共配置 |
| `rk3588-evb1-lp4-v10-linux.dts` | EVB1 LPDDR4 v1.0 Linux 完整板级定义 |
| `rk3588-evb2-lp4.dtsi` / `...` | EVB2~EVB7 各版本 |
| `rk3588-evb10.dtsi` / `...` | EVB10 系列 |

### 1.4 行业方案文件

| 文件前缀 | 场景 |
|----------|------|
| `rk3588-nvr-*` | NVR（网络录像机） |
| `rk3588-pcie-ep-*` | PCIe Endpoint 模式 |
| `rk3588-vehicle-*` | 车载 / ADAS |
| `rk3588-toybrick-*` | Toybrick 开发板 |
| `rk3588s-tablet-*` | 平板方案 |

> **⚠️ 注意**: 正点原子 ATK-RK3588 的专用设备树文件（如 `rk3588-atk.dts`）**在 Rockchip 官方仓库中并不存在**，通常由正点原子自行维护或基于 `rk3588-evb1-lp4-v10-linux.dts` 修改而来。

---

## 2. 核心文件层级关系

```
rk3588-evb1-lp4-v10-linux.dts          ← 顶层板级 DTS
    ├── rk3588-evb1-lp4.dtsi           ← EVB1 LPDDR4 公共
    │       ├── rk3588.dtsi            ← RK3588 高端外设
    │       │       └── rk3588s.dtsi   ← RK3588S 基础 SoC
    │       │               ├── rk3588s-pinctrl.dtsi
    │       │               └── rk3588s-pinconf.dtsi
    │       ├── rk3588-evb.dtsi        ← EVB 公共基础设施
    │       └── rk3588-rk806-dual.dtsi ← 双 PMIC 电源
    ├── rk3588-evb1-imx415.dtsi        ← IMX415 摄像头配置
    └── rk3588-linux.dtsi              ← Linux 通用覆盖
```

**包含策略**：
- `.dts` 文件为最终产物，只能被编译，不能作为 `#include` 目标
- `.dtsi` 文件为可复用片段，可被多层包含
- `rk3588s.dtsi` 是**真正的硬件真相源**，`rk3588.dtsi` 仅追加 RK3588 完整版特有 IP

---

## 3. CPU 架构配置

### 3.1 big.LITTLE 拓扑

```dts
cpus {
    cpu-map {
        cluster0 {          // Little Cluster: 4×Cortex-A55
            core0 { cpu = <&cpu_l0>; }
            core1 { cpu = <&cpu_l1>; }
            core2 { cpu = <&cpu_l2>; }
            core3 { cpu = <&cpu_l3>; }
        }
        cluster1 {          // Big Cluster 0: 2×Cortex-A76
            core0 { cpu = <&cpu_b0>; }
            core1 { cpu = <&cpu_b1>; }
        }
        cluster2 {          // Big Cluster 1: 2×Cortex-A76
            core0 { cpu = <&cpu_b2>; }
            core1 { cpu = <&cpu_b3>; }
        }
    }
}
```

### 3.2 各核详细属性

| 属性 | Cortex-A55 (Little) | Cortex-A76 (Big) |
|------|----------------------|------------------|
| `compatible` | `"arm,cortex-a55"` | `"arm,cortex-a76"` |
| `capacity-dmips-mhz` | 530 | 1024 |
| `enable-method` | `"psci"` | `"psci"` |
| `i-cache-size` | 32768 (32KB) | 65536 (64KB) |
| `d-cache-size` | 32768 (32KB) | 65536 (64KB) |
| `cache-line-size` | 64 | 64 |
| `dynamic-power-coefficient` | 100 | 300 |
| 时钟源 | `SCMI_CLK_CPUL` | `SCMI_CLK_CPUB01` / `SCMI_CLK_CPUB23` |
| OPP 表 | `cluster0_opp_table` | `cluster1_opp_table` / `cluster2_opp_table` |

### 3.3 OPP（Operating Performance Point）表

RK3588 的 OPP 表极为复杂，支持**多种 SKU 分级**（标称版 `-b`、降频版 `-j-m`）：

- **Little 核**: 408 MHz ~ 1800 MHz（标称版最高 1.8GHz）
- **Big 核**: 408 MHz ~ 2400 MHz（标称版最高 2.4GHz）

关键属性示例：
```dts
opp-2400000000 {
    opp-hz = /bits/ 64 <2400000000>;
    opp-microvolt = <825000 825000 1000000>;
    opp-supported-hw = <0xff 0xffff>;
    opp-suspend;
};
```

> **驱动开发注意**: `opp-supported-hw` 是位掩码，用于根据芯片版本 / 速度等级自动筛选可用 OPP。自定义板级时**不可随意删减 OPP 节点**，否则会导致调度器无法正确匹配频率。

---

## 4. 内存与缓存

### 4.1 内存节点

与早期 Rockchip SoC 不同，**RK3588 设备树中通常不显式定义 `memory@...` 节点**。内存信息由以下途径提供：

1. **ATF / U-Boot 阶段**通过 `memreserve` 或 `memory` 节点动态注入
2. 使用 `reserved-memory` 节点在板级 DTS 中预留特定区域

示例（来自 `rk3588-evb1-lp4.dtsi`）：
```dts
reserved-memory {
    #address-cells = <2>;
    #size-cells = <2>;
    ranges;
    cma {
        compatible = "shared-dma-pool";
        reusable;
        reg = <0x0 (256 * 0x100000) 0x0 (256 * 0x100000)>;  // 256MB CMA
        linux,cma-default;
    };
};
```

### 4.2 DMC（Dynamic Memory Controller）

```dts
dmc: dmc {
    compatible = "rockchip,rk3588-dmc";
    ...
    center-supply = <&vdd_logic_s0>;
    mem-supply = <&vdd_ddr_s0>;
    system-status-phandle = <&rockchip_system_monitor>;
};
```

- 负责 DDR 频率动态调频（DFI 接口）
- 与 `dmc_opp_table` 配合：528 MHz / 1068 MHz / 1560 MHz / 2750 MHz

### 4.3 Cache 层级

```
L1 I-Cache / D-Cache (每核独立)
    ↓
L2 Unified Cache (每核 128KB)
    ↓
L3 Unified Cache (系统共享，容量见设备树 l3-cache 节点)
```

---

## 5. 中断控制器 GIC

```dts
gic: interrupt-controller@fe600000 {
    compatible = "arm,gic-v3";
    #interrupt-cells = <3>;
    #address-cells = <2>;
    #size-cells = <2>;
    ranges;
    interrupt-controller;

    reg = <0x0 0xfe600000 0 0x10000>,   // GICD: Distributor
          <0x0 0xfe680000 0 0x100000>;  // GICR: Redistributor
    interrupts = <GIC_PPI 9 IRQ_TYPE_LEVEL_HIGH>;

    its0: msi-controller@fe640000 {
        compatible = "arm,gic-v3-its";
        msi-controller;
        #msi-cells = <1>;
        reg = <0x0 0xfe640000 0x0 0x20000>;
    };

    its1: msi-controller@fe660000 {
        compatible = "arm,gic-v3-its";
        msi-controller;
        #msi-cells = <1>;
        reg = <0x0 0xfe660000 0x0 0x20000>;
    };
};
```

### 关键属性说明

| 属性 | 含义 |
|------|------|
| `#interrupt-cells = <3>` | 中断描述符 3 个 cell：`[中断类型] [中断号] [触发方式]` |
| `GIC_SPI` | Shared Peripheral Interrupt（SPI 中断，外设常用） |
| `GIC_PPI` | Private Peripheral Interrupt（PPI 中断，CPU 私有） |
| `its0` / `its1` | Interrupt Translation Service，用于 PCIe MSI-X 中断映射 |

> **驱动开发注意**: RK3588 使用 GICv3，与 RK3399 的 GIC-400 不同。编写中断驱动时确保 `compatible = "arm,gic-v3"` 被正确识别。

---

## 6. 时钟系统 CRU

```dts
cru: clock-controller@fd7c0000 {
    compatible = "rockchip,rk3588-cru";
    rockchip,grf = <&php_grf>;
    reg = <0x0 0xfd7c0000 0x0 0x5c000>;
    #clock-cells = <1>;
    #reset-cells = <1>;

    assigned-clocks = <&cru PLL_PPLL>, <&cru PLL_AUPLL>, ...;
    assigned-clock-rates = <1100000000>, <786432000>, ...;
};
```

### 6.1 固定时钟源

```dts
xin24m: xin24m {
    compatible = "fixed-clock";
    clock-frequency = <24000000>;
};

xin32k: xin32k {
    compatible = "fixed-clock";
    clock-frequency = <32768>;
};

spll: spll {
    compatible = "fixed-clock";
    clock-frequency = <702000000>;
};
```

### 6.2 关键 PLL

| PLL | 频率 | 用途 |
|-----|------|------|
| PLL_PPLL | 1100 MHz | PCIe / SATA / USB PHY |
| PLL_AUPLL | 786.432 MHz | 音频子系统 |
| PLL_NPLL | 850 MHz | 通用 / NPU |
| PLL_GPLL | 1188 MHz | 通用 AXI / AHB |
| PLL_CPLL | 1500 MHz | CPU 辅助 |

### 6.3 驱动开发关键

- 每个外设节点中 `clocks = <&cru CLK_XXX>` 通过 `#clock-cells = <1>` 索引时钟 ID
- `reset-names` 与 `resets` 配合使用，驱动中通过 `reset_control_reset()` 复位外设
- `assigned-clocks` / `assigned-clock-rates` 在设备树解析阶段由内核自动配置，**无需驱动干预**

---

## 7. GPIO 控制器

RK3588 共有 **5 个 GPIO Bank**，共 **160 个 GPIO**（每 Bank 32 线）：

```dts
pinctrl: pinctrl {
    compatible = "rockchip,rk3588-pinctrl";
    rockchip,grf = <&ioc>;

    gpio0: gpio@fd8a0000 {   // Bank 0: GPIO0_A0 ~ GPIO0_D7 (32线)
        compatible = "rockchip,gpio-bank";
        reg = <0x0 0xfd8a0000 0x0 0x100>;
        interrupts = <GIC_SPI 277 IRQ_TYPE_LEVEL_HIGH>;
        gpio-controller;
        #gpio-cells = <2>;
        gpio-ranges = <&pinctrl 0 0 32>;
        interrupt-controller;
        #interrupt-cells = <2>;
    };

    gpio1: gpio@fec20000 { gpio-ranges = <&pinctrl 0 32 32>; }   // Bank 1
    gpio2: gpio@fec30000 { gpio-ranges = <&pinctrl 0 64 32>; }   // Bank 2
    gpio3: gpio@fec40000 { gpio-ranges = <&pinctrl 0 96 32>; }   // Bank 3
    gpio4: gpio@fec50000 { gpio-ranges = <&pinctrl 0 128 32>; }  // Bank 4
};
```

### GPIO 使用示例

```dts
hp-det-gpio = <&gpio1 RK_PD5 GPIO_ACTIVE_LOW>;
```

- `&gpio1` → GPIO Bank 1
- `RK_PD5` → 该 Bank 内第 29 号引脚（D5 = 4*8 + 5 = 29）
- `GPIO_ACTIVE_LOW` → 低电平有效

---

## 8. UART 串口

RK3588 集成 **10 路 UART**（`uart0` ~ `uart9`），其中 `uart0` 位于 PMU 域，其余位于主域。

### 8.1 UART0（调试串口，位于 PMU 域）

```dts
uart0: serial@fd890000 {
    compatible = "rockchip,rk3588-uart", "snps,dw-apb-uart";
    reg = <0x0 0xfd890000 0x0 0x100>;
    interrupts = <GIC_SPI 331 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru SCLK_UART0>, <&cru PCLK_UART0>;
    clock-names = "baudclk", "apb_pclk";
    reg-shift = <2>;
    reg-io-width = <4>;
    dmas = <&dmac0 6>, <&dmac0 7>;
    pinctrl-names = "default";
    pinctrl-0 = <&uart0m1_xfer>;
    status = "disabled";
};
```

### 8.2 UART1~UART9（主域）

| UART | 基地址 | 中断号 | DMA 通道 | 默认引脚 |
|------|--------|--------|----------|----------|
| uart1 | `0xfeb40000` | GIC_SPI 332 | dmac0 8/9 | uart1m0_xfer |
| uart2 | `0xfeb50000` | GIC_SPI 333 | dmac0 10/11 | uart2m0_xfer |
| uart3 | `0xfeb60000` | GIC_SPI 334 | dmac0 12/13 | uart3m0_xfer |
| uart4 | `0xfeb70000` | GIC_SPI 335 | dmac0 14/15 | uart4m0_xfer |
| uart5 | `0xfeb80000` | GIC_SPI 336 | dmac1 7/8 | uart5m1_xfer |
| uart6 | `0xfeb90000` | GIC_SPI 337 | dmac1 9/10 | uart6m0_xfer |
| uart7 | `0xfeba0000` | GIC_SPI 338 | dmac1 11/12 | uart7m0_xfer |
| uart8 | `0xfebb0000` | GIC_SPI 339 | dmac1 13/14 | uart8m1_xfer |
| uart9 | `0xfebc0000` | GIC_SPI 340 | dmac1 19/20 | uart9m0_xfer |

### 驱动开发关键属性

| 属性 | 说明 |
|------|------|
| `reg-shift = <2>` | 寄存器地址按 4 字节对齐（`1 << 2 = 4`） |
| `reg-io-width = <4>` | 寄存器访问宽度为 32-bit |
| `dmas` | 支持 DMA 传输，需配合 `dma-names = "tx", "rx"` |
| `pinctrl-0` | 默认引脚配置，可在板级 DTS 中覆盖为其他 MUX 组 |

---

## 9. I2C 控制器

RK3588 集成 **9 路 I2C**（`i2c0` ~ `i2c8`），均支持标准 / 快速 / 快速+ 模式。

### 9.1 I2C0（位于 PMU 域）

```dts
i2c0: i2c@fd880000 {
    compatible = "rockchip,rk3588-i2c", "rockchip,rk3399-i2c";
    reg = <0x0 0xfd880000 0x0 0x1000>;
    clocks = <&cru CLK_I2C0>, <&cru PCLK_I2C0>;
    clock-names = "i2c", "pclk";
    interrupts = <GIC_SPI 317 IRQ_TYPE_LEVEL_HIGH>;
    pinctrl-names = "default";
    pinctrl-0 = <&i2c0m0_xfer>;
    resets = <&cru SRST_I2C0>, <&cru SRST_P_I2C0>;
    reset-names = "i2c", "apb";
    #address-cells = <1>;
    #size-cells = <0>;
    status = "disabled";
};
```

### 9.2 I2C1~I2C8（主域）

| I2C | 基地址 | 中断号 | 默认引脚 |
|-----|--------|--------|----------|
| i2c1 | `0xfea90000` | GIC_SPI 318 | i2c1m0_xfer |
| i2c2 | `0xfeaa0000` | GIC_SPI 319 | i2c2m0_xfer |
| i2c3 | `0xfeab0000` | GIC_SPI 320 | i2c3m0_xfer |
| i2c4 | `0xfeac0000` | GIC_SPI 321 | i2c4m0_xfer |
| i2c5 | `0xfead0000` | GIC_SPI 322 | i2c5m0_xfer |
| i2c6 | `0xfec80000` | GIC_SPI 323 | i2c6m0_xfer |
| i2c7 | `0xfec90000` | GIC_SPI 324 | i2c7m0_xfer |
| i2c8 | `0xfeca0000` | GIC_SPI 325 | i2c8m0_xfer |

> **驱动开发注意**: `compatible` 同时包含 `"rockchip,rk3588-i2c"` 和 `"rockchip,rk3399-i2c"`，内核 I2C 驱动通过后者回退兼容。RK3588 特有的时钟配置需要 `rk3588-cru.h` 中的时钟 ID。

---

## 10. SPI 控制器

RK3588 集成 **5 路 SPI**（`spi0` ~ `spi4`），其中 `spi5` 实际为 SFC（Serial Flash Controller）。

```dts
spi0: spi@feb00000 {
    compatible = "rockchip,rk3066-spi";
    reg = <0x0 0xfeb00000 0x0 0x1000>;
    interrupts = <GIC_SPI 326 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru CLK_SPI0>, <&cru PCLK_SPI0>;
    clock-names = "spiclk", "apb_pclk";
    dmas = <&dmac0 14>, <&dmac0 15>;
    dma-names = "tx", "rx";
    pinctrl-names = "default";
    pinctrl-0 = <&spi0m0_cs0 &spi0m0_cs1 &spi0m0_pins>;
    num-cs = <2>;
    status = "disabled";
};
```

| SPI | 基地址 | 中断号 | DMA | CS 数量 | 默认引脚 |
|-----|--------|--------|-----|---------|----------|
| spi0 | `0xfeb00000` | GIC_SPI 326 | dmac0 14/15 | 2 | spi0m0_cs0/cs1/pins |
| spi1 | `0xfeb10000` | GIC_SPI 327 | dmac0 16/17 | 2 | spi1m1_cs0/cs1/pins |
| spi2 | `0xfeb20000` | GIC_SPI 328 | dmac1 15/16 | 2 | spi2m2_cs0/cs1/pins |
| spi3 | `0xfeb30000` | GIC_SPI 329 | dmac1 17/18 | 2 | spi3m1_cs0/cs1/pins |
| spi4 | `0xfecb0000` | GIC_SPI 330 | dmac2 10/11 | 2 | spi4m1_cs0/cs1/pins |
| sfc  | `0xfe2b0000` | GIC_SPI 91  | — | 1 | spi5m0_pins |

---

## 11. MIPI CSI / DSI

### 11.1 MIPI CSI2 接口

RK3588 拥有 **6 路 MIPI CSI2 接口**，支持高达 **8K@30fps** 视频输入：

| 接口 | D-PHY | 通道数 | 用途 |
|------|-------|--------|------|
| `mipi0_csi2` | `csi2_dphy0` | 4-lane | 主摄像头 |
| `mipi1_csi2` | `csi2_dphy1` | 4-lane | 副摄像头 |
| `mipi2_csi2` | `csi2_dphy2` | 4-lane | 第三路 |
| `mipi3_csi2` | `csi2_dphy3` | 4-lane | 第四路 |
| `mipi4_csi2` | `csi2_dphy4` | 2-lane | 第五路 |
| `mipi5_csi2` | `csi2_dphy5` | 2-lane | 第六路 |

**硬件 PHY 层**:
- `csi2_dphy0_hw` ~ `csi2_dphy1_hw`: 传统 D-PHY（`0xfedc0000`, `0xfedc8000`）
- `csi2_dcphy0` / `csi2_dcphy1`: C-PHY / D-PHY 组合 PHY（支持 D-PHY 4-lane 或 C-PHY 3-trio）
- `mipidcphy0` / `mipidcphy1`: 专用 DCPHY（`0xfeda0000`, `0xfedb0000`）

```dts
csi2_dcphy0: csi2-dcphy0 {
    compatible = "rockchip,rk3588-mipi-csi2-dcphy";
    ...
};
```

### 11.2 MIPI DSI 接口

RK3588 拥有 **2 路 MIPI DSI2** 输出接口：

```dts
dsi0: dsi@fde20000 {
    compatible = "rockchip,rk3588-mipi-dsi2";
    reg = <0x0 0xfde20000 0x0 0x10000>;
    interrupts = <GIC_SPI 167 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru PCLK_DSIHOST0>, <&cru CLK_DSIHOST0>;
    phys = <&mipidcphy0>;
    phy-names = "dcphy";
    rockchip,grf = <&vop_grf>;
    status = "disabled";
};

dsi1: dsi@fde30000 {
    compatible = "rockchip,rk3588-mipi-dsi2";
    reg = <0x0 0xfde30000 0x0 0x10000>;
    interrupts = <GIC_SPI 168 IRQ_TYPE_LEVEL_HIGH>;
    phys = <&mipidcphy1>;
    ...
};
```

> **驱动开发注意**: DSI 接口通过 `ports` 节点与 VOP（Video Output Processor）的 `vp2` / `vp3` 端口连接。使能 DSI 时，**必须同时使能对应的 `mipidcphy`**。

---

## 12. 显示子系统

RK3588 显示子系统极为复杂，支持**四路独立显示输出**：

### 12.1 VOP（Video Output Processor）

```dts
vop: vop@fdd90000 {
    compatible = "rockchip,rk3588-vop";
    reg = <0x0 0xfdd90000 0x0 0x40000>;
    interrupts = <GIC_SPI 152 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru DCLK_VOP0>, <&cru DCLK_VOP1>,
             <&cru DCLK_VOP2>, <&cru DCLK_VOP3>, ...;
    ...

    ports {
        vp0: port@0 {  // Video Port 0 → HDMI0 / DP0 / eDP0
            vp0_out_dp0: endpoint@0  { remote-endpoint = <&dp0_in_vp0>; }
            vp0_out_edp0: endpoint@1 { remote-endpoint = <&edp0_in_vp0>; }
            vp0_out_hdmi0: endpoint@2 { remote-endpoint = <&hdmi0_in_vp0>; }
        }
        vp1: port@1 {  // Video Port 1 → HDMI1 / DP1 / eDP1
            vp1_out_dp0: endpoint@0   { ... }
            vp1_out_edp0: endpoint@1  { ... }
            vp1_out_hdmi0: endpoint@2 { ... }
        }
        vp2: port@2 {  // Video Port 2 → DSI0 / DSI1 / DP0 / eDP0
            vp2_out_dsi0: endpoint@3  { remote-endpoint = <&dsi0_in_vp2>; }
            vp2_out_dsi1: endpoint@4  { remote-endpoint = <&dsi1_in_vp2>; }
            ...
        }
        vp3: port@3 {  // Video Port 3 → DSI0 / DSI1 / RGB
            vp3_out_dsi0: endpoint@0  { remote-endpoint = <&dsi0_in_vp3>; }
            vp3_out_dsi1: endpoint@1  { remote-endpoint = <&dsi1_in_vp3>; }
            vp3_out_rgb: endpoint@2   { ... }
        }
    }
};
```

### 12.2 显示接口汇总

| 接口 | 基地址 | 最大分辨率 | 连接 VOP |
|------|--------|-----------|----------|
| HDMI0 | `0xfde80000` | 8K@60fps | vp0 |
| HDMI1 | `0xfdea0000` | 8K@60fps | vp1 |
| DP0 | `0xfde50000` | 4K@120fps | vp0/vp1/vp2 |
| DP1 | `0xfde60000` | 4K@120fps | vp0/vp1/vp2 |
| eDP0 | `0xfdec0000` | 4K@120fps | vp0/vp1/vp2 |
| eDP1 | `0xfded0000` | 4K@120fps | vp0/vp1/vp2 |
| DSI0 | `0xfde20000` | 2560×1440 | vp2/vp3 |
| DSI1 | `0xfde30000` | 2560×1440 | vp2/vp3 |
| RGB | — | 1080p | vp3 |
| HDMI RX | `0xfdee0000` | 4K@60fps | 输入 |

### 12.3 显示路由（Display Route）

```dts
route_hdmi0: route-hdmi0 {
    status = "disabled";
    connect = <&vp0_out_hdmi0>;
};
```

板级 DTS 中通过覆盖 `route_*` 节点的 `status = "okay"` 来**使能特定显示通路**。

---

## 13. USB 控制器

RK3588 USB 子系统包含：

### 13.1 USB3.0 DRD（Dual Role Device）

```dts
usbdrd3_0: usbdrd3_0 {          // USB3.0 OTG0
    compatible = "rockchip,rk3588-dwc3", "rockchip,rk3399-dwc3";
    usbdrd_dwc3_0: usb@fc000000 {
        compatible = "snps,dwc3";
        reg = <0x0 0xfc000000 0x0 0x400000>;
        interrupts = <GIC_SPI 220 IRQ_TYPE_LEVEL_HIGH>;
        dr_mode = "otg";       // otg / host / peripheral
        phys = <&u2phy0_otg>, <&usbdp_phy0_u3>;
        phy-names = "usb2-phy", "usb3-phy";
    }
}

usbdrd3_1: usbdrd3_1 {          // USB3.0 OTG1
    usbdrd_dwc3_1: usb@fc400000 {
        dr_mode = "host";
        phys = <&u2phy1_otg>, <&usbdp_phy1_u3>;
    }
}
```

### 13.2 USB2.0 Host

```dts
usb_host0_ehci: usb@fc800000 { compatible = "generic-ehci"; }
usb_host0_ohci: usb@fc840000 { compatible = "generic-ohci"; }
usb_host1_ehci: usb@fc880000 { compatible = "generic-ehci"; }
usb_host1_ohci: usb@fc8c0000 { compatible = "generic-ohci"; }
```

### 13.3 USB3.0 Host

```dts
usbhost3_0: usbhost3_0 {
    usbhost_dwc3_0: usb@fcd00000 {
        compatible = "snps,dwc3";
        dr_mode = "host";
    }
}
```

### 13.4 USB2.0 PHY

```dts
u2phy0: usb2-phy@0 {            // OTG PHY
    u2phy0_otg: otg-port { #phy-cells = <0>; }
}
u2phy2: usb2-phy@8000 {         // Host PHY0
    u2phy2_host: host-port { #phy-cells = <0>; }
}
u2phy3: usb2-phy@c000 {         // Host PHY1
    u2phy3_host: host-port { #phy-cells = <0>; }
}
```

### 13.5 USBDP Combo PHY（USB3 + DP 复用）

```dts
usbdp_phy0: phy@fed80000 {
    compatible = "rockchip,rk3588-usbdp-phy";
    usbdp_phy0_dp: dp-port { #phy-cells = <0>; }
    usbdp_phy0_u3: u3-port { #phy-cells = <0>; }
};
```

> **驱动开发注意**: USBDP PHY 支持 USB3 和 DisplayPort 模式切换。Type-C 方案中需通过 `fusb302` 或类似 PD 控制器配合 `orientation-switch` 和 `svid` 属性实现 Alt-Mode。

---

## 14. PCIe 控制器

RK3588 拥有 **5 组 PCIe 控制器**：

| 控制器 | 类型 | 通道数 | 最大速率 | 基地址 |
|--------|------|--------|----------|--------|
| `pcie3x4` | PCIe 3.0 | 4-lane | Gen3 | `0xfe150000` |
| `pcie3x2` | PCIe 3.0 | 2-lane | Gen3 | `0xfe160000` |
| `pcie2x1l0` | PCIe 2.0 | 1-lane | Gen2 | `0xfe170000` |
| `pcie2x1l1` | PCIe 2.0 | 1-lane | Gen2 | `0xfe180000` |
| `pcie2x1l2` | PCIe 2.0 | 1-lane | Gen2 | `0xfe190000` |

### 14.1 PCIe 3.0 ×4

```dts
pcie3x4: pcie@fe150000 {
    compatible = "rockchip,rk3588-pcie", "snps,dw-pcie";
    #address-cells = <3>;
    #size-cells = <2>;
    bus-range = <0x00 0x0f>;
    clocks = <&cru ACLK_PCIE_4L_MSTR>, ...;
    clock-names = "aclk_mst", "aclk_slv", "aclk_dbi", "pclk", "aux", "pipe";
    device_type = "pci";
    interrupts = <GIC_SPI 263 IRQ_TYPE_LEVEL_HIGH>, ...;
    interrupt-names = "sys", "pmc", "msg", "legacy", "err";
    max-link-speed = <3>;
    num-lanes = <4>;
    msi-map = <0x0000 &its1 0x0000 0x1000>;
    phys = <&pcie30phy>;
    phy-names = "pcie-phy";
    power-domains = <&power RK3588_PD_PCIE>;
    ranges = <0x81000000 0x0 0xf0100000 0x0 0xf0100000 0x0 0x100000
              0x82000000 0x0 0xf0200000 0x0 0xf0200000 0x0 0xe00000
              0xc3000000 0x9 0x00000000 0x9 0x00000000 0x0 0x40000000>;
    reg = <0x0 0xfe150000 0x0 0x10000>,    // pcie-apb
          <0xa 0x40000000 0x0 0x400000>,   // pcie-dbi
          <0x0 0xf0000000 0x0 0x100000>;   // config
    resets = <&cru SRST_PCIE0_POWER_UP>, <&cru SRST_P_PCIE0>;
    reset-names = "pcie", "periph";
    rockchip,pipe-grf = <&php_grf>;
    status = "disabled";
};
```

### 14.2 PCIe PHY

```dts
pcie30phy: phy@fee80000 {
    compatible = "rockchip,rk3588-pcie3-phy";
    reg = <0x0 0xfee80000 0x0 0x20000>;
    #phy-cells = <0>;
    rockchip,pipe-grf = <&php_grf>;
    rockchip,phy-grf = <&pcie30_phy_grf>;
};

combphy0_ps: phy@fee00000 {      // Combo PHY0: PCIe / SATA / USB
    compatible = "rockchip,rk3588-naneng-combphy";
    #phy-cells = <1>;           // PHY_TYPE_PCIE / PHY_TYPE_SATA / PHY_TYPE_USB
    ...
}
```

### 14.3 Combo PHY 复用

| Combo PHY | 支持模式 | 引脚 |
|-----------|----------|------|
| `combphy0_ps` | PCIe2x1l0 / SATA0 / USB | 复用 |
| `combphy1_ps` | PCIe2x1l1 / SATA1 / USB | 复用 |
| `combphy2_psu` | PCIe2x1l2 / SATA2 / USB | 复用 |

> **驱动开发注意**: Combo PHY 通过 `#phy-cells = <1>` 的参数选择工作模式，由 `phy.h` 中的 `PHY_TYPE_*` 宏定义。RK3588 特有的 `rockchip,pcie1ln-sel-bits` 用于控制 PCIe 1-lane 选择位。

---

## 15. GMAC 以太网

RK3588 集成 **2 路 GMAC**（`gmac0`, `gmac1`），均基于 Synopsys DWC Ethernet MAC（`snps,dwmac-4.20a`）。

### 15.1 GMAC0

```dts
gmac0: ethernet@fe1b0000 {
    compatible = "rockchip,rk3588-gmac", "snps,dwmac-4.20a";
    reg = <0x0 0xfe1b0000 0x0 0x10000>;
    interrupts = <GIC_SPI 227 IRQ_TYPE_LEVEL_HIGH>,
                 <GIC_SPI 226 IRQ_TYPE_LEVEL_HIGH>;
    interrupt-names = "macirq", "eth_wake_irq";
    rockchip,grf = <&sys_grf>;
    rockchip,php_grf = <&php_grf>;
    clocks = <&cru CLK_GMAC_125M>, <&cru CLK_GMAC_50M>,
             <&cru PCLK_GMAC0>, <&cru ACLK_GMAC0>,
             <&cru CLK_GMAC0_PTP_REF>;
    clock-names = "stmmaceth", "clk_mac_ref",
                  "pclk_mac", "aclk_mac", "ptp_ref";
    resets = <&cru SRST_A_GMAC0>;
    reset-names = "stmmaceth";
    power-domains = <&power RK3588_PD_GMAC>;

    snps,mixed-burst;
    snps,tso;                    // TCP Segmentation Offload
    snps,axi-config = <&gmac0_stmmac_axi_setup>;
    snps,mtl-rx-config = <&gmac0_mtl_rx_setup>;
    snps,mtl-tx-config = <&gmac0_mtl_tx_setup>;
    status = "disabled";

    mdio0: mdio {
        compatible = "snps,dwmac-mdio";
        #address-cells = <0x1>;
        #size-cells = <0x0>;
    };
};
```

### 15.2 板级配置示例（RGMII）

```dts
&gmac0 {
    phy-mode = "rgmii-rxid";        // RGMII + RX 延迟由 PHY 提供
    clock_in_out = "output";         // MAC 输出 TX 时钟
    tx_delay = <0x43>;               // TX 延迟 0x43（67/128 UI）
    /* rx_delay = <0x3f>; */         // 使用 rgmii-rxid 时注释掉

    snps,reset-gpio = <&gpio4 RK_PB3 GPIO_ACTIVE_LOW>;
    snps,reset-delays-us = <0 20000 100000>;

    pinctrl-names = "default";
    pinctrl-0 = <&gmac0_miim &gmac0_tx_bus2 &gmac0_rx_bus2
                 &gmac0_rgmii_clk &gmac0_rgmii_bus>;

    phy-handle = <&rgmii_phy>;
    status = "okay";
};

&mdio0 {
    rgmii_phy: phy@1 {
        compatible = "ethernet-phy-ieee802.3-c22";
        reg = <0x1>;
    };
};
```

### 15.3 GMAC 关键属性速查

| 属性 | 含义 | 常用值 |
|------|------|--------|
| `phy-mode` | PHY 接口模式 | `rgmii`, `rgmii-id`, `rgmii-rxid`, `rgmii-txid`, `rmii` |
| `tx_delay` | TX 方向 RGMII 延迟 | `0x00` ~ `0x7f`（步进 1/128 UI） |
| `rx_delay` | RX 方向 RGMII 延迟 | `0x00` ~ `0x7f` |
| `clock_in_out` | 时钟方向 | `input`（PHY 提供）/ `output`（MAC 提供） |
| `snps,reset-gpio` | PHY 复位 GPIO | 低电平有效通常配 `GPIO_ACTIVE_LOW` |
| `snps,reset-delays-us` | 复位时序 | `<assert_delay deassert_delay post_delay>` |

---

## 16. NPU / GPU / 视频编解码

### 16.1 NPU（6 TOPS AI 加速器）

```dts
rknpu: npu@fdab0000 {
    compatible = "rockchip,rk3588-rknpu";
    reg = <0x0 0xfdab0000 0x0 0x8000>;
    interrupts = <GIC_SPI 392 IRQ_TYPE_LEVEL_HIGH>,
                 <GIC_SPI 393 IRQ_TYPE_LEVEL_HIGH>;
    interrupt-names = "npu0", "npu1";
    clocks = <&cru HCLK_NPU_ROOT>, <&cru ACLK_NPU>,
             <&cru PCLK_NPU>, <&cru CLK_NPU_DSU0>,
             <&cru CLK_NPU_DSU1>, <&cru CLK_NPU_DSU2>;
    clock-names = "hclk_npu", "aclk_npu", "pclk_npu",
                  "clk_npu_dsu0", "clk_npu_dsu1", "clk_npu_dsu2";
    power-domains = <&power RK3588_PD_NPU>;
    iommus = <&rknpu_mmu>;
    status = "disabled";
};
```

### 16.2 GPU（Mali-G610 MC4）

```dts
gpu: gpu@fb000000 {
    compatible = "arm,mali-valhall", "arm,mali-bifrost";
    reg = <0x0 0xfb000000 0x0 0x200000>;
    interrupts = <GIC_SPI 6 IRQ_TYPE_LEVEL_HIGH>,
                 <GIC_SPI 7 IRQ_TYPE_LEVEL_HIGH>,
                 <GIC_SPI 14 IRQ_TYPE_LEVEL_HIGH>;
    interrupt-names = "job", "mmu", "gpu";
    clocks = <&cru CLK_GPU>;
    clock-names = "clk_mali";
    power-domains = <&power RK3588_PD_GPU>;
    operating-points-v2 = <&gpu_opp_table>;
    #cooling-cells = <2>;
    status = "disabled";
};
```

### 16.3 视频编解码器

| IP | 基地址 | 功能 | 说明 |
|----|--------|------|------|
| `rkvdec0` | `0xfdc38000` | 4K/8K 视频解码 | H.265/H.264/VP9/AV1 |
| `rkvdec1` | `0xfdc48000` | 4K/8K 视频解码 | 第二路解码器 |
| `rkvenc0` | `0xfdbd0000` | 4K 视频编码 | H.265/H.264 |
| `rkvenc1` | `0xfdbe0000` | 4K 视频编码 | 第二路编码器 |
| `av1d` | `0xfdc70000` | AV1 专用解码 | AV1 8K@30fps |
| `rga3_core0` | `0xfdb60000` | 2D 图形加速 | RGA3.0 |
| `rga3_core1` | `0xfdb70000` | 2D 图形加速 | RGA3.0 |
| `rga2` | `0xfdb80000` | 2D 图形加速 | RGA2.0 兼容 |

---

## 17. 电源域管理

RK3588 拥有业界领先的**多级分层电源域**架构，通过 `pmu` 节点统一管理。

### 17.1 电源域层级（部分）

```
RK3588_PD_NPU
    └── RK3588_PD_NPUTOP
        ├── RK3588_PD_NPU1
        └── RK3588_PD_NPU2

RK3588_PD_GPU

RK3588_PD_VCODEC
    ├── RK3588_PD_RKVDEC0
    ├── RK3588_PD_RKVDEC1
    └── RK3588_PD_VENC0
        └── RK3588_PD_VENC1

RK3588_PD_VDPU
    ├── RK3588_PD_AV1
    ├── RK3588_PD_RKVDEC0
    ├── RK3588_PD_RKVDEC1
    └── RK3588_PD_RGA30

RK3588_PD_VOP
    ├── RK3588_PD_VO0
    └── RK3588_PD_VO1

RK3588_PD_VI
    ├── RK3588_PD_ISP1
    └── RK3588_PD_FEC

RK3588_PD_USB
RK3588_PD_GMAC
RK3588_PD_PCIE
RK3588_PD_SDIO
RK3588_PD_SDMMC
RK3588_PD_AUDIO
```

### 17.2 电源域使用示例

```dts
&gmac0 {
    power-domains = <&power RK3588_PD_GMAC>;
    status = "okay";
};
```

> **驱动开发注意**: `power-domains` 属性指向 `power-controller` 的 phandle。驱动在 `probe` 阶段应调用 `pm_runtime_get_sync()` 自动使能对应电源域，否则外设寄存器不可访问。

---

## 18. 设备树绑定文档

设备树绑定（Bindings）定义了每个节点**合法的属性名称、类型和取值范围**，位于：

```
Documentation/devicetree/bindings/
```

### 18.1 已验证的 Rockchip 绑定文件

| 绑定文件 | 路径 | 说明 |
|----------|------|------|
| `rockchip.yaml` | `bindings/arm/rockchip.yaml` | Rockchip 平台级 compatible 定义 |
| `rockchip-dwmac.yaml` | `bindings/net/rockchip-dwmac.yaml` | GMAC 以太网绑定 |
| `rockchip-dw-pcie.yaml` | `bindings/pci/rockchip-dw-pcie.yaml` | PCIe 绑定 |
| `rockchip,pinctrl.yaml` | `bindings/pinctrl/rockchip,pinctrl.yaml` | 引脚控制器绑定 |
| `rockchip-vop.yaml` | `bindings/display/rockchip/rockchip-vop.yaml` | 显示控制器绑定 |
| `syscon.yaml` | `bindings/mfd/syscon.yaml` | Syscon 通用绑定 |

### 18.2 绑定验证工具

```bash
# 使用 dt-schema 验证设备树（内核源码中）
make dt_binding_check
make dtbs_check
```

---

## 19. 驱动开发关键属性速查表

### 19.1 通用属性

| 属性 | 类型 | 用途 | 示例 |
|------|------|------|------|
| `compatible` | string list | 驱动匹配键 | `"rockchip,rk3588-gmac", "snps,dwmac-4.20a"` |
| `reg` | `<addr size>...` | 寄存器空间 | `<0x0 0xfe1b0000 0x0 0x10000>` |
| `interrupts` | `<type num trigger>` | 中断描述 | `<GIC_SPI 227 IRQ_TYPE_LEVEL_HIGH>` |
| `clocks` | phandle list | 时钟引用 | `<&cru CLK_GMAC_125M>` |
| `clock-names` | string list | 时钟语义名 | `"stmmaceth", "clk_mac_ref"` |
| `resets` | phandle list | 复位信号 | `<&cru SRST_A_GMAC0>` |
| `reset-names` | string list | 复位语义名 | `"stmmaceth"` |
| `power-domains` | phandle cell | 电源域 | `<&power RK3588_PD_GMAC>` |
| `pinctrl-0` | phandle list | 默认引脚配置 | `<&gmac0_miim &gmac0_tx_bus2>` |
| `pinctrl-names` | string list | 引脚配置名 | `"default"` |
| `status` | string | 使能/禁用 | `"okay"` / `"disabled"` |
| `iommus` | phandle list | IOMMU 关联 | `<&gmac0_mmu>` |
| `dmas` | phandle list | DMA 通道 | `<&dmac0 6>` |
| `dma-names` | string list | DMA 语义名 | `"tx"`, `"rx"` |

### 19.2 中断触发方式宏

```dts
IRQ_TYPE_NONE           = 0x00000000
IRQ_TYPE_EDGE_RISING    = 0x00000001
IRQ_TYPE_EDGE_FALLING   = 0x00000002
IRQ_TYPE_EDGE_BOTH      = (IRQ_TYPE_EDGE_FALLING | IRQ_TYPE_EDGE_RISING)
IRQ_TYPE_LEVEL_HIGH     = 0x00000004
IRQ_TYPE_LEVEL_LOW      = 0x00000008
```

### 19.3 GPIO 标志宏

```dts
GPIO_ACTIVE_HIGH = 0
GPIO_ACTIVE_LOW  = 1
```

### 19.4 引脚命名规则

```dts
RK_PA0 ~ RK_PA7   // Bank X, Port A, Pin 0~7
RK_PB0 ~ RK_PB7   // Bank X, Port B, Pin 0~7
RK_PC0 ~ RK_PC7   // Bank X, Port C, Pin 0~7
RK_PD0 ~ RK_PD7   // Bank X, Port D, Pin 0~7
```

---

## 附录 A: 文件包含关系图（完整版）

```
rk3588-evb1-lp4-v10-linux.dts
├── rk3588-evb1-lp4.dtsi
│   ├── dt-bindings/usb/pd.h
│   ├── rk3588.dtsi
│   │   ├── dt-bindings/phy/phy-snps-pcie3.h
│   │   ├── rk3588s.dtsi
│   │   │   ├── dt-bindings/clock/rk3588-cru.h
│   │   │   ├── dt-bindings/gpio/gpio.h
│   │   │   ├── dt-bindings/interrupt-controller/arm-gic.h
│   │   │   ├── dt-bindings/interrupt-controller/irq.h
│   │   │   ├── dt-bindings/phy/phy.h
│   │   │   ├── dt-bindings/pinctrl/rockchip.h
│   │   │   ├── dt-bindings/power/rk3588-power.h
│   │   │   ├── dt-bindings/soc/rockchip,boot-mode.h
│   │   │   ├── dt-bindings/soc/rockchip-system-status.h
│   │   │   ├── dt-bindings/suspend/rockchip-rk3588.h
│   │   │   ├── dt-bindings/thermal/thermal.h
│   │   │   ├── rk3588s-pinctrl.dtsi
│   │   │   └── rk3588s-pinconf.dtsi
│   │   └── rk3588-vccio3-pinctrl.dtsi
│   ├── rk3588-evb.dtsi
│   │   ├── dt-bindings/gpio/gpio.h
│   │   ├── dt-bindings/pwm/pwm.h
│   │   ├── dt-bindings/pinctrl/rockchip.h
│   │   ├── dt-bindings/input/rk-input.h
│   │   ├── dt-bindings/display/drm_mipi_dsi.h
│   │   └── dt-bindings/display/rockchip_vop.h
│   └── rk3588-rk806-dual.dtsi
├── rk3588-evb1-imx415.dtsi
└── rk3588-linux.dtsi
```

---

## 附录 B: 关键寄存器基地址汇总

| 外设 | 基地址 | 备注 |
|------|--------|------|
| GIC Distributor | `0xFE60_0000` | GICv3 |
| GIC Redistributor | `0xFE68_0000` | |
| CRU 时钟控制器 | `0xFD7C_0000` | |
| GPIO0 | `0xFD8A_0000` | PMU 域 |
| I2C0 | `0xFD88_0000` | PMU 域 |
| UART0 | `0xFD89_0000` | PMU 域 |
| GPIO1 | `0xFEC2_0000` | |
| GPIO2 | `0xFEC3_0000` | |
| GPIO3 | `0xFEC4_0000` | |
| GPIO4 | `0xFEC5_0000` | |
| GIC ITS0 | `0xFE64_0000` | MSI 控制器 |
| GIC ITS1 | `0xFE66_0000` | MSI 控制器 |
| PCIe3×4 | `0xFE15_0000` | |
| PCIe3×2 | `0xFE16_0000` | |
| PCIe2×1l0 | `0xFE17_0000` | |
| PCIe2×1l1 | `0xFE18_0000` | |
| PCIe2×1l2 | `0xFE19_0000` | |
| GMAC0 | `0xFE1B_0000` | |
| GMAC1 | `0xFE1C_0000` | |
| SFC (SPI Flash) | `0xFE2B_0000` | |
| SDMMC | `0xFE2C_0000` | |
| SDIO | `0xFE2D_0000` | |
| SDHCI | `0xFE2E_0000` | |
| GPU (Mali-G610) | `0xFB00_0000` | |
| NPU | `0xFDAB_0000` | |
| VOP | `0xFDD9_0000` | 显示控制器 |
| HDMI0 | `0xFDE8_0000` | |
| HDMI1 | `0xFDEA_0000` | |
| DP0 | `0xFDE5_0000` | |
| DP1 | `0xFDE6_0000` | |
| eDP0 | `0xFDEC_0000` | |
| eDP1 | `0xFDED_0000` | |
| DSI0 | `0xFDE2_0000` | |
| DSI1 | `0xFDE3_0000` | |
| HDMI RX | `0xFDEE_0000` | |
| USB3.0 OTG0 (DWC3) | `0xFC00_0000` | |
| USB3.0 OTG1 (DWC3) | `0xFC40_0000` | |
| USB3.0 Host (DWC3) | `0xFCD0_0000` | |

---

## 附录 C: 推荐编译验证命令

```bash
# 1. 进入内核目录
cd /home/para26/rk3588-kernel

# 2. 配置交叉编译工具链
export CROSS_COMPILE=aarch64-linux-gnu-
export ARCH=arm64

# 3. 编译特定设备树
make rk3588-evb1-lp4-v10-linux.dtb

# 4. 编译所有 RK3588 设备树
make dtbs

# 5. 反编译 dtb 回 dts（调试用）
dtc -I dtb -O dts -o output.dts arch/arm64/boot/dts/rockchip/rk3588-evb1-lp4-v10-linux.dtb

# 6. 设备树绑定检查
make dt_binding_check
make dtbs_check
```

---

## 总结

RK3588 的设备树是 Rockchip 系列中最为庞大和复杂的之一，充分体现了该 SoC 的**高性能、高集成度**特点：

1. **CPU**: big.LITTLE 三簇架构，OPP 表支持多 SKU 分级
2. **显示**: 四路独立视频端口，支持 HDMI2.1 / DP / eDP / DSI / RGB 同时输出
3. **多媒体**: 6 路 MIPI CSI2、双 4K 编解码、AV1 8K 解码、Mali-G610 GPU、6 TOPS NPU
4. **高速接口**: 5 组 PCIe（最高 Gen3×4）、双 GMAC、多路 USB3.0
5. **电源管理**: 多级分层电源域，支持精细化功耗控制

对于驱动开发工程师，最核心的文件是 **`rk3588s.dtsi`** 和 **`rk3588.dtsi`**，它们定义了所有外设的硬件真相。板级 DTS（如 `rk3588-evb1-lp4-v10-linux.dts`）仅负责**使能外设、配置引脚、连接 PHY/设备**。

> **最后提醒**: 修改设备树前，务必先用 `make dtbs` 验证语法正确性；提交代码前，运行 `make dtbs_check` 确保绑定合规。

---

*报告完成 — dev Agent（元一 🔮）*

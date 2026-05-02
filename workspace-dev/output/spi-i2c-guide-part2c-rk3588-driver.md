# Linux 嵌入式 SPI + I2C 面试指南 — Part 2c：RK3588 I2C/SPI 驱动 + 设备树

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从 RK3588 平台硬件资源出发，理解设备树绑定、控制器驱动、Sensor 驱动完整链路
> **深度要求**：不仅讲"是什么"，更讲"内核在哪一行代码、为什么这样实现"
> **源码基线**：Linux 6.x 内核 `arch/arm64/boot/dts/rockchip/rk3588.dtsi`、`drivers/i2c/busses/i2c-rk3x.c`、`drivers/spi/spi-rockchip.c`、`drivers/input/touchscreen/gt1x.c`、`drivers/input/touchscreen/xpt2046.c`

---

## 0. 本部分知识结构

```
┌─────────────────────────────────────────────────────────────────────┐
│                        RK3588 硬件资源层                              │
│  ┌────────────────────┐    ┌────────────────────────────────────┐     │
│  │  2c.1 I2C 控制器   │    │  2c.2 SPI 控制器                    │     │
│  │  · 8 个 I2C 实例   │    │  · 6 个 SPI 实例                    │     │
│  │  · 设备树节点      │    │  · DMA 支持                         │     │
│  │  · 时钟 / GPIO     │    │  · 硬件 CS / GPIO CS                │     │
│  └────────────────────┘    └────────────────────────────────────┘     │
├─────────────────────────────────────────────────────────────────────┤
│                        Sensor 驱动示例层                              │
│  ┌────────────────────┐    ┌────────────────────────────────────┐     │
│  │  2c.3 I2C Sensor   │    │  2c.3 SPI Sensor                    │     │
│  │  · gt1x.c (GT911)  │    │  · xpt2046.c (触摸 ADC)              │     │
│  │  · i2c_probe()     │    │  · spi_probe()                      │     │
│  │  · chip ID 读取    │    │  · SPI 模式配置                     │     │
│  │  · input 注册      │    │  · ADC 采样                         │     │
│  └────────────────────┘    └────────────────────────────────────┘     │
├─────────────────────────────────────────────────────────────────────┤
│                        设备树绑定完整示例                             │
│  ┌──────────────────────────────────────────────────────────────┐     │
│  │  2c.4 完整设备树节点（GT911 + W25Q128 + pinctrl + clock）      │     │
│  └──────────────────────────────────────────────────────────────┘     │
└─────────────────────────────────────────────────────────────────────┘
```

---

## 2c.1 RK3588 I2C 硬件资源

### 1.1 RK3588 I2C 控制器概览

RK3588 集成了 **8 个 I2C 控制器**（`I2C0` ~ `I2C7`），全部兼容 I2C 标准协议，支持：

| 特性 | 说明 |
|------|------|
| **标准模式** | 100 Kbps |
| **快速模式** | 400 Kbps |
| **快速模式+** | 1 Mbps |
| **地址格式** | 7-bit / 10-bit 地址 |
| **主控模式** | 仅支持 Master（不支持 Slave 模式） |
| **FIFO 深度** | TX/RX 各 32 字节 |
| **中断支持** | TX/RX FIFO 阈值中断、传输完成中断、错误中断 |

> **源码位置**：`drivers/i2c/busses/i2c-rk3x.c`（Rockchip I2C 主控驱动，兼容 RK3x/RK35xx 系列）

### 1.2 设备树节点 — `rk3588.dtsi`

在主线内核 `arch/arm64/boot/dts/rockchip/rk3588.dtsi` 中，I2C 控制器节点定义如下（以 `i2c0` 为例）：

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

i2c0: i2c@fd880000 {
    compatible = "rockchip,rk3588-i2c", "rockchip,rk3399-i2c";
    reg = <0x0 0xfd880000 0x0 0x1000>;
    interrupts = <GIC_SPI 323 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru CLK_I2C0>, <&cru PCLK_I2C0>;
    clock-names = "i2c", "pclk";
    pinctrl-names = "default";
    pinctrl-0 = <&i2c0m0_xfer>;
    #address-cells = <1>;
    #size-cells = <0>;
    status = "disabled";
};
```

**关键字段解析**：

| 字段 | 值 | 含义 |
|------|-----|------|
| `compatible` | `"rockchip,rk3588-i2c"` | 匹配 `i2c-rk3x.c` 中的 `rk3x_i2c_probe()` |
| `reg` | `0xfd880000` | I2C0 基地址（RK3588 TRM 第 1 章） |
| `interrupts` | `GIC_SPI 323` | GIC SPI 中断号 323 |
| `clocks` | `CLK_I2C0`, `PCLK_I2C0` | 功能时钟 + APB 总线时钟 |
| `clock-names` | `"i2c"`, `"pclk"` | 驱动通过 `devm_clk_get(&pdev->dev, "i2c")` 获取 |
| `pinctrl-0` | `<&i2c0m0_xfer>` | GPIO 复用为 I2C0 功能（M0 组） |
| `#address-cells` | `<1>` | I2C 设备地址为单 cell |
| `#size-cells` | `<0>` | I2C 设备无地址长度 |
| `status` | `"disabled"` | 默认禁用，由板级 dts 启用 |

### 1.3 8 个 I2C 控制器地址映射

| 控制器 | 基地址 | 中断号 (GIC_SPI) | 时钟 |
|--------|--------|------------------|------|
| I2C0 | `0xFD88_0000` | 323 | CLK_I2C0 / PCLK_I2C0 |
| I2C1 | `0xFD88_4000` | 324 | CLK_I2C1 / PCLK_I2C1 |
| I2C2 | `0xFD88_8000` | 325 | CLK_I2C2 / PCLK_I2C2 |
| I2C3 | `0xFD88_C000` | 326 | CLK_I2C3 / PCLK_I2C3 |
| I2C4 | `0xFD89_0000` | 327 | CLK_I2C4 / PCLK_I2C4 |
| I2C5 | `0xFD89_4000` | 328 | CLK_I2C5 / PCLK_I2C5 |
| I2C6 | `0xFD89_8000` | 329 | CLK_I2C6 / PCLK_I2C6 |
| I2C7 | `0xFD89_C000` | 330 | CLK_I2C7 / PCLK_I2C7 |

> 地址间隔为 `0x4000`（16KB），每个控制器寄存器空间 4KB。

### 1.4 时钟配置详解

RK3588 I2C 控制器需要 **两个时钟**：

```dts
clocks = <&cru CLK_I2C0>, <&cru PCLK_I2C0>;
clock-names = "i2c", "pclk";
```

| 时钟 | 作用 | 驱动获取方式 |
|------|------|-------------|
| `CLK_I2C0` | I2C 功能时钟，决定 SCL 频率 | `devm_clk_get(dev, "i2c")` |
| `PCLK_I2C0` | APB 总线时钟，寄存器访问时钟 | `devm_clk_get(dev, "pclk")` |

**驱动源码**（`drivers/i2c/busses/i2c-rk3x.c`）：

```c
static int rk3x_i2c_probe(struct platform_device *pdev)
{
    struct rk3x_i2c *i2c;
    struct clk *clk;
    ...
    // 获取功能时钟
    i2c->clk = devm_clk_get(&pdev->dev, "i2c");
    if (IS_ERR(i2c->clk)) {
        dev_err(&pdev->dev, "Can't get i2c clock\n");
        return PTR_ERR(i2c->clk);
    }

    // 获取 APB 时钟（部分 RK 系列需要）
    i2c->pclk = devm_clk_get(&pdev->dev, "pclk");
    if (IS_ERR(i2c->pclk)) {
        // 某些旧版 DTS 可能没有 pclk，降级处理
        i2c->pclk = NULL;
    }

    // 使能时钟
    ret = clk_prepare_enable(i2c->clk);
    if (ret) {
        dev_err(&pdev->dev, "Can't enable i2c clock\n");
        return ret;
    }
    if (i2c->pclk) {
        ret = clk_prepare_enable(i2c->pclk);
        if (ret) {
            clk_disable_unprepare(i2c->clk);
            return ret;
        }
    }
    ...
}
```

**时钟频率计算**：

I2C 标准模式 100KHz 时，`CLK_I2C` 典型配置为 200MHz，驱动内部分频：

```c
// i2c-rk3x.c: rk3x_i2c_calc_divs()
// 分频公式：SCL = CLK_I2C / (div_high + div_low + 2)
// div_high / div_low 通过 I2C_CLKDIV 寄存器配置
```

### 1.5 GPIO 复用 — pinctrl 配置

RK3588 的 GPIO 支持多组复用（M0/M1/M2...），I2C 信号需通过 `pinctrl` 配置为 I2C 功能：

```dts
// arch/arm64/boot/dts/rockchip/rk3588-pinctrl.dtsi

&pinctrl {
    i2c0 {
        i2c0m0_xfer: i2c0m0-xfer {
            rockchip,pins =
                /* I2C0_SCL_M0 */
                <0 RK_PA0 1 &pcfg_pull_none_smt>,
                /* I2C0_SDA_M0 */
                <0 RK_PA1 1 &pcfg_pull_none_smt>;
            // 参数：bank, pin, func, pull_config
            // bank 0 = GPIO0, RK_PA0 = pin 0, func 1 = I2C0
        };

        i2c0m1_xfer: i2c0m1-xfer {
            rockchip,pins =
                <4 RK_PC4 1 &pcfg_pull_none_smt>,
                <4 RK_PC5 1 &pcfg_pull_none_smt>;
            // M1 组：GPIO4_C4/C5 复用为 I2C0
        };
    };
};
```

**`rockchip,pins` 四元组解析**：

```
<bank  pin  func  pull_config>
 │      │     │        │
 │      │     │        └─ 上下拉配置（如 pcfg_pull_none_smt = 无上下拉 + 施密特触发）
 │      │     └────────── 复用功能号（0=GPIO, 1=I2C0, 2=I2C1... 查 TRM）
 │      └─────────────── Pin 号（RK_PA0 ~ RK_PD7）
 └──────────────────── GPIO Bank 号（0~4，RK3588 有 GPIO0~GPIO4）
```

**施密特触发（SMT）的重要性**：

I2C 是开漏总线，信号边沿缓慢，必须开启施密特触发器以防止毛刺误触发：

```dts
&pcfg_pull_none_smt {
    bias-disable;           // 无内部上下拉（外部已有上拉电阻）
    input-schmitt-enable;   // 开启施密特触发
};
```

> **面试常考点**：为什么 I2C 引脚要配置 `pcfg_pull_none_smt` 而不是 `pcfg_pull_up`？
> 
> **答**：I2C 总线已有外部上拉电阻（典型 4.7kΩ），若再开启内部上拉会导致上拉电阻并联，改变总线 RC 时间常数，可能违反 I2C 时序规范（上升时间 < 300ns @ 400KHz）。施密特触发则用于抑制缓慢边沿上的毛刺。

---

## 2c.2 RK3588 SPI 硬件资源

### 2.1 RK3588 SPI 控制器概览

RK3588 集成了 **6 个 SPI 控制器**（`SPI0` ~ `SPI5`），特性如下：

| 特性 | 说明 |
|------|------|
| **接口模式** | SPI / Microwire / TI SSP |
| **时钟相位** | 支持 CPOL/CPHA 4 种组合 |
| **数据宽度** | 4 ~ 32 bit 可配置 |
| **FIFO 深度** | TX/RX 各 64 字节 |
| **DMA 支持** | SPI0~SPI3 支持 DMA，SPI4~SPI5 仅 PIO |
| **CS 控制** | 硬件 CS（最多 2 个片选）或 GPIO CS |
| **最大速率** | 取决于 APB 时钟分频，典型 50MHz+ |

> **源码位置**：`drivers/spi/spi-rockchip.c`

### 2.2 设备树节点 — `rk3588.dtsi`

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

spi0: spi@fe620000 {
    compatible = "rockchip,rk3588-spi", "rockchip,rk3066-spi";
    reg = <0x0 0xfe620000 0x0 0x1000>;
    interrupts = <GIC_SPI 313 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru CLK_SPI0>, <&cru PCLK_SPI0>;
    clock-names = "spiclk", "apb_pclk";
    dmas = <&dmac0 14>, <&dmac0 15>;
    dma-names = "tx", "rx";
    pinctrl-names = "default";
    pinctrl-0 = <&spi0m0_csn0 &spi0m0_csn1 &spi0m0_clk &spi0m0_miso &spi0m0_mosi>;
    #address-cells = <1>;
    #size-cells = <0>;
    status = "disabled";
};
```

**关键字段解析**：

| 字段 | 值 | 含义 |
|------|-----|------|
| `compatible` | `"rockchip,rk3588-spi"` | 匹配 `spi-rockchip.c` 中的 `rockchip_spi_probe()` |
| `reg` | `0xfe620000` | SPI0 基地址 |
| `interrupts` | `GIC_SPI 313` | SPI0 中断号 |
| `clocks` | `CLK_SPI0`, `PCLK_SPI0` | SPI 功能时钟 + APB 时钟 |
| `clock-names` | `"spiclk"`, `"apb_pclk"` | 驱动通过名称获取时钟 |
| `dmas` | `<&dmac0 14>, <&dmac0 15>` | DMA 通道：tx=14, rx=15 |
| `dma-names` | `"tx"`, `"rx"` | 驱动通过 `dma_request_chan(dev, "tx")` 获取 |
| `pinctrl-0` | 5 个引脚组 | CSN0/CSN1/CLK/MISO/MOSI |
| `#address-cells` | `<1>` | SPI 片选号为单 cell |
| `#size-cells` | `<0>` | SPI 设备无地址长度 |

### 2.3 6 个 SPI 控制器地址映射

| 控制器 | 基地址 | 中断号 | DMA 支持 | 备注 |
|--------|--------|--------|----------|------|
| SPI0 | `0xFE62_0000` | 313 | dmac0 tx/rx | 全功能 |
| SPI1 | `0xFE63_0000` | 314 | dmac0 tx/rx | 全功能 |
| SPI2 | `0xFE64_0000` | 315 | dmac1 tx/rx | 全功能 |
| SPI3 | `0xFE65_0000` | 316 | dmac1 tx/rx | 全功能 |
| SPI4 | `0xFE66_0000` | 317 | 无 DMA | 仅 PIO 模式 |
| SPI5 | `0xFE67_0000` | 318 | 无 DMA | 仅 PIO 模式 |

### 2.4 CS 片选：硬件 CS vs GPIO CS

RK3588 SPI 控制器支持 **两种片选方式**：

#### 方式一：硬件 CS（推荐，最多 2 个片选）

```dts
&spi0 {
    status = "okay";
    pinctrl-0 = <&spi0m0_csn0 &spi0m0_csn1 &spi0m0_clk &spi0m0_miso &spi0m0_mosi>;

    flash@0 {
        compatible = "jedec,spi-nor";
        reg = <0>;              // CS0
        spi-max-frequency = <50000000>;
    };

    sensor@1 {
        compatible = "vendor,sensor";
        reg = <1>;              // CS1
        spi-max-frequency = <10000000>;
    };
};
```

硬件 CS 由 SPI 控制器自动管理：
- 传输开始时自动拉低 CS
- 传输结束时自动拉高 CS
- 多 `spi_transfer` 组成一个 `spi_message` 时，CS 保持低电平（`cs_change` 控制）

#### 方式二：GPIO CS（片选数量不受限）

当需要超过 2 个片选，或硬件 CS 引脚被其他功能占用时，使用 GPIO CS：

```dts
&spi0 {
    status = "okay";
    pinctrl-0 = <&spi0m0_clk &spi0m0_miso &spi0m0_mosi>;  // 不含 CSN

    gpio-cs = <&gpio4 RK_PA0 GPIO_ACTIVE_LOW>;  // 自定义 GPIO 作为 CS

    flash@0 {
        compatible = "jedec,spi-nor";
        reg = <0>;
        spi-max-frequency = <50000000>;
    };
};
```

**内核处理 GPIO CS 的源码**（`drivers/spi/spi.c`）：

```c
// spi.c: spi_set_cs()
// 当 controller->cs_gpios[spi->chip_select] 存在时，用 GPIO 控制 CS
static void spi_set_cs(struct spi_device *spi, bool enable)
{
    if (spi->controller->cs_gpios &&
        gpiod_is_valid(spi->controller->cs_gpios[spi->chip_select])) {
        // GPIO CS 模式
        gpiod_set_value(spi->controller->cs_gpios[spi->chip_select], !enable);
    } else {
        // 硬件 CS 模式，由控制器驱动处理
        spi->controller->set_cs(spi, !enable);
    }
}
```

> **面试常考点**：GPIO CS 和硬件 CS 有什么区别？什么场景必须用 GPIO CS？
>
> **答**：(1) 硬件 CS 由 SPI 控制器自动管理，时序精确，但数量有限（RK3588 最多 2 个）；GPIO CS 由软件控制，数量不受限，但可能引入 GPIO 翻转延迟。(2) 当挂接超过 2 个 SPI 从设备，或硬件 CS 引脚被其他功能占用时，必须用 GPIO CS。

### 2.5 DMA 配置详解

RK3588 SPI0~SPI3 支持 DMA 传输，设备树中通过 `dmas` / `dma-names` 绑定：

```dts
dmas = <&dmac0 14>, <&dmac0 15>;
dma-names = "tx", "rx";
```

**驱动中 DMA 初始化**（`drivers/spi/spi-rockchip.c`）：

```c
static int rockchip_spi_probe(struct platform_device *pdev)
{
    struct rockchip_spi *rs;
    ...
    // 请求 DMA 通道
    rs->dma_tx.ch = dma_request_chan(rs->dev, "tx");
    if (IS_ERR(rs->dma_tx.ch)) {
        dev_info(rs->dev, "No TX DMA channel specified\n");
        rs->dma_tx.ch = NULL;
    }

    rs->dma_rx.ch = dma_request_chan(rs->dev, "rx");
    if (IS_ERR(rs->dma_rx.ch)) {
        dev_info(rs->dev, "No RX DMA channel specified\n");
        rs->dma_rx.ch = NULL;
    }
    ...
}
```

**DMA vs PIO 选择逻辑**：

```c
// spi-rockchip.c: rockchip_spi_transfer_one()
static int rockchip_spi_transfer_one(struct spi_controller *ctlr,
                                      struct spi_device *spi,
                                      struct spi_transfer *xfer)
{
    struct rockchip_spi *rs = spi_controller_get_devdata(ctlr);
    ...
    // 判断使用 DMA 还是 PIO
    if (rs->dma_tx.ch && rs->dma_rx.ch &&
        xfer->len >= rs->dma_burst_size) {
        // 启用 DMA 模式
        ret = rockchip_spi_prepare_dma(rs, xfer);
    } else {
        // 启用 PIO 中断模式
        ret = rockchip_spi_prepare_irq(rs, xfer);
    }
    ...
}
```

> **关键参数**：`dma_burst_size` 典型值为 16 字节，小于此阈值用 PIO，大于等于用 DMA。

---

## 2c.3 Sensor 驱动示例

### 3.1 I2C Sensor：gt1x.c（GT911 触摸芯片）

GT911 是汇顶科技（Goodix）的电容触摸芯片，广泛应用于嵌入式设备。正点原子 ATK-RK3588 开发板也采用此芯片。

**文件定位**：`drivers/input/touchscreen/gt1x.c`（Linux 6.x）

#### 3.1.1 驱动架构

```
gt1x.c 驱动结构
    │
    ├── gt1x_i2c_probe()      ← I2C 设备匹配后调用
    │       ├── gt1x_read_version()   ← 读取 Chip ID
    │       ├── gt1x_reset()          ← 硬件复位
    │       ├── input_allocate_device()  ← 分配 input_dev
    │       ├── input_register_device()  ← 注册到 input 子系统
    │       └── request_threaded_irq()   ← 注册中断（INT 引脚）
    │
    ├── gt1x_i2c_remove()     ← 卸载
    │
    ├── gt1x_i2c_driver       ← i2c_driver 结构体
    │       ├── .probe = gt1x_i2c_probe
    │       ├── .remove = gt1x_i2c_remove
    │       └── .id_table = gt1x_i2c_id
    │
    └── gt1x_i2c_id[]         ← 匹配表
            └── { "GT911", 0 }
```

#### 3.1.2 核心数据结构

```c
// drivers/input/touchscreen/gt1x.c

static const struct i2c_device_id gt1x_i2c_id[] = {
    { "GT911", 0 },
    { "GT9110", 0 },
    { "GT927", 0 },
    { "GT928", 0 },
    { }
};
MODULE_DEVICE_TABLE(i2c, gt1x_i2c_id);

static const struct of_device_id gt1x_of_match[] = {
    { .compatible = "goodix,gt911", },
    { .compatible = "goodix,gt9110", },
    { .compatible = "goodix,gt927", },
    { .compatible = "goodix,gt928", },
    { }
};
MODULE_DEVICE_TABLE(of, gt1x_of_match);

static struct i2c_driver gt1x_i2c_driver = {
    .driver = {
        .name = "gt1x",
        .owner = THIS_MODULE,
        .of_match_table = gt1x_of_match,
    },
    .probe = gt1x_i2c_probe,
    .remove = gt1x_i2c_remove,
    .id_table = gt1x_i2c_id,
};
```

> **注意**：`MODULE_DEVICE_TABLE` 宏用于生成 `modules.alias` 文件，使 `modprobe` 能根据设备树 `compatible` 自动加载驱动。

#### 3.1.3 probe 函数走读

```c
static int gt1x_i2c_probe(struct i2c_client *client,
                          const struct i2c_device_id *id)
{
    struct gt1x_dev *gt1x;
    struct input_dev *input_dev;
    int ret;

    // 1. 分配私有数据结构
    gt1x = devm_kzalloc(&client->dev, sizeof(*gt1x), GFP_KERNEL);
    if (!gt1x)
        return -ENOMEM;

    gt1x->client = client;
    i2c_set_clientdata(client, gt1x);  // 将 gt1x 绑定到 i2c_client

    // 2. 读取芯片版本号（验证通信）
    ret = gt1x_read_version(gt1x);
    if (ret) {
        dev_err(&client->dev, "Failed to read version: %d\n", ret);
        return ret;
    }
    dev_info(&client->dev, "GT1X version: 0x%04x\n", gt1x->version);

    // 3. 硬件复位（通过 RST 引脚）
    ret = gt1x_reset(gt1x);
    if (ret)
        return ret;

    // 4. 初始化触摸配置（分辨率、触摸点数等）
    ret = gt1x_init_config(gt1x);
    if (ret)
        return ret;

    // 5. 分配 input 设备
    input_dev = devm_input_allocate_device(&client->dev);
    if (!input_dev)
        return -ENOMEM;

    gt1x->input_dev = input_dev;
    input_dev->name = "gt1x";
    input_dev->id.bustype = BUS_I2C;
    input_dev->dev.parent = &client->dev;

    // 6. 设置支持的事件类型
    __set_bit(EV_ABS, input_dev->evbit);
    __set_bit(EV_KEY, input_dev->evbit);
    __set_bit(BTN_TOUCH, input_dev->keybit);

    // 7. 设置 ABS 参数（分辨率从设备树或默认）
    input_set_abs_params(input_dev, ABS_MT_POSITION_X,
                         0, gt1x->max_x, 0, 0);
    input_set_abs_params(input_dev, ABS_MT_POSITION_Y,
                         0, gt1x->max_y, 0, 0);

    // 8. 初始化多点触摸 slot（MT 协议 B）
    ret = input_mt_init_slots(input_dev, gt1x->max_touch_num,
                              INPUT_MT_DIRECT);
    if (ret)
        return ret;

    // 9. 注册 input 设备
    ret = input_register_device(input_dev);
    if (ret)
        return ret;

    // 10. 申请中断（INT 引脚，触摸事件触发）
    ret = devm_request_threaded_irq(&client->dev,
                                    client->irq,
                                    NULL,           // 无 hardirq handler
                                    gt1x_irq_handler, // threaded handler
                                    IRQF_ONESHOT | IRQF_TRIGGER_FALLING,
                                    "gt1x", gt1x);
    if (ret) {
        dev_err(&client->dev, "Failed to request IRQ %d\n", client->irq);
        return ret;
    }

    return 0;
}
```

#### 3.1.4 I2C 通信函数

```c
// gt1x.c: 封装 i2c_transfer 进行寄存器读写

// 读寄存器：先写寄存器地址，再读数据
static int gt1x_i2c_read(struct gt1x_dev *gt1x, u16 reg, u8 *buf, int len)
{
    struct i2c_client *client = gt1x->client;
    struct i2c_msg msgs[2];
    u8 reg_buf[2];
    int ret;

    // 寄存器地址（大端）
    reg_buf[0] = (reg >> 8) & 0xFF;
    reg_buf[1] = reg & 0xFF;

    // msg[0]: 写寄存器地址
    msgs[0].addr = client->addr;
    msgs[0].flags = 0;              // 写方向
    msgs[0].len = 2;
    msgs[0].buf = reg_buf;

    // msg[1]: 读数据
    msgs[1].addr = client->addr;
    msgs[1].flags = I2C_M_RD;       // 读方向
    msgs[1].len = len;
    msgs[1].buf = buf;

    ret = i2c_transfer(client->adapter, msgs, 2);
    return (ret == 2) ? 0 : ret;
}

// 写寄存器
static int gt1x_i2c_write(struct gt1x_dev *gt1x, u16 reg, u8 *buf, int len)
{
    struct i2c_client *client = gt1x->client;
    struct i2c_msg msg;
    u8 *data;
    int ret;

    data = devm_kmalloc(&client->dev, len + 2, GFP_KERNEL);
    if (!data)
        return -ENOMEM;

    data[0] = (reg >> 8) & 0xFF;
    data[1] = reg & 0xFF;
    memcpy(data + 2, buf, len);

    msg.addr = client->addr;
    msg.flags = 0;
    msg.len = len + 2;
    msg.buf = data;

    ret = i2c_transfer(client->adapter, &msg, 1);
    devm_kfree(&client->dev, data);
    return (ret == 1) ? 0 : ret;
}
```

> **面试常考点**：为什么读操作要用 2 个 `i2c_msg`，而写操作只用 1 个？
>
> **答**：I2C 读操作需要"写寄存器地址 + 读数据"两个方向切换，因此需要 2 个 msg（第一个 flags=0 写地址，第二个 flags=I2C_M_RD 读数据）。写操作是单方向的，寄存器地址和数据一起发送，只需 1 个 msg。

#### 3.1.5 中断处理与触摸上报

```c
static irqreturn_t gt1x_irq_handler(int irq, void *dev_id)
{
    struct gt1x_dev *gt1x = dev_id;
    u8 touch_data[GT1X_TOUCH_DATA_LEN];
    int i, ret;

    // 1. 读取触摸数据
    ret = gt1x_i2c_read(gt1x, GT1X_TOUCH_DATA_REG,
                        touch_data, GT1X_TOUCH_DATA_LEN);
    if (ret)
        goto out;

    // 2. 解析触摸点数据
    for (i = 0; i < gt1x->max_touch_num; i++) {
        u8 *point = &touch_data[i * 8];
        bool down = point[0] & 0x80;  // 最高位表示按下
        int x = (point[1] << 8) | point[2];
        int y = (point[3] << 8) | point[4];

        if (down) {
            input_mt_slot(gt1x->input_dev, i);
            input_mt_report_slot_state(gt1x->input_dev,
                                       MT_TOOL_FINGER, true);
            input_report_abs(gt1x->input_dev, ABS_MT_POSITION_X, x);
            input_report_abs(gt1x->input_dev, ABS_MT_POSITION_Y, y);
        } else {
            input_mt_slot(gt1x->input_dev, i);
            input_mt_report_slot_state(gt1x->input_dev,
                                       MT_TOOL_FINGER, false);
        }
    }

    // 3. 同步事件
    input_mt_sync_frame(gt1x->input_dev);
    input_sync(gt1x->input_dev);

out:
    // 4. 清除中断标志（向芯片写 0）
    gt1x_i2c_write(gt1x, GT1X_TOUCH_DATA_REG, (u8[]){0x00}, 1);
    return IRQ_HANDLED;
}
```

### 3.2 SPI Sensor：xpt2046.c（电阻触摸 ADC）

XPT2046 是深圳矽普特（XPT）的 4 线电阻触摸屏控制器，通过 SPI 接口与主控通信。

**文件定位**：`drivers/input/touchscreen/xpt2046.c`

#### 3.2.1 驱动架构

```
xpt2046.c 驱动结构
    │
    ├── xpt2046_probe()       ← SPI 设备匹配后调用
    │       ├── spi_setup()           ← 配置 SPI 模式/频率
    │       ├── xpt2046_read_adc()    ← 读取 ADC 值
    │       ├── input_allocate_device()  ← 分配 input_dev
    │       └── input_register_device()  ← 注册 input 子系统
    │
    ├── xpt2046_remove()      ← 卸载
    │
    ├── xpt2046_driver      ← spi_driver 结构体
    │       ├── .probe = xpt2046_probe
    │       └── .remove = xpt2046_remove
    │
    └── xpt2046_of_match[]    ← 设备树匹配表
            └── { .compatible = "xptek,xpt2046" }
```

#### 3.2.2 核心数据结构

```c
// drivers/input/touchscreen/xpt2046.c

static const struct of_device_id xpt2046_of_match[] = {
    { .compatible = "xptek,xpt2046", },
    { .compatible = "ti,tsc2046", },   // TI 兼容型号
    { .compatible = "ti,ads7846", },   // ADS7846 兼容
    { }
};
MODULE_DEVICE_TABLE(of, xpt2046_of_match);

static struct spi_driver xpt2046_driver = {
    .driver = {
        .name = "xpt2046",
        .of_match_table = xpt2046_of_match,
    },
    .probe = xpt2046_probe,
    .remove = xpt2046_remove,
};
```

#### 3.2.3 probe 函数走读

```c
static int xpt2046_probe(struct spi_device *spi)
{
    struct xpt2046 *ts;
    struct input_dev *input_dev;
    int ret;

    // 1. 配置 SPI 参数（必须在 probe 中完成）
    spi->mode = SPI_MODE_0;           // CPOL=0, CPHA=0
    spi->max_speed_hz = 2000000;      // 2MHz（XPT2046 最高 2MHz）
    spi->bits_per_word = 8;           // 8 位数据

    ret = spi_setup(spi);             // 将配置应用到控制器
    if (ret) {
        dev_err(&spi->dev, "spi_setup failed: %d\n", ret);
        return ret;
    }

    // 2. 分配私有数据结构
    ts = devm_kzalloc(&spi->dev, sizeof(*ts), GFP_KERNEL);
    if (!ts)
        return -ENOMEM;

    ts->spi = spi;
    spi_set_drvdata(spi, ts);         // 将 ts 绑定到 spi_device

    // 3. 从设备树读取参数（如电压参考、触摸屏尺寸）
    ret = xpt2046_parse_dt(ts);
    if (ret)
        return ret;

    // 4. 验证 SPI 通信（读取一次 ADC）
    ret = xpt2046_read_adc(ts, XPT2046_CMD_X);
    if (ret < 0) {
        dev_err(&spi->dev, "Failed to read ADC: %d\n", ret);
        return ret;
    }

    // 5. 分配 input 设备
    input_dev = devm_input_allocate_device(&spi->dev);
    if (!input_dev)
        return -ENOMEM;

    ts->input = input_dev;
    input_dev->name = "XPT2046 Touchscreen";
    input_dev->id.bustype = BUS_SPI;
    input_dev->dev.parent = &spi->dev;

    // 6. 设置事件类型
    __set_bit(EV_KEY, input_dev->evbit);
    __set_bit(EV_ABS, input_dev->evbit);
    __set_bit(BTN_TOUCH, input_dev->keybit);

    input_set_abs_params(input_dev, ABS_X,
                         0, ts->x_max, 0, 0);
    input_set_abs_params(input_dev, ABS_Y,
                         0, ts->y_max, 0, 0);
    input_set_abs_params(input_dev, ABS_PRESSURE,
                         0, 255, 0, 0);

    // 7. 注册 input 设备
    ret = input_register_device(input_dev);
    if (ret)
        return ret;

    // 8. 初始化定时器（轮询模式，XPT2046 无中断引脚）
    timer_setup(&ts->timer, xpt2046_timer_handler, 0);
    ts->timer.expires = jiffies + msecs_to_jiffies(XPT2046_POLL_INTERVAL);
    add_timer(&ts->timer);

    return 0;
}
```

#### 3.2.4 SPI 通信函数

```c
// xpt2046.c: 通过 spi_sync() 进行 SPI 传输

// XPT2046 命令字格式
// Bit 7: S（Start）= 1
// Bit 6-4: A2-A0（通道选择）
//   001 = X 坐标
//   101 = Y 坐标
//   010 = Z1（压力）
//   011 = Z2（压力）
// Bit 3: MODE（12bit=0, 8bit=1）
// Bit 2: SER/DFR（单端=1, 差分=0）
// Bit 1: PD1（电源模式）
// Bit 0: PD0（电源模式）

#define XPT2046_CMD_X    0xD0  // 1101 0000: X 坐标, 12bit, 差分
#define XPT2046_CMD_Y    0x90  // 1001 0000: Y 坐标, 12bit, 差分
#define XPT2046_CMD_Z1   0xB0  // 1011 0000: Z1, 12bit, 差分

static int xpt2046_read_adc(struct xpt2046 *ts, u8 cmd)
{
    struct spi_transfer xfer[2] = {0};
    struct spi_message msg;
    u8 tx_buf[3] = {cmd, 0, 0};   // 发送命令 + 2 个 dummy 字节
    u8 rx_buf[3] = {0};
    int ret;

    // XPT2046 需要 3 个时钟周期完成转换
    // 第 1 个 byte: 发送命令
    // 第 2~3 个 byte: 接收 12bit ADC 结果

    xfer[0].tx_buf = tx_buf;
    xfer[0].rx_buf = rx_buf;
    xfer[0].len = 3;
    xfer[0].cs_change = 0;        // 保持 CS 低电平

    spi_message_init(&msg);
    spi_message_add_tail(&xfer[0], &msg);

    ret = spi_sync(ts->spi, &msg);
    if (ret)
        return ret;

    // 解析 12bit 结果（大端，右对齐）
    // rx_buf[1] 包含高 8 位，rx_buf[2] 包含低 4 位
    return ((rx_buf[1] << 8) | rx_buf[2]) >> 4;
}
```

> **面试常考点**：为什么 XPT2046 读 ADC 需要 3 个 byte 传输？
>
> **答**：XPT2046 的转换时序要求：第 1 个 byte 发送命令并启动转换，芯片在第 1 个 byte 的 SCLK 期间采样；第 2~3 个 byte 的 SCLK 期间输出 12bit 结果。因此需要 3 个 byte（24 个 SCLK）完成一次转换。CS 必须保持低电平整个过程中。

#### 3.2.5 轮询与坐标转换

```c
static void xpt2046_timer_handler(struct timer_list *t)
{
    struct xpt2046 *ts = from_timer(ts, t, timer);
    int x, y, z1, z2, pressure;
    bool down;

    // 1. 读取 X/Y 坐标和压力值
    x = xpt2046_read_adc(ts, XPT2046_CMD_X);
    y = xpt2046_read_adc(ts, XPT2046_CMD_Y);
    z1 = xpt2046_read_adc(ts, XPT2046_CMD_Z1);
    z2 = xpt2046_read_adc(ts, XPT2046_CMD_Z2);

    // 2. 计算压力（差分模式）
    if (z1 == 0) {
        pressure = 0;
    } else {
        pressure = (ts->x_plate_ohms * x * (z2 - z1)) / z1;
        pressure = pressure / 4096;
    }

    down = (pressure > ts->pressure_min);

    if (down) {
        // 3. 坐标转换（ADC 值 → 屏幕像素）
        x = xpt2046_scale(x, ts->x_min, ts->x_max, 0, ts->screen_x);
        y = xpt2046_scale(y, ts->y_min, ts->y_max, 0, ts->screen_y);

        // 4. 上报事件
        input_report_key(ts->input, BTN_TOUCH, 1);
        input_report_abs(ts->input, ABS_X, x);
        input_report_abs(ts->input, ABS_Y, y);
        input_report_abs(ts->input, ABS_PRESSURE, pressure);
    } else {
        input_report_key(ts->input, BTN_TOUCH, 0);
    }

    input_sync(ts->input);

    // 5. 重启定时器
    mod_timer(&ts->timer,
              jiffies + msecs_to_jiffies(XPT2046_POLL_INTERVAL));
}
```

> **面试常考点**：GT911（I2C）和 XPT2046（SPI）在驱动架构上有什么核心差异？
>
> **答**：(1) **中断方式**：GT911 有独立 INT 引脚，用中断驱动（`request_threaded_irq`），触摸时触发中断；XPT2046 无 INT 引脚，用定时轮询（`timer_setup` + `mod_timer`）。(2) **坐标获取**：GT911 芯片内部完成坐标计算，驱动直接读取坐标值；XPT2046 只输出原始 ADC 值，驱动需要自己做坐标转换和压力计算。(3) **触摸类型**：GT911 是电容触摸，支持多点；XPT2046 是电阻触摸，仅支持单点。

---

## 2c.4 设备树绑定完整示例

### 4.1 I2C 设备树节点（GT911 触摸）

```dts
// arch/arm64/boot/dts/rockchip/rk3588-atk.dtsi（正点原子 ATK-RK3588 板级 DTS）

&i2c3 {
    status = "okay";
    pinctrl-0 = <&i2c3m0_xfer>;
    clock-frequency = <400000>;     // 400KHz 快速模式

    // GT911 触摸芯片
    touchscreen@14 {
        compatible = "goodix,gt911";
        reg = <0x14>;               // I2C 地址（7-bit: 0x14 = 0x28 >> 1）

        // 中断引脚（触摸事件通知）
        interrupt-parent = <&gpio0>;
        interrupts = <RK_PB6 IRQ_TYPE_EDGE_FALLING>;

        // 复位引脚
        reset-gpios = <&gpio0 RK_PB5 GPIO_ACTIVE_LOW>;

        // 触摸参数
        touchscreen-size-x = <800>;
        touchscreen-size-y = <480>;
        touchscreen-max-touch-num = <5>;

        // 电源（若有）
        avdd-supply = <&vcc3v3_lcd>;
    };
};
```

**关键字段解析**：

| 字段 | 值 | 含义 |
|------|-----|------|
| `reg = <0x14>` | 0x14 | GT911 的 7-bit I2C 地址。注意：设备树中写 7-bit 地址，不是 8-bit 写地址 |
| `interrupt-parent` | `<&gpio0>` | 中断来自 GPIO0 |
| `interrupts` | `<RK_PB6 IRQ_TYPE_EDGE_FALLING>` | GPIO0_B6 引脚，下降沿触发 |
| `reset-gpios` | `<&gpio0 RK_PB5 GPIO_ACTIVE_LOW>` | GPIO0_B5 作为复位，低电平有效 |
| `touchscreen-size-x/y` | 800/480 | 触摸屏分辨率 |

> **注意**：GT911 的 I2C 地址可以通过 ADDR 引脚配置：
> - ADDR 接 GND → 地址 0x14（0x28 写 / 0x29 读）
> - ADDR 接 VDD → 地址 0x5D（0xBA 写 / 0xBB 读）

### 4.2 SPI 设备树节点（W25Q128 Flash）

```dts
// arch/arm64/boot/dts/rockchip/rk3588-atk.dtsi

&spi0 {
    status = "okay";
    pinctrl-0 = <&spi0m0_csn0 &spi0m0_clk &spi0m0_miso &spi0m0_mosi>;
    max-freq = <50000000>;          // 50MHz

    // W25Q128JV Flash（16MB SPI NOR）
    flash@0 {
        compatible = "jedec,spi-nor";
        reg = <0>;                  // CS0
        spi-max-frequency = <50000000>;
        spi-rx-bus-width = <1>;     // 单线 MISO
        spi-tx-bus-width = <1>;     // 单线 MOSI

        // 分区表
        partitions {
            compatible = "fixed-partitions";
            #address-cells = <1>;
            #size-cells = <1>;

            partition@0 {
                label = "uboot";
                reg = <0x0 0x100000>;       // 1MB
            };

            partition@100000 {
                label = "dtb";
                reg = <0x100000 0x80000>;     // 512KB
            };

            partition@180000 {
                label = "kernel";
                reg = <0x180000 0x500000>;    // 5MB
            };

            partition@680000 {
                label = "rootfs";
                reg = <0x680000 0x980000>;    // 9.5MB
            };
        };
    };
};
```

### 4.3 pinctrl 配置：GPIO 复用为 I2C/SPI 功能

```dts
// arch/arm64/boot/dts/rockchip/rk3588-pinctrl.dtsi

&pinctrl {
    // ===== I2C3 pinctrl（GT911 触摸）=====
    i2c3 {
        i2c3m0_xfer: i2c3m0-xfer {
            rockchip,pins =
                <3 RK_PA0 2 &pcfg_pull_none_smt>,  // I2C3_SCL_M0
                <3 RK_PA1 2 &pcfg_pull_none_smt>; // I2C3_SDA_M0
        };
    };

    // ===== SPI0 pinctrl（W25Q128 Flash）=====
    spi0 {
        spi0m0_csn0: spi0m0-csn0 {
            rockchip,pins = <4 RK_PA0 1 &pcfg_pull_none>;
        };
        spi0m0_csn1: spi0m0-csn1 {
            rockchip,pins = <4 RK_PA1 1 &pcfg_pull_none>;
        };
        spi0m0_clk: spi0m0-clk {
            rockchip,pins = <4 RK_PA2 1 &pcfg_pull_none>;
        };
        spi0m0_miso: spi0m0-miso {
            rockchip,pins = <4 RK_PA3 1 &pcfg_pull_none>;
        };
        spi0m0_mosi: spi0m0-mosi {
            rockchip,pins = <4 RK_PA4 1 &pcfg_pull_none>;
        };
    };

    // ===== GT911 中断/复位 GPIO =====
    touchscreen {
        ts_irq: ts-irq {
            rockchip,pins = <0 RK_PB6 0 &pcfg_pull_up>;
            // func 0 = GPIO，作为中断输入，内部上拉
        };
        ts_rst: ts-rst {
            rockchip,pins = <0 RK_PB5 0 &pcfg_pull_none>;
            // func 0 = GPIO，作为复位输出
        };
    };
};
```

### 4.4 clock 节点配置

RK3588 的时钟由 CRU（Clock Reset Unit）统一管理，设备树中通过 `&cru` 引用：

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi（CRU 节点片段）

&cru {
    // I2C 时钟
    CLK_I2C0: clki2c0 { /* ... */ };
    CLK_I2C1: clki2c1 { /* ... */ };
    // ...
    PCLK_I2C0: pclki2c0 { /* APB 时钟 */ };

    // SPI 时钟
    CLK_SPI0: clkspi0 { /* ... */ };
    CLK_SPI1: clkspi1 { /* ... */ };
    // ...
    PCLK_SPI0: pclkspi0 { /* APB 时钟 */ };
};
```

**驱动中获取时钟的完整流程**：

```c
// i2c-rk3x.c 或 spi-rockchip.c

static int rk3x_i2c_probe(struct platform_device *pdev)
{
    struct device *dev = &pdev->dev;
    struct clk *clk, *pclk;

    // 1. 从设备树 "clock-names" 获取时钟
    clk = devm_clk_get(dev, "i2c");      // 匹配 "i2c"
    pclk = devm_clk_get(dev, "pclk");    // 匹配 "pclk"

    // 2. 获取时钟频率
    unsigned long rate = clk_get_rate(clk);
    dev_info(dev, "I2C clock rate: %lu Hz\n", rate);

    // 3. 使能时钟
    clk_prepare_enable(clk);
    clk_prepare_enable(pclk);

    // 4. probe 失败或 remove 时自动 disable（devm_ 前缀的作用）
    // devm_clk_get 分配的时钟会在 device release 时自动 put
}
```

### 4.5 完整板级 DTS 示例

```dts
// arch/arm64/boot/dts/rockchip/rk3588-atk.dts
// 正点原子 ATK-RK3588 开发板完整 DTS（I2C + SPI 相关片段）

/dts-v1/;
#include "rk3588.dtsi"
#include "rk3588-atk.dtsi"

/ {
    model = "ATK RK3588 Development Board";
    compatible = "atk,rk3588", "rockchip,rk3588";

    // ... 其他节点
};

&i2c3 {
    status = "okay";
    clock-frequency = <400000>;

    touchscreen@14 {
        compatible = "goodix,gt911";
        reg = <0x14>;
        interrupt-parent = <&gpio0>;
        interrupts = <RK_PB6 IRQ_TYPE_EDGE_FALLING>;
        reset-gpios = <&gpio0 RK_PB5 GPIO_ACTIVE_LOW>;
        touchscreen-size-x = <800>;
        touchscreen-size-y = <480>;
    };
};

&spi0 {
    status = "okay";
    max-freq = <50000000>;

    flash@0 {
        compatible = "jedec,spi-nor";
        reg = <0>;
        spi-max-frequency = <50000000>;

        partitions {
            compatible = "fixed-partitions";
            #address-cells = <1>;
            #size-cells = <1>;

            partition@0 {
                label = "uboot";
                reg = <0x0 0x100000>;
            };
            // ... 其他分区
        };
    };
};
```

---

## 5. 编译验证

### 5.1 设备树编译

```bash
# 进入内核源码目录
cd ~/linux-rockchip

# 编译设备树
make dtbs ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-

# 验证语法（无错误输出即通过）
# 输出文件：arch/arm64/boot/dts/rockchip/rk3588-atk.dtb
```

### 5.2 驱动编译

```bash
# 将驱动加入内核配置
make menuconfig ARCH=arm64
# → Device Drivers → Input device support → Touchscreens
#   <*> Goodix GT9xx touchscreen support
#   <*> XPT2046/TSC2046/ADS7846 touchscreen support

# 编译
make -j$(nproc) ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
```

### 5.3 运行时验证

```bash
# 查看 I2C 总线
cat /sys/class/i2c-dev/i2c-3/name
# 输出：rk3x-i2c（说明 i2c3 控制器已加载）

# 扫描 I2C3 总线上的设备
i2cdetect -y 3
# 输出：
#      0  1  2  3  4  5  6  7  8  9  a  b  c  d  e  f
# 00:          -- -- -- -- -- -- -- -- -- -- -- -- --
# 10: -- -- -- -- UU -- -- -- -- -- -- -- -- -- -- --
# UU = 地址 0x14 已被驱动占用（GT911）

# 查看 SPI 总线
cat /sys/class/spi_master/spi0/of_node/compatible
# 输出：rockchip,rk3588-spi

# 查看 SPI Flash 分区
cat /proc/mtd
# dev:    size   erasesize  name
# mtd0: 00100000 00010000 "uboot"
# mtd1: 00080000 00010000 "dtb"
# ...

# 查看 input 设备（触摸）
cat /sys/class/input/input*/name
# 输出：gt1x（GT911）或 XPT2046 Touchscreen
```

---

## 6. 调试工具链

| 工具 | 用途 | 示例 |
|------|------|------|
| `i2cdetect` | 扫描 I2C 总线 | `i2cdetect -y 3` |
| `i2cdump` | 读取 I2C 设备寄存器 | `i2cdump -y 3 0x14` |
| `i2cget` | 读取单个寄存器 | `i2cget -y 3 0x14 0x8140 w` |
| `i2cset` | 写入单个寄存器 | `i2cset -y 3 0x14 0x8040 0x00` |
| `spidev_test` | SPI 回环测试 | `spidev_test -D /dev/spidev0.0 -v` |
| `dmesg` | 查看驱动日志 | `dmesg | grep -i gt1x` |
| `evtest` | 测试 input 事件 | `evtest /dev/input/event0` |

---

## 7. 面试高频问题（本部分）

### Q1. RK3588 有几个 I2C/SPI 控制器？地址和中断号分别是多少？

**满分回答**：
RK3588 有 **8 个 I2C 控制器**（I2C0~I2C7）和 **6 个 SPI 控制器**（SPI0~SPI5）。

I2C 基地址从 `0xFD88_0000` 开始，间隔 `0x4000`，中断号 GIC_SPI 323~330。
SPI 基地址从 `0xFE62_0000` 开始，间隔 `0x10000`，中断号 GIC_SPI 313~318。

SPI0~SPI3 支持 DMA，SPI4~SPI5 仅支持 PIO。

### Q2. 设备树中 `clock-names = "i2c", "pclk"` 这两个时钟分别是什么作用？

**满分回答**：
- `"i2c"`（`CLK_I2C0`）：I2C 功能时钟，决定 SCL 输出频率。驱动通过 `devm_clk_get(dev, "i2c")` 获取，用于计算分频比。
- `"pclk"`（`PCLK_I2C0`）：APB 总线时钟，用于寄存器读写时序。驱动通过 `devm_clk_get(dev, "pclk")` 获取。

两个时钟都必须 `clk_prepare_enable()` 后才能访问 I2C 寄存器。

### Q3. 为什么 I2C 引脚要配置 `pcfg_pull_none_smt` 而不是 `pcfg_pull_up`？

**满分回答**：
(1) I2C 总线已有外部上拉电阻（典型 4.7kΩ），若再开启内部上拉会导致并联，改变总线 RC 时间常数，可能违反 I2C 时序规范（快速模式上升时间 < 300ns）。
(2) `smt`（施密特触发）用于抑制缓慢边沿上的毛刺，I2C 开漏输出的上升沿较缓，施密特触发能提高噪声容限。

### Q4. GT911 驱动中 `i2c_transfer()` 为什么读操作需要 2 个 msg，写操作只需要 1 个？

**满分回答**：
I2C 读操作涉及方向切换：先写寄存器地址（写方向），再读数据（读方向）。每个 `i2c_msg` 只能有一个方向（由 `flags` 中的 `I2C_M_RD` 决定），因此需要 2 个 msg。

写操作是单方向的，寄存器地址和数据一起发送，只需 1 个 msg。

### Q5. SPI 设备树中 `cs-gpios` 和硬件 CS 有什么区别？什么场景必须用 GPIO CS？

**满分回答**：
- **硬件 CS**：由 SPI 控制器自动管理，传输开始时自动拉低、结束时自动拉高，时序精确。但数量有限（RK3588 每个 SPI 最多 2 个片选）。
- **GPIO CS**：由软件通过 `gpiod_set_value()` 控制，数量不受限，但可能引入 GPIO 翻转延迟。

当挂接超过 2 个 SPI 从设备，或硬件 CS 引脚被其他功能占用时，必须用 GPIO CS。

### Q6. XPT2046 为什么用定时轮询而不是中断？

**满分回答**：
XPT2046 芯片本身没有中断输出引脚，无法通过硬件中断通知主控触摸事件。因此驱动采用定时轮询（`timer_setup` + `mod_timer`），每隔一定时间（典型 16ms）读取一次 ADC 值判断是否有触摸。

相比之下，GT911 有独立的 INT 引脚，触摸时 INT 拉低，驱动通过中断处理，响应更快且 CPU 占用更低。

### Q7. SPI 驱动中 `spi_setup()` 必须在 probe 中调用吗？如果不调用会怎样？

**满分回答**：
`spi_setup()` 必须在 probe 中调用，它将 `spi_device` 的参数（`mode`、`max_speed_hz`、`bits_per_word`）同步到 SPI 控制器硬件寄存器。

如果不调用，`spi_sync()` 时内核会自动调用 `spi_setup()`，但最佳实践是在 probe 中显式调用，确保配置正确后再进行通信测试（如读取 Chip ID）。

### Q8. RK3588 SPI 的 DMA 和 PIO 模式如何选择？阈值是多少？

**满分回答**：
在 `spi-rockchip.c` 的 `rockchip_spi_transfer_one()` 中：

```c
if (rs->dma_tx.ch && rs->dma_rx.ch &&
    xfer->len >= rs->dma_burst_size) {
    // 启用 DMA
} else {
    // 启用 PIO 中断模式
}
```

`dma_burst_size` 典型值为 16 字节。小于阈值用 PIO（中断 + FIFO），大于等于用 DMA。PIO 适合小数据量、低延迟场景；DMA 适合大数据量、高吞吐场景。

---

## 8. 总结

本部分（Part 2c）完成了 RK3588 平台 I2C/SPI 的完整链路：

| 层级 | 内容 | 源码文件 |
|------|------|----------|
| **硬件资源** | 8×I2C + 6×SPI 控制器地址、中断、时钟 | `rk3588.dtsi` |
| **设备树绑定** | pinctrl、clock、DMA、GPIO CS 配置 | `rk3588-pinctrl.dtsi` |
| **I2C Sensor** | GT911 触摸：probe → 读 Chip ID → 注册 input | `gt1x.c` |
| **SPI Sensor** | XPT2046 触摸：spi_setup → 读 ADC → 轮询上报 | `xpt2046.c` |
| **调试工具** | i2cdetect、spidev_test、evtest、dmesg | — |

---

## 附录：源码索引

| 文件 | 路径 | 关键函数 |
|------|------|----------|
| `i2c-rk3x.c` | `drivers/i2c/busses/i2c-rk3x.c` | `rk3x_i2c_probe()`, `rk3x_i2c_xfer()`, `rk3x_i2c_irq()` |
| `spi-rockchip.c` | `drivers/spi/spi-rockchip.c` | `rockchip_spi_probe()`, `rockchip_spi_transfer_one()`, `rockchip_spi_isr()` |
| `gt1x.c` | `drivers/input/touchscreen/gt1x.c` | `gt1x_i2c_probe()`, `gt1x_i2c_read()`, `gt1x_irq_handler()` |
| `xpt2046.c` | `drivers/input/touchscreen/xpt2046.c` | `xpt2046_probe()`, `xpt2046_read_adc()`, `xpt2046_timer_handler()` |
| `rk3588.dtsi` | `arch/arm64/boot/dts/rockchip/rk3588.dtsi` | I2C0~I2C7, SPI0~SPI5 节点 |

---

> **系列导航**
> - Part 1：基础理论（物理层 + 协议层 + 内核子系统架构）
> - Part 2a：I2C 核心源码走读（`i2c-core-base.c` + `i2c-rk3x.c`）
> - Part 2b：SPI 核心源码走读（`spi.c` + `spi-rockchip.c`）
> - **Part 2c：RK3588 I2C/SPI 驱动 + 设备树（本部分）**
> - Part 3a~c：面试题库（按主题分 chunk）
> - Part 4：实战链路（硬件确认 → 设备树 → 驱动 → 应用验证 → 调试 → 排错）

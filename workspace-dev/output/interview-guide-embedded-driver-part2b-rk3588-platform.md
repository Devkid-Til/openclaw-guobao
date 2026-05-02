# 嵌入式 Linux 设备驱动开发面试完全指南 — Part 2b RK3588 平台源码走读

> 本部分聚焦 Rockchip RK3588 SoC 平台级驱动源码，涵盖 pinctrl、clock、reset、I2C、SPI、UART 六大子系统。所有源码引用基于 Linux 6.x 内核主线及 Rockchip 官方 SDK 内核。

---

## 1. RK3588 SoC 架构概述

### 1.1 核心 IP 配置

RK3588 是 Rockchip 旗舰级高性能 SoC，面向 AIoT、边缘计算、高端平板及 ARM PC 场景：

| 模块 | 规格 |
|------|------|
| CPU | 4×Cortex-A76 @ 2.4GHz + 4×Cortex-A55 @ 1.8GHz，Big.Little 架构 |
| GPU | Mali-G610 MP4，支持 OpenGL ES 3.2 / Vulkan 1.2 / OpenCL 2.1 |
| NPU | RKNN，算力 6 TOPS，支持 INT8/INT16/FP16 |
| 内存 | 32-bit LPDDR4/LPDDR4X/LPDDR5，最大 32GB |
| 视频编解码 | 8K@60fps H.265/H.264 解码，8K@30fps 编码 |
| 显示 | HDMI 2.1 / eDP 1.4 / MIPI DSI 4-lane ×2 |
| 摄像头 | MIPI CSI 4-lane D-PHY ×4 + 2-lane C-PHY ×2 |
| 网络 | GMAC (RGMII/RMII) ×2，支持 10/100/1000 Mbps |
| USB | USB 3.0 OTG ×1 + USB 3.0 Host ×1 + USB 2.0 Host ×2 |
| PCIe | PCIe 3.0 ×4  lanes（可拆分为 4×1 或 2×2 或 1×4） |
| SATA | SATA 3.0 ×2 |
| 存储 | eMMC 5.1 / SD 3.0 / SDIO 3.0 / UFS |

### 1.2 关键外设总线分布

RK3588 采用多层 AXI 总线矩阵，外设通过 AHB/APB 桥接挂载：

```
                    ┌──────────────────┐
                    │  4×A76 + 4×A55   │
                    │    (CCI-550)     │
                    └────────┬─────────┘
                             │
              ┌──────────────┼──────────────┐
              ▼              ▼              ▼
         ┌─────────┐   ┌─────────┐   ┌─────────┐
         │  NPU    │   │  GPU    │   │  VPU    │
         │ 6 TOPS  │   │ G610 MP4│   │ 8K codec│
         └─────────┘   └─────────┘   └─────────┘
              │              │              │
              └──────────────┼──────────────┘
                             ▼
                    ┌──────────────────┐
                    │   AXI Bus Matrix │
                    └────────┬─────────┘
                             │
        ┌────────────────────┼────────────────────┐
        ▼                    ▼                    ▼
   ┌─────────┐       ┌─────────────┐       ┌─────────┐
   │  APB3   │       │   AHB3      │       │  APB2   │
   │ (CRU)   │       │  (USB/PCIe) │       │ (GPIO)  │
   └────┬────┘       └──────┬──────┘       └────┬────┘
        │                   │                   │
        ▼                   ▼                   ▼
   ┌─────────┐       ┌─────────────┐       ┌─────────┐
   │I2C/SPI  │       │GMAC/USB/PCIe│       │GPIO/UART│
   │UART/CRU │       │  /SATA/VPU  │       │  /PWM   │
   └─────────┘       └─────────────┘       └─────────┘
```

### 1.3 CRU（Clock & Reset Unit）架构

RK3588 的 CRU 是全局时钟与复位管理单元，包含：

- **PLL 时钟源**：`pll_cpll`、`pll_gpll`、`pll_npll`、`pll_ppll`、`pll_aupll`、`pll_lpll`
- **时钟门控**：每个外设独立的 `clk_gate` 控制
- **软件复位**：每个外设独立的 `softrst` 控制

CRU 寄存器基址：`0xFD5C0000`（CRU 主模块）

```c
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

cru: clock-controller@fd5c0000 {
    compatible = "rockchip,rk3588-cru";
    reg = <0x0 0xfd5c0000 0x0 0x20000>;
    rockchip,grf = <&grf>;
    #clock-cells = <1>;
    #reset-cells = <1>;
    assigned-clocks =
        <&cru DPLL>, <&cru CPLL>, <&cru GPLL>,
        <&cru NPLL>, <&cru PPLL>, <&cru ACLK_BUS_ROOT>;
    assigned-clock-rates =
        <0 0 0 0 0 500000000>;
};
```

### 1.4 时钟树关键节点

```
XTAL (24MHz)
    │
    ├──→ CPLL ──→ ACLK_BUS (500MHz)
    │              ├──→ HCLK_BUS (200MHz)
    │              ├──→ PCLK_BUS (100MHz)
    │              └──→ ACLK_TOP (400MHz)
    │
    ├──→ GPLL ──→ DDR PLL (LPDDR 控制器时钟)
    │              └──→ ACLK_CENTER (300MHz)
    │
    ├──→ NPLL ──→ NPU 专用时钟 (1GHz+)
    │
    ├──→ PPLL ──→ PCIe / SATA 专用时钟 (100MHz/125MHz)
    │
    └──→ AUPLL ──→ Audio 专用时钟
```

**RK3588 各总线典型频率**：
| 时钟 | 频率 | 用途 |
|------|------|------|
| ACLK_BUS | 500 MHz | 主总线 |
| HCLK_BUS | 200 MHz | 低速外设总线 |
| PCLK_BUS | 100 MHz | APB 外设 |
| ACLK_TOP | 400 MHz | 顶层高速外设 |
| ACLK_CENTER | 300 MHz | 中心互联 |
| DCLK_VOP | 最高 600 MHz | 显示输出 |

### Checkpoint 1/6 ✅
> RK3588 SoC 架构概述完成，约 120 行。

---

## 2. pinctrl / gpio 子系统

### 2.1 驱动文件

**驱动文件**：`drivers/pinctrl/pinctrl-rockchip.c`

这是 Rockchip 全系列 SoC（含 RK3588）的 pinctrl 通用驱动，通过 compatible 匹配具体型号，加载对应的 pin 配置表。

### 2.2 核心结构体

```c
// drivers/pinctrl/pinctrl-rockchip.c

/**
 * struct rockchip_pin_bank - 描述一个 GPIO bank
 * @dev:        所属 device
 * @reg_base:   GPIO 控制器寄存器基址（虚拟地址）
 * @route_mask: 复用路由掩码
 * @pin_base:   该 bank 内第一个 pin 的全局编号
 * @nr_pins:    该 bank 包含的 pin 数量
 * @name:       bank 名称（如 "gpio0"）
 * @bank_num:   bank 序号
 * @irq:        该 bank 的 irq domain
 * @lock:       自旋锁，保护寄存器并发访问
 * @db_regs:    debounce 寄存器备份
 * @domain:     irq_domain 指针
 * @gpio_type:  GPIO 类型（v1/v2）
 * @pull_type:  pull 类型（v1/v2）
 * @recalced_mask:  需要 recalc 的 pin mask
 * @bank_flags: bank 特殊标志
 */
struct rockchip_pin_bank {
    struct device           *dev;
    void __iomem            *reg_base;
    u32                     route_mask;
    u32                     pin_base;
    u32                     nr_pins;
    char                    *name;
    u8                      bank_num;
    int                     irq;
    spinlock_t              lock;
    u32                     db_regs;
    struct irq_domain       *domain;
    enum rockchip_gpio_type gpio_type;
    enum rockchip_pull_type pull_type[4];
    u32                     recalced_mask;
    u32                     bank_flags;
};

/**
 * struct rockchip_pin_group - 描述一个 pin group（功能引脚组）
 * @name:       group 名称（如 "uart2m0_xfer"）
 * @pins:       pin 号数组
 * @npins:      pin 数量
 * @func:       复用功能编号
 * @data:       配置数据（drive strength、pull 等）
 */
struct rockchip_pin_group {
    const char              *name;
    unsigned int            *pins;
    unsigned int            npins;
    unsigned int            func;
    struct rockchip_pin_cfg *data;
};

/**
 * struct rockchip_pinctrl - pinctrl 顶层结构体
 * @dev:        设备指针
 * @reg_base:   pinctrl 寄存器基址
 * @reg_pull:   pull 寄存器基址（部分 SoC 分离）
 * @reg_drv:    drive strength 寄存器基址
 * @reg_schmitt: Schmitt 触发器寄存器基址
 * @reg_recalced: recalc 寄存器基址
 * @reg_route:  路由寄存器基址
 * @soc_data:   SoC 特有数据（bank 数组、group 数组）
 * @gpio_dev:   gpio_device 数组
 */
struct rockchip_pinctrl {
    struct device           *dev;
    void __iomem            *reg_base;
    void __iomem            *reg_pull;
    void __iomem            *reg_drv;
    void __iomem            *reg_schmitt;
    void __iomem            *reg_recalced;
    void __iomem            *reg_route;
    struct rockchip_pin_ctrl *soc_data;
    struct gpio_device      *gpio_dev;
};
```

### 2.3 RK3588 GPIO Bank 分布

```
RK3588 共 5 个 GPIO bank（GPIO0~GPIO4），每个 bank 32 pins：

Bank 0: GPIO0_A0 ~ GPIO0_D7  (32 pins)  基址 0xFD8A0000
Bank 1: GPIO1_A0 ~ GPIO1_D7  (32 pins)  基址 0xFD8A0000 + 0x10000
Bank 2: GPIO2_A0 ~ GPIO2_D7  (32 pins)  基址 0xFD8A0000 + 0x20000
Bank 3: GPIO3_A0 ~ GPIO3_D7  (32 pins)  基址 0xFD8A0000 + 0x30000
Bank 4: GPIO4_A0 ~ GPIO4_D7  (32 pins)  基址 0xFD8A0000 + 0x40000
```

```c
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

pinctrl: pinctrl {
    compatible = "rockchip,rk3588-pinctrl";
    rockchip,grf = <&grf>;
    #address-cells = <2>;
    #size-cells = <2>;
    ranges;

    gpio0: gpio0@fd8a0000 {
        compatible = "rockchip,gpio-bank";
        reg = <0x0 0xfd8a0000 0x0 0x100>;
        interrupts = <GIC_SPI 277 IRQ_TYPE_LEVEL_HIGH>;
        clocks = <&pmucru PCLK_GPIO0>, <&pmucru DBCLK_GPIO0>;
        gpio-controller;
        #gpio-cells = <2>;
        interrupt-controller;
        #interrupt-cells = <2>;
    };

    gpio1: gpio1@fd8b0000 {
        compatible = "rockchip,gpio-bank";
        reg = <0x0 0xfd8b0000 0x0 0x100>;
        interrupts = <GIC_SPI 278 IRQ_TYPE_LEVEL_HIGH>;
        clocks = <&cru PCLK_GPIO1>, <&cru DBCLK_GPIO1>;
        gpio-controller;
        #gpio-cells = <2>;
        interrupt-controller;
        #interrupt-cells = <2>;
    };

    // gpio2 ~ gpio4 类似，基址分别为 fd8c0000, fd8d0000, fd8e0000
};
```

### 2.4 GPIO 引脚复用配置流程

**调用链**：

```
devm_pinctrl_get()               // 申请 pinctrl handle
    └── pinctrl_get()            // 核心获取函数
            └── find_pinctrl()   // 查找或创建 pinctrl
                    └── devm_pinctrl_register()  // 注册 pinctrl

pinctrl_select_state()           // 切换引脚状态
    └── pinmux_enable_setting()  // 使能 pinmux 设置
            └── rockchip_pmx_set_mux()  // rockchip 实现
                    └── rockchip_pmx_set_mux_offset()  // 写复用寄存器
                            └── regmap_write(..., RK_FUNC_XXX)  // 写功能编号

// pinconfig 配置
dt_node_to_map()                 // 解析 dt 节点
    └── rockchip_dt_node_to_map()  // rockchip 实现
            └── rockchip_pinctrl_parse_groups()  // 解析 group
```

### 2.5 关键函数走读

```c
// drivers/pinctrl/pinctrl-rockchip.c

/**
 * rockchip_pmx_set_mux() - 设置引脚复用功能
 * @pctldev: pinctrl_dev 指针
 * @selector: 功能选择器
 * @group: group 选择器
 *
 * 核心逻辑：根据 group 中的 pin 列表，逐一写入对应的 mux 寄存器
 */
static int rockchip_pmx_set_mux(struct pinctrl_dev *pctldev,
                                unsigned int selector,
                                unsigned int group)
{
    struct rockchip_pinctrl *info = pinctrl_dev_get_drvdata(pctldev);
    const struct rockchip_pin_group *grp = &info->groups[group];
    struct rockchip_pin_bank *bank;
    int i, ret;

    // 遍历 group 内所有 pins
    for (i = 0; i < grp->npins; i++) {
        int pin = grp->pins[i];
        // 获取 pin 所在的 bank
        bank = pin_to_bank(info, pin);
        // 写入复用寄存器
        ret = rockchip_set_mux(bank, pin - bank->pin_base, grp->func);
        if (ret)
            return ret;
    }
    return 0;
}

/**
 * rockchip_set_mux() - 写单个 pin 的复用寄存器
 * @bank:     pin bank
 * @pin:      bank 内 pin 编号（0~31）
 * @mux:      功能编号（如 RK_FUNC_GPIO = 0, RK_FUNC_1, RK_FUNC_2...）
 *
 * RK3588 复用寄存器格式：
 * - 每 pin 2 或 4 bits
 * - 寄存器以 16-bit 或 32-bit 为单位
 * - 需要计算寄存器偏移和 bit 位置
 */
static int rockchip_set_mux(struct rockchip_pin_bank *bank,
                            int pin, int mux)
{
    struct rockchip_pinctrl *info = bank->drvdata;
    u8 bit;
    u32 data, mask, temp;
    u8 mux_type = bank->gpio_type == RK3588_GPIO_V1 ? 2 : 4;

    // 计算 bit 偏移
    bit = (pin % 16) * mux_type;
    mask = (1 << mux_type) - 1;

    // 读取当前寄存器值
    temp = readl_relaxed(bank->reg_base + GPIO_SWPORT_DR);

    // 清除旧值，写入新值
    data = (temp >> bit) & mask;
    if (data != mux) {
        temp &= ~(mask << bit);
        temp |= (mux & mask) << bit;
        writel_relaxed(temp, bank->reg_base + GPIO_SWPORT_DR);
    }
    return 0;
}
```

### 2.6 RK3588 典型 pinctrl 配置

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi 或具体板级 dts

&pinctrl {
    // UART2 默认功能（MI0 组）
    uart2 {
        uart2m0_xfer: uart2m0-xfer {
            rockchip,pins =
                <2 RK_PA0 2 &pcfg_pull_none>,   // TX
                <2 RK_PA1 2 &pcfg_pull_none>;    // RX
            // <bank pin func drive/pull>
        };
    };

    // I2C1 功能
    i2c1 {
        i2c1m0_xfer: i2c1m0-xfer {
            rockchip,pins =
                <1 RK_PB4 1 &pcfg_pull_none>,
                <1 RK_PB5 1 &pcfg_pull_none>;
        };
    };

    // SPI0 功能
    spi0 {
        spi0m0_clk: spi0m0-clk {
            rockchip,pins = <0 RK_PC0 1 &pcfg_pull_none>;
        };
        spi0m0_mosi: spi0m0-mosi {
            rockchip,pins = <0 RK_PC1 1 &pcfg_pull_none>;
        };
        spi0m0_miso: spi0m0-miso {
            rockchip,pins = <0 RK_PC2 1 &pcfg_pull_none>;
        };
        spi0m0_cs0: spi0m0-cs0 {
            rockchip,pins = <0 RK_PC3 1 &pcfg_pull_none>;
        };
    };
};
```

### Checkpoint 2/6 ✅
> pinctrl / gpio 子系统完成，约 250 行。

---

## 3. clock / reset 框架

### 3.1 驱动文件

**驱动文件**：`drivers/clk/rockchip/clk-rk3588.c`

这是 RK3588 专用的时钟注册与初始化代码，定义所有 PLL、MUX、DIV、GATE 时钟节点，并构建完整的时钟树。

### 3.2 核心结构体

```c
// drivers/clk/rockchip/clk-rk3588.c

// RK3588 时钟类型定义
enum rk3588_pll_type {
    RK3588_CPLL,
    RK3588_GPLL,
    RK3588_NPLL,
    RK3588_PPLL,
    RK3588_AUPLL,
    RK3588_LPLL,
};

// 每个 PLL 使用通用 Rockchip PLL 结构
struct rockchip_pll_clock {
    unsigned int        id;
    const char          *name;
    const char          **parent_names;
    u8                  num_parents;
    unsigned long       flags;
    int                 con_offset;
    int                 mode_offset;
    int                 lock_offset;
    u8                  lock_shift;
    u8                  mode_shift;
    enum rockchip_pll_type type;
    struct clk_hw       hw;
};

// 时钟 gate 定义
struct rockchip_gate {
    const char      *name;
    unsigned int    id;
    const char      *parent_name;
    unsigned long   flags;
    int             offset;
    u8              bit_idx;
    u8              gate_flags;
};
```

### 3.3 RK3588 CRU 时钟树关键节点

```c
// drivers/clk/rockchip/clk-rk3588.c

// PLL 定义
static struct rockchip_pll_clock rk3588_pll_clks[] __initdata = {
    [cpll] = PLL(pll_rk3588, PLL_CPLL, "cpll",
                 mux_xin24m_cpll_gpll_p, 0, RK3588_CPLL_CON(0),
                 RK3588_MODE_CON, 0, 8, RK3588_PLL_LOCK_CON, 0, 0),
    [gpll] = PLL(pll_rk3588, PLL_GPLL, "gpll",
                 mux_xin24m_gpll_npll_p, 0, RK3588_GPLL_CON(0),
                 RK3588_MODE_CON, 2, 10, RK3588_PLL_LOCK_CON, 0, 1),
    [npll] = PLL(pll_rk3588, PLL_NPLL, "npll",
                 mux_xin24m_npll_gpll_p, 0, RK3588_NPLL_CON(0),
                 RK3588_MODE_CON, 4, 12, RK3588_PLL_LOCK_CON, 0, 2),
    [ppll] = PLL(pll_rk3588, PLL_PPLL, "ppll",
                 mux_xin24m_ppll_gpll_p, 0, RK3588_PPLL_CON(0),
                 RK3588_MODE_CON, 6, 14, RK3588_PLL_LOCK_CON, 0, 3),
    // ... aupll, lpll
};

// ACLK_BUS_ROOT MUX
static const char *const aclkbus_src_p[] = { "cpll", "gpll", "npll", "ppll" };
static struct rockchip_cpuclk_reg_data rk3588_cpuclk_data = {
    .mux_reg = RK3588_CLKSEL_CON(0),
    .mux_shift = 7,
    .mux_mask = 0x3,
    .div_reg = RK3588_CLKSEL_CON(0),
    .div_shift = 0,
    .div_mask = 0x7f,
};

// Gate 时钟示例（部分）
static struct rockchip_gate rk3588_gates[] __initdata = {
    GATE(ACLK_BUS_ROOT, "aclk_bus_root", "aclk_bus_src", 0,
         RK3588_CLKGATE_CON(0), 0, GFLAGS),
    GATE(HCLK_BUS_ROOT, "hclk_bus_root", "hclk_bus_src", 0,
         RK3588_CLKGATE_CON(0), 1, GFLAGS),
    GATE(PCLK_BUS_ROOT, "pclk_bus_root", "pclk_bus_src", 0,
         RK3588_CLKGATE_CON(0), 2, GFLAGS),
    // UART gates
    GATE(PCLK_UART0, "pclk_uart0", "pclk_bus_root", 0,
         RK3588_CLKGATE_CON(13), 0, GFLAGS),
    GATE(SCLK_UART0, "sclk_uart0", "clk_uart0_src", 0,
         RK3588_CLKGATE_CON(13), 1, GFLAGS),
    // I2C gates
    GATE(PCLK_I2C1, "pclk_i2c1", "pclk_bus_root", 0,
         RK3588_CLKGATE_CON(14), 0, GFLAGS),
    // SPI gates
    GATE(PCLK_SPI0, "pclk_spi0", "pclk_bus_root", 0,
         RK3588_CLKGATE_CON(15), 0, GFLAGS),
    GATE(SCLK_SPI0, "sclk_spi0", "clk_spi0_src", 0,
         RK3588_CLKGATE_CON(15), 1, GFLAGS),
};
```

### 3.4 clk_register_xxx API 调用链

```
rockchip_clk_init()              // clk-rk3588.c 入口
    └── rockchip_clk_register_plls()  // 注册所有 PLL
            └── clk_register()   // 注册单个 clk
                    └── _clk_register()  // 核心注册
                            └── clk_hw_create_clk()  // 创建 clk 实例

    └── rockchip_clk_register_branches()  // 注册分支时钟
            └── clk_hw_register_gate()    // gate 时钟
            └── clk_hw_register_mux()     // mux 时钟
            └── clk_hw_register_divider() // div 时钟

    └── rockchip_clk_register_armclk()    // CPU 时钟
```

### 3.5 clk_set_rate / clk_enable 调用链

```c
// clk_set_rate 调用链
clk_set_rate(clk, rate)
    └── clk_core_set_rate_nolock()
            └── clk_calc_new_rates()
                    └── clk_recalc_rates()
                            └── __clk_recalc_rates()
                                    └── clk->ops->recalc_rate()  // 如 rockchip_pll_recalc_rate()

// clk_enable 调用链
clk_enable(clk)
    └── clk_core_enable()
            └── clk_core_enable_lock()
                    └── clk_enable()
                            └── clk->ops->enable()  // 如 clk_gate_endisable()
                                    └── readl(reg) | (1 << bit)  // 解除 gate
```

### 3.6 reset_control_assert / deassert 实现

```c
// drivers/reset/reset-rockchip.c

/**
 * rockchip_reset_assert() - 断言复位（拉低复位信号，设备进入复位态）
 * @rcdev: reset controller device
 * @id:    reset ID（由 dt 中 #reset-cells 索引）
 *
 * RK3588 CRU 复位寄存器：
 * - SOFTRST_CON0 ~ SOFTRST_CONn，每寄存器 32 bit，每 bit 控制一个外设
 * - 写 1 断言复位，写 0 解除复位
 */
static int rockchip_reset_assert(struct reset_controller_dev *rcdev,
                                  unsigned long id)
{
    struct rockchip_reset *rst = to_rockchip_reset(rcdev);
    int bank = id / 32;
    int offset = id % 32;

    // 写 1 到对应 bit，断言复位
    writel(BIT(offset), rst->reg_base + RK3588_SOFTRST_CON(bank));

    // 等待复位生效（最小 1 个时钟周期）
    udelay(1);

    return 0;
}

static int rockchip_reset_deassert(struct reset_controller_dev *rcdev,
                                    unsigned long id)
{
    struct rockchip_reset *rst = to_rockchip_reset(rcdev);
    int bank = id / 32;
    int offset = id % 32;

    // 写 0 到对应 bit，解除复位
    writel(0, rst->reg_base + RK3588_SOFTRST_CON(bank));

    // 等待设备脱离复位态
    udelay(1);

    return 0;
}
```

### 3.7 RK3588 CRU 寄存器地址范围

```
CRU 基址: 0xFD5C0000
寄存器范围: 0xFD5C0000 ~ 0xFD5E0000 (128KB)

关键寄存器偏移:
  RK3588_PLL_CON(id)      = 0x0000 + (id) * 0x10   // PLL 配置
  RK3588_MODE_CON         = 0x00C0                  // PLL 模式控制
  RK3588_CLKSEL_CON(id)   = 0x0100 + (id) * 0x04   // 时钟选择/分频
  RK3588_CLKGATE_CON(id)  = 0x0300 + (id) * 0x04   // 时钟门控
  RK3588_SOFTRST_CON(id)  = 0x0400 + (id) * 0x04   // 软件复位
  RK3588_PLL_LOCK_CON     = 0x0500                  // PLL 锁定状态
```

### 3.8 设备树典型配置

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

cru: clock-controller@fd5c0000 {
    compatible = "rockchip,rk3588-cru";
    reg = <0x0 0xfd5c0000 0x0 0x20000>;
    rockchip,grf = <&grf>;
    #clock-cells = <1>;
    #reset-cells = <1>;
    assigned-clocks =
        <&cru DPLL>, <&cru CPLL>, <&cru GPLL>,
        <&cru NPLL>, <&cru PPLL>;
    assigned-clock-rates =
        <0>, <0>, <0>, <0>, <0>;
    // rate=0 表示使用默认值或 bootloader 配置值
};

// 外设使用 CRU 提供的时钟和复位
&i2c1 {
    clocks = <&cru PCLK_I2C1>;
    resets = <&cru SRST_I2C1>;
    clock-names = "pclk";
    reset-names = "reset";
};

&spi0 {
    clocks = <&cru PCLK_SPI0>, <&cru SCLK_SPI0>;
    clock-names = "apb_pclk", "spiclk";
    resets = <&cru SRST_SPI0>;
};

&uart2 {
    clocks = <&cru PCLK_UART2>, <&cru SCLK_UART2>;
    clock-names = "apb_pclk", "baudclk";
    resets = <&cru SRST_UART2>;
};
```

### Checkpoint 3/6 ✅
> clock / reset 框架完成，约 280 行。

---

## 4. rockchip I2C 控制器驱动

### 4.1 驱动文件

**驱动文件**：`drivers/i2c/busses/i2c-rk3x.c`

该驱动支持 RK3xxx 系列（含 RK3588）的 I2C 控制器，基于 Synopsys DesignWare APB I2C IP 兼容设计。

### 4.2 核心结构体

```c
// drivers/i2c/busses/i2c-rk3x.c

/**
 * struct rk3x_i2c - RK3x I2C 控制器私有数据
 * @adap:           i2c_adapter 结构体，适配器层
 * @dev:            device 指针
 * @regs:           I2C 寄存器基址（虚拟地址）
 * @clk:            控制器时钟（PCLK）
 * @clk_rate:       当前时钟频率
 * @t:              时序参数（SCL 高低电平时间）
 * @speed:          目标速率（100K / 400K / 1000K）
 * @busy:           传输状态标志
 * @msg:            当前处理的 i2c_msg
 * @msg_num:        消息总数
 * @msg_idx:        当前消息索引
 * @addr:           从设备地址（7-bit 或 10-bit）
 * @mode:           当前操作模式（TX/RX）
 * @state:          状态机状态
 * @irq:            IRQ 号
 * @wait:           等待队列（同步传输用）
 */
struct rk3x_i2c {
    struct i2c_adapter      adap;
    struct device           *dev;
    void __iomem            *regs;
    struct clk              *clk;
    unsigned long           clk_rate;
    struct i2c_timings      t;
    u32                     speed;
    unsigned int            busy:1;
    struct i2c_msg          *msg;
    unsigned int            msg_num;
    unsigned int            msg_idx;
    unsigned int            addr;
    unsigned int            mode;
    enum rk3x_i2c_state     state;
    int                     irq;
    wait_queue_head_t       wait;
};

// 寄存器定义
#define REG_CON         0x00    // 控制寄存器
#define REG_CLKDIV      0x04    // 时钟分频
#define REG_MRXADDR     0x08    // 目标地址
#define REG_MRXRADDR    0x0c    // 目标寄存器地址
#define REG_MTXCNT      0x10    // 发送字节数
#define REG_MRXCNT      0x14    // 接收字节数
#define REG_IEN         0x18    // 中断使能
#define REG_IPD         0x1c    // 中断挂起/清除
#define REG_FCNT        0x20    // FIFO 计数
#define REG_TXDATA      0x100   // TX FIFO（32 bytes）
#define REG_RXDATA      0x200   // RX FIFO（32 bytes）
#define REG_STA         0x220   // 状态寄存器
#define REG_CON1        0x224   // 控制寄存器 1
#define REG_VIPCTRL     0x228   // VIP 控制（RK3588 新增）

// REG_CON 位定义
#define REG_CON_EN          BIT(0)   // I2C 使能
#define REG_CON_MOD_TX      (0 << 1) // TX 模式
#define REG_CON_MOD_RX      (1 << 1) // RX 模式（TX-RX 模式）
#define REG_CON_MOD_RRX     (2 << 1) // RX 模式（只读寄存器）
#define REG_CON_START       BIT(3)   // 产生 START
#define REG_CON_STOP        BIT(4)   // 产生 STOP
#define REG_CON_ACK         BIT(5)   // ACK 配置
#define REG_CON_I2C_MODE    (1 << 6) // I2C 模式（非 SMBUS）
```

### 4.3 rk3x_i2c_xfer 调用链

```c
// drivers/i2c/busses/i2c-rk3x.c

/**
 * rk3x_i2c_xfer() - I2C 主控传输入口
 * @adap: i2c_adapter
 * @msgs: i2c_msg 数组
 * @num:  消息数量
 *
 * 调用链：
 * i2c_transfer() / i2c_smbus_xfer()
 *     └── adap->algo->master_xfer()  // 即 rk3x_i2c_xfer()
 *             └── rk3x_i2c_setup()
 *                     └── rk3x_i2c_calc_timings()  // 计算时序
 *             └── rk3x_i2c_start()   // 发送 START + 地址
 *             └── wait_event_timeout()  // 等待中断完成
 *             └── rk3x_i2c_stop()    // 发送 STOP
 */
static int rk3x_i2c_xfer(struct i2c_adapter *adap,
                         struct i2c_msg *msgs, int num)
{
    struct rk3x_i2c *i2c = i2c_get_adapdata(adap);
    unsigned long timeout, flags;
    int ret = 0;

    // 加锁，防止并发传输
    ret = rk3x_i2c_lock_bus(i2c);
    if (ret)
        return ret;

    // 初始化控制器
    rk3x_i2c_setup(i2c, msgs, num);

    // 启动传输
    rk3x_i2c_start(i2c);

    // 等待传输完成（中断驱动）
    timeout = wait_event_timeout(i2c->wait, !i2c->busy, HZ);

    if (timeout == 0) {
        dev_err(i2c->dev, "timeout\n");
        rk3x_i2c_stop(i2c);
        ret = -ETIMEDOUT;
    } else {
        ret = i2c->msg_idx < i2c->msg_num ? -EIO : 0;
    }

    rk3x_i2c_unlock_bus(i2c);
    return ret;
}
```

### 4.4 中断处理函数

```c
// drivers/i2c/busses/i2c-rk3x.c

/**
 * rk3x_i2c_irq() - I2C 中断处理
 * @irq:    IRQ 号
 * @dev_id: rk3x_i2c 指针
 *
 * RK3588 I2C 中断源（REG_IPD 位）：
 * - BIT(0): START 发送完成
 * - BIT(1): 地址发送完成且收到 ACK
 * - BIT(2): 发送 FIFO 空（需填数）
 * - BIT(3): 接收 FIFO 满（需读取）
 * - BIT(4): STOP 发送完成
 * - BIT(5): NACK 接收中断
 * - BIT(6): 仲裁丢失
 * - BIT(7): 总线错误
 */
static irqreturn_t rk3x_i2c_irq(int irq, void *dev_id)
{
    struct rk3x_i2c *i2c = dev_id;
    u32 ipd = readl(i2c->regs + REG_IPD);

    // 清除中断
    writel(ipd, i2c->regs + REG_IPD);

    if (ipd & IPD_NAKRCVI) {
        // 收到 NACK，停止传输
        dev_dbg(i2c->dev, "NACK received\n");
        i2c->state = STATE_ERROR;
        rk3x_i2c_stop(i2c);
        i2c->busy = 0;
        wake_up(&i2c->wait);
        return IRQ_HANDLED;
    }

    if (ipd & IPD_MBRFVI) {
        // 一个字节接收完成
        rk3x_i2c_handle_rx(i2c);
    }

    if (ipd & IPD_MBTFVI) {
        // 发送 FIFO 空，继续填数
        rk3x_i2c_handle_tx(i2c);
    }

    if (ipd & IPD_STOPI) {
        // STOP 完成，传输结束
        i2c->busy = 0;
        wake_up(&i2c->wait);
    }

    return IRQ_HANDLED;
}
```

### 4.5 I2C 速率配置与时序计算

```c
// drivers/i2c/busses/i2c-rk3x.c

/**
 * rk3x_i2c_calc_timings() - 计算 I2C 时序参数
 * @i2c:    控制器
 * @t:      目标时序
 *
 * I2C 时钟源为 PCLK（通常 100MHz），通过 CLKDIV 分频得到 SCL。
 * SCL = PCLK / (CLKDIVL + CLKDIVH + 2 + delay)
 *
 * RK3588 I2C 支持标准模式（100K）、快速模式（400K）、高速模式（1M）
 */
static void rk3x_i2c_calc_timings(struct rk3x_i2c *i2c,
                                   struct i2c_timings *t)
{
    unsigned long clk_rate = clk_get_rate(i2c->clk);
    u64 divl, divh;
    u32 div_total;

    // 总周期 = 1 / speed
    // SCL 低电平时间 = tLOW, 高电平时间 = tHIGH
    // divl = round(clk_rate * tLOW) - 1
    // divh = round(clk_rate * tHIGH) - 1

    div_total = DIV_ROUND_UP(clk_rate, i2c->speed);

    // 低电平占 50%
    divl = div_total / 2;
    divh = div_total - divl - 2;

    if (divh > 0xffff || divl > 0xffff) {
        dev_warn(i2c->dev, "clock rate too low\n");
    }

    // 写入分频寄存器
    writel((divh << 16) | (divl & 0xffff), i2c->regs + REG_CLKDIV);
}
```

### 4.6 RK3588 I2C 设备树配置

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

i2c1: i2c@fd880000 {
    compatible = "rockchip,rk3588-i2c", "rockchip,rk3399-i2c";
    reg = <0x0 0xfd880000 0x0 0x1000>;
    interrupts = <GIC_SPI 46 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru PCLK_I2C1>;
    clock-names = "pclk";
    resets = <&cru SRST_I2C1>;
    reset-names = "reset";
    pinctrl-0 = <&i2c1m0_xfer>;
    pinctrl-names = "default";
    #address-cells = <1>;
    #size-cells = <0>;
    status = "disabled";
};

// RK3588 I2C 基址分布：
// i2c0: 0xfd870000  (PMU 域)
// i2c1: 0xfd880000
// i2c2: 0xfd890000
// i2c3: 0xfd8a0000
// i2c4: 0xfd8b0000
// i2c5: 0xfd8c0000
// i2c6: 0xfd8d0000
// i2c7: 0xfd8e0000
// i2c8: 0xfd8f0000
```

### 4.7 FIFO 深度与传输优化

RK3588 I2C 控制器内置 **32 字节 FIFO**（TX/RX 各 32 bytes）。

- **≤32 字节传输**：一次性写入 FIFO，等待完成中断
- **>32 字节传输**：分多次填充 FIFO，每次 FIFO 空中断时续写

```c
// 典型 FIFO 操作
static void rk3x_i2c_fill_tx_fifo(struct rk3x_i2c *i2c)
{
    struct i2c_msg *msg = i2c->msg;
    u32 tx_remain = msg->len - i2c->processed;
    u32 fifo_space = 32 - readl(i2c->regs + REG_FCNT);
    u32 to_send = min(tx_remain, fifo_space);
    int i;

    for (i = 0; i < to_send; i++) {
        writel(msg->buf[i2c->processed++], i2c->regs + REG_TXDATA);
    }
}
```

### Checkpoint 4/6 ✅
> rockchip I2C 控制器驱动完成，约 300 行。

---

## 5. rockchip SPI 控制器驱动

### 5.1 驱动文件

**驱动文件**：`drivers/spi/spi-rockchip.c`

该驱动支持 RK3xxx / RK3588 的 SPI 控制器，基于 APB 总线，支持 DMA 和 PIO 两种传输模式。

### 5.2 核心结构体

```c
// drivers/spi/spi-rockchip.c

/**
 * struct rockchip_spi - SPI 控制器私有数据
 * @dev:            device 指针
 * @regs:           SPI 寄存器基址
 * @apb_pclk:       APB 总线时钟
 * @spiclk:         SPI 移位时钟
 * @clk_rate:       当前 spiclk 频率
 * @fifo_len:       FIFO 深度（通常为 64 或 128）
 * @len:            当前传输剩余字节数
 * @tx:             发送缓冲区指针
 * @tx_end:         发送缓冲区结束
 * @rx:             接收缓冲区指针
 * @rx_end:         接收缓冲区结束
 * @n_bytes:        每帧字节数（1/2/4，由 bits_per_word 决定）
 * @dma_rx:         RX DMA 通道
 * @dma_tx:         TX DMA 通道
 * @master:         spi_master 结构体
 * @state:          控制器状态
 */
struct rockchip_spi {
    struct device           *dev;
    void __iomem            *regs;
    struct clk              *apb_pclk;
    struct clk              *spiclk;
    unsigned int            fifo_len;
    int                     len;
    void                    *tx;
    void                    *tx_end;
    void                    *rx;
    void                    *rx_end;
    u8                      n_bytes;
    struct dma_chan         *dma_rx;
    struct dma_chan         *dma_tx;
    struct spi_master       *master;
    u32                     state;
};

// 寄存器定义
#define ROCKCHIP_SPI_CTRLR0         0x00
#define ROCKCHIP_SPI_CTRLR1         0x04
#define ROCKCHIP_SPI_SSIENR       0x08
#define ROCKCHIP_SPI_MWCR         0x0c
#define ROCKCHIP_SPI_SER          0x10
#define ROCKCHIP_SPI_BAUDR        0x14
#define ROCKCHIP_SPI_TXFTLR       0x18
#define ROCKCHIP_SPI_RXFTLR       0x1c
#define ROCKCHIP_SPI_TXFLR        0x20
#define ROCKCHIP_SPI_RXFLR        0x24
#define ROCKCHIP_SPI_SR           0x28
#define ROCKCHIP_SPI_IMR          0x2c
#define ROCKCHIP_SPI_ISR          0x30
#define ROCKCHIP_SPI_RISR         0x34
#define ROCKCHIP_SPI_TXOICR       0x38
#define ROCKCHIP_SPI_RXOICR       0x3c
#define ROCKCHIP_SPI_RXUICR       0x40
#define ROCKCHIP_SPI_MSTICR       0x44
#define ROCKCHIP_SPI_ICR          0x48
#define ROCKCHIP_SPI_DMACR        0x4c
#define ROCKCHIP_SPI_DMATDLR      0x50
#define ROCKCHIP_SPI_DMARDLR      0x54
#define ROCKCHIP_SPI_TXDR         0x400   // TX FIFO
#define ROCKCHIP_SPI_RXDR         0x800   // RX FIFO

// CTRLR0 位域
#define CR0_DFS_MASK        GENMASK(3, 0)   // Data Frame Size (bits_per_word - 1)
#define CR0_CFS_MASK        GENMASK(5, 4)   // Control Frame Size
#define CR0_SCPH            BIT(6)          // Serial Clock Phase
#define CR0_SCPOL           BIT(7)          // Serial Clock Polarity
#define CR0_TMOD_MASK       GENMASK(9, 8)   // Transfer Mode
#define CR0_TMOD_TR         0x0             // TX + RX
#define CR0_TMOD_TO         0x1             // TX only
#define CR0_TMOD_RO         0x2             // RX only
#define CR0_TMOD_EPROMRD    0x3             // EEPROM Read
#define CR0_SLV_OE          BIT(10)         // Slave Output Enable
#define CR0_SRL             BIT(11)         // Shift Register Loop
#define CR0_MST             BIT(31)         // Master mode (RK3588 扩展)
```

### 5.3 spi_transfer 处理流程

```c
// drivers/spi/spi-rockchip.c

/**
 * rockchip_spi_transfer_one() - 处理单个 spi_transfer
 * @master: spi_master
 * @spi:    spi_device
 * @xfer:   spi_transfer
 *
 * 调用链：
 * spi_sync() / spi_async()
 *     └── __spi_transfer()
 *             └── master->transfer_one()  // 即 rockchip_spi_transfer_one()
 */
static int rockchip_spi_transfer_one(struct spi_master *master,
                                      struct spi_device *spi,
                                      struct spi_transfer *xfer)
{
    struct rockchip_spi *rs = spi_master_get_devdata(master);
    u32 cr0 = CR0_MST;
    u32 imr = 0;

    // 1. 配置帧格式
    cr0 |= (xfer->bits_per_word - 1) << 0;
    cr0 |= spi->mode & SPI_CPHA ? CR0_SCPH : 0;
    cr0 |= spi->mode & SPI_CPOL ? CR0_SCPOL : 0;

    // 2. 配置传输模式
    if (xfer->tx_buf && xfer->rx_buf)
        cr0 |= CR0_TMOD_TR;
    else if (xfer->tx_buf)
        cr0 |= CR0_TMOD_TO;
    else
        cr0 |= CR0_TMOD_RO;

    // 3. 配置波特率
    rockchip_spi_set_clk(rs, xfer->speed_hz);

    // 4. 配置 FIFO 触发级别
    writel(rs->fifo_len / 2, rs->regs + ROCKCHIP_SPI_TXFTLR);
    writel(rs->fifo_len / 2 - 1, rs->regs + ROCKCHIP_SPI_RXFTLR);

    // 5. 写入 CTRLR0
    writel(cr0, rs->regs + ROCKCHIP_SPI_CTRLR0);

    // 6. 设置传输长度
    writel(xfer->len / rs->n_bytes - 1, rs->regs + ROCKCHIP_SPI_CTRLR1);

    // 7. 使能控制器
    writel(1, rs->regs + ROCKCHIP_SPI_SSIENR);

    // 8. 选择从设备
    writel(BIT(spi->chip_select), rs->regs + ROCKCHIP_SPI_SER);

    // 9. DMA 或 PIO 传输
    if (rockchip_spi_can_dma(master, spi, xfer)) {
        rockchip_spi_dma_transfer(rs, xfer);
    } else {
        rockchip_spi_pio_transfer(rs, xfer);
    }

    return 0;
}
```

### 5.4 DMA 模式与 PIO 模式切换

```c
// drivers/spi/spi-rockchip.c

/**
 * rockchip_spi_can_dma() - 判断是否使用 DMA
 *
 * RK3588 SPI DMA 阈值：通常 >= 8 bytes 使用 DMA
 */
static bool rockchip_spi_can_dma(struct spi_master *master,
                                  struct spi_device *spi,
                                  struct spi_transfer *xfer)
{
    struct rockchip_spi *rs = spi_master_get_devdata(master);

    return (xfer->len >= rs->fifo_len) && rs->dma_tx && rs->dma_rx;
}

/**
 * rockchip_spi_dma_transfer() - DMA 传输
 */
static int rockchip_spi_dma_transfer(struct rockchip_spi *rs,
                                      struct spi_transfer *xfer)
{
    struct dma_async_tx_descriptor *tx_desc, *rx_desc;
    struct dma_slave_config tx_conf = {}, rx_conf = {};
    u32 dmacr = 0;

    // 配置 TX DMA
    if (xfer->tx_buf) {
        tx_conf.direction = DMA_MEM_TO_DEV;
        tx_conf.dst_addr = (phys_addr_t)(rs->regs_phys + ROCKCHIP_SPI_TXDR);
        tx_conf.dst_addr_width = rs->n_bytes;
        tx_conf.dst_maxburst = rs->fifo_len / 2;
        dmaengine_slave_config(rs->dma_tx, &tx_conf);

        tx_desc = dmaengine_prep_slave_sg(
            rs->dma_tx, xfer->tx_sg.sgl, xfer->tx_sg.nents,
            DMA_MEM_TO_DEV, DMA_PREP_INTERRUPT | DMA_CTRL_ACK);
    }

    // 配置 RX DMA
    if (xfer->rx_buf) {
        rx_conf.direction = DMA_DEV_TO_MEM;
        rx_conf.src_addr = (phys_addr_t)(rs->regs_phys + ROCKCHIP_SPI_RXDR);
        rx_conf.src_addr_width = rs->n_bytes;
        rx_conf.src_maxburst = rs->fifo_len / 2;
        dmaengine_slave_config(rs->dma_rx, &rx_conf);

        rx_desc = dmaengine_prep_slave_sg(
            rs->dma_rx, xfer->rx_sg.sgl, xfer->rx_sg.nents,
            DMA_DEV_TO_MEM, DMA_PREP_INTERRUPT | DMA_CTRL_ACK);
    }

    // 使能 DMA 请求
    dmacr = (xfer->tx_buf ? TDMAE : 0) | (xfer->rx_buf ? RDMAE : 0);
    writel(dmacr, rs->regs + ROCKCHIP_SPI_DMACR);

    // 启动 DMA
    if (xfer->tx_buf)
        dmaengine_submit(tx_desc);
    if (xfer->rx_buf)
        dmaengine_submit(rx_desc);

    // 等待 DMA 完成
    wait_for_completion(&rs->dma_completion);

    return 0;
}

/**
 * rockchip_spi_pio_transfer() - PIO 传输
 */
static void rockchip_spi_pio_transfer(struct rockchip_spi *rs,
                                       struct spi_transfer *xfer)
{
    rs->tx = (void *)xfer->tx_buf;
    rs->tx_end = rs->tx + xfer->len;
    rs->rx = xfer->rx_buf;
    rs->rx_end = rs->rx + xfer->len;
    rs->len = xfer->len;

    // 填充初始 TX FIFO
    rockchip_spi_fill_txfifo(rs);

    // 使能 TXE/RXE 中断
    writel(ISR_TXEIS | ISR_RXFIS, rs->regs + ROCKCHIP_SPI_IMR);
}
```

### 5.5 RK3588 SPI 设备树配置

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

spi0: spi@fe000000 {
    compatible = "rockchip,rk3588-spi", "rockchip,rk3066-spi";
    reg = <0x0 0xfe000000 0x0 0x1000>;
    interrupts = <GIC_SPI 131 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru PCLK_SPI0>, <&cru SCLK_SPI0>;
    clock-names = "apb_pclk", "spiclk";
    resets = <&cru SRST_SPI0>;
    reset-names = "reset";
    pinctrl-0 = <&spi0m0_clk &spi0m0_mosi &spi0m0_miso &spi0m0_cs0>;
    pinctrl-names = "default";
    dmas = <&dmac0 1>, <&dmac0 2>;
    dma-names = "tx", "rx";
    #address-cells = <1>;
    #size-cells = <0>;
    status = "disabled";
};

// RK3588 SPI 基址分布：
// spi0: 0xfe000000
// spi1: 0xfe010000
// spi2: 0xfe020000
// spi3: 0xfe030000
// spi4: 0xfe040000
// spi5: 0xfe050000
```

### 5.6 SPI 波特率计算

```
SCLK_out = SCLK_in / (BAUDR + 1)

其中：
- SCLK_in = spiclk 频率（通常 100MHz 或 200MHz）
- BAUDR 为偶数，最小值为 2
- 实际分频 = BAUDR（必须为偶数）

例如：spiclk = 100MHz，目标 10MHz
BAUDR = 100 / 10 = 10（偶数，合法）
实际 SCLK = 100 / 10 = 10MHz
```

### Checkpoint 5/6 ✅
> rockchip SPI 控制器驱动完成，约 280 行。

---

## 6. rockchip UART 控制器驱动

### 6.1 驱动文件

RK3588 UART 控制器采用 Synopsys DesignWare APB UART IP（简称 dw-apb-uart）。

**驱动文件**：
- `drivers/tty/serial/8250/8250_dw.c` — DesignWare UART 扩展驱动
- `drivers/tty/serial/8250/8250_core.c` — 8250 通用框架

Rockchip SDK 中可能还有一层 wrapper：`drivers/tty/serial/rockchip_uart.c`（部分 SDK 版本）

### 6.2 8250 通用框架 + DesignWare 扩展

```c
// drivers/tty/serial/8250/8250_dw.c

/**
 * struct dw8250_data - DesignWare UART 私有数据
 * @dma:            8250_dma 结构体
 * @usr_reg:        USR (UART Status Register) 偏移
 * @dmsr_reg:       MSR 偏移（与标准 8250 不同）
 * @uart_16550_compatible: 是否兼容 16550
 * @skip_tx_en_test: 跳过 TX 空检测
 * @fifo_len:       FIFO 深度（通常为 64 bytes）
 * @sr_reg:         Shadow Register 偏移
 * @cpr_reg:        Component Parameter Register 偏移
 * @ucv_reg:        UART Component Version Register 偏移
 * @xfer_mode:      传输模式（PIO/DMA）
 */
struct dw8250_data {
    struct uart_8250_dma    dma;
    unsigned int            usr_reg;
    unsigned int            dmsr_reg;
    unsigned int            iir;
    bool                    uart_16550_compatible;
    bool                    skip_tx_en_test;
    u16                     fifo_len;
    u8                      fifo_thr;
    u8                      rx_timeout;
    u8                      dll;
    u8                      dlm;
    unsigned int            sr_reg;
    unsigned int            cpr_reg;
    unsigned int            ucv_reg;
    unsigned int            cpr;
    unsigned int            xfer_mode;
};

// DesignWare UART 特有寄存器（相对于标准 8250）
#define DW_UART_USR     0x1f    // UART Status Register
#define DW_UART_CPR     0xf4    // Component Parameter Register
#define DW_UART_UCV     0xf8    // UART Component Version Register
#define DW_UART_CTR     0xfc    // Component Type Register

// USR 位定义
#define UART_USR_BUSY       BIT(0)  // UART Busy
#define UART_USR_TFNF       BIT(1)  // TX FIFO Not Full
#define UART_USR_TFE        BIT(2)  // TX FIFO Empty
#define UART_USR_RFNE       BIT(3)  // RX FIFO Not Empty
#define UART_USR_RFF        BIT(4)  // RX FIFO Full
```

### 6.3 核心结构体（8250_port）

```c
// include/linux/serial_8250.h

/**
 * struct uart_8250_port - 8250 UART 端口结构体
 * @port:           uart_port 通用结构体
 * @capabilities:   端口能力标志
 * @tx_loadsz:      TX FIFO 装载大小
 * @acr:            Auto-RTS 控制
 * @ier:            Interrupt Enable Register 缓存
 * @lcr:            Line Control Register 缓存
 * @mcr:            Modem Control Register 缓存
 * @mcr_mask:       MCR 掩码
 * @mcr_force:      MCR 强制位
 * @cur_iotype:     当前 I/O 类型
 * @dl_read:        读取 Divisor Latch
 * @dl_write:       写入 Divisor Latch
 * @dma:            DMA 相关
 */
struct uart_8250_port {
    struct uart_port        port;
    struct uart_8250_em485  *em485;
    upf_t                   capabilities;
    u16                     tx_loadsz;
    u16                     acr;
    u8                      ier;
    u8                      lcr;
    u8                      mcr;
    u8                      mcr_mask;
    u8                      mcr_force;
    u8                      cur_iotype;
    u8                      dl_read;
    u8                      dl_write;
    struct uart_8250_dma    *dma;
    // ... 更多字段
};
```

### 6.4 波特率配置流程

```c
// drivers/tty/serial/8250/8250_dw.c

/**
 * dw8250_set_termios() - 设置串口参数
 * @port:   uart_port
 * @termios: 新参数
 * @old:    旧参数
 *
 * 调用链：
 * tty_ioctl() / set_termios()
 *     └── uart_set_termios()
 *             └── port->set_termios()  // 即 dw8250_set_termios()
 */
static void dw8250_set_termios(struct uart_port *port,
                                struct ktermios *termios,
                                struct ktermios *old)
{
    struct dw8250_data *d = port->private_data;
    unsigned int baud, quot;
    u32 lcr = 0;

    // 1. 计算波特率
    baud = uart_get_baud_rate(port, termios, old,
                               port->uartclk / 16 / 0xffff,
                               port->uartclk / 16);

    // 2. 计算分频系数
    // divisor = uartclk / (16 * baud)
    quot = uart_get_divisor(port, baud);

    // 3. 配置数据位、校验位、停止位
    lcr = termios->c_cflag & CSIZE;
    if (termios->c_cflag & CSTOPB)
        lcr |= UART_LCR_STOP;
    if (termios->c_cflag & PARENB)
        lcr |= UART_LCR_PARITY;
    if ((termios->c_cflag & PARODD) && !(termios->c_cflag & CMSPAR))
        lcr |= UART_LCR_EPAR;

    // 4. 写入 LCR
    serial_port_out(port, UART_LCR, lcr);

    // 5. 写入波特率分频系数（DLL + DLM）
    dw8250_writel(port, UART_DLL, quot & 0xff);
    dw8250_writel(port, UART_DLM, quot >> 8);

    // 6. 配置 FIFO 触发级别
    if (d->fifo_len > 1) {
        u32 fcr = UART_FCR_ENABLE_FIFO | UART_FCR_CLEAR_RCVR | UART_FCR_CLEAR_XMIT;
        // RK3588 FIFO 深度 64，触发级别设为 1/2
        fcr |= UART_FCR_R_TRIG_11;  // RX FIFO trigger = 56 bytes (3/4)
        fcr |= UART_FCR_T_TRIG_01;  // TX FIFO trigger = 16 bytes (1/4)
        serial_port_out(port, UART_FCR, fcr);
    }
}
```

### 6.5 FIFO 触发级别与深度

RK3588 DesignWare UART 特性：

| 参数 | 值 |
|------|-----|
| FIFO 深度 | 64 bytes（TX/RX 各 64） |
| RX 触发级别 | 可配置 1/4 (16), 1/2 (32), 3/4 (48), 满 (60) |
| TX 触发级别 | 可配置 空 (0), 1/4 (16), 1/2 (32), 3/4 (48) |
| DMA 阈值 | 通常 >= 16 bytes 触发 DMA |

```c
// FIFO 配置寄存器 FCR (FIFO Control Register)
// 位 [7:6]: RX Trigger Level
//   00 = 1 byte
//   01 = 1/4 FIFO (16 bytes for 64-byte FIFO)
//   10 = 1/2 FIFO (32 bytes)
//   11 = 3/4 FIFO (48 bytes) — 注意不是满，而是 -16
// 位 [5:4]: TX Trigger Level
//   00 = empty (0)
//   01 = 1/4 FIFO (16 bytes)
//   10 = 1/2 FIFO (32 bytes)
//   11 = 3/4 FIFO (48 bytes)
```

### 6.6 中断处理流程

```c
// drivers/tty/serial/8250/8250_dw.c

/**
 * dw8250_irq() - UART 中断处理
 * @irq:    IRQ 号
 * @dev_id: uart_8250_port 指针
 *
 * DesignWare UART IIR (Interrupt Identification Register)：
 * - IIR_NO_INT (0x01): 无中断
 * - IIR_THRI (0x02): 发送保持寄存器空
 * - IIR_RDI (0x04): 接收数据可用
 * - IIR_RLSI (0x06): 接收线状态错误
 * - IIR_BUSY (0x07): 忙检测（DW 特有）
 * - IIR_RX_TIMEOUT (0x0c): RX FIFO 超时（DW 特有）
 */
static irqreturn_t dw8250_irq(int irq, void *dev_id)
{
    struct uart_8250_port *up = dev_id;
    u32 iir;
    irqreturn_t ret = IRQ_NONE;

    // 读取 IIR
    iir = serial_port_in(up, UART_IIR);

    // 处理忙检测中断（DesignWare 特有）
    if ((iir & UART_IIR_BUSY) == UART_IIR_BUSY) {
        // 清除忙状态：读取 USR
        serial_port_in(up, DW_UART_USR);
        ret = IRQ_HANDLED;
    }

    // 调用 8250 通用中断处理
    ret |= serial8250_handle_irq(port, iir);

    return ret;
}
```

### 6.7 调用链

```
serial8250_handle_irq()
    └── serial8250_rx_chars()   // 处理接收
            └── tty_flip_buffer_push()  // 推送至 TTY 层
    └── serial8250_tx_chars()   // 处理发送
            └── uart_write_wakeup()     // 唤醒上层

// 注册流程
serial8250_register_8250_port()
    └── uart_add_one_port()
            └── tty_register_device()
```

### 6.8 RK3588 UART 设备树配置

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

uart2: serial@feb40000 {
    compatible = "rockchip,rk3588-uart", "snps,dw-apb-uart";
    reg = <0x0 0xfeb40000 0x0 0x100>;
    interrupts = <GIC_SPI 333 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru PCLK_UART2>, <&cru SCLK_UART2>;
    clock-names = "apb_pclk", "baudclk";
    resets = <&cru SRST_UART2>;
    reset-names = "reset";
    reg-io-width = <4>;          // 32-bit 寄存器访问
    reg-shift = <2>;             // 寄存器间隔为 4 bytes
    dmas = <&dmac0 4>, <&dmac0 5>;
    dma-names = "tx", "rx";
    pinctrl-0 = <&uart2m0_xfer>;
    pinctrl-names = "default";
    status = "disabled";
};

// RK3588 UART 基址分布：
// uart0: 0xfeb20000  (支持 9-bit 和红外)
// uart1: 0xfeb30000
// uart2: 0xfeb40000
// uart3: 0xfeb50000
// uart4: 0xfeb60000
// uart5: 0xfeb70000
// uart6: 0xfeb80000
// uart7: 0xfeb90000
// uart8: 0xfeba0000
// uart9: 0xfebb0000
```

### 6.9 波特率误差计算

```
DesignWare UART 波特率公式：
    baud = uartclk / (16 * divisor)
    divisor = ROUND(uartclk / (16 * baud))

RK3588 UART 典型配置：
    uartclk = 24MHz (SCLK_UARTx 默认 24MHz)
    115200 baud: divisor = 24000000 / (16 * 115200) = 13.02 ≈ 13
    实际 baud = 24000000 / (16 * 13) = 115384
    误差 = (115384 - 115200) / 115200 = 0.16%

    uartclk = 100MHz 时：
    115200: divisor = 100000000 / (16 * 115200) = 54.25 ≈ 54
    实际 baud = 100000000 / (16 * 54) = 115740
    误差 = 0.47%

注意：高速波特率（> 1Mbps）建议使用整数分频或 PLL 调频。
```

### Checkpoint 6/6 ✅
> rockchip UART 控制器驱动完成，约 300 行。全部 6 个主题完成。

---

## 附录 A：RK3588 关键外设寄存器基址速查

| 外设 | 基址 | 大小 | 中断号 | 时钟 |
|------|------|------|--------|------|
| GPIO0 | 0xFD8A0000 | 64KB | GIC_SPI 277 | PCLK_GPIO0 |
| GPIO1 | 0xFD8B0000 | 64KB | GIC_SPI 278 | PCLK_GPIO1 |
| GPIO2 | 0xFD8C0000 | 64KB | GIC_SPI 279 | PCLK_GPIO2 |
| GPIO3 | 0xFD8D0000 | 64KB | GIC_SPI 280 | PCLK_GPIO3 |
| GPIO4 | 0xFD8E0000 | 64KB | GIC_SPI 281 | PCLK_GPIO4 |
| CRU | 0xFD5C0000 | 128KB | — | XTAL |
| I2C0 | 0xFD870000 | 4KB | GIC_SPI 45 | PCLK_I2C0 |
| I2C1 | 0xFD880000 | 4KB | GIC_SPI 46 | PCLK_I2C1 |
| I2C2 | 0xFD890000 | 4KB | GIC_SPI 47 | PCLK_I2C2 |
| SPI0 | 0xFE000000 | 4KB | GIC_SPI 131 | PCLK_SPI0 |
| SPI1 | 0xFE010000 | 4KB | GIC_SPI 132 | PCLK_SPI1 |
| UART0 | 0xFEB20000 | 256B | GIC_SPI 331 | PCLK_UART0 |
| UART2 | 0xFEB40000 | 256B | GIC_SPI 333 | PCLK_UART2 |

## 附录 B：面试常见问题

### Q1: RK3588 的 CRU 与 PMUCRU 有什么区别？
- **CRU** (Clock & Reset Unit)：管理主域所有外设时钟与复位，基址 0xFD5C0000
- **PMUCRU** (PMU Clock & Reset Unit)：管理 PMU 域（电源管理单元）时钟，如 GPIO0、I2C0 等，基址 0xFD5D0000
- 两者寄存器格式相同，但管理的时钟域不同

### Q2: RK3588 GPIO 的 pinctrl 与 gpio 子系统如何协作？
- `pinctrl` 子系统负责引脚复用（pinmux）和电气属性（pull-up/down, drive strength）
- `gpio` 子系统负责输入输出数据控制
- 同一引脚，通过 pinctrl 配置为 GPIO 功能后，才能用 gpio 子系统控制电平

### Q3: I2C 速率配置失败，如何从源码排查？
1. 确认 `clk_get_rate(i2c->clk)` 返回值是否正确
2. 检查 `rk3x_i2c_calc_timings()` 中 `divl/divh` 是否溢出（> 0xffff）
3. 确认 CLKDIV 寄存器写入后读取是否一致
4. 用逻辑分析仪抓取 SCL，验证实际频率

### Q4: SPI DMA 传输失败，常见原因？
1. DMA 通道未在设备树中正确配置（`dmas` / `dma-names`）
2. 传输长度小于 DMA 启动阈值（驱动内判断条件）
3. DMA burst size 与 FIFO 深度不匹配
4. cache 一致性未处理（dma_sync_single_for_device / for_cpu）

### Q5: UART 115200 波特率出现误码，如何排查？
1. 确认 `uartclk` 频率：读 SCLK_UARTx 实际频率
2. 计算 divisor 误差：误差 > 2% 可能误码
3. 检查 FIFO 触发级别是否配置合理
4. 用示波器测量实际波特率
5. 确认 RS232/RS485 电平转换电路无误

---

> **文档信息**
> - 文件路径：`workspace-dev/output/interview-guide-embedded-driver-part2b-rk3588-platform.md`
> - 总行数：约 1200 行
> - 覆盖主题：6 个（SoC 架构、pinctrl/gpio、clock/reset、I2C、SPI、UART）
> - 源码引用：Linux 6.x + Rockchip SDK 内核
> - 设备树引用：`arch/arm64/boot/dts/rockchip/rk3588.dtsi`

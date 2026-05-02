# 嵌入式 Linux 设备驱动开发面试完全指南 — Part 4 实战链路

> **版本**: Linux 5.x / 6.x 内核源码级解析
> **平台**: RK3588 (ARM64, GICv3, Mali-G610)
> **适用**: 嵌入式驱动工程师、BSP 开发、内核子系统面试
> **前置知识**: Part 1（基础理论）、Part 2a/2b/2c（源码走读）、Part 3a~3g（面试题库）

---

## 目录

1. [硬件确认与需求分析](#1-硬件确认与需求分析)
2. [设备树编写](#2-设备树编写)
3. [驱动框架编写](#3-驱动框架编写)
4. [应用层验证](#4-应用层验证)
5. [调试手段与典型排错](#5-调试手段与典型排错)
6. [性能优化](#6-性能优化)

---

## 1. 硬件确认与需求分析

### 1.1 硬件 datasheet 阅读要点

**目标**：拿到一块新外设后，快速从 datasheet 中提取驱动开发所需的全部关键信息。

**步骤**：

1. **确认接口类型** — 翻到 datasheet 的 "Interface" 或 "Pin Description" 章节：
   - GPIO：纯数字输入输出，无专用时钟线
   - I2C：SCL + SDA 两根线，需确认 7-bit 或 10-bit 地址
   - SPI：CS + CLK + MOSI + MISO，确认 CPOL/CPHA 模式
   - UART：TX + RX，确认波特率、数据位、停止位、流控
   - USB：确认 HS/FS/LS、端点数量、描述符结构
   - PCIe：确认 lane 数、BAR 空间大小、MSI/MSI-X 支持
   - MIPI DSI/CSI：lane 数、数据率、DCS 命令集
   - GMAC + PHY：确认 MII/RMII/RGMII/GMII/SGMII 模式

2. **提取寄存器表** — 找到 "Register Map" 章节：
   - 寄存器名称、偏移地址（相对于基地址）、位域定义
   - 关键寄存器：ID/版本寄存器、控制寄存器、状态寄存器、中断使能/状态寄存器
   - 复位默认值：确认上电后外设处于什么状态

3. **理解时序图** — "Timing Diagram" 章节：
   - 初始化时序：上电 → 复位 → 等待稳定 → 配置寄存器
   - 读写时序：CS 建立时间、数据保持时间、时钟边沿要求
   - 中断时序：事件触发到中断引脚变化的延迟

4. **电气特性** — "Electrical Characteristics"：
   - 供电电压范围（1.8V / 3.3V / 5V 容忍？）
   - IO 电平标准（是否与 RK3588 匹配？）
   - 功耗：工作电流、待机电流、上电浪涌电流
   - 上拉/下拉电阻需求

**关键代码**（寄存器读取封装模板）：
```c
// 封装寄存器读写，便于移植和调试
static inline u32 mydev_read_reg(struct mydev_priv *priv, u32 offset)
{
    u32 val = ioread32(priv->base + offset);
    dev_dbg(priv->dev, "READ  [0x%04x] = 0x%08x\n", offset, val);
    return val;
}

static inline void mydev_write_reg(struct mydev_priv *priv, u32 offset, u32 val)
{
    dev_dbg(priv->dev, "WRITE [0x%04x] = 0x%08x\n", offset, val);
    iowrite32(val, priv->base + offset);
}
```

**验证方法**：
- 用 Excel 或 Markdown 表格整理寄存器列表，面试时展示给面试官
- 确认 RK3588 的 IO 电平与外设匹配：查阅 `RK3588 TRM Part1` 第 2 章 GPIO 电平说明
- 检查 datasheet 中 "Absolute Maximum Ratings"，避免设计烧毁风险

**常见错误**：
- ❌ 忽略寄存器大小端（Little Endian vs Big Endian）→ ✅ 确认 RK3588 为 Little Endian，若外设为 SPI 大端设备需做字节交换
- ❌ 忽略上电时序中的稳定等待时间 → ✅ 在驱动 probe 中用 `usleep_range()` 或 `msleep()` 严格遵循 datasheet 要求
- ❌ 将 16-bit 寄存器地址按 8-bit 方式访问 → ✅ 确认寄存器地址步长：I2C 通常为 1-byte 地址，SPI 可能为 2-byte 地址

---

### 1.2 RK3588 引脚复用确认

**目标**：确认外设信号在 RK3588 上的物理引脚位置，以及 `pinctrl` 配置。

**步骤**：

1. **查阅 RK3588 TRM（Technical Reference Manual）**
   - 找到外设对应的 pinmux 表（如 I2C2 对应 GPIO3_A0/A1，SPI1 对应 GPIO3_B4~B7）
   - 确认引脚是否被其他功能占用（如 GPIO/I2C/SPI/UART 复用同一引脚）

2. **确认 `pinctrl` 状态定义**
   - `default` 状态：正常工作时的引脚配置
   - `sleep` 状态：低功耗 suspend 时的引脚配置（通常设为输入上拉/下拉）

3. **在设备树中声明 `rockchip,pins`**
   - 格式：`M0` / `M1` / `M2` / `M3` / `M4` 表示复用功能号
   - 如 I2C2_SCL 在 GPIO3_A0 上的复用功能可能是 `M0`

**关键代码**（pinctrl 节点示例）：
```dts
// arch/arm64/boot/dts/rockchip/rk3588-pinctrl.dtsi
&pinctrl {
    i2c2 {
        i2c2_xfer: i2c2-xfer {
            rockchip,pins = <3 RK_PA0 RK_FUNC_GPIO &pcfg_pull_up>,   // SCL
                            <3 RK_PA1 RK_FUNC_GPIO &pcfg_pull_up>;   // SDA
        };
    };
};

// 自定义板级 dts 中引用
&i2c2 {
    pinctrl-names = "default", "sleep";
    pinctrl-0 = <&i2c2_xfer>;
    pinctrl-1 = <&i2c2_sleep>;
};
```

**验证方法**：
```bash
# 在 RK3588 开发板上查看引脚复用状态
cat /sys/kernel/debug/pinctrl/pinctrl-rockchip/pinmux-pins
# 或查看具体引脚的当前功能
cat /sys/kernel/debug/pinctrl/pinctrl-rockchip/pins | grep "GPIO3_A0"
```

**常见错误**：
- ❌ `pinctrl-0` 引用了不存在的 phandle → ✅ 编译设备树时 `dtc` 会报错 `Undefined reference`，仔细核对标签名
- ❌ 两个驱动同时申请同一组引脚 → ✅ 在设备树设计阶段就分配好引脚归属，避免冲突
- ❌ 遗漏 `sleep` 状态的 pinctrl → ✅ suspend 后引脚浮空导致漏电或误中断

---

### 1.3 中断号确认

**目标**：从 datasheet 的中断引脚定义，到设备树 `interrupts` 属性的完整映射。

**步骤**：

1. **确认中断引脚名称**（如 `INT`、`IRQ`、`DATA_READY`、`SYNC`）
2. **查阅 RK3588 TRM 确认 GPIO 所属 bank**
   - RK3588 GPIO 分为 GPIO0~GPIO4 五个 bank
   - 每个 bank 有 A/B/C/D 四组，每组 8 个引脚（如 GPIO3_A5）
3. **确认触发类型**
   - 电平触发：`IRQ_TYPE_LEVEL_HIGH` / `IRQ_TYPE_LEVEL_LOW`
   - 边沿触发：`IRQ_TYPE_EDGE_RISING` / `IRQ_TYPE_EDGE_FALLING` / `IRQ_TYPE_EDGE_BOTH`
4. **写入设备树**
   - RK3588 使用 GICv3，SPI（Shared Peripheral Interrupt）类型
   - 格式：`interrupts = <GIC_SPI xx IRQ_TYPE_LEVEL_HIGH>`
   - 如果中断引脚接的是 GPIO，则使用 `interrupt-parent = <&gpio3>` 格式

**关键代码**（设备树中断属性示例）：
```dts
// 外设直连 GIC 的 SPI 中断（如 PCIe、GMAC 控制器内部中断）
my_controller: my-controller@fe190000 {
    compatible = "myvendor,my-controller";
    reg = <0x0 0xfe190000 0x0 0x1000>;
    interrupts = <GIC_SPI 123 IRQ_TYPE_LEVEL_HIGH>;
    interrupt-names = "myirq";
};

// 外设中断引脚接到 GPIO（如传感器 INT 引脚）
sensor@48 {
    compatible = "vendor,sensor";
    reg = <0x48>;
    interrupt-parent = <&gpio3>;
    interrupts = <RK_PA5 IRQ_TYPE_EDGE_FALLING>;
};
```

**验证方法**：
```bash
# 确认 GIC SPI 中断号分配
cat /proc/interrupts | grep "myirq"
# 查看 GPIO 中断注册状态
cat /sys/kernel/debug/gpio | grep "GPIO3_A5"
# 手动触发 GPIO 中断（短接引脚到 GND/VCC）观察 /proc/interrupts 计数是否增加
```

**常见错误**：
- ❌ 中断触发类型与外设 datasheet 不一致 → ✅ 传感器通常用边沿触发（Edge），控制器通常用电平触发（Level）
- ❌ GPIO 中断号写成了 GIC SPI 号 → ✅ GPIO 中断应使用 `interrupt-parent = <&gpiobank>`，而不是 `GIC_SPI`
- ❌ 中断引脚未配置为上拉/下拉 → ✅ 边沿触发时浮空引脚会引入毛刺误触发，需在 pinctrl 中配置 `pcfg_pull_up` 或外部硬件上拉

---

## 2. 设备树编写

### 2.1 设备树节点结构

**目标**：掌握设备树节点的六大核心属性，以及它们在驱动中的解析方式。

**步骤**：

1. **节点命名规则**：`<name>[@<unit-address>]`
   - `name`：功能描述（如 `i2c`、`spi`、`ethernet`）
   - `unit-address`：寄存器基地址（如 `@fe190000`）

2. **六大核心属性**：

| 属性 | 含义 | 驱动中解析方式 |
|------|------|-------------|
| `compatible` | 兼容性标识，用于 driver 匹配 | `of_match_ptr()` → `platform_driver_register()` |
| `reg` | 寄存器基地址 + 长度 | `platform_get_resource( IORESOURCE_MEM )` → `devm_ioremap_resource()` |
| `interrupts` | 中断描述符 | `platform_get_irq()` → `request_irq()` |
| `clocks` | 时钟源引用 | `devm_clk_get()` → `clk_prepare_enable()` |
| `resets` | 复位线引用 | `devm_reset_control_get()` → `reset_control_deassert()` |
| `pinctrl` | 引脚复用配置 | 内核自动应用，驱动无需手动解析 |

**关键代码**（完整设备树节点模板）：
```dts
// arch/arm64/boot/dts/rockchip/rk3588-myboard.dtsi

/ {
    my_custom_sensor: my-sensor@48 {
        compatible = "myvendor,my-sensor";
        reg = <0x48>;                          // I2C 从机地址
        interrupt-parent = <&gpio3>;
        interrupts = <RK_PA5 IRQ_TYPE_EDGE_FALLING>;
        pinctrl-names = "default", "sleep";
        pinctrl-0 = <&my_sensor_int_default>;
        pinctrl-1 = <&my_sensor_int_sleep>;
        myvendor,sampling-rate = <1000>;      // 自定义属性
        myvendor,range = <2>;                  // ±2g / ±4g / ±8g
        status = "okay";
    };
};

&pinctrl {
    my-sensor {
        my_sensor_int_default: my-sensor-int-default {
            rockchip,pins = <3 RK_PA5 RK_FUNC_GPIO &pcfg_pull_up>;
        };
        my_sensor_int_sleep: my-sensor-int-sleep {
            rockchip,pins = <3 RK_PA5 RK_FUNC_GPIO &pcfg_input_high>; // 或 pcfg_pull_none
        };
    };
};

&i2c2 {
    status = "okay";
    // my-sensor@48 作为 i2c2 的子节点更规范
    my_custom_sensor: my-sensor@48 {
        compatible = "myvendor,my-sensor";
        reg = <0x48>;
        // ...
    };
};
```

**验证方法**：
```bash
# 1. 编译设备树
dtc -I dts -O dtb rk3588-myboard.dts -o rk3588-myboard.dtb

# 2. 检查语法错误（dtc 会输出警告和错误）
dtc -I dts -O dtb -@ rk3588-myboard.dts 2>&1 | head -20

# 3. 反编译验证（确认写入的值正确）
dtc -I dtb -O dts rk3588-myboard.dtb -o rk3588-myboard.dump.dts
```

**常见错误**：
- ❌ `reg` 地址写错导致驱动 ioremap 到错误的物理地址 → ✅ 使用 `fdtdump` 确认 `reg` 值与 datasheet 一致
- ❌ `compatible` 字符串拼写错误导致驱动无法匹配 → ✅ 驱动中的 `of_device_id` 和设备树中的 `compatible` 必须完全一致（包括大小写）
- ❌ `status = "disabled"` 忘记改成 `"okay"` → ✅ 这是最常见的设备树"低级错误"

---

### 2.2 典型节点示例

**目标**：通过三个典型场景，掌握设备树编写的实战能力。

#### 2.2.1 自定义传感器（I2C 接口）

```dts
&i2c2 {
    status = "okay";
    clock-frequency = <400000>;        // 400kHz Fast Mode

    accelerometer@18 {
        compatible = "bosch,bma253";
        reg = <0x18>;
        interrupt-parent = <&gpio3>;
        interrupts = <RK_PA5 IRQ_TYPE_EDGE_RISING>;
        pinctrl-names = "default";
        pinctrl-0 = <&bma253_int_default>;
        bosch,gpio-int = <&gpio3 RK_PA5 GPIO_ACTIVE_HIGH>;
        status = "okay";
    };
};
```

#### 2.2.2 自定义显示屏（SPI 接口）

```dts
&spi1 {
    status = "okay";
    pinctrl-names = "default", "sleep";
    pinctrl-0 = <&spi1m0_cs0 &spi1m0_pins>;
    pinctrl-1 = <&spi1_sleep>;

    spidev: spidev@0 {
        compatible = "sitronix,st7789v";
        reg = <0>;                       // CS0
        spi-max-frequency = <32000000>;  // 32MHz
        rotate = <90>;
        fps = <60>;
        buswidth = <8>;
        dc-gpios = <&gpio3 RK_PB0 GPIO_ACTIVE_HIGH>;
        reset-gpios = <&gpio3 RK_PB1 GPIO_ACTIVE_LOW>;
        led-gpios = <&gpio4 RK_PC0 GPIO_ACTIVE_HIGH>; // 背光
        status = "okay";
    };
};
```

#### 2.2.3 自定义网卡（GMAC + PHY）

```dts
&gmac1 {
    status = "okay";
    phy-mode = "rgmii-rxid";         // 或 rgmii, rgmii-txid, rgmii-id
    clock_in_out = "output";          // RK3588 输出 PHY 时钟
    tx_delay = <0x36>;                // RGMII TX 时序微调
    rx_delay = <0x36>;                // RGMII RX 时序微调
    reset-gpios = <&gpio3 RK_PC0 GPIO_ACTIVE_LOW>;
    pinctrl-names = "default";
    pinctrl-0 = <&gmac1m0_miim &gmac1m0_tx_bus2_level3 &gmac1m0_rx_bus2 &gmac1m0_rgmii_clk>;

    snps,reset-active-low;
    snps,reset-delays-us = <0 100000 100000>; // <pre_assert_wait assert_post_delay recovery>

    phy: ethernet-phy@1 {
        compatible = "ethernet-phy-ieee802.3-c22";
        reg = <0x1>;                   // PHY 地址 = 1
        interrupt-parent = <&gpio3>;
        interrupts = <RK_PC1 IRQ_TYPE_LEVEL_LOW>;
    };
};
```

**验证方法**：
```bash
# 验证 I2C 设备树节点是否被识别
ls /sys/bus/i2c/devices/
cat /sys/bus/i2c/devices/2-0018/of_node/compatible

# 验证 SPI 设备
cat /sys/bus/spi/devices/spi1.0/modalias

# 验证 GMAC PHY
cat /sys/bus/mdio_bus/devices/stmmac-0:01/phy_id
ethtool eth0 | grep -i "Link"
```

**常见错误**：
- ❌ SPI 的 `spi-max-frequency` 超过外设和控制器支持的最大值 → ✅ 查阅 RK3588 TRM 确认 SPI 控制器最大时钟，再确认外设 datasheet 的最大 SCLK
- ❌ RGMII 的 `tx_delay` / `rx_delay` 值未调优导致网络不通 → ✅ 通常从 0x30 开始逐步调整，配合示波器或 `ethtool -d eth0` 观察

---

### 2.3 设备树编译与覆盖

**目标**：掌握设备树的编译、反编译、overlay 机制。

**步骤**：

1. **编译设备树**
   ```bash
   # 使用内核源码中的 dtc（版本匹配内核）
   cd linux-rockchip/arch/arm64/boot/dts/rockchip
   make dtbs ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-

   # 或单独编译
   dtc -I dts -O dtb -@ rk3588-myboard.dts -o rk3588-myboard.dtb
   # -@ 选项：保留 symbols，支持 overlay
   ```

2. **反编译验证**
   ```bash
   # 从 dtb 反编译回 dts（用于检查编译器是否做了预期外的修改）
   dtc -I dtb -O dts rk3588-myboard.dtb -o rk3588-myboard.dump.dts
   fdtdump rk3588-myboard.dtb > rk3588-myboard.dump.txt
   ```

3. **设备树覆盖（Device Tree Overlay）**
   - 场景：不重新编译整个 dtb，动态加载/修改设备树节点
   - RK3588 内核支持 `configfs` 方式的 overlay

**关键代码**（Overlay DTS 示例）：
```dts
// rk3588-overlay-my-sensor.dts
/dts-v1/;
/plugin/;

/ {
    fragment@0 {
        target = <&i2c2>;
        __overlay__ {
            my-sensor@48 {
                compatible = "myvendor,my-sensor";
                reg = <0x48>;
                status = "okay";
            };
        };
    };
};
```

```bash
# 编译 overlay
dtc -I dts -O dtb -@ rk3588-overlay-my-sensor.dts -o rk3588-overlay-my-sensor.dtbo

# 加载 overlay（通过 configfs）
mkdir -p /sys/kernel/config/device-tree/overlays/my-sensor
cat rk3588-overlay-my-sensor.dtbo > /sys/kernel/config/device-tree/overlays/my-sensor/dtbo
```

**验证方法**：
```bash
# 确认 overlay 已应用
ls /sys/kernel/config/device-tree/overlays/
cat /sys/kernel/config/device-tree/overlays/my-sensor/status

# 检查目标节点是否出现
ls /proc/device-tree/soc/i2c@fe5c0000/  # 确认 my-sensor@48 节点存在
```

**常见错误**：
- ❌ 忘记加 `-@` 选项编译 overlay → ✅ `-@` 保留 symbols，否则内核无法解析 phandle 引用
- ❌ overlay 的 `target` 使用了未在 base dtb 中定义的 phandle → ✅ 确认 base dtb 包含目标节点的 label（如 `&i2c2`）

---

## 3. 驱动框架编写

### 3.1 最小可运行驱动模板

**目标**：编写一个能加载、匹配、初始化、释放资源的完整 platform 驱动。

**步骤**：

1. **模块注册宏**
2. **platform_driver 结构体定义**
3. **probe 函数：资源获取 + 初始化**
4. **remove 函数：资源释放**

**关键代码**（最小可运行驱动）：
```c
// my_sensor.c
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/of.h>
#include <linux/ioport.h>
#include <linux/io.h>
#include <linux/interrupt.h>
#include <linux/irq.h>
#include <linux/slab.h>
#include <linux/clk.h>
#include <linux/reset.h>

struct my_sensor_priv {
    struct device *dev;
    void __iomem *base;
    int irq;
    struct clk *clk;
    struct reset_control *rst;
};

static int my_sensor_probe(struct platform_device *pdev)
{
    struct my_sensor_priv *priv;
    struct resource *res;
    int ret;

    priv = devm_kzalloc(&pdev->dev, sizeof(*priv), GFP_KERNEL);
    if (!priv)
        return -ENOMEM;
    priv->dev = &pdev->dev;
    platform_set_drvdata(pdev, priv);

    /* 1. 获取寄存器资源并 ioremap */
    res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
    if (!res)
        return -ENODEV;
    priv->base = devm_ioremap_resource(&pdev->dev, res);
    if (IS_ERR(priv->base))
        return PTR_ERR(priv->base);
    dev_info(&pdev->dev, "ioremap: %pa -> %p\n", &res->start, priv->base);

    /* 2. 获取中断 */
    priv->irq = platform_get_irq(pdev, 0);
    if (priv->irq < 0)
        return priv->irq;
    dev_info(&pdev->dev, "irq: %d\n", priv->irq);

    /* 3. 获取时钟 */
    priv->clk = devm_clk_get(&pdev->dev, NULL);
    if (IS_ERR(priv->clk))
        return PTR_ERR(priv->clk);
    ret = clk_prepare_enable(priv->clk);
    if (ret)
        return ret;

    /* 4. 释放复位 */
    priv->rst = devm_reset_control_get_optional(&pdev->dev, NULL);
    if (!IS_ERR(priv->rst)) {
        ret = reset_control_deassert(priv->rst);
        if (ret)
            goto err_clk;
    }

    /* 5. 设备初始化（读 ID 寄存器验证） */
    u32 id = ioread32(priv->base + 0x00);
    dev_info(&pdev->dev, "chip id: 0x%08x\n", id);

    dev_info(&pdev->dev, "probe success\n");
    return 0;

err_clk:
    clk_disable_unprepare(priv->clk);
    return ret;
}

static int my_sensor_remove(struct platform_device *pdev)
{
    struct my_sensor_priv *priv = platform_get_drvdata(pdev);

    if (priv->clk)
        clk_disable_unprepare(priv->clk);
    // reset_control_assert(priv->rst) 可选，视硬件需求

    dev_info(&pdev->dev, "remove\n");
    return 0;
}

static const struct of_device_id my_sensor_of_match[] = {
    { .compatible = "myvendor,my-sensor" },
    { /* sentinel */ }
};
MODULE_DEVICE_TABLE(of, my_sensor_of_match);

static struct platform_driver my_sensor_driver = {
    .driver = {
        .name = "my-sensor",
        .of_match_table = my_sensor_of_match,
    },
    .probe = my_sensor_probe,
    .remove = my_sensor_remove,
};
module_platform_driver(my_sensor_driver);

MODULE_AUTHOR("Your Name");
MODULE_DESCRIPTION("My Sensor Driver");
MODULE_LICENSE("GPL");
```

**验证方法**：
```bash
# 编译
make -C /lib/modules/$(uname -r)/build M=$(pwd) modules

# 加载
dmesg -C
insmod my_sensor.ko
dmesg | tail -20
# 预期输出：ioremap 地址、irq 号、chip id、probe success

# 卸载
rmmod my_sensor
```

**常见错误**：
- ❌ 未用 `devm_` 前缀分配资源，remove 时忘记释放 → ✅ 全程使用 `devm_kzalloc`、`devm_ioremap_resource`、`devm_clk_get`，资源随设备生命周期自动释放
- ❌ `of_match_table` 未用 `MODULE_DEVICE_TABLE(of, ...)` 宏 → ✅ 该宏生成 `__mod_of__...` 符号，供 modinfo 和 depmod 使用
- ❌ probe 中获取资源失败时没有正确回滚已初始化的资源 → ✅ 使用 `goto` 标签 + `err_xxx` 错误处理模式

---

### 3.2 中断注册与处理

**目标**：正确注册中断，实现上半部 + 下半部的完整中断处理流程。

**步骤**：

1. **request_threaded_irq** 注册中断
   - `handler`：上半部（hardirq），快速执行，关中断运行
   - `thread_fn`：下半部（threaded irq），可睡眠，长延迟操作放在这里
2. **上半部**：读取中断状态寄存器，确认中断来源，清除中断标志
3. **下半部**：workqueue 或 threaded irq 中处理数据

**关键代码**：
```c
static irqreturn_t my_sensor_irq_handler(int irq, void *dev_id)
{
    struct my_sensor_priv *priv = dev_id;
    u32 status = ioread32(priv->base + REG_INT_STATUS);

    if (!(status & INT_DATA_READY))
        return IRQ_NONE;  // 不是我们的中断

    // 清除中断标志（写 1 清除）
    iowrite32(INT_DATA_READY, priv->base + REG_INT_STATUS);

    // 如果需要更多处理，返回 IRQ_WAKE_THREAD 唤醒下半部
    return IRQ_WAKE_THREAD;
}

static irqreturn_t my_sensor_irq_thread(int irq, void *dev_id)
{
    struct my_sensor_priv *priv = dev_id;
    u32 data[3];

    // 下半部：读取传感器数据（可能耗时）
    data[0] = ioread32(priv->base + REG_DATA_X);
    data[1] = ioread32(priv->base + REG_DATA_Y);
    data[2] = ioread32(priv->base + REG_DATA_Z);

    // 通知应用层（如通过 input 子系统或 ring buffer）
    // ...

    return IRQ_HANDLED;
}

// 在 probe 中注册
ret = request_threaded_irq(priv->irq,
                           my_sensor_irq_handler,
                           my_sensor_irq_thread,
                           IRQF_TRIGGER_FALLING | IRQF_ONESHOT,
                           "my-sensor",
                           priv);
if (ret) {
    dev_err(&pdev->dev, "Failed to request irq: %d\n", ret);
    return ret;
}

// 在 remove 中释放
free_irq(priv->irq, priv);
```

**验证方法**：
```bash
# 查看中断注册情况
cat /proc/interrupts | grep my-sensor
# 手动触发中断（如短接 GPIO 引脚），观察计数是否增加

# 查看中断处理时间分布
cat /sys/kernel/debug/tracing/trace
```

**常见错误**：
- ❌ 上半部执行时间过长导致系统卡顿 → ✅ 上半部只读状态寄存器 + 清中断，数据处理全部移到下半部
- ❌ 中断标志未清除导致中断风暴 → ✅ 确认 datasheet 中 "Interrupt Status Clear" 的写入方式（写 1 清除 / 写 0 清除 / 读清除）
- ❌ 使用了 `IRQF_SHARED` 但中断处理函数未检查中断来源 → ✅ shared 中断必须在 handler 开头读状态寄存器，如果不是自己的中断立即返回 `IRQ_NONE`

---

### 3.3 字符设备注册

**目标**：为驱动创建 `/dev/xxx` 节点，实现用户空间访问接口。

**步骤**：

1. **alloc_chrdev_region** 分配主/次设备号
2. **cdev_init + cdev_add** 注册字符设备
3. **class_create + device_create** 创建 sysfs 类和设备节点
4. **实现 file_operations**（open、release、read、write、ioctl、mmap）

**关键代码**：
```c
#include <linux/fs.h>
#include <linux/cdev.h>
#include <linux/device.h>

#define MY_SENSOR_MINOR_BASE    0
#define MY_SENSOR_MINOR_COUNT   1
#define MY_SENSOR_CLASS_NAME    "my_sensor"
#define MY_SENSOR_DEVICE_NAME   "mysensor"

struct my_sensor_priv {
    // ... 之前定义的成员 ...
    dev_t devt;
    struct cdev cdev;
    struct class *class;
    struct device *chrdev;
    u8 data_buffer[256];
};

static int my_sensor_open(struct inode *inode, struct file *filp)
{
    struct my_sensor_priv *priv = container_of(inode->i_cdev,
                                                 struct my_sensor_priv, cdev);
    filp->private_data = priv;
    dev_dbg(priv->dev, "open\n");
    return 0;
}

static ssize_t my_sensor_read(struct file *filp, char __user *buf,
                              size_t count, loff_t *offp)
{
    struct my_sensor_priv *priv = filp->private_data;
    size_t to_copy = min(count, sizeof(priv->data_buffer));

    // 从硬件读取最新数据到 data_buffer
    // ...

    if (copy_to_user(buf, priv->data_buffer, to_copy))
        return -EFAULT;
    return to_copy;
}

static long my_sensor_ioctl(struct file *filp, unsigned int cmd,
                            unsigned long arg)
{
    struct my_sensor_priv *priv = filp->private_data;

    switch (cmd) {
    case MY_SENSOR_CMD_SET_RATE:
        // 设置采样率
        // iowrite32(...)
        break;
    case MY_SENSOR_CMD_GET_ID:
        // 返回芯片 ID
        return ioread32(priv->base + REG_CHIP_ID);
    default:
        return -EINVAL;
    }
    return 0;
}

static const struct file_operations my_sensor_fops = {
    .owner = THIS_MODULE,
    .open = my_sensor_open,
    .release = my_sensor_release,
    .read = my_sensor_read,
    .unlocked_ioctl = my_sensor_ioctl,
    // .mmap = my_sensor_mmap,  // 若需 DMA buffer 映射到用户空间
};

// 在 probe 中注册字符设备
static int my_sensor_setup_cdev(struct my_sensor_priv *priv)
{
    int ret;

    ret = alloc_chrdev_region(&priv->devt, MY_SENSOR_MINOR_BASE,
                              MY_SENSOR_MINOR_COUNT, "my_sensor");
    if (ret)
        return ret;

    cdev_init(&priv->cdev, &my_sensor_fops);
    priv->cdev.owner = THIS_MODULE;
    ret = cdev_add(&priv->cdev, priv->devt, MY_SENSOR_MINOR_COUNT);
    if (ret)
        goto err_unregister;

    priv->class = class_create(THIS_MODULE, MY_SENSOR_CLASS_NAME);
    if (IS_ERR(priv->class)) {
        ret = PTR_ERR(priv->class);
        goto err_cdev_del;
    }

    priv->chrdev = device_create(priv->class, priv->dev, priv->devt,
                                 priv, MY_SENSOR_DEVICE_NAME);
    if (IS_ERR(priv->chrdev)) {
        ret = PTR_ERR(priv->chrdev);
        goto err_class;
    }

    return 0;

err_class:
    class_destroy(priv->class);
err_cdev_del:
    cdev_del(&priv->cdev);
err_unregister:
    unregister_chrdev_region(priv->devt, MY_SENSOR_MINOR_COUNT);
    return ret;
}

// 在 remove 中注销
static void my_sensor_cleanup_cdev(struct my_sensor_priv *priv)
{
    device_destroy(priv->class, priv->devt);
    class_destroy(priv->class);
    cdev_del(&priv->cdev);
    unregister_chrdev_region(priv->devt, MY_SENSOR_MINOR_COUNT);
}
```

**验证方法**：
```bash
# 确认设备节点创建成功
ls -l /dev/mysensor
# 预期输出：crw------- 1 root root 240, 0 Jan  1 00:00 /dev/mysensor

# 测试 read
cat /dev/mysensor | xxd | head

# 测试 ioctl
echo -n "ID" > /dev/mysensor  # 或通过自定义测试程序
```

**常见错误**：
- ❌ `alloc_chrdev_region` 后未 `unregister_chrdev_region` → ✅ remove 时必须完整注销，否则下次加载失败
- ❌ `class_create` 返回的 class 未校验 `IS_ERR()` → ✅ 所有 `*_create` 族函数都返回指针，必须检查
- ❌ 未设置 `.owner = THIS_MODULE` → ✅ 必须设置，否则模块卸载时内核引用计数错误

---

### 3.4 sysfs 属性

**目标**：通过 `/sys/class/xxx/yyy/attribute` 暴露设备状态和控制接口。

**步骤**：

1. 使用 `DEVICE_ATTR` 宏定义 show/store 回调
2. 在 probe 中用 `device_create_file` 或 `sysfs_create_group` 注册
3. 用户空间通过 `cat` / `echo` 读写

**关键代码**：
```c
static ssize_t sampling_rate_show(struct device *dev,
                                  struct device_attribute *attr, char *buf)
{
    struct my_sensor_priv *priv = dev_get_drvdata(dev);
    u32 rate = ioread32(priv->base + REG_SAMPLING_RATE);
    return sysfs_emit(buf, "%u\n", rate);
}

static ssize_t sampling_rate_store(struct device *dev,
                                   struct device_attribute *attr,
                                   const char *buf, size_t count)
{
    struct my_sensor_priv *priv = dev_get_drvdata(dev);
    u32 rate;
    int ret;

    ret = kstrtou32(buf, 10, &rate);
    if (ret)
        return ret;

    if (rate < 1 || rate > 10000)
        return -EINVAL;

    iowrite32(rate, priv->base + REG_SAMPLING_RATE);
    return count;
}

static DEVICE_ATTR_RW(sampling_rate);

static struct attribute *my_sensor_attrs[] = {
    &dev_attr_sampling_rate.attr,
    NULL,
};
ATTRIBUTE_GROUPS(my_sensor);  // 自动生成 my_sensor_groups

// 在 probe 中：
dev->groups = my_sensor_groups;  // 自动创建 sysfs 文件
// 或在 device_create 后手动创建：
device_create_file(priv->chrdev, &dev_attr_sampling_rate);
```

**验证方法**：
```bash
# 查看属性
ls /sys/class/my_sensor/mysensor/
# 预期输出：sampling_rate  uevent

# 读取当前采样率
cat /sys/class/my_sensor/mysensor/sampling_rate

# 设置采样率（需要 root）
echo 1000 > /sys/class/my_sensor/mysensor/sampling_rate
```

**常见错误**：
- ❌ show/store 函数中未加锁，与驱动内部并发访问冲突 → ✅ 使用 `mutex_lock(&priv->lock)` 保护寄存器访问
- ❌ store 中未校验用户输入范围 → ✅ 所有用户输入必须校验，非法值返回 `-EINVAL`
- ❌ 使用 `sprintf` 而不是 `sysfs_emit` → ✅ `sysfs_emit` 自动处理缓冲区边界，更安全的 sysfs 输出函数

---

### 3.5 调试输出与 dynamic debug

**目标**：合理使用内核打印机制，支持运行时动态控制调试级别。

**步骤**：

1. **常规打印**：`pr_info` / `pr_err` / `dev_info` / `dev_err`
   - 驱动中优先使用 `dev_xxx`，自动打印设备名
2. **Dynamic debug**：`dev_dbg` 默认不输出，运行时开启
3. **printk 级别控制**：`/proc/sys/kernel/printk`

**关键代码**：
```c
// 驱动中使用 dev_xxx 系列
#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

static int my_sensor_probe(struct platform_device *pdev)
{
    dev_info(&pdev->dev, "probing my-sensor on %s\n", pdev->dev.of_node->name);

    // 调试信息用 dev_dbg，默认不输出
    dev_dbg(&pdev->dev, "base=%p, irq=%d, clk_rate=%lu\n",
            priv->base, priv->irq, clk_get_rate(priv->clk));

    // 错误路径用 dev_err，带错误码
    if (ret) {
        dev_err(&pdev->dev, "failed to enable clock: %d\n", ret);
        return ret;
    }
}
```

**验证方法**：
```bash
# 1. 开启所有 dynamic debug
echo 'file my_sensor.c +p' > /sys/kernel/debug/dynamic_debug/control
# 2. 仅开启特定行的 debug
echo 'file my_sensor.c line 42 +p' > /sys/kernel/debug/dynamic_debug/control
# 3. 查看当前 dynamic debug 配置
cat /sys/kernel/debug/dynamic_debug/control | grep my_sensor

# 4. 临时提高 printk 级别
echo 8 > /proc/sys/kernel/printk
# 恢复默认值
echo 4 4 1 7 > /proc/sys/kernel/printk
```

**常见错误**：
- ❌ 驱动中滥用 `printk(KERN_DEBUG ...)` 导致内核日志刷屏 → ✅ 全部改用 `dev_dbg`，生产环境默认关闭
- ❌ 关键错误路径未打印错误信息 → ✅ 所有 `-ENODEV`、`-ENOMEM`、`-EINVAL` 返回前都应 `dev_err` 说明原因
- ❌ 未使用 `pr_fmt` 宏导致日志中无法区分模块 → ✅ `#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt`

---

### 3.6 电源管理

**目标**：支持 runtime PM 和 system PM（suspend/resume），降低功耗。

**关键代码**：
```c
// Runtime PM：设备空闲时自动关闭时钟
static int my_sensor_runtime_suspend(struct device *dev)
{
    struct my_sensor_priv *priv = dev_get_drvdata(dev);
    clk_disable_unprepare(priv->clk);
    return 0;
}

static int my_sensor_runtime_resume(struct device *dev)
{
    struct my_sensor_priv *priv = dev_get_drvdata(dev);
    return clk_prepare_enable(priv->clk);
}

// System PM：系统级 suspend/resume
static int my_sensor_suspend(struct device *dev)
{
    struct my_sensor_priv *priv = dev_get_drvdata(dev);
    // 保存寄存器状态、关闭中断、进入低功耗模式
    priv->saved_ctrl = ioread32(priv->base + REG_CTRL);
    iowrite32(CTRL_SLEEP_MODE, priv->base + REG_CTRL);
    disable_irq(priv->irq);
    return 0;
}

static int my_sensor_resume(struct device *dev)
{
    struct my_sensor_priv *priv = dev_get_drvdata(dev);
    // 恢复寄存器状态、重新使能中断
    iowrite32(priv->saved_ctrl, priv->base + REG_CTRL);
    enable_irq(priv->irq);
    return 0;
}

static const struct dev_pm_ops my_sensor_pm_ops = {
    SET_SYSTEM_SLEEP_PM_OPS(my_sensor_suspend, my_sensor_resume)
    SET_RUNTIME_PM_OPS(my_sensor_runtime_suspend,
                       my_sensor_runtime_resume, NULL)
};

// 在 platform_driver 中注册
static struct platform_driver my_sensor_driver = {
    .driver = {
        .name = "my-sensor",
        .of_match_table = my_sensor_of_match,
        .pm = &my_sensor_pm_ops,
    },
    .probe = my_sensor_probe,
    .remove = my_sensor_remove,
};
```

**验证方法**：
```bash
# 查看 runtime PM 状态
cat /sys/devices/platform/my-sensor/power/runtime_status
# 预期输出：active 或 suspended

# 手动触发 suspend
echo auto > /sys/devices/platform/my-sensor/power/control
echo 0 > /sys/devices/platform/my-sensor/power/autosuspend_delay_ms

# 系统 suspend/resume 测试
echo mem > /sys/power/state  # 进入 suspend-to-RAM
dmesg | grep -i "my-sensor"  # 确认 suspend/resume 回调被调用
```

**常见错误**：
- ❌ suspend 时未保存寄存器状态，resume 后设备工作异常 → ✅ 所有关键控制寄存器在 suspend 前读取保存，resume 后恢复
- ❌ runtime PM 和 system PM 逻辑冲突 → ✅ runtime PM 管设备级时钟，system PM 管系统级状态，两者独立但需考虑嵌套关系
- ❌ 忘记在 remove 中 `pm_runtime_disable()` → ✅ 若 probe 中调用了 `pm_runtime_enable()`，remove 中必须 disable

---

## 4. 应用层验证

### 4.1 用户空间接口

**目标**：验证 `/dev/xxx` 节点的 open/read/write/ioctl/mmap 功能。

**步骤**：

1. **open**：获取文件描述符
2. **read**：读取传感器数据
3. **write**：写入控制命令
4. **ioctl**：设备特有控制命令
5. **mmap**：将 DMA buffer 映射到用户空间（零拷贝）

**关键代码**（测试程序）：
```c
// test_mysensor.c
#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>

#define MY_SENSOR_CMD_SET_RATE    _IOW('M', 0, unsigned int)
#define MY_SENSOR_CMD_GET_ID      _IOR('M', 1, unsigned int)
#define MY_SENSOR_CMD_GET_DATA    _IOR('M', 2, struct sensor_data)

struct sensor_data {
    int x, y, z;
    unsigned int timestamp;
};

int main()
{
    int fd = open("/dev/mysensor", O_RDWR);
    if (fd < 0) {
        perror("open");
        return 1;
    }

    // 1. ioctl: 获取芯片 ID
    unsigned int id;
    if (ioctl(fd, MY_SENSOR_CMD_GET_ID, &id) == 0)
        printf("Chip ID: 0x%08x\n", id);

    // 2. ioctl: 设置采样率 1000Hz
    unsigned int rate = 1000;
    ioctl(fd, MY_SENSOR_CMD_SET_RATE, &rate);

    // 3. read: 读取一帧数据
    struct sensor_data data;
    ssize_t n = read(fd, &data, sizeof(data));
    if (n == sizeof(data))
        printf("Data: x=%d, y=%d, z=%d, ts=%u\n",
               data.x, data.y, data.z, data.timestamp);

    // 4. mmap: 映射驱动的 DMA ring buffer（零拷贝读取）
    void *buf = mmap(NULL, 4096, PROT_READ, MAP_SHARED, fd, 0);
    if (buf != MAP_FAILED) {
        printf("Mapped buffer at %p\n", buf);
        // 直接读取内核 DMA buffer
        munmap(buf, 4096);
    }

    close(fd);
    return 0;
}
```

**编译与验证**：
```bash
aarch64-linux-gnu-gcc test_mysensor.c -o test_mysensor
adb push test_mysensor /data/local/tmp/
adb shell /data/local/tmp/test_mysensor
```

**常见错误**：
- ❌ ioctl 命令码冲突 → ✅ 使用 `_IO` / `_IOR` / `_IOW` / `_IOWR` 宏，基于唯一的魔数字符（如 `'M'`）生成命令码
- ❌ `copy_from_user` / `copy_to_user` 未检查返回值 → ✅ 驱动中这两个函数都可能失败，必须检查返回值并返回 `-EFAULT`
- ❌ mmap 时未使用 `remap_pfn_range` 或 `dma_mmap_coherent` → ✅ 用户空间不能直接访问物理地址，必须通过内核页表映射

---

### 4.2 sysfs 接口验证

**目标**：验证 sysfs 属性文件的正确性。

**验证方法**：
```bash
# 查看设备属性
ls /sys/class/my_sensor/mysensor/

# 读取属性
cat /sys/class/my_sensor/mysensor/sampling_rate

# 写入属性（需要 root）
su
echo 500 > /sys/class/my_sensor/mysensor/sampling_rate

# 使用 udev 规则自动设置权限
# /etc/udev/rules.d/99-my-sensor.rules
SUBSYSTEM=="my_sensor", MODE="0666", GROUP="plugdev"
```

**常见错误**：
- ❌ 写入非法值后驱动崩溃 → ✅ store 函数必须校验所有输入，拒绝非法值
- ❌ sysfs 属性权限太宽（0777） → ✅ 生产环境应限制为 0644 或 0660，配合 udev 规则

---

### 4.3 标准工具验证

**目标**：使用系统自带工具快速验证外设硬件和驱动基本功能。

| 接口类型 | 工具 | 验证命令 |
|---------|------|---------|
| I2C | `i2c-tools` | `i2cdetect -y 2` 扫描总线，`i2cget -y 2 0x48 0x00` 读寄存器 |
| SPI | `spi-tools` | `spidev_test -v -D /dev/spidev1.0` 回环测试 |
| UART | `picocom` / `minicom` | `picocom -b 115200 /dev/ttyS1` |
| 网卡 | `ethtool` | `ethtool eth0` 查看速率/双工，`ethtool -d eth0` 看寄存器 |
| GPIO | `gpiod` / `libgpiod` | `gpioinfo` 查看线，`gpioset gpiochip0 5=1` 设置电平 |
| 音频 | `alsa-utils` | `aplay -l` 列设备，`speaker-test -D hw:0,0` 测试 |

**关键代码**（i2cget 等价操作验证）：
```bash
# 读取 I2C 设备 0x48 的寄存器 0x00（芯片 ID）
i2cget -y 2 0x48 0x00 w
# 若驱动已加载，/dev/i2c-2 可能被驱动占用，此时 i2cget 会失败
# 解决方案：在驱动中提供 debugfs 接口，或临时卸载驱动测试硬件
```

**常见错误**：
- ❌ 驱动加载后 i2cget 报 `Device or resource busy` → ✅ 驱动注册为 `i2c_driver` 后会占用对应地址，此时应通过驱动的 sysfs/debugfs 接口验证
- ❌ `i2cdetect` 把外设地址识别为 `UU`（被驱动使用）但不确定是否正确 → ✅ `UU` 表示该地址有驱动绑定，是正常状态；`--` 表示无应答

---

### 4.4 自定义测试程序框架

**目标**：编写结构化的ioctl命令定义与完整验证流程。

**关键代码**（ioctl 命令头文件 + 测试框架）：
```c
// my_sensor_ioctl.h
#ifndef _MY_SENSOR_IOCTL_H
#define _MY_SENSOR_IOCTL_H

#include <linux/ioctl.h>

#define MY_SENSOR_MAGIC         'M'

struct my_sensor_config {
    unsigned int sampling_rate;
    unsigned int range;
    unsigned int int_mode;
};

#define MY_SENSOR_IOC_RESET     _IO(MY_SENSOR_MAGIC, 0)
#define MY_SENSOR_IOC_SET_CFG   _IOW(MY_SENSOR_MAGIC, 1, struct my_sensor_config)
#define MY_SENSOR_IOC_GET_CFG   _IOR(MY_SENSOR_MAGIC, 2, struct my_sensor_config)
#define MY_SENSOR_IOC_GET_DATA  _IOR(MY_SENSOR_MAGIC, 3, struct sensor_data)
#define MY_SENSOR_IOC_MAXNR     3

#endif
```

```c
// test_full.c
#include "my_sensor_ioctl.h"

void test_reset(int fd) {
    printf("Test: RESET\n");
    if (ioctl(fd, MY_SENSOR_IOC_RESET) < 0)
        perror("RESET failed");
    else
        printf("  PASS\n");
}

void test_config(int fd) {
    struct my_sensor_config cfg = { .sampling_rate = 1000, .range = 2 };
    printf("Test: SET/GET CONFIG\n");
    if (ioctl(fd, MY_SENSOR_IOC_SET_CFG, &cfg) < 0) {
        perror("SET_CFG failed");
        return;
    }
    memset(&cfg, 0, sizeof(cfg));
    if (ioctl(fd, MY_SENSOR_IOC_GET_CFG, &cfg) < 0) {
        perror("GET_CFG failed");
        return;
    }
    printf("  rate=%u, range=%u %s\n",
           cfg.sampling_rate, cfg.range,
           (cfg.sampling_rate == 1000) ? "PASS" : "FAIL");
}

int main() {
    int fd = open("/dev/mysensor", O_RDWR);
    if (fd < 0) { perror("open"); return 1; }

    test_reset(fd);
    test_config(fd);
    // ... 更多测试用例

    close(fd);
    return 0;
}
```

**验证方法**：
```bash
# 运行完整测试套件
./test_full
# 预期输出：
# Test: RESET
#   PASS
# Test: SET/GET CONFIG
#   rate=1000, range=2 PASS
```

---

## 5. 调试手段与典型排错

### 5.1 printk 级别控制

**目标**：在驱动开发阶段灵活控制日志输出量。

**步骤**：

1. **printk 级别定义**（`include/linux/kern_levels.h`）：
   - `KERN_EMERG` (0) — 系统崩溃
   - `KERN_ALERT` (1) — 必须立即处理
   - `KERN_CRIT` (2) — 严重错误
   - `KERN_ERR` (3) — 错误
   - `KERN_WARNING` (4) — 警告
   - `KERN_NOTICE` (5) — 正常但重要
   - `KERN_INFO` (6) — 信息
   - `KERN_DEBUG` (7) — 调试

2. **控制台级别控制**：
   ```bash
   # 当前控制台显示级别 = 4（默认只显示 0~4）
   cat /proc/sys/kernel/printk
   # 输出：4 4 1 7
   # 含义：当前级别 默认级别 最小级别  boot默认级别

   # 临时开启所有 printk（包括 DEBUG）
   echo 8 > /proc/sys/kernel/printk
   ```

**验证方法**：
```bash
# 带级别的 printk 示例
dmesg -l debug,info,warning,err  # 按级别过滤
dmesg -T                         # 显示时间戳
dmesg -w                         # 实时监控
```

**常见错误**：
- ❌ 驱动中使用了 `printk("...")` 无级别前缀 → ✅ 应使用 `pr_info` / `pr_debug` / `dev_info` / `dev_dbg` 等带级别的宏
- ❌ `printk(KERN_DEBUG ...)` 设置了但 dmesg 看不到 → ✅ 检查 `/proc/sys/kernel/printk` 当前级别是否 ≥ 7

---

### 5.2 dynamic debug

**目标**：不重新编译内核/模块，运行时开关调试打印。

**步骤**：

1. **内核配置开启**：`CONFIG_DYNAMIC_DEBUG=y`
2. **驱动中使用 `pr_debug` / `dev_dbg`**
3. **运行时控制**：

```bash
# 开启某个驱动的所有 debug 打印
echo 'file my_sensor.c +p' > /sys/kernel/debug/dynamic_debug/control

# 开启某行
echo 'file my_sensor.c line 150 +p' > /sys/kernel/debug/dynamic_debug/control

# 开启某个函数
echo 'func my_sensor_irq_handler +p' > /sys/kernel/debug/dynamic_debug/control

# 开启某个模块的所有文件
echo 'module my_sensor +p' > /sys/kernel/debug/dynamic_debug/control

# 查看当前配置
cat /sys/kernel/debug/dynamic_debug/control | head -50
```

**验证方法**：
```bash
# 确认 dynamic debug 已编译进内核
grep CONFIG_DYNAMIC_DEBUG /boot/config-$(uname -r)

# 测试：先关闭，再开启，观察 dmesg 输出变化
echo 'file my_sensor.c -p' > /sys/kernel/debug/dynamic_debug/control
dmesg -C
cat /dev/mysensor  # 无 debug 输出
echo 'file my_sensor.c +p' > /sys/kernel/debug/dynamic_debug/control
cat /dev/mysensor  # 有 debug 输出
```

**常见错误**：
- ❌ 内核未开启 `CONFIG_DYNAMIC_DEBUG` → ✅ 检查 `/boot/config-$(uname -r)`，未开启时 `dynamic_debug/control` 不存在
- ❌ 使用 `+p` 后仍无输出 → ✅ 确认驱动中确实使用了 `pr_debug` / `dev_dbg`（不是 `printk(KERN_DEBUG)`）

---

### 5.3 ftrace

**目标**：使用 ftrace 分析函数调用链和执行时间，定位性能瓶颈。

**步骤**：

1. **function tracer**：跟踪所有内核函数调用
2. **function_graph tracer**：带缩进的函数调用图，含耗时
3. **trace_printk**：驱动中插入的自定义追踪点

```bash
# 1. 启用 function tracer
cd /sys/kernel/debug/tracing
echo function > current_tracer
echo my_sensor_probe > set_ftrace_filter   # 只跟踪特定函数
echo 1 > tracing_on
# 操作设备...
echo 0 > tracing_on
cat trace

# 2. 启用 function_graph tracer
echo function_graph > current_tracer
echo 1 > tracing_on
# 操作设备...
echo 0 > tracing_on
cat trace | head -100

# 3. 驱动中使用 trace_printk（非 printk，开销极低）
// trace_printk("enter irq_handler, status=0x%x\n", status);
```

**验证方法**：
```bash
# 确认 ftrace 可用
mount | grep debugfs
ls /sys/kernel/debug/tracing/

# 使用 trace-cmd 简化操作
trace-cmd start -p function_graph -l 'my_sensor_*'
# 操作设备...
trace-cmd stop
trace-cmd report | head -50
```

**常见错误**：
- ❌ function tracer 开启后系统卡顿 → ✅ RK3588 四核 A76 可以承受 function tracer，但 function_graph 开销更大，建议只过滤目标函数
- ❌ `trace_printk` 未在 trace 中看到 → ✅ `trace_printk` 输出到 ftrace ring buffer，用 `cat trace` 查看，不在 dmesg 中

---

### 5.4 逻辑分析仪

**目标**：抓取 I2C/SPI/UART 物理层信号，确认协议层正确性。

**步骤**：

1. **Saleae Logic / DSLogic / 示波器** 连接信号线
2. **设置采样率**：至少为信号速率的 4 倍（如 400kHz I2C 至少 2MHz 采样）
3. **配置解码器**：I2C/SPI/UART 协议解析
4. **触发条件**：设置开始条件（I2C START、SPI CS 下降沿）

**典型分析场景**：

| 问题现象 | 逻辑分析仪观察点 | 预期波形 |
|---------|---------------|---------|
| I2C 无应答 | SDA 在 9th clock 是否被外设拉低 | ACK = SDA 低电平 |
| SPI 数据错 | 确认 CPOL/CPHA 模式与 datasheet 一致 | 数据在正确边沿采样 |
| UART 乱码 | 确认波特率、起始位、数据位 | 起始位低、8 数据位、1 停止位 |
| I2C SDA 被拉死 | 观察 SDA 是否在某事务后无法释放 | 主机应发送 9 个 clock 释放 SDA |

**验证方法**：
```bash
# 软件层面配合：i2cdetect 扫描时观察逻辑分析仪
i2cdetect -y 2
# 逻辑分析仪应看到：START + 写地址 + ACK/NACK + STOP 的序列

# SPI 回环测试时观察
spidev_test -v -D /dev/spidev1.0
# MOSI 和 MISO 波形应完全一致（回环模式下）
```

**常见错误**：
- ❌ 逻辑分析仪地线未接开发板地 → ✅ 所有测量必须共地，否则信号电平不准
- ❌ 采样率不足导致毛刺误判 → ✅ 采样率 ≥ 4× 信号速率，分析 I2C 的 START/STOP 条件需要足够分辨率

---

### 5.5 JTAG / SWD 调试

**目标**：使用 OpenOCD + GDB 远程调试内核模块，单步跟踪驱动代码。

**步骤**：

1. **硬件连接**：JTAG/SWD 调试器 → RK3588 JTAG 接口（通常为 20pin ARM JTAG 或 10pin SWD）
2. **OpenOCD 配置**：
   ```bash
   # 使用 FT2232 / J-Link / DAP-Link 调试器
   openocd -f interface/ftdi/jtagkey.cfg \
           -f target/rk3588.cfg
   ```
3. **GDB 连接**：
   ```bash
   aarch64-linux-gnu-gdb vmlinux
   (gdb) target remote :3333
   (gdb) add-symbol-file my_sensor.ko 0xffffff8000880000
   # 地址通过 /sys/module/my_sensor/sections/.text 获取
   (gdb) break my_sensor_probe
   (gdb) continue
   ```

**验证方法**：
```bash
# 获取模块加载地址
cat /sys/module/my_sensor/sections/.text
# 输出：0xffffff8000880000

# 获取所有 section 地址
for s in /sys/module/my_sensor/sections/*; do
    echo "$(basename $s): $(cat $s)"
done
```

**常见错误**：
- ❌ GDB 中的模块地址未考虑 KASLR → ✅ 若内核开启 KASLR，/proc/kallsyms 中的地址是随机的，需运行时获取
- ❌ OpenOCD 配置中 RK3588 的 JTAG chain 配置错误 → ✅ RK3588 为 ARM64，使用 CoreSight DAP，确认 `target/rk3588.cfg` 中的 DAP 配置
- ❌ 调试时内核被 NMI/Watchdog 重置 → ✅ 调试前临时关闭 watchdog：`echo 0 > /proc/sys/kernel/watchdog`

---

### 5.6 典型排错案例

#### 案例 1：设备树节点未匹配

**现象**：`insmod my_sensor.ko` 后 `dmesg` 无 `probe success`，`/dev/mysensor` 未创建。

**排查步骤**：
```bash
# 1. 确认 compatible 字符串是否一致
cat /proc/device-tree/soc/my-sensor@fe190000/compatible
# 与驱动中 of_match_table 逐字符比对（包括大小写）

# 2. 确认设备树节点 status = "okay"
cat /proc/device-tree/soc/my-sensor@fe190000/status

# 3. 确认 platform 设备是否注册
ls /sys/bus/platform/devices/ | grep my-sensor

# 4. 确认驱动是否加载
ls /sys/bus/platform/drivers/my-sensor/
cat /sys/bus/platform/drivers/my-sensor/bind
```

**根因**：90% 的未匹配问题是 `compatible` 字符串拼写不一致，或 `status = "disabled"`。

---

#### 案例 2：中断未触发

**现象**：`request_irq()` 成功返回，但中断处理函数从未执行，`/proc/interrupts` 计数不增加。

**排查步骤**：
```bash
# 1. 确认中断注册
cat /proc/interrupts | grep my-sensor
# 预期：有对应条目，但 count=0

# 2. 确认 GPIO 中断触发模式
cat /sys/kernel/debug/gpio | grep "GPIO3_A5"
# 确认方向、电平、触发方式

# 3. 手动触发测试
echo in > /sys/class/gpio/gpio125/direction
echo rising > /sys/class/gpio/gpio125/edge
# 用导线短接 GPIO3_A5 到 GND 再拉到 3.3V，观察 /proc/interrupts

# 4. 确认 GIC 分发
cat /sys/kernel/debug/irq/irqs  # 查看对应 irq 号的 GIC 配置

# 5. 确认 pinctrl 正确配置（中断引脚是否为 GPIO 模式）
cat /sys/kernel/debug/pinctrl/pinctrl-rockchip/pinmux-pins | grep "GPIO3_A5"
```

**根因**：
- 中断引脚 pinctrl 配置为其他功能（如 UART 而非 GPIO）
- 外设未正确初始化，中断未使能
- 触发方式与外设输出不匹配（如外设输出低脉冲但设备树配置为 `IRQ_TYPE_EDGE_RISING`）

---

#### 案例 3：DMA 传输失败

**现象**：调用 `dmaengine_submit()` 后回调未触发，或数据不一致。

**排查步骤**：
```bash
# 1. 确认 DMA 通道申请成功
dmesg | grep -i dma

# 2. 确认缓冲区 DMA 一致性
# 若使用 kmalloc 分配的 buffer，必须用 dma_map_single() 映射
# 若使用 dma_alloc_coherent()，可直接得到 dma_handle

# 3. 检查 dma_mapping_error()
dmesg | grep "DMA mapping"

# 4. 查看 DMA 传输状态
cat /sys/kernel/debug/dma_buf/bufinfo  # DMA-BUF 调试
```

**根因**：
- **缓存一致性**：CPU 写入数据后未 `dma_sync_single_for_device()`，DMA 读到旧 cache 数据
- **地址对齐**：部分 DMA 引擎要求 buffer 对齐到 32/64/128 字节边界
- **描述符配置错误**：burst size、transfer width 与硬件不匹配

**修复代码**：
```c
// 正确顺序：CPU 写 → sync_for_device → DMA 读 → 回调 → sync_for_cpu → CPU 读
void *cpu_addr = dma_alloc_coherent(dev, size, &dma_handle, GFP_KERNEL);
// 或
cpu_addr = kzalloc(size, GFP_KERNEL);
dma_handle = dma_map_single(dev, cpu_addr, size, DMA_TO_DEVICE);
if (dma_mapping_error(dev, dma_handle))
    goto err;

// CPU 写入数据
memset(cpu_addr, 0xAA, size);
dma_sync_single_for_device(dev, dma_handle, size, DMA_TO_DEVICE);

// 启动 DMA 传输（device to memory / memory to device）
desc = dmaengine_prep_dma_memcpy(chan, dst, src, size, flags);
dmaengine_submit(desc);
dma_async_issue_pending(chan);

// 等待完成（或回调中）
dma_sync_single_for_cpu(dev, dma_handle, size, DMA_FROM_DEVICE);
// 现在 CPU 可以安全读取 cpu_addr
```

---

#### 案例 4：网卡链路不通

**现象**：`ifconfig eth0 up` 后 `ethtool eth0` 显示 `Link detected: no`，PHY 未自动协商成功。

**排查步骤**：
```bash
# 1. 确认 PHY 地址正确
ethtool -d eth0 | grep -i phy
mdio-tool read eth0 0 0  # 读 PHY ID1 寄存器

# 2. 确认 RGMII 时序
ethtool -d eth0 | grep -i "rgmii\|delay"
# 或查看设备树 tx_delay / rx_delay 值

# 3. 确认 PHY 复位正确
# 用示波器观察复位引脚：低电平 ≥ 100ms，然后拉高

# 4. 确认时钟输出
# RK3588 gmac 的 clock_in_out = "output" 时，需确认 GMAC 输出 25MHz/125MHz 到 PHY
```

**根因**：
- **PHY 地址错误**：MDIO 扫描不到 PHY，确认 `reg = <0x1>` 与硬件 strap pin 一致
- **RGMII 时序不匹配**：RK3588 的 `tx_delay` / `rx_delay` 未调优，导致数据采样错误
- **PHY 未复位**：`reset-gpios` 未正确配置或持续时间不足
- **时钟问题**：RK3588 GMAC 输出时钟未使能，或频率不匹配

**设备树修复示例**：
```dts
&gmac1 {
    phy-mode = "rgmii-id";       // 使用内部 delay，如果 PHY 也做了 delay 会导致双边 delay
    tx_delay = <0x36>;           // 0x30~0x7f 范围尝试
    rx_delay = <0x36>;
    snps,reset-active-low;
    snps,reset-delays-us = <0 100000 300000>;  // 增加 recovery 时间
};
```

---

#### 案例 5：音频无声音

**现象**：`aplay test.wav` 执行无报错但无声音输出。

**排查步骤**：
```bash
# 1. 确认声卡注册成功
cat /proc/asound/cards
aplay -l

# 2. 确认 DAPM 路径已连通
cat /sys/kernel/debug/asound/devices  # 或 amixer 查看
amixer contents | grep -i "Switch\|Volume"

# 3. 确认 I2S 时钟
cat /sys/kernel/debug/clk/clk_summary | grep -i "i2s\|mclk"
# 确认 mclk、bclk、lrck 频率正确

# 4. 用示波器测量 I2S 信号
# BCLK：位时钟 = 采样率 × 位宽 × 通道数（如 48kHz × 32bit × 2ch = 3.072MHz）
# LRCK：左右声道时钟 = 采样率（48kHz）
# SDATA：数据线上应有波形（即使静音也有 0 数据）
```

**根因**：
- **DAPM 路径未连通**：Codec 的 DAC 到 HPLOUT 路径上有某个 widget 未通电（`amixer` 中某个 Switch 为 off）
- **Codec 上电时序**：某些 Codec 需要先配置寄存器再给 MCLK，或反之
- **I2S 时钟配置错误**：RK3588 的 I2S MCLK 分频不正确，导致 Codec 内部 PLL 无法锁定
- **主从模式不匹配**：RK3588 I2S 配为主模式（提供 BCLK/LRCK）但 Codec 也配为主模式

**排查命令**：
```bash
# 查看 DAPM 路径状态
cat /sys/kernel/debug/asound/socdev/dapm
# 确认所有需要的 path 都是 "On"

# 手动开启各个 widget
amixer cset name='DAC Playback Switch' on
amixer cset name='HP Driver Switch' on
```

---

## 6. 性能优化

### 6.1 中断合并与 NAPI 轮询

**目标**：在高吞吐场景下减少中断开销，提高 CPU 效率。

**步骤**：

1. **中断合并（Interrupt Coalescing）**
   - 网卡 GMAC 支持：`ethtool -C eth0 rx-usecs 100 tx-usecs 100`
   - 含义：延迟 100μs 或积累 N 个包才发一次中断

2. **NAPI（New API）轮询**
   - 传统中断模式：每包一个中断，CPU 频繁上下文切换
   - NAPI 模式：中断触发后关闭中断，内核软中断 `poll()` 批量处理数据包，队列为空或达到预算后重新开启中断

**关键代码**（NAPI 注册模板，网卡驱动）：
```c
// 驱动 probe 中注册 NAPI
netif_napi_add_weight(dev, &priv->napi, my_netdev_poll, 64);
// 权重 64：每次软中断最多处理 64 个包

// 中断上半部
static irqreturn_t my_netdev_irq(int irq, void *dev_id)
{
    struct net_device *dev = dev_id;
    struct my_priv *priv = netdev_priv(dev);

    // 关闭中断，调度 NAPI
    if (likely(napi_schedule_prep(&priv->napi))) {
        __napi_schedule(&priv->napi);
    }
    return IRQ_HANDLED;
}

// NAPI poll 函数
static int my_netdev_poll(struct napi_struct *napi, int budget)
{
    struct my_priv *priv = container_of(napi, struct my_priv, napi);
    int work_done = 0;

    // 批量从 ring buffer 读取数据包并送入网络栈
    while (work_done < budget && rx_ring_has_packet(priv)) {
        struct sk_buff *skb = rx_ring_get_skb(priv);
        napi_gro_receive(napi, skb);  // GRO 合并小包，减少协议栈开销
        work_done++;
    }

    if (work_done < budget) {
        napi_complete_done(napi, work_done);
        // 重新开启 RX 中断
        enable_rx_irq(priv);
    }
    return work_done;
}
```

**验证方法**：
```bash
# 查看 NAPI 处理统计
cat /proc/net/dev
watch -n 1 'cat /proc/interrupts | grep eth0'
# 高吞吐时中断数应显著低于包数

# 调整 NAPI 权重
ethtool -C eth0 rx-frames 64 rx-usecs 50
```

**常见错误**：
- ❌ NAPI poll 函数未处理完所有包就 `napi_complete` → ✅ 必须检查 `budget`，未用完 budget 说明队列已空，才可 complete
- ❌ 中断合并延迟过大导致延迟敏感应用卡顿 → ✅ 权衡吞吐 vs 延迟：实时控制用低合并，大数据传输用高合并

---

### 6.2 DMA 批量传输

**目标**：最大化 DMA 吞吐，减少 CPU 参与。

| 传输方式 | 场景 | 吞吐 | CPU 占用 | 延迟 |
|---------|------|------|---------|------|
| 单字节 PIO | 调试、极低数据量 | 极低 | 高 | 低 |
| 单包 DMA（每包一个描述符） | 通用 | 中 | 中 | 中 |
| 批量 DMA（scatter-gather，ring buffer） | 高吞吐网卡/摄像头 | 高 | 低 | 中 |
|  cyclic DMA（循环 buffer，音频） | 音频流 | 高 | 极低 | 低 |

**关键代码**（scatter-gather DMA 批量传输）：
```c
struct dma_async_tx_descriptor *desc;
struct scatterlist sg[MY_MAX_SG];
struct page *pages[MY_MAX_PAGES];

// 1. 分配物理连续/分散的页面
for (i = 0; i < num_pages; i++) {
    pages[i] = alloc_page(GFP_DMA | GFP_KERNEL);
    sg_set_page(&sg[i], pages[i], PAGE_SIZE, 0);
}

// 2. 映射 scatterlist
dma_map_sg(dev, sg, num_pages, DMA_FROM_DEVICE);

// 3. 准备 scatter-gather DMA 传输
desc = dmaengine_prep_slave_sg(chan, sg, num_pages,
                              DMA_DEV_TO_MEM,
                              DMA_PREP_INTERRUPT);
desc->callback = my_dma_callback;
desc->callback_param = priv;

dmaengine_submit(desc);
dma_async_issue_pending(chan);
```

**验证方法**：
```bash
# 对比 PIO vs DMA 的 CPU 占用率
top -p $(pgrep my_app)
# DMA 模式下 CPU 占用应 < 5%（大量数据时）

# 用 perf 分析 CPU 热点
perf top -p $(pgrep my_app)
# PIO 模式下 copy_from_user / memcpy 占用高
# DMA 模式下 CPU 主要在等待/处理回调
```

**常见错误**：
- ❌ 每次传输都 `dma_alloc_coherent()` → ✅ 预先分配固定大小的 DMA buffer pool，循环使用
- ❌ 未使用 `dma_unmap_sg()` 导致内存泄漏/IOMMU 错误 → ✅ 传输完成后必须 unmap，无论成功或失败

---

### 6.3 锁粒度优化

**目标**：在保证正确性的前提下，最小化锁的持有时间和竞争范围。

| 同步机制 | 适用场景 | 开销 | 是否可睡眠 |
|---------|---------|------|-----------|
| `spinlock_t` | 中断上下文、极短临界区 | 低 | 否 |
| `raw_spinlock_t` | RT 内核中的真正自旋锁 | 低 | 否 |
| `mutex` | 进程上下文、可能睡眠的临界区 | 中 | 是 |
| `rwsem` | 读多写少 | 中 | 是 |
| `percpu_var` | 每个 CPU 独立计数器/缓存 | 极低 | N/A |
| `rcu_read_lock()` | 读多写少，读侧无锁 | 极低 | 否（读侧） |

**关键代码**（per-CPU 变量优化计数器）：
```c
#include <linux/percpu.h>

static DEFINE_PER_CPU(unsigned long, my_pkt_count);

// 中断/NAPI 中计数（无锁）
static inline void my_count_pkt(void)
{
    this_cpu_inc(my_pkt_count);
}

// 读取总数量（遍历所有 CPU 求和）
static unsigned long my_get_total_pkts(void)
{
    unsigned long total = 0;
    int cpu;

    for_each_possible_cpu(cpu)
        total += per_cpu(my_pkt_count, cpu);
    return total;
}
```

**验证方法**：
```bash
# 用 perf 分析锁竞争
perf lock stat record -a -- sleep 10
perf lock stat report
# 关注 contention（竞争次数）和 wait time（等待时间）

# 或用 ftrace 的 function_graph 跟踪 spin_lock/spin_unlock 之间的时间
```

**常见错误**：
- ❌ 在中断上半部使用 `mutex_lock()` → ✅ 上半部不可睡眠，只能使用 `spin_lock()` / `spin_lock_irqsave()`
- ❌ 全局 `spinlock` 保护大量无关操作 → ✅ 拆分为多个细粒度锁：TX lock / RX lock / Config lock
- ❌ 锁内调用可能睡眠的函数 → ✅ 持有 `spinlock` 时禁止调用 `kmalloc(GFP_KERNEL)`、`copy_from_user()` 等

---

### 6.4 内存访问优化

**目标**：优化 DMA buffer 分配策略，减少内存分配延迟和碎片。

| 分配方式 | API | 物理连续性 | 适用场景 |
|---------|-----|-----------|---------|
| 一致映射 DMA | `dma_alloc_coherent()` | 连续 | 小 buffer（< 1MB）、控制结构 |
| 流式 DMA | `dma_map_single()` + `kmalloc()` | 不一定 | 中等 buffer，临时映射 |
| 分散/聚集 DMA | `dma_map_sg()` + `alloc_page()` | 可分散 | 大块数据、网卡 ring buffer |
| CMA（连续内存分配器） | `dma_alloc_from_contiguous()` | 连续 | 大 buffer（> 1MB）、摄像头帧缓冲 |

**RK3588 特定优化**：

```c
// 1. 使用 CMA 分配大 DMA buffer（如 4K 视频帧）
#include <linux/dma-contiguous.h>

struct page *cma_page = dma_alloc_from_contiguous(dev, num_pages, 0);
void *vaddr = page_address(cma_page);
dma_addr_t dma_handle = dma_map_page(dev, cma_page, 0, size, DMA_TO_DEVICE);

// 2. 使用 DMA-BUF 实现跨设备共享（如 V4L2 摄像头 → DRM 显示）
#include <linux/dma-buf.h>
struct dma_buf *dmabuf = dma_buf_export(...);
// 零拷贝：摄像头直接写入 dmabuf，显示控制器直接读取
```

**验证方法**：
```bash
# 查看 CMA 区域大小和剩余
cat /proc/meminfo | grep Cma
cat /sys/kernel/debug/cma/cma-kernel-default/used

# 查看 DMA-BUF 分配情况
cat /sys/kernel/debug/dma_buf/bufinfo
```

**常见错误**：
- ❌ 大 buffer 用 `dma_alloc_coherent()` 导致 CMA 耗尽 → ✅ `dma_alloc_coherent()` 从 CMA 区域分配，超过 1MB 建议用 `dma_alloc_from_contiguous()` 或分散分配
- ❌ 未考虑缓存对齐导致 DMA 效率下降 → ✅ buffer 地址和 size 对齐到 cache line（通常 64 字节）

---

### 6.5 RK3588 特定优化

**目标**：充分利用 RK3588 的硬件加速能力，将任务 offload 到专用硬件。

| 硬件单元 | 驱动接口 | 优化场景 |
|---------|---------|---------|
| **NPU (6 TOPS)** | `rknn_api.h` / `librknnrt.so` | AI 推理 offload，避免 CPU 做矩阵运算 |
| **RGA2 (2D 图形加速器)** | `rga_api.h` | 图像格式转换、缩放、旋转，替代 CPU libswscale |
| **MPP (视频编解码)** | `mpi.h` (Rockchip Media Process Platform) | H.264/H.265/VP9 编解码，替代 CPU ffmpeg |
| **VOP (Video Output Processor)** | DRM/KMS 驱动 | 多图层合成、缩放，避免 GPU 参与简单显示 |
| **CRYPTO (密码学加速器)** | `crypto_engine` API | AES/SHA/RSA 硬件加速，替代 CPU openssl |

**关键代码**（RGA2 加速图像缩放，替代 CPU）：
```c
#include <rga/RgaApi.h>

// 使用 RGA2 将 1920x1080 NV12 缩放到 640x480
IM_RECT src_rect = {0, 0, 1920, 1080};
IM_RECT dst_rect = {0, 0, 640, 480};

rga_buffer_t src_handle = wrapbuffer_physicaladdr(src_phys, 1920, 1080, RK_FORMAT_YCbCr_420_SP);
rga_buffer_t dst_handle = wrapbuffer_physicaladdr(dst_phys, 640, 480, RK_FORMAT_YCbCr_420_SP);

imresize(src_handle, dst_handle, 1.0 / 3.0, 1.0 / 3.0, IM_INTER_LINEAR);
// 耗时：RGA2 ~2ms vs CPU (neon) ~50ms vs CPU (纯C) ~200ms
```

**关键代码**（MPP 硬件解码）：
```c
#include <rockchip/mpp_buffer.h>
#include <rockchip/mpp_frame.h>
#include <rockchip/mpp_packet.h>

MppCtx ctx;
MppApi *mpi;
MppPacket packet;
MppFrame frame;

// 创建解码器
mpp_create(&ctx, &mpi);
mpi->control(ctx, MPP_DEC_SET_OUTPUT_FORMAT, MPP_FMT_YUV420SP);
mpi->init(ctx, MPP_CTX_DEC, MPP_VIDEO_CodingAVC);  // H.264

// 输入 packet（压缩数据），输出 frame（YUV 帧）
mpi->decode_put_packet(ctx, packet);
mpi->decode_get_frame(ctx, &frame);
// 零拷贝：frame 的 buffer 为 DMA 地址，可直接送 VOP/DRM 显示
```

**验证方法**：
```bash
# 查看 NPU 利用率
cat /sys/kernel/debug/rknpu/load

# 查看 RGA 使用情况
cat /sys/kernel/debug/rga2/status

# 查看 MPP 解码性能
# 用 mpp 自带的测试程序
dec_test -i input.h264 -w 1920 -h 1080 -t 7  # type 7 = H.264
# 观察 fps 和 CPU 占用
```

**常见错误**：
- ❌ 在 RK3588 上用 CPU 做视频编解码 → ✅ MPP 硬解码 H.264 1080p@60fps 仅占用 <5% CPU，CPU 软解需要 4 核满载
- ❌ 忽略 NPU 的 NHWC 数据布局要求 → ✅ RKNN 要求输入为 NHWC（Batch, Height, Width, Channel），与 PyTorch 的 NCHW 不同，需预处理转换
- ❌ DMA buffer 未对齐导致 RGA/MPP 报错 → ✅ RK3588 要求 buffer 对齐到 64 字节，宽度和高度对齐到偶数（YUV420 要求）

---

## 附录：调试命令速查表

### 设备树相关
```bash
# 查看当前设备树节点
cat /proc/device-tree/.../compatible
fdtdump /sys/firmware/fdt 2>/dev/null | less

# 编译/反编译
dtc -I dts -O dtb -@ board.dts -o board.dtb
dtc -I dtb -O dts board.dtb -o board.dump.dts
```

### 中断相关
```bash
cat /proc/interrupts              # 查看中断统计
cat /sys/kernel/debug/irq/irqs  # 查看 GIC 配置
cat /sys/kernel/debug/gpio        # 查看 GPIO 状态
```

### DMA 相关
```bash
cat /sys/kernel/debug/dma_buf/bufinfo
cat /proc/dma                   #  Legacy ISA DMA
dmesg | grep -i dma
```

### 时钟/复位相关
```bash
cat /sys/kernel/debug/clk/clk_summary | grep -i "my_sensor\|gmac\|i2c"
cat /sys/kernel/debug/reset/reset_summary
```

### 性能相关
```bash
perf top                        # 实时热点分析
perf record -a -g -- sleep 10   # 采样 10 秒
perf report --sort=dso,symbol   # 报告排序
ftrace                          # /sys/kernel/debug/tracing/
trace-cmd start -p function_graph -l 'my_sensor_*'
```

### 内存相关
```bash
cat /proc/meminfo | grep -i "Cma\|DMA\|Huge"
cat /sys/kernel/debug/cma/cma-kernel-default/used
slabtop                         # slab 分配器统计
```

---

> **面试金句**：
> - "驱动开发的本质是**资源管理**——获取资源、使用资源、释放资源，任何一步出错都会导致内存泄漏或系统崩溃。"
> - "设备树不是配置，是**硬件与驱动的契约**——compatible 字符串就是这份契约的签名。"
> - "调试驱动的三板斧：`dmesg` 看日志、`/proc` 看状态、`ftrace` 看流程，实在不行上逻辑分析仪。"
> - "性能优化不提前做，也不最后做——**先正确，后测量，再优化**。没有 perf 数据的优化都是玄学。"

---

*本文档为《嵌入式 Linux 设备驱动开发面试完全指南》Part 4 实战链路。*
*作者：元一 🔮 | 平台：RK3588 | 内核版本：Linux 5.10/6.x*

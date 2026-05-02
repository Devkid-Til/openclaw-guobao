# Linux 嵌入式 DRM + MIPI DSI 面试指南 — Part 4：RK3588 实战链路

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正正原子 ATK-RK3588 平台）
> **目标**：从零开始，完整走通 RK3588 MIPI DSI 显示的硬件确认 → 设备树配置 → 驱动编译 → 应用验证 → 调试排障 全流程
> **深度要求**：不仅讲"怎么做"，更讲"每一步背后的原理"和"出错时怎么看"
> **前置知识**：Part 1（基础理论）、Part 2a/2b（源码走读）、Part 3a~3d（面试题库）

---

## 目录

- [4.1 硬件确认](#41-硬件确认)
- [4.2 设备树配置](#42-设备树配置)
- [4.3 驱动编译与加载](#43-驱动编译与加载)
- [4.4 应用层验证](#44-应用层验证)
- [4.5 调试命令速查表](#45-调试命令速查表)
- [4.6 常见问题与解决](#46-常见问题与解决)

---

## 4.1 硬件确认

### 4.1.1 RK3588 开发板 MIPI DSI 接口引脚定义

RK3588 的 MIPI DSI 接口通过 **DSI0** 和 **DSI1** 两组控制器引出，每组支持 **1/2/4 lane** 配置。以正点原子 ATK-RK3588 开发板为例，MIPI DSI 连接器通常为 **30pin 或 40pin FPC 座**，引脚定义如下：

| 引脚号 | 信号名 | 说明 |
|--------|--------|------|
| 1 | VCC_3V3 | 3.3V 供电（IO 电平） |
| 2 | VCC_3V3 | 3.3V 供电 |
| 3 | GND | 地 |
| 4 | GND | 地 |
| 5 | DSI_D0P | Data Lane 0 正 |
| 6 | DSI_D0N | Data Lane 0 负 |
| 7 | GND | 地 |
| 8 | DSI_D1P | Data Lane 1 正 |
| 9 | DSI_D1N | Data Lane 1 负 |
| 10 | GND | 地 |
| 11 | DSI_CLKP | Clock Lane 正 |
| 12 | DSI_CLKN | Clock Lane 负 |
| 13 | GND | 地 |
| 14 | DSI_D2P | Data Lane 2 正（4-lane 模式） |
| 15 | DSI_D2N | Data Lane 2 负（4-lane 模式） |
| 16 | GND | 地 |
| 17 | DSI_D3P | Data Lane 3 正（4-lane 模式） |
| 18 | DSI_D3N | Data Lane 3 负（4-lane 模式） |
| 19 | GND | 地 |
| 20 | TP_INT | 触摸中断（I2C 触摸面板） |
| 21 | TP_SDA | I2C 数据（触摸） |
| 22 | TP_SCL | I2C 时钟（触摸） |
| 23 | TP_RST | 触摸复位 |
| 24 | BL_PWM | 背光 PWM 控制 |
| 25 | BL_EN | 背光使能 |
| 26 | LCD_RST | LCD 复位 |
| 27 | VCC_5V | 5V 供电（背光驱动） |
| 28 | VCC_5V | 5V 供电 |
| 29 | GND | 地 |
| 30 | GND | 地 |

> **关键注意**：
> - DSI 差分对必须等长（长度差 < 0.5mm），阻抗控制 100Ω ±10%
> - Clock Lane 和 Data Lane 的走线长度差 < 1mm
> - 2-lane 模式只使用 D0/D1，4-lane 模式使用 D0~D3
> - 部分 Panel 的 BL_PWM 和 BL_EN 可能合并为一根线

### 4.1.2 DSI Panel 选型（常见型号及参数）

嵌入式开发中常用的 MIPI DSI Panel 型号：

| 型号 | 分辨率 | 尺寸 | Lane 数 | 接口 | 触摸 | 常见用途 |
|------|--------|------|---------|------|------|----------|
| **JD9365** | 800×480 | 5" | 2 | DSI | 电容 | 工业控制 |
| **ST7701S** | 480×800 | 4" | 2 | DSI | 电容 | 便携设备 |
| **ILI9881C** | 720×1280 | 5.5" | 4 | DSI | 电容 | 手机屏改 |
| **RM68200** | 720×1280 | 5.5" | 4 | DSI | 电容 | 手机屏改 |
| **HX8394** | 1080×1920 | 5.5" | 4 | DSI | 电容 | 高分辨率 |
| **NT35510** | 480×800 | 4.3" | 2 | DSI | 电阻 | 低成本 |
| **OTM8009A** | 800×480 | 7" | 2 | DSI | 电容 | 车载显示 |

> **选型原则**：
> 1. **Lane 数匹配**：RK3588 DSI0/DSI1 支持 1/2/4 lane，Panel 的 lane 数不能超过控制器支持的最大值
> 2. **带宽计算**：分辨率 × 刷新率 × 色深 ≤ lane数 × 数据率 × 效率（约 80%）
> 3. **初始化序列**：确认 Panel 的 DCS 初始化命令序列是否已有开源驱动支持
> 4. **触摸集成**：I2C 触摸控制器（如 GT911、FT5x06）是否与 Panel 的 FPC 一起引出

### 4.1.3 硬件接线详解

#### DSI 差分对接线

```
RK3588 DSI0          DSI Panel
┌─────────┐         ┌─────────┐
│ D0P  ───┼─────────┼─── D0P  │
│ D0N  ───┼─────────┼─── D0N  │
│ D1P  ───┼─────────┼─── D1P  │
│ D1N  ───┼─────────┼─── D1N  │
│ CLKP ───┼─────────┼─── CLKP │
│ CLKN ───┼─────────┼─── CLKN │
│ D2P  ───┼─────────┼─── D2P  │  (4-lane)
│ D2N  ───┼─────────┼─── D2N  │  (4-lane)
│ D3P  ───┼─────────┼─── D3P  │  (4-lane)
│ D3N  ───┼─────────┼─── D3N  │  (4-lane)
└─────────┘         └─────────┘
```

> **布线规则**：
> - 差分对间距 = 2× 线宽（典型 4mil 线宽，8mil 间距）
> - 差分对与其他信号间距 ≥ 3× 线宽
> - 避免跨分割平面，参考地平面完整
> - 过孔数量最小化，必要时使用对称过孔

#### I2C 触摸接线

```
RK3588 GPIO/I2C      触摸控制器（如 GT911）
┌─────────┐         ┌─────────┐
│ I2C2_SCL├───┬─────┼─── SCL  │
│ I2C2_SDA├───┼─────┼─── SDA  │
│ GPIO3_A5├───┼─────┼─── INT  │  触摸中断
│ GPIO3_A6├───┼─────┼─── RST  │  触摸复位
│ 3.3V    ├───┘     │   VCC   │
│ GND     ├─────────┼─── GND  │
└─────────┘         └─────────┘
```

> **注意**：I2C 需要 2.2kΩ~4.7kΩ 上拉电阻，部分开发板已集成。

#### 背光 PWM 接线

```
RK3588 PWM           背光驱动（如 MP3302）
┌─────────┐         ┌─────────┐
│ PWM3    ├─────────┼─── DIM  │  PWM 调光
│ GPIO4_C0├─────────┼─── EN   │  背光使能
│ 5V      ├─────────┼─── VIN  │  输入电压
│ GND     ├─────────┼─── GND  │
└─────────┘         └─────────┘
```

> **PWM 频率**：通常 5kHz~20kHz，频率过低会有频闪，过高会引入 EMI。

#### Reset GPIO 接线

```
RK3588 GPIO          Panel
┌─────────┐         ┼─────────┐
│ GPIO4_C1├───[10kΩ]─┼─── RST  │  上拉电阻确保默认高电平
│         │         │         │
└─────────┘         └─────────┘
```

> **复位时序**：先拉低 ≥ 10ms，再拉高 ≥ 120ms，等待 Panel 稳定。

### 4.1.4 硬件检查清单

在软件调试之前，必须确认以下硬件条件：

| 检查项 | 方法 | 通过标准 |
|--------|------|----------|
| 供电电压 | 万用表测量 VCC_3V3 / VCC_5V | 3.3V ±5%，5V ±5% |
| 差分对连通 | 万用表通断档 | D0P-D0N、CLKP-CLKN 等对应连通 |
| 差分对阻抗 | TDR 或阻抗测试仪 | 100Ω ±10% |
| I2C 上拉 | 万用表测量 SCL/SDA 对地电压 | 空闲时 3.3V（有上拉） |
| 背光使能 | 示波器或万用表测量 BL_EN | 软件使能后应为高电平 |
| PWM 信号 | 示波器测量 BL_PWM | 有 PWM 波形，频率正确 |
| Reset 时序 | 示波器测量 LCD_RST | 低电平 ≥10ms，然后拉高 |
| 触摸中断 | 示波器测量 TP_INT | 触摸时应有中断脉冲 |

> **仙人提醒**：硬件问题占 DSI 调试问题的 30% 以上。如果软件配置正确但屏幕无显示，先回查硬件接线。

---

## 4.2 设备树配置

设备树（Device Tree）是连接硬件和驱动的桥梁。RK3588 的 MIPI DSI 显示链路涉及 **VOP → DSI → Panel** 三个主要节点，以及 **背光、触摸、复位** 等辅助节点。

### 4.2.1 完整 DTS 节点示例

以下是一个完整的 RK3588 MIPI DSI 设备树配置示例，以 **JD9365 5" 800×480 Panel** 为例：

```dts
// arch/arm64/boot/dts/rockchip/rk3588-atk-dev.dtsi

/ {
    // 背光节点
    backlight: backlight {
        compatible = "pwm-backlight";
        pwms = <&pwm3 0 25000 0>;  // PWM3, 25kHz
        brightness-levels = <0 4 8 16 32 64 128 255>;
        default-brightness-level = <6>;
        enable-gpios = <&gpio4 RK_PC0 GPIO_ACTIVE_HIGH>;
    };

    // 触摸节点（GT911）
    touchscreen@5d {
        compatible = "goodix,gt911";
        reg = <0x5d>;
        interrupt-parent = <&gpio3>;
        interrupts = <RK_PA5 IRQ_TYPE_EDGE_FALLING>;
        reset-gpios = <&gpio3 RK_PA6 GPIO_ACTIVE_LOW>;
        irq-gpios = <&gpio3 RK_PA5 GPIO_ACTIVE_LOW>;
        touchscreen-size-x = <800>;
        touchscreen-size-y = <480>;
    };
};

&dsi {
    status = "okay";
    // DSI 控制器配置
    rockchip,lane-rate = <1000>;  // Mbps per lane
    // 视频模式：burst / non-burst / non-burst-with-sync-events
    video-mode = <2>;  // 2 = non-burst with sync events
};

&dsi0 {
    status = "okay";
    
    // Panel 节点
    panel@0 {
        compatible = "rocktech,jd9365";
        reg = <0>;
        
        // 背光引用
        backlight = <&backlight>;
        
        // 复位 GPIO
        reset-gpios = <&gpio4 RK_PC1 GPIO_ACTIVE_LOW>;
        
        // 电源供应（如果有）
        // power-supply = <&vcc_lcd>;
        
        // 初始化命令序列
        init-sequence = [
            05 01        // DCS_SOFT_RESET
            78 00        // 延时 120ms
            
            // 退出睡眠模式
            29 01        // DCS_EXIT_SLEEP_MODE
            78 00        // 延时 120ms
            
            // 设置显示方向
            36 01 00     // DCS_SET_ADDRESS_MODE, 正常方向
            
            // 设置像素格式
            3A 01 77     // DCS_SET_PIXEL_FORMAT, 24bpp (RGB888)
            
            // 显示开
            29 01        // DCS_SET_DISPLAY_ON
            14 00        // 延时 20ms
        ];
        
        // 显示时序参数
        display-timings {
            native-mode = <&timing0>;
            
            timing0: timing0 {
                clock-frequency = <33000000>;  // 33MHz
                hactive = <800>;
                vactive = <480>;
                hfront-porch = <40>;
                hback-porch = <40>;
                hsync-len = <48>;
                vfront-porch = <10>;
                vback-porch = <10>;
                vsync-len = <3>;
                hsync-active = <0>;
                vsync-active = <0>;
                de-active = <0>;
                pixelclk-active = <0>;
            };
        };
        
        // ports 连接定义
        ports {
            panel_in_dsi: endpoint {
                remote-endpoint = <&dsi_out_panel>;
            };
        };
    };
    
    // DSI 输出端口
    ports {
        dsi_out_panel: endpoint@0 {
            remote-endpoint = <&panel_in_dsi>;
        };
    };
};

&vop {
    status = "okay";
    
    // VOP 输出端口，连接到 DSI
    ports = <&vop_out>;
};

&vop_out {
    vop_out_dsi: endpoint@0 {
        remote-endpoint = <&dsi_in_vop>;
    };
};

&dsi {
    ports {
        dsi_in_vop: endpoint@0 {
            remote-endpoint = <&vop_out_dsi>;
        };
    };
};
```

### 4.2.2 `&vop` 节点配置详解

VOP（Video Output Processor）是 RK3588 的显示控制器，负责将帧缓冲数据转换为显示时序信号。

```dts
&vop {
    status = "okay";
    compatible = "rockchip,rk3588-vop";
    reg = <0x0 0xfdd90000 0x0 0x2000>;
    interrupts = <GIC_SPI 148 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru DCLK_VOP0>, <&cru HCLK_VOP0>, <&cru ACLK_VOP0>;
    clock-names = "dclk", "hclk", "aclk";
    power-domains = <&power RK3588_PD_VO>;
    iommus = <&vop0_mmu>;
    
    // VOP 支持的显示模式
    assigned-clocks = <&cru DCLK_VOP0>;
    assigned-clock-rates = <0>;  // 由内核动态设置
    
    // 多显示输出时的端口配置
    ports = <&vop_out_dsi>, <&vop_out_hdmi>;
    
    vop_out: port@0 {
        reg = <0>;
        
        vop_out_dsi: endpoint@0 {
            reg = <0>;
            remote-endpoint = <&dsi_in_vop>;
        };
        
        vop_out_hdmi: endpoint@1 {
            reg = <1>;
            remote-endpoint = <&hdmi_in_vop>;
        };
    };
};
```

> **关键字段说明**：
> - `clocks`：VOP 需要三个时钟——`dclk`（像素时钟）、`hclk`（总线时钟）、`aclk`（AXI 时钟）
> - `power-domains`：VOP 属于 `RK3588_PD_VO`（Video Output）电源域
> - `iommus`：IOMMU 用于地址转换，支持离散内存的连续显示
> - `assigned-clock-rates = <0>`：表示时钟频率由内核根据显示模式动态计算

### 4.2.3 `&dsi` 节点详解

```dts
&dsi {
    status = "okay";
    compatible = "rockchip,rk3588-dsi";
    reg = <0x0 0xfde20000 0x0 0x10000>;
    interrupts = <GIC_SPI 149 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru PCLK_DSITX_0>, <&cru CLK_DSITX_0_ESC>;
    clock-names = "pclk", "esc";
    resets = <&cru SRST_DSITX_0>;
    reset-names = "apb";
    power-domains = <&power RK3588_PD_VO>;
    
    // DSI 物理层配置
    rockchip,grf = <&grf>;
    
    // Lane 数配置：1/2/4
    rockchip,lane-num = <2>;
    
    // 每 lane 的数据率（Mbps）
    rockchip,lane-rate = <1000>;
    
    // 视频模式：
    // 0 = burst mode
    // 1 = non-burst mode
    // 2 = non-burst mode with sync events
    video-mode = <2>;
    
    // 颜色格式：
    // 0 = RGB565
    // 1 = RGB666
    // 2 = RGB888
    color-format = <2>;
    
    // 虚拟通道（通常 0）
    virtual-channel = <0>;
    
    // DSI 输出端口
    ports {
        reg = <0>;
        
        dsi_in_vop: endpoint@0 {
            reg = <0>;
            remote-endpoint = <&vop_out_dsi>;
        };
        
        dsi_out_panel: endpoint@1 {
            reg = <1>;
            remote-endpoint = <&panel_in_dsi>;
        };
    };
};
```

> **关键字段说明**：
> - `rockchip,lane-num`：根据 Panel 规格和带宽需求选择 1/2/4 lane
> - `rockchip,lane-rate`：典型值 500~1500 Mbps，需满足 `lane-num × lane-rate ≥ 带宽需求`
> - `video-mode`：burst mode 带宽效率高但要求 Panel 支持；non-burst 兼容性好
> - `color-format`：必须与 Panel 支持的像素格式一致（通过 `DCS_SET_PIXEL_FORMAT` 命令设置）

### 4.2.4 `&dsi_panel` 节点详解

Panel 节点是设备树中最复杂的部分，包含初始化序列、显示时序、背光控制等。

```dts
panel@0 {
    compatible = "rocktech,jd9365";
    reg = <0>;
    
    // 背光引用
    backlight = <&backlight>;
    
    // 复位 GPIO：active low，即低电平复位
    reset-gpios = <&gpio4 RK_PC1 GPIO_ACTIVE_LOW>;
    
    // 电源供应（可选）
    // power-supply = <&vcc_lcd>;
    
    // 初始化命令序列
    // 格式：[命令类型 参数数量 参数... 延时]
    // 命令类型：0x05 = DCS 短包（无参数），0x15 = DCS 短包（1 参数），0x39 = DCS 长包
    init-sequence = [
        // 软件复位
        05 01              // DCS 短包，命令 0x01 (SOFT_RESET)
        78 00              // 延时 120ms (0x78 = 120)
        
        // 退出睡眠模式
        29 01              // DCS 短包，命令 0x11 (EXIT_SLEEP_MODE)
        78 00              // 延时 120ms
        
        // 设置地址模式（扫描方向）
        15 02 36 00        // DCS 短包，命令 0x36，参数 0x00
        
        // 设置像素格式
        15 02 3A 77        // DCS 短包，命令 0x3A，参数 0x77 (24bpp)
        
        // 设置列地址
        39 05 2A 00 00 03 1F  // DCS 长包，命令 0x2A，参数 0x00 0x00 0x03 0x1F (0~799)
        
        // 设置页地址
        39 05 2B 00 00 01 DF  // DCS 长包，命令 0x2B，参数 0x00 0x00 0x01 0xDF (0~479)
        
        // 显示开
        29 01              // DCS 短包，命令 0x29 (SET_DISPLAY_ON)
        14 00              // 延时 20ms
    ];
    
    // 显示时序参数
    display-timings {
        native-mode = <&timing0>;
        
        timing0: timing0 {
            // 像素时钟频率（Hz）
            // 计算：H_total × V_total × 刷新率
            // H_total = 800 + 40 + 40 + 48 = 928
            // V_total = 480 + 10 + 10 + 3 = 503
            // 60Hz: 928 × 503 × 60 = 28,007,040 ≈ 33MHz (留有余量)
            clock-frequency = <33000000>;
            
            // 有效显示区域
            hactive = <800>;    // 水平有效像素
            vactive = <480>;    // 垂直有效行数
            
            // 水平消隐期
            hfront-porch = <40>;   // 水平前沿
            hback-porch = <40>;    // 水平后沿
            hsync-len = <48>;      // 水平同步宽度
            
            // 垂直消隐期
            vfront-porch = <10>;   // 垂直前沿
            vback-porch = <10>;    // 垂直后沿
            vsync-len = <3>;       // 垂直同步宽度
            
            // 极性（0 = 低电平有效，1 = 高电平有效）
            hsync-active = <0>;
            vsync-active = <0>;
            de-active = <0>;       // 数据使能
            pixelclk-active = <0>; // 像素时钟
        };
    };
    
    // 端口连接
    ports {
        reg = <0>;
        
        panel_in_dsi: endpoint {
            remote-endpoint = <&dsi_out_panel>;
        };
    };
};
```

> **初始化命令序列格式详解**：
> - `05 01`：DCS 短包，命令字节 0x01（SOFT_RESET），无参数
> - `15 02 36 00`：DCS 短包，命令字节 0x36，1 个参数 0x00
> - `39 05 2A 00 00 03 1F`：DCS 长包，命令字节 0x2A，4 个参数
> - `78 00`：延时 120ms（0x78 = 120）

### 4.2.5 `ports` / `remote-endpoint` 连接关系图

RK3588 的显示链路通过设备树的 `ports` 和 `remote-endpoint` 机制描述连接关系：

```
┌─────────────────────────────────────────────────────────────┐
│                         设备树连接关系图                        │
├─────────────────────────────────────────────────────────────┤
│                                                             │
│   ┌─────────┐      ┌─────────┐      ┌─────────┐          │
│   │  &vop   │──────│  &dsi   │──────│  panel  │          │
│   │         │      │         │      │         │          │
│   │ vop_out │      │ dsi_in  │      │ panel_in│          │
│   │   │     │      │   ↑     │      │   ↑     │          │
│   │   │     │      │   │     │      │   │     │          │
│   │   ▼     │      │   │     │      │   │     │          │
│   │ endpoint│      │endpoint │      │endpoint │          │
│   │         │      │         │      │         │          │
│   │ remote  │──────│ remote  │      │ remote  │          │
│   │endpoint │      │endpoint │      │endpoint │          │
│   │   ↑     │      │   ↑     │      │   ↑     │          │
│   │   │     │      │   │     │      │   │     │          │
│   │   │     │      │   │     │      │   │     │          │
│   │ vop_out_│      │dsi_in_  │      │panel_in_│          │
│   │  dsi    │      │  vop    │      │  dsi    │          │
│   └─────────┘      └─────────┘      └─────────┘          │
│                                                             │
│   连接规则：                                                 │
│   1. vop_out_dsi.remote-endpoint = <&dsi_in_vop>          │
│   2. dsi_in_vop.remote-endpoint = <&vop_out_dsi>          │
│   3. dsi_out_panel.remote-endpoint = <&panel_in_dsi>       │
│   4. panel_in_dsi.remote-endpoint = <&dsi_out_panel>      │
│                                                             │
└─────────────────────────────────────────────────────────────┘
```

> **关键理解**：`remote-endpoint` 是双向引用，必须成对出现。如果只有单向引用，内核的 `of_graph` 解析会失败，导致连接无法建立。

### 4.2.6 多显示输出时的设备树差异（HDMI + DSI）

RK3588 支持多显示输出，典型场景是 **HDMI（主屏）+ DSI（副屏）** 同时工作。

```dts
// 多显示输出设备树示例

&vop {
    status = "okay";
    
    // VOP 同时输出到 DSI 和 HDMI
    ports = <&vop_out_dsi>, <&vop_out_hdmi>;
};

// DSI 链路（副屏）
&dsi {
    status = "okay";
    rockchip,lane-num = <2>;
    video-mode = <2>;
    
    ports {
        dsi_in_vop: endpoint@0 {
            remote-endpoint = <&vop_out_dsi>;
        };
        
        dsi_out_panel: endpoint@1 {
            remote-endpoint = <&panel_in_dsi>;
        };
    };
};

// HDMI 链路（主屏）
&hdmi {
    status = "okay";
    
    ports {
        hdmi_in_vop: endpoint@0 {
            remote-endpoint = <&vop_out_hdmi>;
        };
    };
};

// VOP 端口定义
&vop_out {
    vop_out_dsi: endpoint@0 {
        reg = <0>;
        remote-endpoint = <&dsi_in_vop>;
    };
    
    vop_out_hdmi: endpoint@1 {
        reg = <1>;
        remote-endpoint = <&hdmi_in_vop>;
    };
};
```

> **多显示注意事项**：
> 1. **VOP 资源分配**：RK3588 有 4 个 VOP，VOP0/VOP1 支持 4K，VOP2/VOP3 支持 2K。需确认每个 VOP 的分配。
> 2. **时钟共享**：多个显示输出可能共享 PLL，需确认时钟树配置。
> 3. **带宽竞争**：多屏同时工作时，DDR 带宽需求增加，需评估系统总带宽。
> 4. **DRM 用户态**：多屏需要用户态程序（如 Weston）正确配置每个 CRTC 的输出。

---

## 4.3 驱动编译与加载

### 4.3.1 内核配置选项

RK3588 的 DRM 显示驱动需要以下内核配置：

```bash
# 进入内核配置菜单
make menuconfig
```

**必需配置**：

```
Device Drivers  --->
    Graphics support  --->
        <*> Direct Rendering Manager (XFree86 4.1.0 and higher DRI support)
        <*> DRM Support for Rockchip
        [*] Rockchip VOP driver
        <*> Synopsys DesignWare MIPI DSI host controller
        <*> DRM Panel drivers  --->
            <*> Rocktech JD9365 DSI Panel
            <*> 其他 Panel 驱动（根据实际硬件选择）
```

**相关配置（自动依赖）**：

```
Device Drivers  --->
    Graphics support  --->
        <*> Lowlevel video output control support
        <*> Backlight & LCD device support  --->
            <*> Generic PWM based Backlight driver
    I2C support  --->
        <*> I2C device interface
    Input device support  --->
        <*> Event interface
        <*> Generic input layer (needed for keyboard, mouse, ...)
        <*> Touchscreens  --->
            <*> Goodix GT9xx capacitive touchscreen
```

**通过 .config 文件直接确认**：

```bash
# 检查关键配置是否启用
grep CONFIG_DRM_ROCKCHIP .config
grep CONFIG_DRM_PANEL_JD9365 .config  # 或其他 Panel
grep CONFIG_DRM_DW_MIPI_DSI .config
```

预期输出：
```
CONFIG_DRM_ROCKCHIP=y
CONFIG_DRM_PANEL_JD9365=y
CONFIG_DRM_DW_MIPI_DSI=y
```

> **注意**：`=y` 表示编译进内核，`=m` 表示编译为模块。嵌入式系统通常编译进内核。

### 4.3.2 编译命令

```bash
# 1. 设置交叉编译环境
export ARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu-

# 2. 使用 RK3588 默认配置
make rockchip_linux_defconfig

# 3. 修改配置（如果需要）
make menuconfig

# 4. 编译内核和设备树
make -j$(nproc)
make -j$(nproc) dtbs

# 5. 编译模块（如果配置为模块）
make -j$(nproc) modules

# 6. 安装模块到目标文件系统
make modules_install INSTALL_MOD_PATH=/path/to/rootfs
```

**设备树编译验证**：

```bash
# 单独编译设备树（用于语法检查）
make dtbs

# 验证生成的 dtb 文件
ls arch/arm64/boot/dts/rockchip/rk3588-atk-dev.dtb

# 反编译 dtb 检查节点（可选）
dtc -I dtb -O dts rk3588-atk-dev.dtb -o check.dts
```

### 4.3.3 模块加载顺序

如果驱动编译为模块（`.ko`），加载顺序至关重要：

```bash
# 正确的模块加载顺序
# 1. 先加载 DRM 核心
insmod drm.ko

# 2. 加载 Rockchip DRM 主驱动
insmod rockchipdrm.ko

# 3. 加载 VOP 驱动
insmod rockchip_vop.ko

# 4. 加载 MIPI DSI Host 驱动
insmod dw_mipi_dsi.ko

# 5. 加载 Panel 驱动
insmod panel_jd9365.ko

# 6. 加载背光驱动（如果有）
insmod pwm_bl.ko
```

**使用 modprobe 自动解决依赖**：

```bash
# modprobe 会自动加载依赖的模块
modprobe rockchipdrm
modprobe panel_jd9365
```

**检查模块加载状态**：

```bash
# 查看已加载的 DRM 相关模块
lsmod | grep -E "drm|rockchip|dsi|panel"

# 预期输出
# drm                   458752  4 rockchipdrm,drm_kms_helper
# rockchipdrm           163840  0
# dw_mipi_dsi           40960  1 rockchipdrm
# rockchip_vop          77824  1 rockchipdrm
# panel_jd9365          16384  0
# pwm_bl                20480  0
```

### 4.3.4 dmesg 验证：probe 成功标志

驱动加载后，通过 `dmesg` 查看 probe 日志：

```bash
# 查看 DRM 相关日志
dmesg | grep -iE "drm|rockchip|vop|dsi|panel"
```

**正常 probe 成功的日志特征**：

```
[    2.345678] rockchip_drm_probe: probing rockchip drm device
[    2.345789] rockchip_drm_bind: bind vop component
[    2.345890] rockchip_drm_bind: bind dsi component
[    2.345901] rockchip_drm_bind: register crtc
[    2.346012] [drm] Supports vblank timestamp caching Rev 2 (21.10.2013)
[    2.346123] [drm] No driver support for vblank timestamp query
[    2.346234] [drm] Initialized rockchip 1.0.0 20140818 for display-subsystem on minor 0
[    2.346345] [drm] Cannot find any crtc or sizes
[    2.456789] dw_mipi_dsi_probe: probe dw mipi dsi host
[    2.456890] dw_mipi_dsi: lane num: 2, lane rate: 1000Mbps
[    2.567012] panel_jd9365_probe: probe jd9365 panel
[    2.567123] panel_jd9365: send init sequence
[    2.678901] [drm] fb0: rockchipdrm frame buffer device
```

**关键成功标志**：

| 日志关键词 | 含义 |
|-----------|------|
| `Initialized rockchip` | Rockchip DRM 驱动注册成功 |
| `register crtc` | CRTC 注册成功 |
| `fb0: rockchipdrm frame buffer` | fbdev 兼容层创建成功 |
| `dw_mipi_dsi: lane num` | DSI Host 配置正确 |
| `panel_xxx: send init sequence` | Panel 初始化序列发送成功 |

**如果缺少上述日志**，说明对应阶段的 probe 失败，需要逐层排查。

---

## 4.4 应用层验证

### 4.4.1 `modetest` 工具

`modetest` 是 `libdrm` 提供的测试工具，用于查询和设置 DRM/KMS 资源。

**安装 libdrm**：

```bash
# 在目标板上安装 libdrm（如果未安装）
apk add libdrm  # Alpine
apt-get install libdrm-tests  # Debian/Ubuntu
```

**查询所有资源**：

```bash
# 查看所有 CRTC / Connector / Plane / Mode
modetest -M rockchip
```

**典型输出解析**：

```
Encoders:
id  crtc type  possible crtcs possible clones
31   35  DSI    0x00000007     0x00000000

Connectors:
id  encoder status      name      size (mm) modes  encoders
35  31     connected   DSI-1     120x75    1      31
  modes:
  name refresh (Hz) hdisp hss hse htot vdisp vss vse vtot)
  800x480 60  800 840 888 928 480 490 493 503 flags: nhsync, nvsync
  props:
  ...

CRTCs:
id  fb  pos  size
36  39  (0,0)  (800,480)
  800x480  60  800 840 888 928 480 490 493 503 flags: nhsync, nvsync
  props:
  ...

Planes:
id  crtc fb  crtc x,y  gamma size possible crtcs
37  36  39  0,0  0           0x00000007
  formats: XR24 AR24 RG24 BG24
  props:
  ...
```

> **输出解读**：
> - **Encoders**：ID 31 是 DSI Encoder，绑定到 CRTC 35
> - **Connectors**：ID 35 是 DSI Connector，状态 `connected`，支持 1 个模式 `800x480`
> - **CRTCs**：ID 36 是当前激活的 CRTC，分辨率 800×480
> - **Planes**：ID 37 是 Primary Plane，支持 RGB888 格式

**设置显示输出**：

```bash
# 设置 Connector 35 输出 800x480@60Hz
modetest -M rockchip -s 35:800x480

# 设置并指定 CRTC
modetest -M rockchip -s 35:800x480 -c 36

# 使用特定 Plane 输出
modetest -M rockchip -s 35:800x480 -p 37
```

**测试 pattern**：

```bash
# 在屏幕上显示测试图案（彩条）
modetest -M rockchip -s 35:800x480 -P 37@36:800x480
```

### 4.4.2 `kmscube`：OpenGL ES 旋转立方体测试

`kmscube` 是一个使用 DRM/KMS 直接渲染的 OpenGL ES 示例，无需 X11/Wayland。

**编译 kmscube**：

```bash
# 获取源码
git clone https://gitlab.freedesktop.org/mesa/kmscube.git
cd kmscube

# 编译（需要 mesa 开发库）
meson setup build
ninja -C build

# 安装
ninja -C build install
```

**运行 kmscube**：

```bash
# 使用默认 DRM 设备运行
kmscube

# 指定驱动
kmscube -D /dev/dri/card0

# 指定连接器
kmscube -c 35
```

**预期效果**：屏幕上显示一个旋转的彩色立方体，证明 GPU → DRM → DSI → Panel 全链路工作正常。

> **kmscube 工作原理**：
> 1. 打开 `/dev/dri/card0`，查询 KMS 资源
> 2. 创建 GBM surface（GPU buffer）
> 3. 使用 EGL + OpenGL ES 渲染立方体到 GBM surface
> 4. 通过 `drmModeSetPlane()` 将 GBM buffer 提交到 DRM Plane
> 5. VOP 扫描输出到 DSI，显示在 Panel 上

### 4.4.3 `weston`：Wayland Compositor 启动测试

Weston 是 Wayland 协议的参考实现，可以验证完整的图形栈。

**启动 Weston（DRM 后端）**：

```bash
# 启动 Weston，使用 DRM 后端直接输出到 DSI
weston --backend=drm-backend.so --device=/dev/dri/card0

# 或者使用 systemd 服务
systemctl start weston
```

**验证 Weston 正常**：

```bash
# 查看 Weston 进程
ps aux | grep weston

# 查看日志
journalctl -u weston

# 检查 DRM 资源占用
modetest -M rockchip
```

> **Weston 启动失败排查**：
> 1. 确认 `/dev/dri/card0` 存在
> 2. 确认 Weston 有权限访问 DRM 设备（通常在 `video` 组）
> 3. 检查 Weston 日志中的错误信息
> 4. 确认 GPU 驱动（Panfrost/PowerVR）已加载

### 4.4.4 `libdrm` 示例程序

以下是一个使用 `libdrm` 直接操作 DRM/KMS 的最小示例：

```c
// drm_dsi_test.c - 最小 DRM/KMS 显示程序
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <sys/mman.h>

#include <xf86drm.h>
#include <xf86drmMode.h>

#define DRM_DEVICE "/dev/dri/card0"
#define WIDTH  800
#define HEIGHT 480
#define BPP    4  // ARGB8888

int main(int argc, char **argv)
{
    int drm_fd;
    drmModeRes *res;
    drmModeConnector *conn;
    drmModeEncoder *enc;
    drmModeCrtc *crtc;
    drmModeModeInfo *mode;
    uint32_t conn_id, crtc_id, fb_id;
    struct drm_mode_create_dumb create_req;
    struct drm_mode_map_dumb map_req;
    struct drm_mode_destroy_dumb destroy_req;
    void *fb_ptr;
    int ret;

    // 1. 打开 DRM 设备
    drm_fd = open(DRM_DEVICE, O_RDWR | O_CLOEXEC);
    if (drm_fd < 0) {
        perror("open DRM device failed");
        return -1;
    }

    // 2. 获取资源
    res = drmModeGetResources(drm_fd);
    if (!res) {
        perror("drmModeGetResources failed");
        close(drm_fd);
        return -1;
    }

    // 3. 找到第一个 connected 的 connector
    for (int i = 0; i < res->count_connectors; i++) {
        conn = drmModeGetConnector(drm_fd, res->connectors[i]);
        if (conn->connection == DRM_MODE_CONNECTED) {
            conn_id = conn->connector_id;
            mode = &conn->modes[0];  // 使用第一个模式
            printf("Found connector %d, mode %dx%d@%d\n",
                   conn_id, mode->hdisplay, mode->vdisplay, mode->vrefresh);
            break;
        }
        drmModeFreeConnector(conn);
    }

    if (!conn_id) {
        fprintf(stderr, "No connected connector found\n");
        drmModeFreeResources(res);
        close(drm_fd);
        return -1;
    }

    // 4. 找到对应的 encoder 和 crtc
    enc = drmModeGetEncoder(drm_fd, conn->encoder_id);
    crtc_id = enc->crtc_id;
    drmModeFreeEncoder(enc);

    // 5. 创建 dumb buffer
    memset(&create_req, 0, sizeof(create_req));
    create_req.width = WIDTH;
    create_req.height = HEIGHT;
    create_req.bpp = BPP * 8;

    ret = drmIoctl(drm_fd, DRM_IOCTL_MODE_CREATE_DUMB, &create_req);
    if (ret < 0) {
        perror("DRM_IOCTL_MODE_CREATE_DUMB failed");
        goto cleanup;
    }

    // 6. 创建 framebuffer
    ret = drmModeAddFB(drm_fd, WIDTH, HEIGHT, 24, 32,
                       create_req.pitch, create_req.handle, &fb_id);
    if (ret < 0) {
        perror("drmModeAddFB failed");
        goto cleanup;
    }

    // 7. 映射 dumb buffer 到用户态
    memset(&map_req, 0, sizeof(map_req));
    map_req.handle = create_req.handle;
    ret = drmIoctl(drm_fd, DRM_IOCTL_MODE_MAP_DUMB, &map_req);
    if (ret < 0) {
        perror("DRM_IOCTL_MODE_MAP_DUMB failed");
        goto cleanup;
    }

    fb_ptr = mmap(0, create_req.size, PROT_READ | PROT_WRITE, MAP_SHARED,
                  drm_fd, map_req.offset);
    if (fb_ptr == MAP_FAILED) {
        perror("mmap failed");
        goto cleanup;
    }

    // 8. 填充颜色（红色）
    memset(fb_ptr, 0xFF, create_req.size);  // 全白
    // 或者填充红色
    for (int y = 0; y < HEIGHT; y++) {
        for (int x = 0; x < WIDTH; x++) {
            uint32_t *pixel = (uint32_t *)(fb_ptr + y * create_req.pitch + x * BPP);
            *pixel = 0xFFFF0000;  // ARGB: 红
        }
    }

    // 9. 设置 CRTC，输出到屏幕
    ret = drmModeSetCrtc(drm_fd, crtc_id, fb_id, 0, 0,
                         &conn_id, 1, mode);
    if (ret < 0) {
        perror("drmModeSetCrtc failed");
        goto cleanup;
    }

    printf("Display set to %dx%d, press Enter to exit...\n", WIDTH, HEIGHT);
    getchar();

    // 10. 清理
    drmModeSetCrtc(drm_fd, crtc_id, 0, 0, 0, NULL, 0, NULL);
    munmap(fb_ptr, create_req.size);
    drmModeRmFB(drm_fd, fb_id);

    memset(&destroy_req, 0, sizeof(destroy_req));
    destroy_req.handle = create_req.handle;
    drmIoctl(drm_fd, DRM_IOCTL_MODE_DESTROY_DUMB, &destroy_req);

cleanup:
    drmModeFreeConnector(conn);
    drmModeFreeResources(res);
    close(drm_fd);

    return ret;
}
```

**编译和运行**：

```bash
# 编译
gcc -o drm_dsi_test drm_dsi_test.c `pkg-config --cflags --libs libdrm`

# 运行
./drm_dsi_test
```

> **程序流程**：
> 1. 打开 DRM 设备 → 2. 获取资源 → 3. 找到 connected connector → 4. 获取 encoder/crtc → 5. 创建 dumb buffer → 6. 创建 framebuffer → 7. mmap 映射 → 8. 填充像素 → 9. `drmModeSetCrtc()` 输出 → 10. 清理

---

## 4.5 调试命令速查表

### 4.5.1 内核日志排查

```bash
# 查看 DRM 相关内核日志
dmesg | grep -iE "drm|rockchip|vop|dsi|panel"

# 实时跟踪内核日志
journalctl -kf | grep -iE "drm|rockchip|vop|dsi|panel"

# 查看特定驱动的 probe 日志
dmesg | grep -i "dw_mipi_dsi"
dmesg | grep -i "panel_"
dmesg | grep -i "rockchip_drm"
```

### 4.5.2 DRM 状态查询

```bash
# 查看 DRM 设备状态
cat /sys/kernel/debug/dri/0/state

# 查看 DRM 连接器状态
cat /sys/class/drm/card0-DSI-1/status

# 查看 DRM 模式列表
cat /sys/class/drm/card0-DSI-1/modes

# 查看 framebuffer 信息
cat /sys/class/drm/card0/fb0/virtual_size
cat /sys/class/drm/card0/fb0/format
```

### 4.5.3 时钟和电源状态

```bash
# 查看 VOP 相关时钟
cat /sys/kernel/debug/clk/clk_summary | grep -i vop

# 查看 DSI 相关时钟
cat /sys/kernel/debug/clk/clk_summary | grep -i dsi

# 查看电源域状态
cat /sys/kernel/debug/pm_genpd/pm_genpd_summary | grep -i vo

# 查看 regulator 状态
cat /sys/kernel/debug/regulator/regulator_summary
```

### 4.5.4 GPIO 和 I2C 检查

```bash
# 查看 GPIO 状态
cat /sys/kernel/debug/gpio | grep -iE "lcd|backlight|reset"

# 查看 I2C 设备
i2cdetect -y -r 2  # 扫描 I2C bus 2

# 读取触摸控制器 ID（GT911 在 0x5d）
i2cget -y 2 0x5d 0x8140  # 读取产品 ID 寄存器
```

### 4.5.5 modetest 调试

```bash
# 查看所有资源
modetest -M rockchip

# 查看特定 connector 的详细信息
modetest -M rockchip -c 35

# 测试特定模式
modetest -M rockchip -s 35:800x480

# 显示测试图案
modetest -M rockchip -P 37@36:800x480

# 查看 Plane 支持的格式
modetest -M rockchip -p 37
```

### 4.5.6 性能监控

```bash
# CPU 使用率
top

# GPU 使用率（如果有 Panfrost/PowerVR 驱动）
cat /sys/class/misc/mali0/device/utilization  # Mali GPU
cat /sys/kernel/debug/pvr/status  # PowerVR

# 内存带宽（DDR）
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq
vmstat 1

# 查看 VOP 帧率（如果驱动支持）
cat /sys/kernel/debug/dri/0/vop/state
```

---

## 4.6 常见问题与解决

### 4.6.1 黑屏：完全无显示

**排查步骤**：

```
步骤 1：确认 /dev/dri/card0 是否存在
    └── 不存在 → 驱动未加载，检查 dmesg 看 probe 失败原因
    └── 存在 → 继续步骤 2

步骤 2：确认 connector 状态是否为 connected
    $ cat /sys/class/drm/card0-DSI-1/status
    └── disconnected → Panel 未识别，检查设备树和 Panel 驱动
    └── connected → 继续步骤 3

步骤 3：确认背光是否开启
    $ cat /sys/class/backlight/backlight/brightness
    └── 0 → 背光未开启，检查背光驱动和 PWM
    └── 非 0 → 继续步骤 4

步骤 4：确认 Panel 初始化序列是否成功
    $ dmesg | grep -i "panel\|init"
    └── 无 init 成功日志 → Panel 驱动 probe 失败，检查设备树和电源
    └── init 成功 → 继续步骤 5

步骤 5：确认时钟配置是否正确
    $ cat /sys/kernel/debug/clk/clk_summary | grep -i dsi
    └── 时钟未使能 → 检查设备树时钟配置
    └── 时钟正常 → 继续步骤 6

步骤 6：使用 modetest 强制输出
    $ modetest -M rockchip -s 35:800x480
    └── 仍无显示 → 硬件问题（接线、Panel 损坏）
    └── 有显示 → 应用层配置问题
```

**常见原因**：

| 现象 | 原因 | 解决 |
|------|------|------|
| 无 `/dev/dri/card0` | 驱动未编译/未加载 | 检查内核配置，确认模块加载 |
| connector disconnected | Panel 未识别 | 检查设备树 `compatible`，确认 Panel 驱动匹配 |
| 背光不亮 | PWM 未配置/背光驱动未加载 | 检查设备树 `backlight` 节点，确认 PWM 频率 |
| Panel init 失败 | 电源未上电/复位时序错误 | 检查 `power-supply` 和 `reset-gpios` 配置 |
| 时钟错误 | `clock-frequency` 不匹配 | 根据 Panel 规格重新计算时钟 |

### 4.6.2 花屏：显示混乱、颜色异常

**排查步骤**：

```
步骤 1：确认像素格式匹配
    Panel 驱动中的 color-format 必须与 Panel 实际支持的格式一致
    常见格式：RGB565 (16bpp)、RGB666 (18bpp)、RGB888 (24bpp)

步骤 2：确认 DSI lane 数配置正确
    $ dmesg | grep "lane num"
    └── 2-lane Panel 配成 4-lane → 数据错位，花屏
    └── 4-lane Panel 配成 2-lane → 带宽不足，可能花屏或黑屏

步骤 3：确认时钟频率在 Panel 支持范围内
    时钟过高 → 信号完整性问题，花屏
    时钟过低 → 刷新率不足，闪烁

步骤 4：确认显示时序参数正确
    HSA/HBP/HACT/HFP 必须与 Panel datasheet 一致
    时序错误会导致扫描错位，出现花屏或撕裂

步骤 5：检查硬件信号完整性
    使用示波器测量 DSI 差分对信号质量
    阻抗不匹配、串扰、反射都会导致花屏
```

**常见原因**：

| 现象 | 原因 | 解决 |
|------|------|------|
| 颜色错位 | pixel format 不匹配 | 统一为 RGB888 或 RGB565 |
| 水平条纹 | 时钟不稳定 | 检查 PLL 配置，增加时钟余量 |
| 垂直撕裂 | 时序参数错误 | 重新核对 HSA/HBP/HFP/VSA/VBP/VFP |
| 随机噪点 | 信号完整性问题 | 检查 PCB 走线，缩短差分对长度 |
| 固定图案干扰 | lane 数不匹配 | 修改设备树 `rockchip,lane-num` |

### 4.6.3 分辨率异常：显示不全或拉伸

**排查步骤**：

```
步骤 1：确认设备树中的 timing 参数与 Panel 匹配
    $ cat /sys/class/drm/card0-DSI-1/modes
    应该显示正确的分辨率（如 800x480）

步骤 2：确认应用层设置的模式正确
    $ modetest -M rockchip -s 35:800x480
    如果应用层请求了错误的分辨率，会导致拉伸或裁剪

步骤 3：确认 VOP 的缩放配置
    RK3588 VOP 支持硬件缩放，如果启用缩放但未正确配置，
    会导致显示比例异常

步骤 4：确认 framebuffer 大小与显示模式匹配
    $ cat /sys/class/drm/card0/fb0/virtual_size
    应该等于显示模式的宽高
```

**常见原因**：

| 现象 | 原因 | 解决 |
|------|------|------|
| 显示不全（有黑边） | timing 的 active 区域小于 Panel 物理分辨率 | 修改 `hactive`/`vactive` 匹配 Panel |
| 图像拉伸 | 应用层设置了错误的宽高比 | 在应用层强制保持宽高比 |
| 只有部分屏幕有图像 | Plane 的 src/dst 矩形配置错误 | 检查 `drmModeSetPlane()` 参数 |
| 分辨率列表为空 | Panel 驱动未正确注册 mode | 检查 `display-timings` 节点 |

### 4.6.4 多屏异常：HDMI + DSI 同时工作问题

**排查步骤**：

```
步骤 1：确认 VOP 资源分配正确
    RK3588 有 4 个 VOP，需要确认每个输出绑定的 VOP
    $ cat /sys/kernel/debug/dri/0/state

步骤 2：确认时钟不冲突
    多个显示输出可能共享 PLL，如果频率要求不同，
    可能需要使用不同的时钟源

步骤 3：确认 DRM 用户态正确配置多屏
    Weston/X11 需要正确识别多个 CRTC 和 Connector
    $ modetest -M rockchip  # 查看所有资源

步骤 4：检查带宽是否足够
    多屏同时工作会增加 DDR 带宽需求
    1080p@60 × 2 ≈ 8Gbps，需要确认 DDR 总带宽是否足够
```

**常见原因**：

| 现象 | 原因 | 解决 |
|------|------|------|
| 只有一个屏有输出 | VOP 资源冲突 | 修改设备树，分配不同的 VOP |
| 两个屏输出相同内容 | CRTC 绑定错误 | 检查 `remote-endpoint` 配置 |
| 一个屏闪烁 | 时钟共享冲突 | 使用独立的 PLL 或调整时钟树 |
| 性能下降 | DDR 带宽不足 | 降低分辨率或刷新率，或升级 DDR |
| 热插拔异常 | Connector 状态检测问题 | 检查 HPD（热插拔检测）配置 |

### 4.6.5 休眠唤醒失败

**排查步骤**：

```
步骤 1：确认 suspend/resume 回调注册正确
    Panel 驱动需要实现 `prepare/unprepare` 和 `enable/disable`
    DSI Host 驱动需要实现 `suspend/resume`

步骤 2：确认电源域和时钟在休眠时正确关闭/恢复
    $ dmesg | grep -iE "suspend|resume|pm_runtime"

步骤 3：确认 Panel 初始化序列在唤醒后重新发送
    部分 Panel 在断电后需要完整的初始化序列

步骤 4：确认背光在唤醒后正确恢复
    检查 `pwm-backlight` 驱动的 suspend/resume 实现
```

**常见原因**：

| 现象 | 原因 | 解决 |
|------|------|------|
| 唤醒后黑屏 | Panel 未重新初始化 | 在 `panel_prepare()` 中重新发送 init 序列 |
| 唤醒后花屏 | 时钟未正确恢复 | 检查 `pm_runtime` 和时钟恢复逻辑 |
| 唤醒后触摸失效 | I2C 触摸驱动未恢复 | 检查触摸驱动的 suspend/resume |
| 休眠时功耗过高 | 背光未关闭 | 在 `panel_disable()` 中关闭背光 |
| 唤醒时间太长 | 初始化序列太长 | 优化 init 序列，减少延时 |

**休眠唤醒调试命令**：

```bash
# 手动触发休眠
echo mem > /sys/power/state

# 查看电源管理日志
dmesg | grep -iE "suspend|resume|pm_runtime|rockchip"

# 查看设备电源状态
cat /sys/devices/platform/display-subsystem/power/runtime_status

# 强制恢复（如果唤醒失败）
echo on > /sys/devices/platform/display-subsystem/power/control
```

---

## 附录：调试流程总结图

```
┌─────────────────────────────────────────────────────────────┐
│              RK3588 MIPI DSI 调试完整流程图                   │
├─────────────────────────────────────────────────────────────┤
│                                                             │
│  上电                                                       │
│   │                                                         │
│   ▼                                                         │
│  ┌─────────────┐                                            │
│  │ 硬件检查    │  ──万用表/示波器──► 供电/差分对/I2C/PWM   │
│  │ (4.1.4)     │     不通过 → 修复硬件接线                  │
│  └──────┬──────┘                                            │
│         │ 通过                                               │
│         ▼                                                    │
│  ┌─────────────┐                                            │
│  │ 设备树检查  │  ──dtc/dtb──► 节点完整/remote-endpoint     │
│  │ (4.2)       │     不通过 → 修正 DTS                      │
│  └──────┬──────┘                                            │
│         │ 通过                                               │
│         ▼                                                    │
│  ┌─────────────┐                                            │
│  │ 驱动编译    │  ──make──► 配置正确/无编译错误             │
│  │ (4.3)       │     不通过 → 修正内核配置                  │
│  └──────┬──────┘                                            │
│         │ 通过                                               │
│         ▼                                                    │
│  ┌─────────────┐                                            │
│  │ 模块加载    │  ──dmesg──► probe 成功/无错误              │
│  │ (4.3.4)     │     不通过 → 查看日志排错                  │
│  └──────┬──────┘                                            │
│         │ 通过                                               │
│         ▼                                                    │
│  ┌─────────────┐                                            │
│  │ /dev/dri/   │  ──ls──► card0 存在                        │
│  │ card0 存在？ │     不存在 → 驱动未注册，检查 component    │
│  └──────┬──────┘                                            │
│         │ 存在                                               │
│         ▼                                                    │
│  ┌─────────────┐                                            │
│  │ modetest    │  ──modetest -M rockchip──► connector       │
│  │ 查询资源    │     connected / mode 正确                  │
│  │ (4.4.1)     │     异常 → 检查设备树/驱动匹配             │
│  └──────┬──────┘                                            │
│         │ 正常                                               │
│         ▼                                                    │
│  ┌─────────────┐                                            │
│  │ 强制输出    │  ──modetest -s──► 屏幕有显示？             │
│  │ 测试图案    │     无显示 → 检查背光/Panel init/时钟      │
│  │ (4.4.1)     │     花屏 → 检查 lane/format/timing         │
│  └──────┬──────┘                                            │
│         │ 正常显示                                          │
│         ▼                                                    │
│  ┌─────────────┐                                            │
│  │ kmscube/    │  ──运行──► 3D 显示正常？                   │
│  │ weston      │     异常 → 检查 GPU 驱动/显存分配          │
│  │ (4.4.2/4.4.3)│                                           │
│  └──────┬──────┘                                            │
│         │ 正常                                               │
│         ▼                                                    │
│  ┌─────────────┐                                            │
│  │ 应用开发    │  ──libdrm/EGL──► 自定义应用                │
│  │ (4.4.4)     │                                            │
│  └─────────────┘                                            │
│                                                             │
└─────────────────────────────────────────────────────────────┘
```

---

> **元一结语**：Part 4 到此结束。至此，Linux 嵌入式 DRM + MIPI DSI 面试指南全系列（Part 1~4）已完成。从基础理论到源码走读，从面试题库到 RK3588 实战，覆盖了从硬件接线到应用开发的完整链路。祝仙人在嵌入式显示驱动的道路上越走越远。
>
> 如需合并为单文件或生成 PDF/HTML 版本，请告知。

# Linux 嵌入式 SPI + I2C 面试指南 — Part 1：基础理论

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从物理层信号到时序，从协议规范到内核子系统架构，建立 SPI + I2C 的完整知识图谱
> **深度要求**：不仅讲"是什么"，更讲"为什么这样设计"和"内核怎么抽象"
> **源码基线**：Linux 6.x 内核 `drivers/i2c/`、`drivers/spi/`、`include/linux/i2c.h`、`include/linux/spi/spi.h`

---

## 0. 本部分知识结构

```
┌─────────────────────────────────────────────────────────────────────┐
│                        物理层 + 协议层                               │
│  ┌────────────────────┐    ┌────────────────────────────────────┐ │
│  │  1.1 I2C 协议基础   │    │  1.2 SPI 协议基础                   │ │
│  │  · SDA/SCL 开漏     │    │  · MOSI/MISO/SCLK/CS               │ │
│  │  · Start/Stop/ACK   │    │  · CPOL/CPHA 4 种模式               │ │
│  │  · 7/10-bit 地址    │    │  · 全双工时序                       │ │
│  │  · 速度等级         │    │  · 速度特性                         │ │
│  │  · 多主控仲裁       │    │  · 与 I2C 半双工对比                │ │
│  └────────────────────┘    └────────────────────────────────────┘ │
│                              ↓                                      │
│  ┌──────────────────────────────────────────────────────────────┐ │
│  │  1.3 I2C vs SPI 对比表（7 维度）                                │ │
│  └──────────────────────────────────────────────────────────────┘ │
├─────────────────────────────────────────────────────────────────────┤
│                        Linux 内核子系统层                            │
│  ┌────────────────────┐    ┌────────────────────────────────────┐ │
│  │  1.4 I2C 子系统     │    │  1.5 SPI 子系统                     │ │
│  │  · i2c_adapter     │    │  · spi_controller                   │ │
│  │  · i2c_client      │    │  · spi_device                       │ │
│  │  · i2c_driver      │    │  · spi_driver                       │ │
│  │  · i2c_msg + algo  │    │  · spi_transfer + spi_message       │ │
│  │  · 设备树绑定       │    │  · 设备树绑定                       │ │
│  │  · /dev/i2c-X 接口 │    │  · spidev 用户态接口                │ │
│  └────────────────────┘    └────────────────────────────────────┘ │
└─────────────────────────────────────────────────────────────────────┘
```

---

## 1. I2C 协议基础

### 1.1 I2C 物理层

**I2C（Inter-Integrated Circuit）** 由 Philips（现 NXP）于 1982 年提出，是一种**同步、半双工、多主控**的串行总线协议。

#### 信号线

I2C 仅需 **2 根信号线**：

| 信号线 | 方向 | 功能 |
|--------|------|------|
| **SDA** | 双向 | Serial Data Line，数据线 |
| **SCL** | 双向 | Serial Clock Line，时钟线 |

#### 开漏输出 + 上拉电阻

I2C 的 SDA 和 SCL 均采用**开漏（Open-Drain / Open-Collector）输出**：

```
        VCC (3.3V / 1.8V)
          │
         ┌┴┐
         │ │  Rpull（典型 1kΩ~10kΩ，常用 4.7kΩ）
         └┬┘
          ├──────────── SDA / SCL（总线）
          │
    ┌─────┴─────┐
    │   Master  │   ← 开漏输出：只能拉低，不能拉高
    │  (GPIO)   │     拉高靠外部上拉电阻
    └─────┬─────┘
          │
    ┌─────┴─────┐
    │   Slave 1 │   ← 同样开漏输出
    └───────────┘
          │
    ┌─────┴─────┐
    │   Slave 2 │
    └───────────┘
```

**为什么用开漏 + 上拉？**

1. **线与（Wired-AND）特性**：多个设备同时驱动总线时，任意一个拉低即可将总线置低——这是**多主控仲裁**和**时钟同步**的物理基础
2. **电平兼容**：不同电压域设备（如 1.8V SoC 与 3.3V 外设）可通过统一上拉电压协调
3. **避免总线冲突**：推挽输出若两设备一高一低会形成短路电流

> **面试考点**：上拉电阻取值计算
> - 总线电容 Cb ≤ 400pF（Standard/Fast 模式）
> - 上升时间 tr = 0.8473 × R × Cb，I2C 标准规定 tr_max（如 Fast mode: 300ns）
> - R_max = tr_max / (0.8473 × Cb)
> - 同时 R 不能太大，否则高电平驱动能力不足；不能太小，否则低电平时功耗过大

#### 总线状态定义

| 状态 | SDA | SCL | 含义 |
|------|-----|-----|------|
| 空闲（Idle） | 高 | 高 | 无传输 |
| 传输中 | 变化 | 高 | 数据位传输 |
| 数据稳定 | 稳定 | 低 | 准备下一个位 |

---

### 1.2 I2C 时序：Start / Stop / ACK / NACK

#### 起始条件（Start Condition, S）

SCL 为高时，SDA **从高到低**跳变：

```
SCL:  ─────┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌────
            └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘
SDA:  ─────────┐                                          ┌───────────
               └──────────────────────────────────────────┘
               ↑
            Start: SCL=H, SDA 下降沿
```

#### 停止条件（Stop Condition, P）

SCL 为高时，SDA **从低到高**跳变：

```
SCL:  ─────┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌────
            └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘
SDA:  ──────┐                                          ┌──────────────
            └──────────────────────────────────────────┘
                                                     ↑
                                                  Stop: SCL=H, SDA 上升沿
```

#### 重复起始（Repeated Start, Sr）

在一次传输中不发送 Stop，直接发送新的 Start，用于**改变传输方向**（如先写寄存器地址，再读数据）：

```
Master:  S | Addr+W | ACK | RegAddr | ACK | Sr | Addr+R | ACK | Data | NACK | P
         ↑                                    ↑
      第一次Start                        重复Start，不换方向
```

#### ACK（Acknowledge）与 NACK

每传输 8-bit 数据后，第 9 个时钟为**应答位**：

```
SCL:  ─────┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐     ┌──┐  ┌───
            └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └────┘  └────┘
SDA:  D7──D6──D5──D4──D3──D2──D1──D0    ACK
                                          │
                                         ┌┴┐
                                         │ │ ← 接收方将 SDA 拉低
                                         └┬┘   表示 ACK
                                          │
                                         ┌─┐
                                         │ │ ← 接收方保持 SDA 高
                                         └─┘   表示 NACK
```

| 信号 | SDA 状态 | 发送方 | 含义 |
|------|----------|--------|------|
| **ACK** | 低 | 接收方 | 成功接收，继续传输 |
| **NACK** | 高 | 接收方 | 未接收/接收失败/结束传输 |

**NACK 的典型场景**：
1. Slave 不存在或地址不匹配（Master 读不到 ACK）
2. Slave 正忙，无法接收更多数据
3. Master 主动发送 NACK 告知 Slave"这是最后一字节"
4. Master 读取最后一字节后发送 NACK + Stop

#### 完整字节传输时序

```
Master 向 Slave 写一字节：

SCL:  H  L  H  L  H  L  H  L  H  L  H  L  H  L  H  L  H  L  H  L
SDA:     D7    D6    D5    D4    D3    D2    D1    D0   ACK
         │ 数据位（MSB 先发） │              │
         └──────────────────┘              │
                                           ↓
                                         Slave 拉低 SDA = ACK
```

**关键时序约束**（以 Fast mode 400KHz 为例）：

| 参数 | 符号 | 最小值 | 最大值 | 说明 |
|------|------|--------|--------|------|
| SCL 时钟频率 | fSCL | 0 | 400 kHz | 时钟周期 2.5μs |
| Start 保持时间 | tHD;STA | 0.6 μs | — | SCL 低之前 SDA 稳定 |
| SCL 低电平时间 | tLOW | 1.3 μs | — | 至少 1.3μs |
| SCL 高电平时间 | tHIGH | 0.6 μs | — | 至少 0.6μs |
| SDA 建立时间 | tSU;DAT | 100 ns | — | SCL 上升沿前 SDA 稳定 |
| SDA 保持时间 | tHD;DAT | 0 | 0.9 μs | SCL 下降沿后 SDA 保持 |
| 上升时间 | tR | — | 300 ns | 由上拉电阻和总线电容决定 |
| 下降时间 | tF | — | 300 ns | 由驱动能力决定 |

---

### 1.3 I2C 地址：7-bit vs 10-bit

#### 7-bit 地址

I2C 最常见的地址格式。**地址字节 = 7-bit 地址 + 1-bit 读写标志**：

```
Addr Byte:  [A6][A5][A4][A3][A2][A1][A0][R/W]
             └────── 7-bit 地址 ──────┘  │
                                          │
                                          0 = Write (Master → Slave)
                                          1 = Read  (Slave → Master)
```

- 7-bit 地址空间：0x00 ~ 0x7F（理论 128 个）
- 保留地址：0x00（通用调用）、0x01~0x07（CBUS / SMBus 等）
- 实际可用：约 112 个（0x08~0x77）
- **常见设备地址举例**：
  - EEPROM 24C02：0x50（A2A1A0 接地）
  - IMX219 Sensor：0x10
  - OV5647 Sensor：0x36
  - RTC DS3231：0x68

> **注意**：Linux 内核中 `i2c_client.addr` 存储的是**纯 7-bit 地址**（低 7 位），不包含 R/W 位。用户态 `i2c_msg.addr` 同理。

#### 10-bit 地址

为解决 7-bit 地址空间不足问题，I2C 规范定义了 10-bit 寻址：

```
第一字节:  [1][1][1][1][0][A9][A8][R/W]   ← 前 5bit 固定 0xF8，作为 10bit 模式标识
第二字节:  [A7][A6][A5][A4][A3][A2][A1][A0]  ← 剩余 8bit
```

- 10-bit 地址范围：0x000 ~ 0x3FF（1024 个）
- 所有 Slave 先匹配第一字节的 0xF8 前缀
- 只有支持 10-bit 的 Slave 继续接收第二字节
- 7-bit 设备不会响应 0xF8 前缀，因此**10-bit 与 7-bit 设备可共存**

**Linux 内核中的 10-bit 支持**：
```c
// include/uapi/linux/i2c.h
#define I2C_M_TEN		0x0010	/* use only if I2C_FUNC_10BIT_ADDR */

// struct i2c_msg
struct i2c_msg {
    __u16 addr;   // 若 flags 包含 I2C_M_TEN，addr 为 10-bit
    __u16 flags;  // I2C_M_TEN 表示使用 10-bit 地址
    ...
};
```

> **面试考点**：10-bit 地址的兼容性问题
> - 若总线上有**不支持 10-bit 的老旧 7-bit 设备**，Master 发送 10-bit 地址第一字节（0xF8）时，老旧设备会将其视为 7-bit 地址 0x78 + R/W=0，可能误响应
> - 实际工程中，**10-bit 地址使用较少**，通常通过 I2C Switch（如 PCA9548）扩展总线段解决地址冲突

---

### 1.4 I2C 速度等级

I2C 标准历经多次扩展，速度等级如下：

| 模式 | 名称 | 最大速率 | 应用场景 | 关键约束 |
|------|------|----------|----------|----------|
| **Standard Mode** | 标准模式 | 100 Kbps | 低速传感器、EEPROM | 最广泛兼容 |
| **Fast Mode** | 快速模式 | 400 Kbps | 主流 Camera Sensor、Touch | 主流速率 |
| **Fast Mode Plus** | 快速+ | 1 Mbps | 高速外设 | 需更强驱动能力 |
| **High Speed Mode** | 高速模式 | 3.4 Mbps | 显示接口、高速缓存 | 需电流源上拉 |
| **Ultra Fast Mode** | 超快速 | 5 Mbps | 特殊场景 | 非开漏，推挽输出 |

**Linux 内核中的速率定义**（`include/linux/i2c.h`）：

```c
/* I2C Frequency Modes */
#define I2C_MAX_STANDARD_MODE_FREQ	100000
#define I2C_MAX_FAST_MODE_FREQ		400000
#define I2C_MAX_FAST_MODE_PLUS_FREQ	1000000
#define I2C_MAX_TURBO_MODE_FREQ		1400000
#define I2C_MAX_HIGH_SPEED_MODE_FREQ	3400000
#define I2C_MAX_ULTRA_FAST_MODE_FREQ	5000000
```

**High Speed Mode (3.4Mbps) 的特殊机制**：

1. **Master Code**：以 0x08 开头的 8-bit 特殊码，告知所有 Slave"进入高速模式"
2. **电流源上拉**：高速模式下 SCL 上升沿由**电流源**驱动（替代电阻上拉），确保快速上升
3. **单向传输**：进入 HS 模式后，总线方向固定，直到 Stop 退出

**RK3588 平台实践**：
- RK3588 的 I2C 控制器支持 **Standard / Fast / Fast+** 模式
- 设备树中通过 `clock-frequency` 属性配置：
  ```dts
  &i2c1 {
      clock-frequency = <400000>;  /* Fast mode 400KHz */
  };
  ```

---

### 1.5 I2C 多主控：仲裁与时钟同步

#### 多主控场景

现代 SoC 系统中可能出现多个 I2C Master：
- **主 CPU**（Linux 内核驱动）管理常规外设
- **协处理器**（如 MCU、安全核心）管理低功耗传感器
- **Debug 工具**（I2C 分析仪）被动监听

#### 时钟同步（Clock Synchronization）

多主控共享 SCL，若两个 Master 同时启动，SCL 的"线与"特性实现**自然同步**：

```
Master A SCL:  ┐  ┌──┐  ┌────┐  ┌──┐  ┌──
               └──┘  └──┘      └──┘  └──┘
Master B SCL:  ┐  ┌────┐  ┌──┐  ┌──┐  ┌──
               └──┘      └──┘  └──┘  └──┘
               │                 │
Actual SCL:    ┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ← 线与结果：低电平取最长
               └──┘  └──┘  └──┘  └──┘  └──┘    高电平取最短
```

**原理**：
- 任一个 Master 将 SCL 拉低 → 总线 SCL = 低
- 所有 Master 都释放 SCL → 总线 SCL = 高（经上拉）
- **SCL 低电平周期 = 各 Master 低电平周期的最大值**
- **SCL 高电平周期 = 各 Master 高电平周期的最小值**
- 最终 SCL 频率 = 最慢 Master 决定（但通常由 Slave 的最大速率限制）

#### 仲裁机制（Arbitration）

SDA 同样为"线与"，多 Master 同时发送时，**发送高电平但检测到总线为低者输掉仲裁**：

```
Master A 想发:  1  0  1  1 ...
Master B 想发:  1  0  0  1 ...
                │  │  │
SDA 实际:       1  0  0  1 ...  ← 线与结果
                │  │  ↑
                │  │  Master A 发 1 但看到 0 → 仲裁失败！
                │  │  Master A 立即停止，转为监听
                │  │
                └──┘  前两位相同，仲裁继续
```

**仲裁规则**：
1. 仲裁在**每一位数据**上进行，非一次性判决
2. 发送 **SDA=1** 但检测到 **SDA=0** 的 Master **输掉仲裁**
3. 输掉仲裁的 Master **立即转为 Slave 模式**，停止驱动 SDA
4. **仲裁只在地址阶段进行**——数据传输阶段不允许冲突（一旦某 Master 赢得地址仲裁，其余 Master 已转为监听）
5. 若两个 Master 地址完全相同，仲裁继续延伸到数据位，直到一方输掉

> **面试考点**：
> - 为什么仲裁失败 Master 不能重试当前传输？
>   → I2C 协议没有重传机制，Master 必须从头开始（新的 Start + 地址）
> - 若仲裁到数据阶段仍未分出胜负（两 Master 发送完全相同内容）？
>   → 理论上可以"共存"，但实际工程中绝不允许这种设计（数据含义由 Master 上下文决定，即使比特相同语义也可能不同）

---

## 2. SPI 协议基础

### 2.1 SPI 物理层

**SPI（Serial Peripheral Interface）** 由 Motorola 提出，是一种**同步、全双工、单主控**的串行总线协议。

#### 信号线

| 信号线 | 方向（相对 Master） | 功能 |
|--------|---------------------|------|
| **MOSI** | 输出 | Master Output Slave Input，主机发/从机收 |
| **MISO** | 输入 | Master Input Slave Output，主机收/从机发 |
| **SCLK** | 输出 | Serial Clock，时钟由 Master 产生 |
| **CS** (或 SS) | 输出 | Chip Select，低电平有效，选中从机 |

```
    Master                          Slave
  ┌─────────┐                   ┌─────────┐
  │         │─── MOSI ─────────▶│         │
  │   CPU   │◀── MISO ──────────│  Sensor │
  │         │─── SCLK ─────────▶│ / Flash │
  │         │─── CS ───────────▶│         │
  └─────────┘                   └─────────┘
```

**特点**：
- **推挽输出**（非开漏）：驱动能力强，速度快，但不支持多主控
- **独立 CS 每从机**：n 个从机需要 n 条 CS 线 + 共用 MOSI/MISO/SCLK
- **无应答机制**：SPI 没有 ACK/NACK，Master 发出去的数据"默认"Slave 已收，可靠性靠上层协议保证

#### 菊花链（Daisy Chain）模式

某些设备支持菊花链，多个设备串联共用一条 CS：

```
Master
  │
  ├── SCLK ────┬────────┬────────┐
  ├── MOSI ───▶│Slave 1 │──▶│Slave 2 │──▶ ...
  │            │        │        │
  └── CS ──────┴────────┴────────┘
```

- 数据在设备间移位传递
- 所有设备同时被 CS 选中
- 常用于 LED 驱动器（如 WS2812B 的时序类似思想）、多 ADC 级联

---

### 2.2 SPI 工作模式：CPOL / CPHA

SPI 的核心时序由 **CPOL（Clock Polarity，时钟极性）** 和 **CPHA（Clock Phase，时钟相位）** 两比特定义，共 **4 种模式**。

#### CPOL：时钟空闲状态

| CPOL | SCLK 空闲时 |
|------|-------------|
| 0 | SCLK = 低电平 |
| 1 | SCLK = 高电平 |

#### CPHA：数据采样边沿

| CPHA | 数据采样时刻 |
|------|--------------|
| 0 | 第 1 个时钟边沿采样 |
| 1 | 第 2 个时钟边沿采样 |

#### 四种模式详解

**Mode 0：CPOL=0, CPHA=0**

```
        SCLK:  ───┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌───
                 └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘
        MOSI:     ═╪════╪════╪════╪════╪════╪════╪════╪════╪
                    D7    D6    D5    D4    D3    D2    D1    D0
                 ↑  ↑
              Setup│Sample
                 │
              第 1 个上升沿采样（同时是数据变化后的第 1 个边沿）
              
        时序: CS 拉低 → 数据在 SCLK 上升沿前准备好 → 上升沿采样 → 下降沿变化
```

**Mode 1：CPOL=0, CPHA=1**

```
        SCLK:  ───┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌───
                 └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘
        MOSI:     ═╪════╪════╪════╪════╪════╪════╪════╪════╪
                    D7    D6    D5    D4    D3    D2    D1    D0
                    ↑     ↑
                 Setup  Sample
                    │
              第 1 个上升沿变化数据，第 1 个下降沿采样
              
        时序: CS 拉低 → SCLK 上升沿变化数据 → 下降沿采样
```

**Mode 2：CPOL=1, CPHA=0**

```
        SCLK:  ─┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌─
               └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘     
        MOSI:    ═╪════╪════╪════╪════╪════╪════╪════╪════╪
                   D7    D6    D5    D4    D3    D2    D1    D0
                ↑  ↑
             Setup│Sample
                │
             第 1 个下降沿采样（SCLK 从高开始，下降沿为第 1 个有效边沿）
```

**Mode 3：CPOL=1, CPHA=1**

```
        SCLK:  ─┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌─
               └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘
        MOSI:    ═╪════╪════╪════╪════╪════╪════╪════╪════╪
                   D7    D6    D5    D4    D3    D2    D1    D0
                   ↑     ↑
                Setup  Sample
                   │
             下降沿变化数据，上升沿采样
```

#### 四种模式速查表

| 模式 | CPOL | CPHA | 空闲时钟 | 采样边沿 | 常见应用 |
|------|------|------|----------|----------|----------|
| **Mode 0** | 0 | 0 | 低 | 上升沿 | 最常用！W25Q Flash、大多数 Sensor |
| **Mode 1** | 0 | 1 | 低 | 下降沿 | 某些 DAC、特定 Sensor |
| **Mode 2** | 1 | 0 | 高 | 下降沿 | 较少见 |
| **Mode 3** | 1 | 1 | 高 | 上升沿 | 某些 ADC、SD 卡 |

> **面试考点**：
> - 为什么 SPI 有 4 种模式？→ 不同 Slave 芯片的数据建立/保持时间要求不同，Master 需适配
> - 如何确定设备用哪种模式？→ **查 datasheet 的 Timing Diagram**，标注了采样边沿和时钟极性
> - Linux 内核中 SPI mode 定义：
>   ```c
>   #define SPI_CPHA		0x01		/* clock phase */
>   #define SPI_CPOL		0x02		/* clock polarity */
>   #define SPI_CS_HIGH		0x04		/* chipselect active high? */
>   #define SPI_LSB_FIRST		0x08		/* per-word bits-on-wire */
>   #define SPI_3WIRE		0x10		/* SI/SO signals shared */
>   ```

---

### 2.3 SPI 时序：CS → 数据传输 → CS 释放

#### 单次传输时序

```
CS:    ───┐                                          ┌─────────
           └──────────────────────────────────────────┘
           ↑                                          ↑
        CS 拉低（激活 Slave）                      CS 拉高（释放 Slave）

SCLK:      ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐  ┌──┐
           └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘  └──┘

MOSI:  ────╪════╪════╪════╪════╪════╪════╪════╪══════
             D7    D6    D5    D4    D3    D2    D1    D0

MISO:  ────╪════╪════╪════╪════╪════╪════╪════╪══════
             D7    D6    D5    D4    D3    D2    D1    D0
           
           ↑                                          ↑
        tCSS (CS Setup)                           tCSH (CS Hold)
        CS 拉低到第 1 个 SCLK                       最后 1 个 SCLK 到 CS 拉高
        
        ├──────────────────────────────────────────────┤
                     整个传输周期（8 个时钟周期）
```

#### 关键时序参数

| 参数 | 含义 | 典型约束 |
|------|------|----------|
| **tCSS** (CS Setup Time) | CS 拉低到 SCLK 第 1 个边沿 | ≥ 10ns |
| **tCSH** (CS Hold Time) | SCLK 最后 1 个边沿到 CS 拉高 | ≥ 10ns |
| **tCSW** (CS Inactive Time) | 两次传输间 CS 保持高电平的最短时间 | ≥ 20ns |
| **fSCLK** | SCLK 最大频率 | 设备相关，Flash 可达 133MHz+ |

> **Linux 内核 CS 时序配置**：
> ```c
> // struct spi_device
> struct spi_delay cs_setup;    // CS 拉低到第 1 个 SCLK 的延迟
> struct spi_delay cs_hold;     // 最后 SCLK 到 CS 拉高的延迟
> struct spi_delay cs_inactive; // CS 拉高到下次拉高的最小间隔
> struct spi_delay word_delay;  // 字与字之间的延迟
> ```
> 通过 `spi_set_cs_timing()` 设置，底层 controller 驱动在 `set_cs_timing()` 回调中实现。

---

### 2.4 SPI 速度特性

SPI **无理论速率上限**，受限于：

1. **硬件物理层**：PCB 走线长度、阻抗匹配、信号完整性
2. **Master 控制器**：SoC SPI 控制器的最大 SCLK 频率
3. **Slave 芯片**： datasheet 规定的最大 fSCLK
4. **环境因素**：线缆长度、连接器质量、EMI 干扰

**典型速率参考**：

| 应用场景 | 典型速率 | 说明 |
|----------|----------|------|
| 低速 Sensor | 1~10 MHz | 温度传感器、简单 ADC |
| 中速 Flash | 50~104 MHz | SPI NOR Flash 读取 |
| 高速 Flash | 133~200 MHz | QSPI / Octal SPI，DDR 模式 |
| 极高速接口 | 200+ MHz | 需要 DQS 选通信号、特殊 PHY |

**RK3588 SPI 控制器能力**：
- 支持标准 SPI、QSPI（4 线）、Octal SPI（8 线）
- 最高 SCLK 频率与 APB 总线时钟相关，通常可达 **100MHz+**
- 支持 DMA 传输，适合大数据量（如 SPI Flash 烧录、SPI 屏刷新）

---

### 2.5 SPI 全双工 vs I2C 半双工

这是 SPI 与 I2C **最核心的差异**之一。

#### SPI 全双工

```
Master 发送（MOSI）:  TX0  TX1  TX2  TX3  ...
                      │    │    │    │
SCLK:                 ┌─┐  ┌─┐  ┌─┐  ┌─┐
                      └─┘  └─┘  └─┘  └─┘
                      │    │    │    │
Master 接收（MISO）:  RX0  RX1  RX2  RX3  ...
```

- **同一时刻**：MOSI 发送 TXn，MISO 接收 RXn
- 8 个时钟周期内，Master **同时完成 1 字节发送 + 1 字节接收**
- **没有" wasted" 时钟**：每个时钟都在双向传输数据

#### I2C 半双工

```
Master → Slave（写）:  [Start][Addr+W][ACK][Data0][ACK][Data1][ACK]...[Stop]
                                          ↑
                                          同一时刻只能单向传输

Master ← Slave（读）:  [Start][Addr+R][ACK][Data0][ACK][Data1][NACK][Stop]
                                          ↑
                                          读操作必须先发送地址，再切换方向
```

- 同一时刻：SDA 上**只能是 Master 发或 Slave 发**，不能同时
- 读操作需**两次传输**：先写寄存器地址（或命令），再重复 Start 切换方向读取
- **有 overhead**：地址字节、ACK 位、Start/Stop 条件占用总线时间

#### 效率对比（传输 N 字节数据）

| 协议 | 实际数据字节 | 额外开销字节 | 总线利用率 |
|------|-------------|-------------|-----------|
| **SPI 写** | N | 0（仅 CS 切换） | ~100% |
| **SPI 读** | N | 0 | ~100% |
| **I2C 写** | N | 1（地址）+ N（ACK） | ~N/(2N+1) ≈ 50% |
| **I2C 读** | N | 2（Addr+W + RegAddr）+ 1（Addr+R）+ N（ACK） | ~N/(3N+4) ≈ 33% |

> **结论**：SPI 在**吞吐率**上碾压 I2C，但 I2C 在**引脚数**和**总线拓扑**上更灵活。

---

## 3. I2C vs SPI 全面对比

### 3.1 七维度对比表

| 维度 | I2C | SPI |
|------|-----|-----|
| **引脚数** | 2（SDA + SCL），与从机数量无关 | 4 + n（MOSI + MISO + SCLK + CS×n），每增加一个从机需额外 CS |
| **最大速度** | 最高 3.4 Mbps（HS mode），常用 400Kbps | 无理论上限，常用 10~100 MHz，QSPI/Octal 可达 200MHz+ |
| **寻址方式** | 7-bit / 10-bit 地址，总线广播 | 无地址，CS 片选直接选中 |
| **双工模式** | **半双工**，同一时刻只能单向 | **全双工**，同时收发 |
| **多主控** | **支持**，硬件仲裁 + 时钟同步 | **不支持**，单主控架构（无仲裁机制） |
| **传输距离** | 较长（cm ~ m 级），取决于总线电容 | 较短（板级），高速时须考虑走线阻抗 |
| **协议复杂度** | 高（ACK/NACK、Start/Stop、仲裁、地址） | 低（CS + SCLK + 移位，无应答） |
| **错误检测** | ACK 机制 + SMBus PEC 校验 | 无硬件校验，靠上层 CRC/Checksum |
| **热插拔** | 不支持（总线协议不允许） | 理论上不支持，但 CS 独立控制可间接实现 |
| **功耗** | 开漏上拉有静态功耗 | 推挽输出动态功耗，静态极低 |

### 3.2 选型决策树

```
                    选择 I2C 还是 SPI？
                          │
              ┌───────────┴───────────┐
              │                       │
         引脚受限？                 速度优先？
              │                       │
         ┌────┴────┐            ┌────┴────┐
         是        否            是        否
         │         │            │         │
         ▼         ▼            ▼         ▼
      选 I2C   继续判断      选 SPI    继续判断
                    │                    │
              ┌─────┴─────┐          ┌─────┴─────┐
              │           │          │           │
         多主控？     远距离？    大数据量？   简单协议？
              │           │          │           │
         ┌────┴────┐   ┌─┴─┐     ┌──┴──┐     ┌──┴──┐
         是        否   是   否     是     否     是     否
         │         │   │    │     │      │     │      │
         ▼         ▼   ▼    ▼     ▼      ▼     ▼      ▼
      选 I2C   选 SPI 选I2C 选SPI 选SPI 选I2C 选SPI 选I2C
```

### 3.3 嵌入式 Linux 中的典型组合

现代嵌入式系统（如 RK3588 平台）通常**同时使用 I2C 和 SPI**，各司其职：

```
RK3588 SoC
    │
    ├── I2C1 ──── Camera Sensor (IMX219)  ← 控制通道：配置曝光、分辨率
    │              └── I2C 地址 0x10
    │
    ├── I2C2 ──── Touch Controller (GT911) ← 触摸坐标读取
    │              └── I2C 地址 0x5D / 0x14
    │
    ├── I2C3 ──── RTC (DS3231)             ← 时间保持
    │              └── I2C 地址 0x68
    │
    ├── I2C5 ──── PMIC (RK806)             ← 电源管理
    │              └── I2C 地址 0x42
    │
    ├── SPI0 ──── SPI NOR Flash (W25Q128)  ← 固件存储，高速读取
    │              └── Mode 0, 80MHz
    │
    ├── SPI1 ──── SPI LCD / DSI Bridge     ← 屏刷新，大数据量
    │              └── Mode 3, 50MHz
    │
    └── SPI2 ──── FPGA / 高速 ADC          ← 高速数据采集
                   └── Mode 0, 100MHz
```

**设计原则**：
- **I2C**：控制类外设（Sensor config、Touch、RTC、PMIC、EEPROM）——"慢但省引脚"
- **SPI**：数据类外设（Flash、LCD、ADC、FPGA）——"快但费引脚"
- Camera 数据通路：控制走 I2C，图像数据走 MIPI CSI-2（高速差分，与 I2C/SPI 不在一个量级）

---

## 4. Linux I2C 子系统架构

### 4.1 I2C 子系统核心对象

Linux I2C 子系统采用**总线-设备-驱动**模型，核心结构体定义在 `include/linux/i2c.h`：

```
┌─────────────────────────────────────────────────────────────────┐
│                     Userspace                                    │
│  ┌──────────────┐  ┌────────────────┐  ┌──────────────────────┐  │
│  │ /dev/i2c-0   │  │ i2c-tools      │  │ libi2c / smbus       │  │
│  │ i2cdev       │  │ (i2cdetect     │  │ (python-smbus,       │  │
│  │ (read/write) │  │  i2cget/set/dump│  │  i2c_rdwr_ioctl)     │  │
│  └──────┬───────┘  └───────┬────────┘  └──────────┬───────────┘  │
├─────────┼──────────────────┼──────────────────────┼──────────────┤
│         │                  │                      │              │
│  ┌──────▼──────┐     ┌─────▼─────┐          ┌─────▼─────┐       │
│  │  i2c-dev.c  │     │ i2c-core.c│          │ i2c-core.c│       │
│  │ 字符设备层   │     │  bus 层   │          │ SMBus 模拟 │       │
│  │ (i2cdev)    │     │ (match    │          │ (smbus_xfer│       │
│  └──────┬──────┘     │  probe)   │          │ 模拟 I2C)  │       │
│         │            └─────┬─────┘          └───────────┘       │
├─────────┼──────────────────┼───────────────────────────────────┤
│         │    Kernel Space   │                                   │
│  ┌──────▼──────────────────▼──────┐                             │
│  │        i2c_adapter              │  ← 代表一条物理 I2C 总线      │
│  │  (struct i2c_adapter)           │     绑定到 SoC 控制器驱动      │
│  │  ├── algo: i2c_algorithm       │     提供 xfer() 实现         │
│  │  └── nr: 总线编号 (i2c-0, i2c-1)│                              │
│  └──────┬─────────────────────────┘                              │
│         │                                                        │
│  ┌──────▼──────┐  ┌────────────┐  ┌─────────────────────────┐   │
│  │ i2c_client  │  │ i2c_client │  │ i2c_client              │   │
│  │ (Slave 1)   │  │ (Slave 2)  │  │ (Slave 3)               │   │
│  │ 0x10        │  │ 0x36       │  │ 0x50                    │   │
│  │ IMX219      │  │ OV5647     │  │ EEPROM                  │   │
│  └──────┬──────┘  └─────┬──────┘  └────────┬────────────────┘   │
│         │               │                    │                    │
│  ┌──────▼──────┐  ┌─────▼─────┐     ┌──────▼────────┐          │
│  │ i2c_driver  │  │ i2c_driver│     │ i2c_driver    │          │
│  │ (imx219.c)  │  │ (ov5647.c)│     │ (at24.c)      │          │
│  │ probe()     │  │ probe()   │     │ probe()       │          │
│  └─────────────┘  └───────────┘     └───────────────┘          │
├─────────────────────────────────────────────────────────────────┤
│  SoC 控制器驱动 (rk3x-i2c.c / i2c-rockchip.c)                  │
│  ├── 寄存器配置：时钟分频、中断/DMA                             │
│  ├── xfer(): 将 i2c_msg 序列转为寄存器操作                     │
│  └── 设备树绑定：compatible = "rockchip,rk3588-i2c"              │
└─────────────────────────────────────────────────────────────────┘
```

#### struct i2c_adapter —— 代表一条 I2C 总线

```c
// include/linux/i2c.h
/**
 * struct i2c_adapter - represent I2C adapter (bus controller)
 */
struct i2c_adapter {
	struct module *owner;
	unsigned int class;		  /* classes to allow probing for */
	const struct i2c_algorithm *algo; /* the algorithm to access the bus */
	void *algo_data;

	/* data fields that are valid for all devices	*/
	const struct i2c_lock_operations *lock_ops;
	struct rt_mutex bus_lock;
	struct rt_mutex mux_lock;

	int timeout;			/* in jiffies */
	int retries;
	struct device dev;		/* the adapter device */
	unsigned long locked_flags;

	int nr;				/* bus number, e.g. 0 for /dev/i2c-0 */
	char name[48];
	struct completion dev_released;

	struct mutex userspace_clients_lock;
	struct list_head userspace_clients;

	struct i2c_bus_recovery_info *bus_recovery_info;
	const struct i2c_adapter_quirks *quirks;

	struct irq_domain *host_notify_domain;
	struct regulator *bus_regulator;

	struct dentry *debugfs;

	/* 7bit address space */
	DECLARE_BITMAP(addrs_in_instantiation, 1 << 7);
};
```

**关键字段解析**：

| 字段 | 作用 |
|------|------|
| `algo` | 指向 `i2c_algorithm`，包含实际的总线访问函数 `master_xfer()` |
| `nr` | 总线编号，对应 `/dev/i2c-N` |
| `bus_lock` / `mux_lock` | 总线互斥锁，防止并发传输冲突 |
| `timeout` | 传输超时（jiffies），默认通常 1 秒 |
| `retries` | 传输失败重试次数 |
| `quirks` | 控制器特殊限制（如最大 msg 数、不支持 10-bit 地址等） |

#### struct i2c_algorithm —— 总线访问算法

```c
// include/linux/i2c.h
struct i2c_algorithm {
	union {
		int (*xfer)(struct i2c_adapter *adap, struct i2c_msg *msgs,
			    int num);
		int (*master_xfer)(struct i2c_adapter *adap, struct i2c_msg *msgs,
				   int num);
	};
	union {
		int (*xfer_atomic)(struct i2c_adapter *adap,
				   struct i2c_msg *msgs, int num);
		int (*master_xfer_atomic)(struct i2c_adapter *adap,
					   struct i2c_msg *msgs, int num);
	};
	int (*smbus_xfer)(...);
	int (*smbus_xfer_atomic)(...);
	u32 (*functionality)(struct i2c_adapter *adap);
#if IS_ENABLED(CONFIG_I2C_SLAVE)
	int (*reg_slave)(struct i2c_client *client);
	int (*unreg_slave)(struct i2c_client *client);
#endif
};
```

**关键回调**：

| 回调 | 用途 |
|------|------|
| `master_xfer()` | **核心**：执行一次 I2C 传输（一个或多个 `i2c_msg`） |
| `master_xfer_atomic()` | 原子版本，不可睡眠（用于 IRQ 上下文） |
| `smbus_xfer()` | 执行 SMBus 协议传输（若硬件支持则直接走，否则 i2c-core 模拟） |
| `functionality()` | 返回控制器支持的能力掩码（如是否支持 10-bit、DMA 等） |

#### struct i2c_msg —— 单次传输消息

```c
// include/uapi/linux/i2c.h
struct i2c_msg {
	__u16 addr;		/* slave address */
	__u16 flags;
#define I2C_M_RD		0x0001	/* guaranteed to be 0x0001! */
#define I2C_M_TEN		0x0010	/* use only if I2C_FUNC_10BIT_ADDR */
#define I2C_M_DMA_SAFE		0x0200	/* use only in kernel space */
#define I2C_M_RECV_LEN		0x0400	/* use only if I2C_FUNC_SMBUS_READ_BLOCK_DATA */
#define I2C_M_NO_RD_ACK		0x0800	/* use only if I2C_FUNC_PROTOCOL_MANGLING */
#define I2C_M_IGNORE_NAK	0x1000	/* use only if I2C_FUNC_PROTOCOL_MANGLING */
#define I2C_M_REV_DIR_ADDR	0x2000	/* use only if I2C_FUNC_PROTOCOL_MANGLING */
#define I2C_M_NOSTART		0x4000	/* use only if I2C_FUNC_NOSTART */
#define I2C_M_STOP		0x8000	/* use only if I2C_FUNC_PROTOCOL_MANGLING */
	__u16 len;		/* msg length */
	__u8 *buf;		/* pointer to msg data */
};
```

**flags 详解**：

| Flag | 含义 |
|------|------|
| `I2C_M_RD` | 读操作（默认写） |
| `I2C_M_TEN` | 使用 10-bit 地址 |
| `I2C_M_DMA_SAFE` | buffer 是 DMA-safe 的 |
| `I2C_M_NO_RD_ACK` | 读操作不发送 ACK（最后一个字节的标准行为） |
| `I2C_M_IGNORE_NAK` | 忽略 NACK 继续传输 |
| `I2C_M_NOSTART` | 当前 msg 前不发送 Start（用于拼接多 msg） |

#### struct i2c_client —— 代表一个 Slave 设备

```c
// include/linux/i2c.h
struct i2c_client {
	unsigned short flags;
	unsigned short addr;		/* chip address - NOTE: 7bit */
					/* addresses are stored in the	*/
					/* _LOWER_ 7 bits		*/
	char name[I2C_NAME_SIZE];
	struct i2c_adapter *adapter;	/* the adapter we sit on */
	struct device dev;		/* the device structure */
	int init_irq;
	int irq;
	struct list_head detected;
#if IS_ENABLED(CONFIG_I2C_SLAVE)
	i2c_slave_cb_t slave_cb;	/* callback for slave mode */
#endif
	void *devres_group_id;
	struct dentry *debugfs;
};
```

**关键字段**：

| 字段 | 作用 |
|------|------|
| `addr` | **7-bit 地址**（纯地址，不含 R/W 位） |
| `adapter` | 指向所属总线的 `i2c_adapter` |
| `dev` | 内嵌 `struct device`，用于驱动模型匹配 |
| `irq` | 设备中断号（若设备支持中断，如 SMBus Alert） |

#### struct i2c_driver —— 设备驱动

```c
// include/linux/i2c.h
struct i2c_driver {
	unsigned int class;

	/* Standard driver model interfaces */
	int (*probe)(struct i2c_client *client);
	void (*remove)(struct i2c_client *client);
	void (*shutdown)(struct i2c_client *client);

	void (*alert)(struct i2c_client *client, enum i2c_alert_protocol protocol,
		      unsigned int data);
	int (*command)(struct i2c_client *client, unsigned int cmd, void *arg);

	struct device_driver driver;
	const struct i2c_device_id *id_table;

	/* Device detection callback */
	int (*detect)(struct i2c_client *client, struct i2c_board_info *info);
	const unsigned short *address_list;
	struct list_head clients;
	u32 flags;
};
```

---

### 4.2 I2C 核心调用链

**驱动注册与匹配流程**：

```
设备树解析
    │
    ▼
i2c-core.c: of_i2c_register_devices()
    → 遍历 "i2c" 子节点
    → 为每个节点创建 i2c_board_info
    → i2c_new_client_device()  
    │
    ▼
i2c-core.c: i2c_register_driver()
    → driver_register()  // 注册到 driver model
    → bus_for_each_dev() // 遍历总线上已有设备
    │
    ▼
i2c-core.c: i2c_device_probe()
    → i2c_match_id() / i2c_of_match_device() // 匹配 id_table / compatible
    → 匹配成功 → i2c_driver.probe(client)
         │
         ▼
    Sensor 驱动 (imx219.c)
    → imx219_probe()
      → v4l2_i2c_subdev_init()  // 与 V4L2 子系统桥接
      → 初始化寄存器表、media entity
```

**数据传输调用链**：

```
用户态 /dev/i2c-0 写操作
    │
    ▼
i2c-dev.c: i2cdev_ioctl()
    → I2C_RDWR: i2cdev_ioctl_rdwr()
    │
    ▼
i2c-core.c: i2c_transfer()
    → __i2c_transfer(adap, msgs, num)
    │
    ▼
adapter->algo->master_xfer(adap, msgs, num)
    │
    ▼
SoC 控制器驱动 (rk3x-i2c.c)
    → rk3x_i2c_xfer()
      → 配置寄存器：地址、数据长度、方向
      → 启动传输：写入 START bit
      → 等待中断 / 轮询状态
      → 读取 / 写入 FIFO
      → 检测 STOP 条件
      → 返回实际传输字节数
```

---

### 4.3 设备树绑定

RK3588 I2C 控制器设备树节点示例：

```dts
// arch/arm64/boot/dts/rockchip/rk3588s.dtsi
i2c1: i2c@fd880000 {
    compatible = "rockchip,rk3588-i2c", "rockchip,rk3399-i2c";
    reg = <0x0 0xfd880000 0x0 0x1000>;
    interrupts = <GIC_SPI 321 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru CLK_I2C1>, <&cru PCLK_I2C1>;
    clock-names = "i2c", "pclk";
    pinctrl-0 = <&i2c1m0_xfer>;
    pinctrl-names = "default";
    #address-cells = <1>;
    #size-cells = <0>;
    status = "disabled";
};

// 板级 DTS 使能并挂载设备
&i2c1 {
    status = "okay";
    clock-frequency = <400000>;  /* Fast mode */
    pinctrl-0 = <&i2c1m0_xfer>;

    imx219: camera@10 {
        compatible = "sony,imx219";
        reg = <0x10>;            /* 7-bit I2C 地址 */
        clocks = <&cru CLK_CAM0>;
        clock-names = "xclk";
        reset-gpios = <&gpio3 RK_PA0 GPIO_ACTIVE_LOW>;
        /* ... */
    };
};
```

**关键属性**：

| 属性 | 含义 |
|------|------|
| `compatible` | 控制器驱动匹配字符串，优先精确匹配 `"rockchip,rk3588-i2c"` |
| `reg` | 寄存器基地址和长度 |
| `clock-frequency` | 目标 I2C 速率 |
| `pinctrl` | SDA/SCL 引脚配置（复用功能 + 电气特性） |
| `reg = <0x10>` | 子设备 I2C 地址（7-bit） |

---

### 4.4 用户态接口：i2cdev

Linux 通过 `i2c-dev` 驱动将 I2C 总线暴露为字符设备 `/dev/i2c-N`。

**内核配置**：
```
Device Drivers → I2C support → I2C device interface (CONFIG_I2C_CHARDEV)
```

**核心 ioctl 命令**：

| ioctl | 功能 |
|-------|------|
| `I2C_SLAVE` (0x0703) | 设置目标 Slave 地址 |
| `I2C_SLAVE_FORCE` | 强制设置地址（忽略 busy 检查） |
| `I2C_RDWR` (0x0707) | 执行 `i2c_msg` 数组的读写组合 |
| `I2C_SMBUS` (0x0720) | 执行 SMBus 协议操作 |

**用户态代码示例**：

```c
#include <linux/i2c-dev.h>
#include <sys/ioctl.h>

int fd = open("/dev/i2c-1", O_RDWR);
ioctl(fd, I2C_SLAVE, 0x10);  // 设置 IMX219 地址

// 写寄存器
uint8_t buf[3] = {0x01, 0x02, 0x03};  // reg_hi, reg_lo, value
write(fd, buf, 3);

// 读寄存器（先写地址，再读数据）
struct i2c_msg msgs[2];
struct i2c_rdwr_ioctl_data rdwr;

uint8_t reg[2] = {0x01, 0x02};  // 16-bit 寄存器地址
uint8_t val;

msgs[0].addr  = 0x10;
msgs[0].flags = 0;           // 写
msgs[0].len   = 2;
msgs[0].buf   = reg;

msgs[1].addr  = 0x10;
msgs[1].flags = I2C_M_RD;    // 读
msgs[1].len   = 1;
msgs[1].buf   = &val;

rdwr.msgs  = msgs;
rdwr.nmsgs = 2;
ioctl(fd, I2C_RDWR, &rdwr);
```

---

## 5. Linux SPI 子系统架构

### 5.1 SPI 子系统核心对象

Linux SPI 子系统同样采用总线-设备-驱动模型，核心结构体定义在 `include/linux/spi/spi.h`：

```
┌─────────────────────────────────────────────────────────────────────┐
│                         Userspace                                    │
│  ┌──────────────┐  ┌────────────────┐  ┌──────────────────────────┐ │
│  │ /dev/spidev0 │  │ spi-tools      │  │ libgpiod + spidev        │ │
│  │ (read/write/ │  │ (spidev_test   │  │ (ioctl SPI_IOC_MESSAGE)  │ │
│  │  ioctl)      │  │  回环测试)      │  │                          │ │
│  └──────┬───────┘  └───────┬────────┘  └──────────┬───────────────┘ │
├─────────┼──────────────────┼──────────────────────┼───────────────┤
│         │                  │                      │               │
│  ┌──────▼──────┐     ┌─────▼─────┐         ┌─────▼─────┐       │
│  │ spidev.c    │     │ spi.c     │         │ spi.c     │       │
│  │ 字符设备层   │     │ bus 层     │         │ 核心 API  │       │
│  │ (spidev     │     │ (match    │         │ (spi_sync │       │
│  │  driver)    │     │  probe)   │         │  spi_async│       │
│  └──────┬──────┘     └─────┬─────┘         └─────┬─────┘       │
│         │                  │                     │             │
├─────────┼──────────────────┼─────────────────────┼─────────────┤
│         │   Kernel Space   │                     │             │
│  ┌──────▼──────────────────▼────────────────────▼─────┐      │
│  │           spi_controller                             │      │
│  │  (struct spi_controller, 旧称 spi_master)            │      │
│  │  ├── bus_num: 控制器编号                              │      │
│  │  ├── num_chipselect: CS 数量                          │      │
│  │  ├── setup(): 配置设备模式/时钟                       │      │
│  │  ├── transfer(): 提交 spi_message                     │      │
│  │  └── transfer_one / prepare_message: 新版 queued API  │      │
│  └──────┬──────────────────────────────────────────────┘      │
│         │                                                      │
│  ┌──────▼──────┐  ┌────────────┐  ┌────────────────────────┐ │
│  │ spi_device  │  │ spi_device │  │ spi_device             │ │
│  │ (Slave 1)   │  │ (Slave 2)  │  │ (Slave 3)              │ │
│  │ CS=0        │  │ CS=1       │  │ CS=2                   │ │
│  │ W25Q Flash  │  │ SPI LCD    │  │ SPI ADC                │ │
│  │ mode=0      │  │ mode=3     │  │ mode=0                 │ │
│  └──────┬──────┘  └─────┬──────┘  └────────┬───────────────┘ │
│         │               │                    │                 │
│  ┌──────▼──────┐  ┌─────▼─────┐     ┌──────▼────────┐       │
│  │ spi_driver  │  │ spi_driver│     │ spi_driver    │       │
│  │ (m25p80.c)  │  │ (fb_xxx.c)│     │ (adc_xxx.c)   │       │
│  │ probe()     │  │ probe()   │     │ probe()       │       │
│  └─────────────┘  └───────────┘     └───────────────┘       │
├───────────────────────────────────────────────────────────────┤
│  SoC 控制器驱动 (spi-rockchip.c / spi-pl022.c 等)            │
│  ├── 寄存器配置：时钟分频、CPOL/CPHA、CS 极性、FIFO/DMA        │
│  ├── transfer_one_message(): 将 spi_transfer 转为寄存器操作  │
│  └── 设备树绑定：compatible = "rockchip,rk3588-spi"            │
└───────────────────────────────────────────────────────────────┘
```

#### struct spi_controller —— 代表 SPI 控制器（旧称 spi_master）

```c
// include/linux/spi/spi.h
struct spi_controller {
	struct device	dev;
	struct list_head list;

	s16		bus_num;          /* controller 编号，如 0 → /dev/spidev0.x */
	u16		num_chipselect;   /* 支持的 CS 数量 */
	u16		num_data_lanes;   /* 数据 lane 数（QSPI/Octal SPI） */
	u16		dma_alignment;

	u32		mode_bits;        /* 本控制器支持的 mode 位 */
	u32		buswidth_override_bits;
	u32		bits_per_word_mask; /* 支持的 bits_per_word */

	u32		min_speed_hz;
	u32		max_speed_hz;     /* 控制器最大速率 */

	u16		flags;
#define SPI_CONTROLLER_HALF_DUPLEX	BIT(0)
#define SPI_CONTROLLER_NO_RX		BIT(1)
#define SPI_CONTROLLER_NO_TX		BIT(2)
#define SPI_CONTROLLER_MUST_RX		BIT(3)
#define SPI_CONTROLLER_MUST_TX		BIT(4)
#define SPI_CONTROLLER_GPIO_SS		BIT(5)
#define SPI_CONTROLLER_SUSPENDED	BIT(6)
#define SPI_CONTROLLER_MULTI_CS		BIT(7)

	bool		queued;           /* 使用新版 queued API */
	struct kthread_worker	*kworker;
	struct task_struct	*kthread_task;

	int		(*setup)(struct spi_device *spi);
	int		(*set_cs_timing)(struct spi_device *spi);
	int		(*transfer)(struct spi_device *spi, struct spi_message *mesg);
	void		(*cleanup)(struct spi_device *spi);
	bool		(*can_dma)(struct spi_controller *ctlr,
				   struct spi_device *spi,
				   struct spi_transfer *xfer);

	/* Queued API（推荐） */
	int		(*prepare_message)(struct spi_controller *ctlr,
					   struct spi_message *message);
	int		(*unprepare_message)(struct spi_controller *ctlr,
					     struct spi_message *message);
	int		(*prepare_transfer_hardware)(...);
	int		(*transfer_one_message)(...);
	int		(*transfer_one)(...);
	void		(*set_cs)(struct spi_device *spi, bool enable);

	/* Statistics */
	struct spi_statistics __percpu *pcpu_statistics;
};
```

**关键字段解析**：

| 字段 | 作用 |
|------|------|
| `bus_num` | 控制器编号，对应用户态 `/dev/spidevB.C` 中的 B |
| `num_chipselect` | 硬件 CS 线数量 |
| `mode_bits` | 控制器支持的 SPI mode 掩码 |
| `max_speed_hz` | 控制器硬件最大 SCLK 频率 |
| `flags` | 控制器能力/限制标志 |
| `queued` | 是否使用内核提供的 message queue 机制 |

#### struct spi_device —— 代表一个 SPI 从设备

```c
// include/linux/spi/spi.h
struct spi_device {
	struct device		dev;
	struct spi_controller	*controller;

	u32			max_speed_hz;      /* 设备支持的最大速率 */
	u8			bits_per_word;     /* 每字位数（常用 8/16/32） */
	bool			rt;                /* pump 线程实时优先级 */
	u32			mode;
#define SPI_CPHA		0x01           /* clock phase */
#define SPI_CPOL		0x02           /* clock polarity */
#define SPI_CS_HIGH		0x04           /* chipselect active high */
#define SPI_LSB_FIRST		0x08           /* LSB 先发 */
#define SPI_3WIRE		0x10           /* 单线双向（MOSI/MISO 共用） */
#define SPI_LOOP		0x20           /* 回环模式（测试用） */
#define SPI_NO_CS		0x40           /* 无 CS 控制 */
#define SPI_READY		0x80           /* slave pull-low ready */
#define SPI_TX_DUAL		0x100          /* 2-lane TX */
#define SPI_TX_QUAD		0x200          /* 4-lane TX */
#define SPI_RX_DUAL		0x400          /* 2-lane RX */
#define SPI_RX_QUAD		0x800          /* 4-lane RX */

	int			irq;
	void			*controller_state;
	void			*controller_data;
	char			modalias[SPI_NAME_SIZE];

	struct spi_statistics __percpu *pcpu_statistics;

	struct spi_delay	word_delay;
	struct spi_delay	cs_setup;
	struct spi_delay	cs_hold;
	struct spi_delay	cs_inactive;

	u8			chip_select[SPI_DEVICE_CS_CNT_MAX];
	u8			num_chipselect;
	u8			cs_index_mask;
	struct gpio_desc	*cs_gpiod[SPI_DEVICE_CS_CNT_MAX];

	u8			 tx_lane_map[SPI_DEVICE_DATA_LANE_CNT_MAX];
	u8			num_tx_lanes;
	u8			 rx_lane_map[SPI_DEVICE_DATA_LANE_CNT_MAX];
	u8			num_rx_lanes;
};
```

**关键字段**：

| 字段 | 作用 |
|------|------|
| `max_speed_hz` | 设备 datasheet 规定的最大 SCLK |
| `bits_per_word` | 每传输字长（8/16/32），0 表示默认 8-bit |
| `mode` | CPOL/CPHA/CS 极性等组合 |
| `chip_select[]` | 物理 CS 编号数组（支持 multi-CS） |
| `cs_gpiod[]` | GPIO 模拟 CS（当硬件 CS 不足时） |
| `num_tx_lanes` / `num_rx_lanes` | QSPI / Octal SPI 的 lane 数 |

#### struct spi_transfer —— 单次数据传输描述

```c
// include/linux/spi/spi.h
struct spi_transfer {
	const void	*tx_buf;        /* 发送缓冲区（NULL = 只读） */
	void		*rx_buf;        /* 接收缓冲区（NULL = 只写） */
	unsigned	len;            /* 传输字节数 */

	u16		error;
	bool		tx_sg_mapped;
	bool		rx_sg_mapped;

	struct sg_table tx_sg;
	struct sg_table rx_sg;
	dma_addr_t	tx_dma;         /* DMA 映射后的 tx 地址 */
	dma_addr_t	rx_dma;         /* DMA 映射后的 rx 地址 */

	unsigned	cs_change:1;    /* 本次 transfer 后切换 CS */
	unsigned	tx_nbits:4;     /* TX lane 模式 */
	unsigned	rx_nbits:4;     /* RX lane 模式 */
	unsigned	multi_lane_mode: 2;

	u8		bits_per_word;  /* 覆盖 spi_device 默认值 */
	struct spi_delay delay;         /* transfer 间延迟 */
	struct spi_delay cs_change_delay; /* CS 切换延迟 */
	struct spi_delay word_delay;    /* 字间延迟 */
	u32		speed_hz;       /* 本次 transfer 速率 */
	u32		effective_speed_hz;
	unsigned int	 offload_flags;
};
```

#### struct spi_message —— 一次完整传输事务

```c
// include/linux/spi/spi.h
struct spi_message {
	struct list_head	transfers;      /* spi_transfer 链表 */
	struct spi_device	*spi;

	bool			pre_optimized;
	bool			optimized;
	bool			prepared;

	int			status;         /* 传输完成状态 */
	void			(*complete)(void *context);
	void			*context;       /* complete 回调参数 */

	unsigned		frame_length;   /* 所有 transfer 总长度 */
	unsigned		actual_length;  /* 实际传输长度 */

	struct list_head	queue;
	void			*state;
	void			*opt_state;
	struct spi_offload	*offload;
};
```

**核心概念**：
- `spi_message` = 一次**完整的事务**（CS 活动期间的一组传输）
- `spi_transfer` = 事务中的**一个传输片段**
- 一个 message 可包含多个 transfer，CS 在整个 message 期间保持有效（除非某 transfer 设置 `cs_change=1`）

#### struct spi_driver —— SPI 设备驱动

```c
// include/linux/spi/spi.h
struct spi_driver {
	const struct spi_device_id *id_table;
	int			(*probe)(struct spi_device *spi);
	void			(*remove)(struct spi_device *spi);
	void			(*shutdown)(struct spi_device *spi);
	struct device_driver	 driver;
};
```

---

### 5.2 SPI 核心调用链

**驱动注册与匹配**：

```
设备树解析
    │
    ▼
spi.c: spi_register_controller()
    → 注册 controller 到 SPI 总线
    → device_add() → 扫描子节点
    │
    ▼
spi.c: spi_add_device()
    → 为每个 "spi" 子节点创建 spi_device
    → 解析属性：reg(CS), compatible, spi-max-frequency, spi-cpol, spi-cpha
    │
    ▼
spi.c: spi_match_device()
    → 匹配 spi_device_id / of_match_table
    │
    ▼
spi_driver.probe(spi_device)
    │
    ▼
Flash 驱动 (spi-nor.c)
    → spi_nor_probe()
      → spi_nor_scan()  // 读取 JEDEC ID
      → mtd_device_register()  // 注册 MTD 分区
```

**同步传输调用链**：

```
协议驱动 (如 spi-nor.c)
    │
    ▼
spi.c: spi_sync(spi_device, spi_message)
    → __spi_sync(spi, message)
    │
    ▼
spi.c: spi_async(spi, message)
    → __spi_async(spi, message)
    │
    ▼
controller->transfer() 或 queued pump
    │
    ▼
SoC 控制器驱动 (spi-rockchip.c)
    → rockchip_spi_transfer_one()
      → 配置寄存器：CTRLR0（模式/帧格式）、BAUDR（分频）
      → 写入 TX FIFO
      → 等待 RX FIFO 非空 / 传输完成中断
      → 读取 RX FIFO
      → 更新 message->actual_length
      → 调用 spi_finalize_current_message()
```

**异步传输流程**：

```
spi_async()
    │
    ▼
message 加入 controller queue
    │
    ▼
kthread_worker 调度 pump thread
    │
    ▼
controller->transfer_one_message()
    → 逐 transfer 执行
    → 每完成一个 transfer 调用 spi_finalize_current_transfer()
    │
    ▼
全部 transfer 完成后
    → spi_finalize_current_message()
    → 调用 message->complete(message->context)
```

---

### 5.3 设备树绑定

RK3588 SPI 控制器设备树节点：

```dts
// arch/arm64/boot/dts/rockchip/rk3588s.dtsi
spi0: spi@fe610000 {
    compatible = "rockchip,rk3588-spi", "rockchip,rk3066-spi";
    reg = <0x0 0xfe610000 0x0 0x1000>;
    interrupts = <GIC_SPI 313 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru CLK_SPI0>, <&cru PCLK_SPI0>;
    clock-names = "spiclk", "apb_pclk";
    dmas = <&dmac0 20>, <&dmac0 21>;
    dma-names = "tx", "rx";
    pinctrl-0 = <&spi0m0_csn0 &spi0m0_clk &spi0m0_miso &spi0m0_mosi>;
    pinctrl-names = "default";
    #address-cells = <1>;
    #size-cells = <0>;
    status = "disabled";
};

// 板级 DTS 挂载 SPI Flash
&spi0 {
    status = "okay";
    pinctrl-0 = <&spi0m0_csn0 &spi0m0_clk &spi0m0_miso &spi0m0_mosi>;

    flash@0 {
        compatible = "jedec,spi-nor";
        reg = <0>;                      /* CS0 */
        spi-max-frequency = <80000000>; /* 80MHz */
        spi-cpol = <0>;                 /* CPOL=0 */
        spi-cpha = <0>;                 /* CPHA=0 → Mode 0 */
        spi-rx-bus-width = <4>;         /* QSPI 4-line 读 */
        spi-tx-bus-width = <1>;         /* 1-line 写 */
        /* ... MTD 分区定义 ... */
    };
};
```

**关键属性**：

| 属性 | 含义 |
|------|------|
| `reg` | CS 编号（从 0 开始） |
| `spi-max-frequency` | 设备最大速率，controller 驱动会取 min(controller_max, device_max) |
| `spi-cpol` / `spi-cpha` | 时钟极性和相位 |
| `spi-cs-high` | CS 高电平有效（默认低电平有效） |
| `spi-3wire` | 单线双向模式 |
| `spi-rx-bus-width` | RX lane 数（1/2/4/8） |
| `spi-tx-bus-width` | TX lane 数 |

---

### 5.4 用户态接口：spidev

`spidev` 是 SPI 的通用字符设备驱动，将 SPI 设备暴露为 `/dev/spidevB.C`（B=bus, C=chip_select）。

**内核配置**：
```
Device Drivers → SPI support → User mode SPI device driver support (CONFIG_SPI_SPIDEV)
```

**核心 ioctl**：

| ioctl | 功能 |
|-------|------|
| `SPI_IOC_RD_MODE` / `SPI_IOC_WR_MODE` | 读写 SPI mode（CPOL/CPHA/CS 等） |
| `SPI_IOC_RD_BITS_PER_WORD` / `SPI_IOC_WR_BITS_PER_WORD` | 读写字长 |
| `SPI_IOC_RD_MAX_SPEED_HZ` / `SPI_IOC_WR_MAX_SPEED_HZ` | 读写速率 |
| `SPI_IOC_MESSAGE(N)` | 执行 N 个 `spi_ioc_transfer` 的传输 |

**用户态代码示例**：

```c
#include <linux/spi/spidev.h>
#include <sys/ioctl.h>

int fd = open("/dev/spidev0.0", O_RDWR);

// 配置模式
uint8_t mode = SPI_MODE_0;  // CPOL=0, CPHA=0
ioctl(fd, SPI_IOC_WR_MODE, &mode);

// 配置速率
uint32_t speed = 8000000;  // 8MHz
ioctl(fd, SPI_IOC_WR_MAX_SPEED_HZ, &speed);

// 单次传输
struct spi_ioc_transfer tr = {
    .tx_buf = (__u64)tx_buf,
    .rx_buf = (__u64)rx_buf,
    .len = len,
    .speed_hz = speed,
    .delay_usecs = 0,
    .bits_per_word = 8,
};
ioctl(fd, SPI_IOC_MESSAGE(1), &tr);
```

**spidev 与专用驱动的区别**：

| | spidev | 专用驱动（如 spi-nor） |
|--|--------|------------------------|
| 位置 | userspace | kernelspace |
| 灵活性 | 高（用户直接控制时序） | 低（由驱动封装） |
| 性能 | 有 ioctl 开销 | 无用户态切换开销 |
| 并发 | 需用户自己锁 | 内核自动排队 |
| DMA | 支持但配置复杂 | 驱动自动管理 |
| 适用场景 | 调试、原型、自定义协议 | 生产环境、标准协议 |

---

## 6. 核心结构体速查表

### 6.1 I2C 核心结构体关系

```
i2c_adapter (总线)
    ├── algo: i2c_algorithm
    │       ├── master_xfer()      ← 底层硬件传输
    │       ├── smbus_xfer()       ← SMBus 传输
    │       └── functionality()    ← 能力查询
    │
    └── i2c_client (设备) × N
            ├── addr: 7-bit 地址
            ├── adapter → 指向所属 i2c_adapter
            └── dev → driver model
                │
                ▼
            i2c_driver (驱动)
                ├── probe(client)  ← 设备匹配后初始化
                ├── remove(client)
                └── id_table / of_match_table
```

### 6.2 SPI 核心结构体关系

```
spi_controller (控制器)
    ├── setup(spi_device)          ← 配置设备参数
    ├── transfer() / transfer_one_message()
    │   ← 底层硬件传输
    │
    └── spi_device (设备) × N
            ├── max_speed_hz
            ├── mode (CPOL/CPHA/CS/...)
            ├── chip_select[]
            └── controller → 指向 spi_controller
                │
                ▼
            spi_driver (驱动)
                ├── probe(spi_device)
                ├── remove(spi_device)
                └── id_table / of_match_table
```

### 6.3 关键结构体定义汇总

| 结构体 | 文件 | 作用 |
|--------|------|------|
| `struct i2c_adapter` | `include/linux/i2c.h:733` | I2C 总线控制器 |
| `struct i2c_algorithm` | `include/linux/i2c.h:544` | 总线访问算法 |
| `struct i2c_client` | `include/linux/i2c.h:331` | I2C 从设备 |
| `struct i2c_driver` | `include/linux/i2c.h:270` | I2C 设备驱动 |
| `struct i2c_msg` | `include/uapi/linux/i2c.h:74` | 单次传输消息 |
| `struct spi_controller` | `include/linux/spi/spi.h:568` | SPI 控制器 |
| `struct spi_device` | `include/linux/spi/spi.h:~180` | SPI 从设备 |
| `struct spi_driver` | `include/linux/spi/spi.h:360` | SPI 设备驱动 |
| `struct spi_transfer` | `include/linux/spi/spi.h:1099` | 单次传输 |
| `struct spi_message` | `include/linux/spi/spi.h:1190` | 完整传输事务 |

---

## 7. 面试高频要点速记

### 7.1 I2C 必会要点

| # | 问题要点 | 答案关键词 |
|---|----------|-----------|
| 1 | 为什么 I2C 用开漏？ | 线与特性、多主仲裁、电平兼容、避免短路 |
| 2 | Start/Stop 条件区别？ | SCL=H 时 SDA 下降沿=Start，上升沿=Stop |
| 3 | 7-bit 地址范围？ | 0x08~0x77（实际可用），Linux 存低 7 位 |
| 4 | ACK 和 NACK 谁发？ | 接收方发，ACK=拉低，NACK=保持高 |
| 5 | 多主控仲裁原理？ | SDA 线与，发 1 检测到 0 者输，立即转 Slave |
| 6 | I2C 速率等级？ | SM 100K / FM 400K / FM+ 1M / HS 3.4M / UF 5M |
| 7 | 上拉电阻怎么选？ | R = tr_max / (0.8473 × Cb)，典型 1K~10K |
| 8 | i2c_msg flags 含义？ | I2C_M_RD 读、I2C_M_TEN 10bit、I2C_M_DMA_SAFE DMA |

### 7.2 SPI 必会要点

| # | 问题要点 | 答案关键词 |
|---|----------|-----------|
| 1 | SPI 几条线？各方向？ | MOSI(M→S)、MISO(S→M)、SCLK(M→S)、CS(M→S) |
| 2 | 为什么 SPI 比 I2C 快？ | 推挽驱动 + 全双工 + 无 ACK 开销 + 无仲裁 |
| 3 | 4 种 mode 区别？ | CPOL(空闲电平) + CPHA(采样边沿) 组合 |
| 4 | 最常用的 mode？ | Mode 0（CPOL=0, CPHA=0） |
| 5 | SPI 有 ACK 吗？ | 没有！靠上层协议或硬件连线保证 |
| 6 | 多从机怎么连？ | 共用 MOSI/MISO/SCLK，每个从机独立 CS |
| 7 | spi_message vs spi_transfer？ | message=完整事务(CS保持)，transfer=事务中的一个片段 |
| 8 | 全双工具体表现？ | 每个 SCLK 周期同时收发 1 bit，8 周期 = 1 字节双向 |

### 7.3 Linux 子系统必会要点

| # | 问题要点 | 答案关键词 |
|---|----------|-----------|
| 1 | I2C 总线模型 4 大结构？ | adapter + algorithm + client + driver |
| 2 | SPI 总线模型 4 大结构？ | controller + device + driver + (transfer/message) |
| 3 | 设备树怎么配 I2C 地址？ | `reg = <0x10>;`（7-bit，不含 R/W） |
| 4 | 设备树怎么配 SPI CS？ | `reg = <0>;`（CS 编号） |
| 5 | 用户态访问 I2C？ | `/dev/i2c-N` + i2cdev ioctl |
| 6 | 用户态访问 SPI？ | `/dev/spidevB.C` + spidev ioctl |
| 7 | i2c_driver.probe 参数？ | `struct i2c_client *client` |
| 8 | spi_driver.probe 参数？ | `struct spi_device *spi` |

---

## 8. 本部分小结

### 知识图谱

```
物理层
├── I2C: SDA/SCL 开漏 + 上拉 → Start/Stop/ACK/NACK → 7/10-bit 地址
│   ├── 速率: 100K / 400K / 1M / 3.4M
│   └── 多主控: 仲裁(线与) + 时钟同步
│
└── SPI: MOSI/MISO/SCLK/CS 推挽
    ├── 4 种模式: CPOL × CPHA
    ├── 全双工: 同时收发
    └── 无地址: CS 片选

协议对比
├── 引脚: I2C 省(2) vs SPI 多(4+n)
├── 速度: I2C 慢(3.4M) vs SPI 快(100M+)
├── 双工: I2C 半双工 vs SPI 全双工
├── 主控: I2C 多主 vs SPI 单主
└── 寻址: I2C 地址 vs SPI CS

Linux 子系统
├── I2C: adapter → algorithm → client → driver → msg
│   ├── 设备树: compatible="rockchip,rk3588-i2c"
│   └── 用户态: /dev/i2c-X + i2cdev
│
└── SPI: controller → device → driver → transfer → message
    ├── 设备树: compatible="rockchip,rk3588-spi"
    └── 用户态: /dev/spidevB.C + spidev
```

### 后续 Part 预告

| Part | 内容 | 核心源码 |
|------|------|----------|
| **Part 2a** | I2C 核心源码走读 | `drivers/i2c/i2c-core.c`, `i2c-core-base.c` |
| **Part 2b** | SPI 核心源码走读 | `drivers/spi/spi.c` |
| **Part 2c** | RK3588 平台驱动 | `drivers/i2c/busses/i2c-rockchip.c`, `drivers/spi/spi-rockchip.c` |
| **Part 3a~c** | 面试题库 | 协议 + 源码 + 实战问题 |
| **Part 4** | 实战链路 | 硬件确认 → 设备树 → 驱动 → 应用验证 → 调试排错 |

---

> **文档信息**
> - 生成时间：2026-05-02
> - 目标平台：RK3588（正点原子 ATK-RK3588）
> - 内核基线：Linux 6.x
> - 源码引用：`include/linux/i2c.h`、`include/linux/spi/spi.h`、`include/uapi/linux/i2c.h`
> - 产出位置：`workspace-dev/output/spi-i2c-guide-part1-theory.md`

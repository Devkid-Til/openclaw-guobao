# 嵌入式 Linux 设备驱动开发面试完全指南 — Part 3d 面试题库

## I2C / SPI / USB 总线驱动

---

### Q1. I2C 子系统架构与驱动编写

**面试问题**：

"请详细描述 Linux I2C 子系统的四层架构，并说明 `i2c_adapter`、`i2c_algorithm`、`i2c_client`、`i2c_driver` 四个核心结构体之间的关系。然后，从源码角度解释一次 `i2c_transfer()` 的完整调用链，直到进入 Rockchip I2C 控制器的 `rk3x_i2c_xfer()`。最后，为什么 `i2c_client` 不是 `platform_device`？"

**满分回答**：

Linux I2C 子系统采用分层架构设计，位于 `drivers/i2c/` 目录下，核心文件包括：

- `i2c-core.h` / `i2c-core-base.c` — 核心框架与总线匹配逻辑
- `i2c-dev.c` — 用户空间 `/dev/i2c-N` 设备节点接口
- `i2c-mux.c` — I2C 多路复用器支持

**四层架构**：

1. **硬件抽象层（Adapter/Algorithm）**：`i2c_adapter` 代表一个物理 I2C 控制器，`i2c_algorithm` 定义其通信算法（如 `master_xfer`）。
2. **设备驱动层**：`i2c_driver` 实现设备驱动逻辑，通过 `probe()`/`remove()` 管理设备生命周期。
3. **设备实例层**：`i2c_client` 代表挂载在总线上的具体设备（如 EEPROM、触摸屏控制器）。
4. **用户空间层**：`i2c-dev` 提供字符设备接口，允许用户空间直接发起 I2C 传输。

**核心结构体关系（以 Rockchip I2C 为例）**：

```c
// include/linux/i2c.h
struct i2c_adapter {
    struct module *owner;
    unsigned int class;
    const struct i2c_algorithm *algo;  /* 通信算法 */
    void *algo_data;
    struct device dev;
    int nr;                            /* 总线编号，如 i2c-0 */
    char name[48];
    struct completion dev_released;
    struct mutex userspace_clients_lock;
    struct list_head userspace_clients;
};

struct i2c_algorithm {
    int (*master_xfer)(struct i2c_adapter *adap,
                       struct i2c_msg *msgs, int num);
    int (*smbus_xfer)(struct i2c_adapter *adap, u16 addr,
                      unsigned short flags, char read_write,
                      u8 command, int size,
                      union i2c_smbus_data *data);
    u32 (*functionality)(struct i2c_adapter *);
};

struct i2c_client {
    unsigned short flags;
    unsigned short addr;              /* 7-bit 或 10-bit 从机地址 */
    char name[I2C_NAME_SIZE];
    struct i2c_adapter *adapter;      /* 指向所属控制器 */
    struct i2c_driver *driver;        /* 绑定驱动 */
    struct device dev;
    int init_irq;
};

struct i2c_driver {
    int (*probe)(struct i2c_client *client,
                 const struct i2c_device_id *id);
    int (*remove)(struct i2c_client *client);
    struct device_driver driver;
    const struct i2c_device_id *id_table;
    int (*detect)(struct i2c_client *, struct i2c_board_info *);
    const unsigned short *address_list;
};
```

**关键关系**：
- `i2c_adapter` 包含 `i2c_algorithm`，一对多关系（一个控制器一种算法）。
- `i2c_client` 包含 `i2c_adapter *`，多对一关系（多个设备挂在一个总线）。
- `i2c_driver` 通过 `i2c_bus_type` 与 `i2c_client` 匹配，匹配规则：先比对 `id_table`，再比对设备树 `compatible`。

**`i2c_transfer()` 完整调用链**：

```
i2c_transfer(adapter, msgs, num)          // drivers/i2c/i2c-core-base.c
  └─> __i2c_transfer(adapter, msgs, num)
        └─> adap->algo->master_xfer(adapter, msgs, num)  // 进入控制器驱动
              └─> rk3x_i2c_xfer()                          // drivers/i2c/busses/i2c-rk3x.c
                    ├─> rk3x_i2c_setup_msg()               // 配置消息参数
                    ├─> rk3x_i2c_start()                 // 写 START 条件到 IP 寄存器
                    │      └─> i2c_writel(I2C_IPD_MASK, IPD)  // 清除中断标志
                    │      └─> i2c_writel(I2C_CON_EN | I2C_CON_START, CON)
                    └─> wait_for_completion_timeout(&i2c->completion, wait_timeout)
                           // 等待中断完成
```

**Rockchip I2C 中断处理（`rk3x_i2c_irq()`）**：

```c
// drivers/i2c/busses/i2c-rk3x.c
static irqreturn_t rk3x_i2c_irq(int irqno, void *dev_id)
{
    struct rk3x_i2c *i2c = dev_id;
    unsigned int ipd = i2c_readl(i2c, I2C_IPD);

    if (ipd & I2C_IPD_ARB_LOST) {
        // 仲裁丢失处理
        i2c->error = -EAGAIN;
        rk3x_i2c_stop(i2c, -EAGAIN);
        return IRQ_HANDLED;
    }

    if (ipd & I2C_IPD_NACK_RECV) {
        // NACK 响应处理
        i2c->error = -ENXIO;
        rk3x_i2c_stop(i2c, -ENXIO);
        return IRQ_HANDLED;
    }

    // 数据收发状态机
    rk3x_i2c_handle_state(i2c);

    // 传输完成
    if (ipd & I2C_IPD_ALL_FINISHED) {
        rk3x_i2c_clean_start(i2c);
        complete(&i2c->completion);
    }

    // 写回清除中断标志
    i2c_writel(ipd, I2C_IPD);
    return IRQ_HANDLED;
}
```

**SMBus 兼容与速率配置**：

```c
// include/linux/i2c.h
#define I2C_MAX_STANDARD_MODE_FREQ  100000   // Standard Mode: 100KHz
#define I2C_MAX_FAST_MODE_FREQ      400000   // Fast Mode: 400KHz
#define I2C_MAX_FAST_MODE_PLUS_FREQ 1000000  // Fast Mode Plus: 1MHz

// 速率通过设备树配置
// arch/arm64/boot/dts/rockchip/rk3588.dtsi
&i2c0 {
    compatible = "rockchip,rk3588-i2c", "rockchip,rk3399-i2c";
    reg = <0x0 0xfdd40000 0x0 0x1000>;
    interrupts = <GIC_SPI 323 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru CLK_I2C0>, <&cru PCLK_I2C0>;
    clock-names = "i2c", "pclk";
    pinctrl-0 = <&i2c0_xfer>;
    status = "disabled";
};
```

**为什么 `i2c_client` 不是 `platform_device`？**

这是面试中最常见的设计陷阱题。核心原因在于**生命周期和发现机制的不同**：

1. `platform_device` 是静态描述（设备树或代码硬编码），在平台总线 `platform_bus_type` 上注册，由内核 boot 阶段解析设备树自动创建。
2. `i2c_client` 是动态发现（或静态描述通过设备树），但注册在 `i2c_bus_type` 上。I2C 设备地址是可变的（由硬件引脚或配置决定），且同一总线上可以有多个同类型设备（如多个 EEPROM 地址不同）。
3. 关键源码：`i2c_new_client_device()` 创建 `i2c_client`，它调用 `device_register()` 但使用 `&i2c_bus_type`，而非 `&platform_bus_type`。
4. `platform_device` 绑定 `platform_driver`（通过 `platform_match()`），而 `i2c_client` 绑定 `i2c_driver`（通过 `i2c_device_match()` 和 `i2c_device_probe()`）。两者的匹配函数和总线类型完全不同。

**追问 1**：

"你在驱动里调用 `i2c_transfer()` 返回 `-EAGAIN`，结合 Rockchip I2C 源码，请解释可能是什么原因导致的，并给出排查步骤。"

**追问 1 回答**：

`-EAGAIN` 在 `rk3x_i2c_xfer()` 的返回路径中，对应**仲裁丢失（Arbitration Lost）**或**控制器尚未就绪**。

**源码级分析**：

```c
// drivers/i2c/busses/i2c-rk3x.c
static int rk3x_i2c_xfer(struct i2c_adapter *adap,
                         struct i2c_msg *msgs, int num)
{
    struct rk3x_i2c *i2c = adap->algo_data;
    int ret = 0;
    unsigned long timeout;

    // 检查控制器是否处于可用状态
    if (i2c->state != STATE_IDLE)
        return -EAGAIN;  // <--- 控制器忙或异常

    // ...
}
```

**导致 `-EAGAIN` 的三类原因**：

1. **多主仲裁丢失**：当 I2C 总线上存在多个 Master（如 RK3588 的 I2C0 和某个外部 MCU 都作为主设备），同时发起传输时，SDA 线上的电平与预期不符，触发 `I2C_IPD_ARB_LOST` 中断，设置 `i2c->error = -EAGAIN`。

2. **前一次传输未完成异常退出**：上一次传输未正常调用 `complete()`，导致 `i2c->state` 卡在 `STATE_READ` 或 `STATE_WRITE`，下一次 `xfer` 进入时检查 `STATE_IDLE` 失败。

3. **中断未清除或 CPU 响应延迟**：`I2C_CON_EN` 使能后，中断处理函数未及时处理完成标志，导致状态机未回退到 `STATE_IDLE`。

**排查步骤**：

```bash
# 1. 确认总线是否被占用
$ i2cdetect -y -r 0     # 扫描总线 0
$ i2cdump -f -y 0 0x50  # 强制访问从机 0x50

# 2. 查看内核日志仲裁丢失信息
$ dmesg | grep -i "arbitration\|i2c"

# 3. 检查 GPIO 复用配置（设备树 pinctrl）
# 确保 pinctrl-0 没有与其他功能冲突

# 4. 用逻辑分析仪抓 SDA/SCL 波形
# 检查：是否有不完整的 START 条件、SDA 是否被外部设备拉低

# 5. 源码级确认：在 rk3x_i2c_irq() 中增加打印
# 打印 ipd 寄存器和 state 状态，定位死锁位置
```

**追问 2**：

"请从源码角度对比 `i2c_master_send()`、`i2c_master_recv()` 和 `i2c_transfer()` 的区别，并解释在什么场景下必须直接使用 `i2c_transfer()`？"

**追问 2 回答**：

**源码实现对比**：

```c
// drivers/i2c/i2c-core-base.c
int i2c_master_send(const struct i2c_client *client,
                    const char *buf, int count)
{
    int ret;
    struct i2c_msg msg;

    msg.addr = client->addr;
    msg.flags = client->flags & I2C_M_TEN;  // 仅保留 10-bit 地址标志
    msg.len = count;
    msg.buf = (char *)buf;

    ret = i2c_transfer(client->adapter, &msg, 1);  // 单条消息写操作
    return (ret == 1) ? count : ret;
}

int i2c_master_recv(const struct i2c_client *client,
                    char *buf, int count)
{
    struct i2c_msg msg;
    int ret;

    msg.addr = client->addr;
    msg.flags = client->flags & I2C_M_TEN;
    msg.flags |= I2C_M_RD;  // <--- 设置读标志
    msg.len = count;
    msg.buf = buf;

    ret = i2c_transfer(client->adapter, &msg, 1);  // 单条消息读操作
    return (ret == 1) ? count : ret;
}
```

**关键区别**：

| 函数 | 消息数 | 方向 | 应用场景 |
|------|--------|------|----------|
| `i2c_master_send()` | 1 | 写 | 简单寄存器写入 |
| `i2c_master_recv()` | 1 | 读 | 简单数据读取 |
| `i2c_transfer()` | N | 混合 | 组合传输、重复 START |

**必须直接使用 `i2c_transfer()` 的场景**：

1. **Write-Read 组合操作（Repeated START）**：大多数 I2C 设备（如传感器、EEPROM）要求先写寄存器地址，再读数据，中间不带 STOP 条件。这是 SMBus 的 `I2C_SMBUS_READ_BLOCK_DATA` 常见模式。

```c
struct i2c_msg msgs[2];

// 第一条：写寄存器地址（不带 STOP）
msgs[0].addr = client->addr;
msgs[0].flags = 0;                    // 写方向
msgs[0].len = 1;
msgs[0].buf = &reg_addr;

// 第二条：读数据（带 I2C_M_RD，与前一条组合成 Repeated START）
msgs[1].addr = client->addr;
msgs[1].flags = I2C_M_RD;             // 读方向
msgs[1].len = len;
msgs[1].buf = buf;

ret = i2c_transfer(client->adapter, msgs, 2);
```

2. **多段离散缓冲区传输**：当数据分散在多个不连续的内存页，使用多条 `i2c_msg` 避免 `kmalloc` 大段连续内存。

3. **10-bit 地址 + 特殊标志**：如 `I2C_M_RECV_LEN`（SMBus 块读长度由首字节动态决定）、`I2C_M_NO_RD_ACK`（读最后一个字节不发 ACK）。

4. **多设备批量操作**：一次 `i2c_transfer()` 可以携带不同 `addr` 的消息（只要在同一总线），减少上下文切换。

---

### Q2. SPI 子系统与协议细节

**面试问题**：

"请描述 Linux SPI 子系统的核心结构体关系：`spi_master`、`spi_device`、`spi_driver`、`spi_transfer`。然后从源码角度追踪 `spi_sync()` 的调用链到 Rockchip SPI 控制器驱动，解释 SPI 同步与异步传输的区别。最后，详细说明 SPI 模式配置：CPOL/CPHA、位序、片选极性，以及这些参数在 Rockchip SPI 寄存器中如何体现。"

**满分回答**：

Linux SPI 子系统位于 `drivers/spi/` 目录，相比 I2C 更简洁，因为 SPI 是全双工、主从架构，无需复杂的仲裁逻辑。

**核心结构体（`include/linux/spi/spi.h`）**：

```c
struct spi_master {
    struct device dev;
    struct list_head list;
    s16 bus_num;                  /* 总线编号，如 spi0 */
    u16 num_chipselect;           /* 支持的片选数量 */
    u16 dma_alignment;
    u16 mode_bits;                /* 支持的 CPOL/CPHA/LSB/CS_HIGH 等 */
    s8 (*cs_gpios[]);             /* GPIO 片选（非硬件 CS 时） */

    int (*setup)(struct spi_device *spi);
    int (*transfer)(struct spi_device *spi, struct spi_message *mesg);
    int (*transfer_one_message)(struct spi_master *master,
                                struct spi_message *mesg);
    void (*set_cs)(struct spi_device *spi, bool enable);
    // ...
};

struct spi_device {
    struct device dev;
    struct spi_master *master;    /* 所属控制器 */
    u32 max_speed_hz;             /* 最大时钟频率 */
    u8 chip_select;               /* 片选编号 */
    u8 bits_per_word;             /* 8/16/32 */
    u16 mode;                     /* CPOL/CPHA/LSB/CS_HIGH/3WIRE 等 */
    int irq;
    char modalias[SPI_NAME_SIZE];
    // ...
};

struct spi_driver {
    const struct spi_device_id *id_table;
    int (*probe)(struct spi_device *spi);
    int (*remove)(struct spi_device *spi);
    struct device_driver driver;
};

struct spi_transfer {
    const void *tx_buf;           /* 发送缓冲区（NULL 表示忽略） */
    void *rx_buf;                 /* 接收缓冲区（NULL 表示忽略） */
    unsigned len;                 /* 传输字节数 */
    dma_addr_t tx_dma;
    dma_addr_t rx_dma;
    unsigned cs_change:1;         /* 传输完成后是否翻转 CS */
    unsigned tx_nbits:3;          /* 双线/四线发送 */
    unsigned rx_nbits:3;
    struct list_head transfer_list;
};

struct spi_message {
    struct list_head transfers;   /* spi_transfer 链表 */
    struct spi_device *spi;
    void (*complete)(void *context);
    void *context;
    unsigned actual_length;       /* 实际完成的字节数 */
    int status;
    struct list_head queue;
    void *state;
};
```

**结构体关系**：
- `spi_master` 代表 SPI 控制器（SOC 内部 IP），一个 SoC 可有多个 Master。
- `spi_device` 代表挂在 SPI 总线上的从设备（如 Flash、显示屏、传感器），通过 `master` 指针关联到控制器。
- `spi_driver` 是设备驱动（如 `spi-nor`、`m25p80`），通过 SPI 总线类型 `spi_bus_type` 与 `spi_device` 匹配。
- `spi_transfer` 是一次 DMA 或 PIO 传输单元，多个 `spi_transfer` 组成一个 `spi_message`。

**`spi_sync()` 调用链（同步传输）**：

```
spi_sync(spi, message)                     // drivers/spi/spi.c
  └─> __spi_sync(spi, message)
        └─> spi_async_locked(spi, message)
              └─> __spi_async(spi, message)
                    └─> master->transfer(spi, message) 或
                        master->transfer_one_message(master, message)
                          └─> rockchip_spi_transfer_one()       // drivers/spi/spi-rockchip.c
                                ├─> rockchip_spi_prepare_message()  // 配置 CR 寄存器
                                ├─> 判断 PIO vs DMA 模式
                                │   └─> len > 8 ? DMA : PIO       // Rockchip 驱动阈值
                                ├─> rockchip_spi_pio_xfer() 或
                                │   rockchip_spi_dma_xfer()
                                └─> rockchip_spi_unprepare_message()
```

**Rockchip SPI 控制器源码（`drivers/spi/spi-rockchip.c`）**：

```c
static int rockchip_spi_transfer_one(struct spi_master *master,
                                     struct spi_device *spi,
                                     struct spi_transfer *xfer)
{
    struct rockchip_spi *rs = spi_master_get_devdata(master);
    int ret = 0;

    // 模式配置写入 CTRLR0 寄存器
    // CPOL -> SCR[6], CPHA -> SCR[7]
    // 数据帧长度 -> DFS[4:0]
    rs->ctrl |= ROCKCHIP_SPI_CTRLR0_SCPH;  // CPHA=1
    if (spi->mode & SPI_CPOL)
        rs->ctrl |= ROCKCHIP_SPI_CTRLR0_SCPOL;  // CPOL=1

    // 位序
    if (spi->mode & SPI_LSB_FIRST)
        rs->ctrl |= ROCKCHIP_SPI_CTRLR0_FRF_MSB;  // 注意：Rockchip 寄存器定义

    // 片选极性
    if (spi->mode & SPI_CS_HIGH)
        rs->ctrl |= ROCKCHIP_SPI_CTRLR0_CSM;      // CS 高电平有效

    writel(rs->ctrl, rs->regs + ROCKCHIP_SPI_CTRLR0);

    // DMA vs PIO 判断
    if (xfer->len <= ROCKCHIP_SPI_MAX_TRANLEN_PIO ||
        (!master->dma_tx || !master->dma_rx)) {
        ret = rockchip_spi_pio_xfer(rs, xfer);
    } else {
        ret = rockchip_spi_dma_xfer(rs, xfer);
    }

    return ret;
}
```

**同步（`spi_sync`）与异步（`spi_async`）区别**：

```c
// drivers/spi/spi.c
int spi_sync(struct spi_device *spi, struct spi_message *message)
{
    DECLARE_COMPLETION_ONSTACK(done);
    int status;

    message->complete = spi_complete;      // 设置完成回调
    message->context = &done;
    status = spi_async(spi, message);       // 提交异步请求
    if (status == 0) {
        wait_for_completion(&done);         // <--- 阻塞等待完成
        status = message->status;
    }
    return status;
}

int spi_async(struct spi_device *spi, struct spi_message *message)
{
    struct spi_master *master = spi->master;

    message->spi = spi;
    // 直接入队，不等待
    return __spi_async(spi, message);       // <--- 非阻塞，立即返回
}
```

| 特性 | `spi_sync()` | `spi_async()` |
|------|-------------|---------------|
| 阻塞性 | 阻塞（内部 `wait_for_completion`） | 非阻塞 |
| 上下文 | 可睡眠上下文（进程） | 不可睡眠上下文（中断、软中断） |
| 完成通知 | 函数返回即完成 | 通过 `message->complete()` 回调 |
| 适用场景 | 寄存器读写、初始化配置 | 高吞吐数据流、音频、显示帧缓冲 |
| 性能 | 上下文切换开销大 | 零拷贝 + DMA 链式传输 |

**SPI 模式配置详解**：

```c
// include/linux/spi/spi.h
#define SPI_CPHA        0x01    /* 时钟相位：第二个边沿采样 */
#define SPI_CPOL        0x02    /* 时钟极性：空闲时高电平 */
#define SPI_CS_HIGH     0x04    /* 片选高电平有效（默认低有效） */
#define SPI_LSB_FIRST   0x08    /* LSB 先传输（默认 MSB） */
#define SPI_3WIRE       0x10    /* 半双工：单线双向 */
#define SPI_LOOP        0x20    /* 回环测试模式 */
#define SPI_NO_CS       0x40    /* 单设备，不使用片选 */
#define SPI_READY       0x80    /* 从机拉低就绪信号 */
```

| 模式 | CPOL | CPHA | 空闲电平 | 采样边沿 | 典型设备 |
|------|------|------|----------|----------|----------|
| Mode 0 | 0 | 0 | 低 | 上升沿 | W25Q128 Flash（大部分） |
| Mode 1 | 0 | 1 | 低 | 下降沿 | 某些传感器 |
| Mode 2 | 1 | 0 | 高 | 下降沿 | 某些 DAC |
| Mode 3 | 1 | 1 | 高 | 上升沿 | SD 卡 |

**Rockchip SPI 设备树示例（RK3588）**：

```dts
// arch/arm64/boot/dts/rockchip/rk3588-evb.dtsi
&spi1 {
    status = "okay";
    pinctrl-0 = <&spi1m2_cs0 &spi1m2_clk &spi1m2_miso &spi1m2_mosi>;

    flash@0 {
        compatible = "jedec,spi-nor";
        reg = <0>;
        spi-max-frequency = <50000000>;
        spi-cpol;                 /* CPOL=1 */
        spi-cpha;                 /* CPHA=1 */
        spi-rx-bus-width = <4>;   /* Quad SPI 读 */
        spi-tx-bus-width = <1>;   /* 单线写 */
    };
};
```

**追问 1**：

"Rockchip SPI 驱动中，PIO 模式和 DMA 模式的切换条件是什么？在什么场景下 DMA 反而不如 PIO？请结合源码解释。"

**追问 1 回答**：

**切换条件（`drivers/spi/spi-rockchip.c`）**：

```c
static int rockchip_spi_transfer_one(struct spi_master *master,
                                     struct spi_device *spi,
                                     struct spi_transfer *xfer)
{
    struct rockchip_spi *rs = spi_master_get_devdata(master);

    // 关键判断：传输长度和 DMA 可用性
    if (xfer->len <= ROCKCHIP_SPI_MAX_TRANLEN_PIO ||
        (!master->dma_tx || !master->dma_rx)) {
        ret = rockchip_spi_pio_xfer(rs, xfer);  // PIO 路径
    } else {
        ret = rockchip_spi_dma_xfer(rs, xfer);  // DMA 路径
    }
}
```

**PIO 模式实现**：

```c
static int rockchip_spi_pio_xfer(struct rockchip_spi *rs,
                                  struct spi_transfer *xfer)
{
    unsigned int remain = xfer->len;
    const u8 *tx_buf = xfer->tx_buf;
    u8 *rx_buf = xfer->rx_buf;

    while (remain > 0) {
        // 等待 TX FIFO 非满
        while (!(readl(rs->regs + ROCKCHIP_SPI_SR) & ROCKCHIP_SPI_SR_TF_EMPTY))
            cpu_relax();

        // 写 TX FIFO
        if (tx_buf)
            writel(*tx_buf++, rs->regs + ROCKCHIP_SPI_TXDR);
        else
            writel(0, rs->regs + ROCKCHIP_SPI_TXDR);  // 仅读时也需写 dummy

        remain--;

        // 读 RX FIFO
        if (rx_buf) {
            while (readl(rs->regs + ROCKCHIP_SPI_SR) & ROCKCHIP_SPI_SR_RF_EMPTY)
                cpu_relax();
            *rx_buf++ = readl(rs->regs + ROCKCHIP_SPI_RXDR);
        }
    }

    // 等待传输完成
    while (readl(rs->regs + ROCKCHIP_SPI_SR) & ROCKCHIP_SPI_SR_BUSY)
        cpu_relax();

    return 0;
}
```

**DMA 模式实现**：

```c
static int rockchip_spi_dma_xfer(struct rockchip_spi *rs,
                                  struct spi_transfer *xfer)
{
    struct dma_async_tx_descriptor *tx_desc = NULL, *rx_desc = NULL;
    dma_cookie_t cookie;

    // 准备 DMA 映射
    if (xfer->tx_buf) {
        tx_desc = dmaengine_prep_slave_single(rs->dma_tx,
                                              xfer->tx_dma,
                                              xfer->len,
                                              DMA_MEM_TO_DEV,
                                              DMA_PREP_INTERRUPT);
    }
    if (xfer->rx_buf) {
        rx_desc = dmaengine_prep_slave_single(rs->dma_rx,
                                              xfer->rx_dma,
                                              xfer->len,
                                              DMA_DEV_TO_MEM,
                                              DMA_PREP_INTERRUPT);
    }

    // 提交并启动 DMA
    if (tx_desc) {
        cookie = tx_desc->tx_submit(tx_desc);
        dma_async_issue_pending(rs->dma_tx);
    }
    if (rx_desc) {
        cookie = rx_desc->tx_submit(rx_desc);
        dma_async_issue_pending(rs->dma_rx);
    }

    // 等待 DMA 完成中断
    wait_for_completion(&rs->dma_done);

    return 0;
}
```

**DMA 反而不如 PIO 的场景**：

1. **小数据量传输**：启动 DMA 的 overhead（配置 DMA 通道、建立描述符、Cache 同步 `dma_sync_single_for_device`/`dma_sync_single_for_cpu`）可能超过直接 PIO 循环的时间。Rockchip 驱动中阈值通常为 8~32 字节。

2. **频繁的寄存器读写**：如传感器每次读取 1~2 字节寄存器，DMA 配置时间 >> 实际传输时间。

3. **非对齐地址**：DMA 通常要求 4 字节或 Cache line 对齐，小量非对齐传输需要 bounce buffer，增加额外 memcpy。

4. **原子性要求**：某些 SPI 设备要求在片选保持期间连续完成多个小传输，PIO 更容易精确控制时序和 CS 信号。

**追问 2**：

"你正在调试一个 SPI 显示屏驱动（如 ILI9341），发现屏幕偶尔出现花屏或错位。已知显示屏要求 Mode 0、MSB、CS 低有效，请给出系统的排查思路和源码级验证方法。"

**追问 2 回答**：

**排查思路（从现象到根因）**：

1. **时序验证**：用逻辑分析仪或示波器抓取 SCK/MOSI/CS 波形，确认：
   - SCK 空闲电平是否为低（CPOL=0）
   - 数据是否在上升沿被从机采样（CPHA=0）
   - CS 低电平是否覆盖完整传输周期

2. **最大频率验证**：显示屏 datasheet 通常标称 `max_speed_hz`（如 10MHz），超频会导致信号完整性问题。

3. **Rockchip 驱动中确认配置（源码验证）**：

```c
// 在 rockchip_spi_transfer_one() 中添加调试打印
static int rockchip_spi_transfer_one(...) {
    dev_info(&spi->dev,
             "SPI config: mode=0x%x, freq=%d, cs=%d, bits=%d, len=%d\n",
             spi->mode, spi->max_speed_hz, spi->chip_select,
             spi->bits_per_word, xfer->len);

    // 打印 CTRLR0 实际写入值
    dev_info(rs->dev, "CTRLR0 = 0x%08x\n", rs->ctrl);
}
```

4. **检查 `spi-cs-high` 和 GPIO CS**：
   - 如果设备树中配置了 `spi-cs-high`，而硬件实际是低有效，CS 在传输中途会翻转，导致从机复位。
   - 如果使用 GPIO CS（`cs-gpios`），检查 GPIO 配置是否有其他复用功能干扰：

```dts
// 错误示例：GPIO CS 与 pinctrl 冲突
&spi1 {
    cs-gpios = <&gpio0 RK_PC0 GPIO_ACTIVE_LOW>;
    pinctrl-0 = <&spi1m2_cs0>;  // <-- 硬件 CS 和 GPIO CS 同时配置会冲突
};
```

5. **检查 DMA 缓冲区一致性**：显示屏帧缓冲通常较大，使用 DMA 时必须在 `spi_message` 完成后调用：

```c
// 驱动中确保 DMA 映射正确
if (!xfer->tx_buf)
    return -EINVAL;

xfer->tx_dma = dma_map_single(dev, (void *)xfer->tx_buf,
                               xfer->len, DMA_TO_DEVICE);
if (dma_mapping_error(dev, xfer->tx_dma))
    return -ENOMEM;

// 传输完成后
spi_sync(spi, &message);
dma_unmap_single(dev, xfer->tx_dma, xfer->len, DMA_TO_DEVICE);
```

6. **检查 `spi_transfer.cs_change`**：如果一次 `spi_message` 包含多个 `spi_transfer`，且中间设置了 `cs_change=1`，片选会翻转，显示屏可能将其识别为新的命令帧。显示屏驱动通常需要在整个帧传输期间保持 CS 低电平。

---

### Q3. USB 子系统架构与驱动编写

**面试问题**：

"请从硬件拓扑到软件抽象，完整描述 Linux USB 子系统的层次结构。然后详细说明 `usb_driver`、`usb_device_id`、`usb_interface` 的匹配机制，以及 USB 描述符链（device → configuration → interface → endpoint）在源码中如何组织。最后，追踪一个 `urb` 的完整生命周期：`usb_alloc_urb()` → `usb_submit_urb()` → complete 回调 → `usb_free_urb()`，并说明在什么场景下必须使用 `usb_kill_urb()`。"

**满分回答**：

**USB 硬件拓扑**：

```
USB Host Controller (EHCI/OHCI/xHCI/DWC3)
    └── Root Hub（虚拟，集成在 Host Controller 中）
            └── Hub（外部扩展，Tier 1）
                    ├── Device A（如 U 盘）
                    │       └── Interface 0: Mass Storage
                    │               └── Endpoint 1: Bulk IN
                    │               └── Endpoint 2: Bulk OUT
                    ├── Device B（如 USB 摄像头）
                    │       └── Interface 0: Video Control
                    │       └── Interface 1: Video Streaming
                    └── Hub（级联，Tier 2，最大 6 层）
                            └── Device C
```

**Linux USB 软件层次（`drivers/usb/`）**：

```
用户空间（libusb / usbfs）
    └── USB Core（usbcore.ko）— drivers/usb/core/
            ├── hub.c      — 热插拔、枚举、电源管理
            ├── driver.c   — 驱动注册与匹配
            ├── urb.c      — URB 核心管理
            ├── message.c  — 控制传输辅助函数
            └── sysfs.c    — /sys/bus/usb 接口
            └── HCD（Host Controller Driver）层 — drivers/usb/host/
                    ├── ehci-hcd.c    — USB 2.0
                    ├── ohci-hcd.c    — USB 1.1
                    ├── xhci-hcd.c    — USB 3.0
                    └── dwc3/          — Synopsys DWC3（RK3588 使用）
                            ├── host.c  — Host 模式
                            └── gadget.c — Gadget 模式
```

**核心结构体匹配机制**：

```c
// include/linux/usb.h
struct usb_device {
    int devnum;                   /* 总线上的地址，1-127 */
    enum usb_device_state state;  /* ATTACHED / POWERED / DEFAULT / ADDRESS / CONFIGURED */
    struct usb_bus *bus;
    struct usb_device_descriptor descriptor;
    struct usb_host_config *config;       /* 所有配置数组 */
    struct usb_host_config *actconfig;    /* 当前激活配置 */
    struct usb_host_endpoint ep0;         /* 控制端点 */
    int maxchild;                 /* Hub 子端口数 */
    struct usb_device *children[USB_MAXCHILDREN];
    // ...
};

struct usb_interface {
    struct usb_host_interface *altsetting;    /* 所有备用设置 */
    struct usb_host_interface *cur_altsetting; /* 当前设置 */
    unsigned num_altsetting;
    struct usb_interface_descriptor *desc;      /* 当前描述符 */
    struct device dev;
    struct device *usb_dev;       /* 指向 usb_device */
    // ...
};

struct usb_driver {
    const char *name;
    int (*probe)(struct usb_interface *intf,
                 const struct usb_device_id *id);
    void (*disconnect)(struct usb_interface *intf);
    int (*suspend)(struct usb_interface *intf, pm_message_t message);
    int (*resume)(struct usb_interface *intf);
    const struct usb_device_id *id_table;
    struct device_driver driver;
};
```

**`usb_device_id` 匹配规则**：

```c
// include/linux/usb/mod_devicetable.h
struct usb_device_id {
    __u16 match_flags;            /* USB_DEVICE_ID_MATCH_* */
    __u16 idVendor;               /* 厂商 ID，如 0x0781 (SanDisk) */
    __u16 idProduct;              /* 产品 ID */
    __u16 bcdDevice_lo;           /* 设备版本号范围 */
    __u16 bcdDevice_hi;
    __u8 bDeviceClass;            /* 设备类 */
    __u8 bDeviceSubClass;
    __u8 bDeviceProtocol;
    __u8 bInterfaceClass;         /* 接口类（常用） */
    __u8 bInterfaceSubClass;
    __u8 bInterfaceProtocol;
    kernel_ulong_t driver_info;
};
```

**匹配源码（`drivers/usb/core/driver.c`）**：

```c
static int usb_match_device(struct usb_device *dev,
                            const struct usb_device_id *id)
{
    if ((id->match_flags & USB_DEVICE_ID_MATCH_VENDOR) &&
        id->idVendor != le16_to_cpu(dev->descriptor.idVendor))
        return 0;

    if ((id->match_flags & USB_DEVICE_ID_MATCH_PRODUCT) &&
        id->idProduct != le16_to_cpu(dev->descriptor.idProduct))
        return 0;

    if ((id->match_flags & USB_DEVICE_ID_MATCH_DEV_CLASS) &&
        id->bDeviceClass != dev->descriptor.bDeviceClass)
        return 0;

    // 接口匹配...
    return 1;
}

static int usb_match_one_id(struct usb_interface *interface,
                            const struct usb_device_id *id)
{
    struct usb_host_interface *intf;
    struct usb_device *dev;

    intf = interface->cur_altsetting;
    dev = interface_to_usbdev(interface);

    if (!usb_match_device(dev, id))
        return 0;

    if ((id->match_flags & USB_DEVICE_ID_MATCH_INT_CLASS) &&
        id->bInterfaceClass != intf->desc->bInterfaceClass)
        return 0;

    if ((id->match_flags & USB_DEVICE_ID_MATCH_INT_SUBCLASS) &&
        id->bInterfaceSubClass != intf->desc->bInterfaceSubClass)
        return 0;

    if ((id->match_flags & USB_DEVICE_ID_MATCH_INT_PROTOCOL) &&
        id->bInterfaceProtocol != intf->desc->bInterfaceProtocol)
        return 0;

    return 1;
}
```

**USB 描述符链组织**：

```c
// 读取描述符的标准控制传输
int usb_get_descriptor(struct usb_device *dev, unsigned char type,
                       unsigned char index, void *buf, int size);

// 设备描述符（固定 18 字节）
struct usb_device_descriptor {
    __u8  bLength;
    __u8  bDescriptorType;         /* USB_DT_DEVICE = 0x01 */
    __le16 bcdUSB;                 /* USB 版本，如 0x0200 = USB 2.0 */
    __u8  bDeviceClass;             /* 类代码 */
    __u8  bDeviceSubClass;
    __u8  bDeviceProtocol;
    __u8  bMaxPacketSize0;         /* EP0 最大包长 */
    __le16 idVendor;
    __le16 idProduct;
    // ...
} __attribute__ ((packed));

// 配置描述符
struct usb_config_descriptor {
    __u8  bLength;
    __u8  bDescriptorType;         /* USB_DT_CONFIG = 0x02 */
    __le16 wTotalLength;           /* 本配置所有描述符总长度 */
    __u8  bNumInterfaces;          /* 接口数量 */
    __u8  bConfigurationValue;     /* Set Configuration 参数 */
    __u8  iConfiguration;
    __u8  bmAttributes;
    __u8  bMaxPower;               /* 最大功耗，2mA 为单位 */
} __attribute__ ((packed));
```

**枚举流程（`drivers/usb/core/hub.c`）**：

```
hub_port_connect_change()          // 检测到端口状态变化
  └─> usb_alloc_dev()              // 创建 usb_device
  └─> hub_port_init()              // 分配地址、获取设备描述符
        ├─> usb_get_device_descriptor(dev, USB_DT_DEVICE_SIZE)
        └─> usb_new_device(dev)    // 进入设备层
              └─> usb_enumerate_device(dev)
                    ├─> usb_get_configuration(dev)    // 获取所有配置
                    ├─> usb_get_bos_descriptor(dev)  // USB 3.0 BOS
                    └─> device_add(&dev->dev)         // 触发 uevent，启动驱动匹配
                          └─> bus_probe_device(&dev->dev)
                                └─> usb_device_probe() 或 usb_interface_probe()
```

**URB 完整生命周期**：

```c
// 1. 分配 URB
struct urb *usb_alloc_urb(int iso_packets, gfp_t mem_flags);
// iso_packets: 同步传输的包数量（控制/批量/中断传 0）
// mem_flags: GFP_KERNEL / GFP_ATOMIC

// 2. 初始化（批量传输示例）
static void fill_bulk_urb(struct urb *urb,
                          struct usb_device *dev,
                          unsigned int pipe,          // usb_sndbulkpipe() / usb_rcvbulkpipe()
                          void *transfer_buffer,
                          int buffer_length,
                          usb_complete_t complete_fn,
                          void *context)
{
    urb->dev = dev;
    urb->pipe = pipe;
    urb->transfer_buffer = transfer_buffer;
    urb->transfer_buffer_length = buffer_length;
    urb->complete = complete_fn;
    urb->context = context;
    urb->setup_packet = NULL;      // 批量传输无 setup
}

// 3. 提交 URB
int usb_submit_urb(struct urb *urb, gfp_t mem_flags);
// 内部调用 HCD 的 endpoint_enqueue()
// 异步：立即返回 0 表示已入队，传输完成后触发 complete 回调

// 4. 完成回调（中断上下文）
static void my_urb_complete(struct urb *urb)
{
    switch (urb->status) {
    case 0:
        // 成功：urb->actual_length 包含实际传输字节
        break;
    case -ECONNRESET:   // usb_kill_urb() 导致
    case -ENOENT:       // usb_unlink_urb() 导致
    case -ESHUTDOWN:    // 设备断开
        break;
    default:
        // 其他错误处理
        break;
    }
    // 可在此重新提交 urb（对于连续数据采集）
}

// 5. 释放 URB
void usb_free_urb(struct urb *urb);
```

**必须使用 `usb_kill_urb()` 的场景**：

```c
// drivers/usb/core/urb.c
void usb_kill_urb(struct urb *urb)
{
    might_sleep();                    // <--- 会睡眠！不能在中断上下文调用
    usb_poison_urb(urb);              // 标记 urb 为不可重新提交
    usb_hcd_unlink_urb(urb, -ENOENT); // 强制从 HCD 队列移除
    wait_event(usb_kill_urb_queue, atomic_read(&urb->use_count) == 0);
    // 等待 URB 完全回收到核心层
}
```

**使用场景**：
1. **驱动卸载（`disconnect()`）**：必须等待所有已提交的 URB 完成，否则 `complete` 回调可能访问已释放的 `usb_interface` 或驱动私有数据。
2. **设备断开**：`usb_disconnect()` 内部调用 `usb_kill_all_urbs()` 清理。
3. ** suspend/resume**：系统挂起前必须终止正在进行的 URB，防止 DMA 在睡眠期间继续访问内存。

**注意**：`usb_kill_urb()` 会睡眠，因此只能在进程上下文调用。如果在中断上下文需要取消 URB，使用 `usb_unlink_urb()`（异步，不等待完成）。

**追问 1**：

"RK3588 使用 DWC3（Synopsys DesignWare USB3.0）控制器，支持 Host、Gadget 和 OTG 三种模式。请从源码角度解释 OTG 角色切换的流程，以及设备树中如何配置 `dr_mode`。"

**追问 1 回答**：

**DWC3 三种模式**：

```c
// drivers/usb/dwc3/core.h
enum dwc3_mode {
    DWC3_MODE_DEVICE,     /* Gadget 模式 */
    DWC3_MODE_HOST,       /* Host 模式 */
    DWC3_MODE_DRD,        /* Dual Role Device (OTG) */
};
```

**设备树配置（`arch/arm64/boot/dts/rockchip/rk3588.dtsi`）**：

```dts
&usbdrd3_0 {
    compatible = "rockchip,rk3588-dwc3", "snps,dwc3";
    reg = <0x0 0xfc000000 0x0 0x400000>;
    interrupts = <GIC_SPI 169 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru REF_CLK_USB3D0>, <&cru SUSPEND_CLK_USB3D0>,
             <&cru ACLK_USB3OTG0>, <&cru ACLK_USB3OTG0_SLV>,
             <&cru ACLK_USB3OTG0_MST>, <&cru PCLK_USB3OTG0>;
    clock-names = "ref", "suspend", "bus", "bus_sl", "bus_mst", "pclk";
    dr_mode = "otg";          /* <--- dual role */
    status = "disabled";
};
```

**OTG 角色切换源码流程（`drivers/usb/dwc3/drd.c`）**：

```c
// drivers/usb/dwc3/drd.c
static int dwc3_otg_update_role(struct dwc3 *dwc)
{
    enum usb_role new_role;

    // 1. 读取 ID 引脚和 VBUS 状态
    new_role = dwc3_get_role(dwc);

    if (new_role == dwc->current_role)
        return 0;

    // 2. 先停止当前模式
    if (dwc->current_role == USB_ROLE_HOST) {
        dwc3_host_exit(dwc);
    } else if (dwc->current_role == USB_ROLE_DEVICE) {
        dwc3_gadget_exit(dwc);
    }

    // 3. 启动新模式
    if (new_role == USB_ROLE_HOST) {
        dwc3_host_init(dwc);      // 初始化 xHCI Host
    } else if (new_role == USB_ROLE_DEVICE) {
        dwc3_gadget_init(dwc);    // 初始化 Gadget Function
    }

    dwc->current_role = new_role;
    return 0;
}
```

**ID 引脚与 VBUS 检测**：

- **ID = 0（接地）**：插入 OTG A 型插头（Host 端），控制器切换为 Host 模式，对外供电（VBUS 输出 5V）。
- **ID = 1（悬空）**：插入 OTG B 型插头（Device 端），控制器切换为 Device 模式，从 VBUS 取电。
- **VBUS 变化中断**：由 `extcon` 或 `gpio-charger` 子系统检测，通过 `usb_role_switch_set_role()` 通知 DWC3。

**Rockchip 定制层（`drivers/usb/dwc3/dwc3-rockchip.c`）**：

```c
static int dwc3_rockchip_otg_init(struct dwc3_rockchip *rockchip)
{
    struct extcon_dev *edev;

    // 注册 extcon 事件监听（检测 USB 线缆类型）
    rockchip->extcon = devm_extcon_dev_allocate(rockchip->dev,
                                                dwc3_rockchip_extcon_cable);
    devm_extcon_dev_register(rockchip->dev, rockchip->extcon);

    // 设置回调：当线缆插入/拔出时触发角色切换
    rockchip->event_nb.notifier_call = dwc3_rockchip_event_notifier;
    extcon_register_notifier(rockchip->extcon, EXTCON_USB,
                             &rockchip->event_nb);
    extcon_register_notifier(rockchip->extcon, EXTCON_USB_HOST,
                             &rockchip->event_nb);

    return 0;
}
```

**追问 2**：

"你在写一个 USB 摄像头（UVC）驱动，需要支持 ISOCHRONOUS 传输模式采集 MJPEG 视频流。请说明 ISOCHRONOUS URB 与普通 BULK URB 在初始化和完成处理上的关键区别，以及为什么视频流必须使用 ISOCHRONOUS。"

**追问 2 回答**：

**ISOCHRONOUS vs BULK URB 关键区别**：

```c
// include/linux/usb.h
struct urb {
    // 通用字段
    struct usb_device *dev;
    unsigned int pipe;
    int status;
    unsigned int transfer_flags;
    void *transfer_buffer;
    dma_addr_t transfer_dma;
    int transfer_buffer_length;
    int actual_length;

    // ISOCHRONOUS 特有
    int number_of_packets;        /* 本次 URB 包含的包数量 */
    int interval;                 /* 轮询间隔（微帧数） */
    struct usb_iso_packet_descriptor iso_frame_desc[0];  /* 变长数组 */
    // 每个 iso_frame_desc 描述一个包的期望长度、实际长度、状态
};

struct usb_iso_packet_descriptor {
    unsigned int offset;          /* 在 transfer_buffer 中的偏移 */
    unsigned int length;          /* 期望长度 */
    unsigned int actual_length;    /* 实际完成长度 */
    int status;                   /* 该包的独立状态 */
};
```

**初始化对比**：

```c
// BULK URB 初始化（简单）
usb_fill_bulk_urb(urb, dev, usb_rcvbulkpipe(dev, ep->bEndpointAddress),
                  buf, len, bulk_complete, ctx);
urb->transfer_flags |= URB_NO_TRANSFER_DMA_MAP;  // 使用 DMA

// ISOCHRONOUS URB 初始化（复杂）
struct urb *urb = usb_alloc_urb(num_packets, GFP_KERNEL);
urb->dev = dev;
urb->pipe = usb_rcvisocpipe(dev, ep->bEndpointAddress);
urb->transfer_buffer = buf;
urb->transfer_buffer_length = num_packets * packet_size;
urb->complete = isoc_complete;
urb->context = ctx;
urb->interval = ep->bInterval;           // 1, 2, 4, ... 微帧
urb->transfer_flags = URB_ISO_ASAP;    // 尽快开始，由核心分配起始帧号
urb->number_of_packets = num_packets;

// 必须为每个 packet 设置 offset 和 length
for (i = 0; i < num_packets; i++) {
    urb->iso_frame_desc[i].offset = i * packet_size;
    urb->iso_frame_desc[i].length = packet_size;
}
```

**完成处理对比**：

```c
// BULK 完成回调
static void bulk_complete(struct urb *urb)
{
    if (urb->status == 0) {
        // 整个 urb->transfer_buffer_length 都有效
        process_buffer(urb->transfer_buffer, urb->actual_length);
    }
    // 重新提交
    usb_submit_urb(urb, GFP_ATOMIC);
}

// ISOCHRONOUS 完成回调
static void isoc_complete(struct urb *urb)
{
    int i;

    for (i = 0; i < urb->number_of_packets; i++) {
        struct usb_iso_packet_descriptor *desc = &urb->iso_frame_desc[i];

        if (desc->status == 0) {
            // 该包成功：desc->actual_length 可能 < desc->length
            // ISO 允许丢包，不需要重传
            process_packet(urb->transfer_buffer + desc->offset,
                           desc->actual_length);
        } else {
            // 该包错误：-EXDEV (数据不足), -EPROTO (CRC 错误)
            // 视频流：直接丢弃该帧，不做重传
            mark_packet_lost(i);
        }
    }

    // 重新初始化 offset 并提交下一个 URB（双缓冲/环形缓冲）
    for (i = 0; i < urb->number_of_packets; i++) {
        urb->iso_frame_desc[i].offset = ...;
        urb->iso_frame_desc[i].length = packet_size;
    }
    usb_submit_urb(urb, GFP_ATOMIC);
}
```

**视频流必须使用 ISOCHRONOUS 的原因**：

1. **实时性保证**：ISOCHRONOUS 在 USB 协议层面预留固定带宽（每微帧 1/2/4/8 个事务），BULK 只能使用剩余带宽，无法保证帧率。

2. **容忍丢包**：视频流是时间敏感的，宁可丢帧也不重传。BULK 传输有 ACK/NAK 重传机制，延迟抖动大；ISO 无 ACK，固定速率发送。

3. **UVC 标准强制要求**：USB Video Class 规范规定视频流端点必须是 ISOCHRONOUS（可选 BULK，但 ISO 是默认且推荐）。

---

### Q4. 总线驱动对比与选型决策

**面试问题**：

"你在设计一个 RK3588 嵌入式产品，需要连接多种外设：PMIC、触摸屏、SPI Flash、USB 摄像头、传感器阵列。请从工程角度对比 I2C、SPI、UART、USB 的速率、距离、拓扑、引脚数、协议复杂度，给出总线选型决策表。然后详细分析三类总线冲突的排查方法：I2C 死锁（SDA/SCL 被拉低）、SPI 时序不匹配、USB 枚举失败。最后，给出 RK3588 的外设总线分配策略建议。"

**满分回答**：

**总线特性对比表**：

| 特性 | I2C | SPI | UART | USB |
|------|-----|-----|------|-----|
| **信号线数** | 2 (SDA+SCL) | 4+ (MOSI+MISO+SCK+CS*n) | 2 (TX+RX) | 2 (D+/D-) + 电源 |
| **拓扑** | 总线型，多主多从 | 星型，一主多从 | 点对点 | 树型，Host 集中控制 |
| **最大速率** | 3.4Mbps (Hs) / 1MHz (FM+) | 100MHz+ (取决于控制器) | 12Mbps (UART 上限约 12Mbps) | 480Mbps (USB2.0) / 5Gbps (USB3.0) |
| **典型距离** | < 1m (400KHz) / < 3m (100KHz) | < 30cm (板上) | < 15m (RS232) / 1200m (RS485) | < 5m (USB2.0) / 3m (USB3.0) |
| **地址/片选** | 7-bit/10-bit 地址 | GPIO/硬件片选 | 无 | 自动枚举分配 1-127 |
| **双工** | 半双工 | 全双工 | 全双工 | 半双工（时分） |
| **仲裁** | 硬件仲裁 (Wired-AND) | 无（单主） | 无 | Host 调度 |
| **协议复杂度** | 中等（ACK/仲裁/时钟拉伸） | 低（简单移位） | 低 | 高（枚举/描述符/URB/电源管理） |
| **功耗** | 低（开漏，可时钟拉伸休眠） | 中（推挽，持续时钟） | 低 | 中（差分信号，终端电阻） |
| **Linux 子系统** | `drivers/i2c/` | `drivers/spi/` | `drivers/tty/serial/` | `drivers/usb/core/` |

**总线选型决策表（RK3588 场景）**：

| 外设类型 | 推荐总线 | 理由 |
|----------|----------|------|
| PMIC (RK8602/RK806) | I2C0 | 标准接口，PMIC 仅支持 I2C/SPI，I2C 省引脚 |
| 触摸屏 (GT911/FT5x06) | I2C1 或 I2C4 | 触摸屏控制器原生 I2C，中断引脚单独 |
| SPI Flash (W25Q256) | SPI0 (FSPI/SPIM0) | 高吞吐，支持 Quad SPI，BootROM 默认从 SPI 启动 |
| 传感器阵列 (IMU+气压+光感) | I2C2 或 I2C3 | 多设备共享总线，地址不冲突即可 |
| USB 摄像头 (UVC) | USB3.0 Host | 高带宽，UVC 标准驱动，即插即用 |
| 调试串口 | UART2 (/Debug) | 固定用于 bootloader/kernel console |
| 高速 ADC / DAC | SPI1 | 全双工，时序精确可控 |
| 外接存储 (U 盘/SSD) | USB3.0 / SATA | 大容量，高吞吐 |

**何时选 I2C？**
- 引脚极度受限（只有 2 根线）
- 同一总线上挂多个低速设备（地址区分）
- 设备仅支持 I2C（如多数触摸屏、PMIC、EEPROM）
- 需要热插拔能力（I2C 比 SPI 更容易实现热插拔）

**何时选 SPI？**
- 高吞吐要求（Flash 启动、显示屏帧缓冲）
- 全双工实时传输（ADC 采样、FPGA 通信）
- 需要精确时序控制（每个 bit 的时钟沿可控）
- 片上距离（< 30cm），引脚数不是瓶颈

**何时选 USB？**
- 需要即插即用、用户可更换设备
- 高带宽（视频、大容量存储）
- 设备自带完整协议栈（UVC、MSC、CDC）
- 需要供电（USB 5V/3A，USB-PD 更高）

**总线冲突排查方法**：

**1. I2C 死锁（SDA/SCL 被拉低）**

```c
// 死锁原因：从机在传输中途拉低 SDA（时钟拉伸或卡死），
// 而主机复位后从机未释放 SDA
// 典型场景：从机未收到完整 STOP 条件，状态机卡住
```

**排查步骤**：

```bash
# 1. 检测总线电平
$ i2cdetect -l                    # 列出所有 I2C 总线
$ i2cdetect -y -r 0               # 扫描总线 0，-r 表示使用接收扫描

# 2. 查看内核日志
$ dmesg | grep i2c
# 常见错误："timeout", "arbitration lost", "NACK"

# 3. GPIO 方式恢复（紧急手段）
# 将 SDA/SCL 切换到 GPIO 模式，手动发送 9 个时钟脉冲
# 让从机完成当前字节，释放 SDA
```

**源码级修复（在控制器驱动中加入 bus recovery）**：

```c
// drivers/i2c/busses/i2c-rk3x.c
static int rk3x_i2c_recovery(struct i2c_adapter *adap)
{
    struct rk3x_i2c *i2c = adap->algo_data;
    int i;

    // 1. 禁用 I2C 控制器
    i2c_writel(i2c, 0, I2C_CON);

    // 2. 切换到 GPIO 模式（通过 pinctrl）
    pinctrl_select_state(i2c->pinctrl, i2c->pins_gpio);

    // 3. 手动发送 9 个 SCL 脉冲
    for (i = 0; i < 9; i++) {
        gpiod_set_value(i2c->scl_gpio, 1);
        udelay(5);  // 100KHz = 10us 周期
        gpiod_set_value(i2c->scl_gpio, 0);
        udelay(5);
    }

    // 4. 发送 STOP 条件（SDA 低 -> SCL 高 -> SDA 高）
    gpiod_set_value(i2c->sda_gpio, 0);
    gpiod_set_value(i2c->scl_gpio, 1);
    udelay(5);
    gpiod_set_value(i2c->sda_gpio, 1);

    // 5. 切回 I2C 功能
    pinctrl_select_state(i2c->pinctrl, i2c->pins_default);

    return 0;
}
```

**2. SPI 时序不匹配**

**排查清单**：
- 确认 CPOL/CPHA 与 datasheet 一致（示波器抓第一个 bit 的采样边沿）
- 确认 CS 低电平覆盖完整传输（`cs_change`、`SPI_CS_HIGH` 标志）
- 确认 `max_speed_hz` 不超过设备标称值（特别是长走线有信号完整性问题时需降速）
- 确认 GPIO CS 的 `gpio-hog` 或 pinctrl 没有冲突
- 确认 `spi-bits-per-word` 是设备支持的（8/16/32）

**3. USB 枚举失败**

```bash
# 排查步骤
$ dmesg | grep -i usb            # 查看枚举日志
$ lsusb -t                       # 查看拓扑树
$ lsusb -v -d 046d:             # 查看指定厂商设备描述符详情
$ cat /sys/kernel/debug/usb/devices   # 内核 debugfs 信息
```

**常见枚举失败原因**：
- **电源不足**：Hub 或端口电流限制，设备反复断开重连（dmesg 中 `usb usb1-port1: unable to enumerate USB device`）
- **信号完整性差**：USB3.0 走线过长或未做阻抗控制，降级到 USB2.0 或完全失败
- **描述符错误**：设备返回的描述符 `bLength`/`bDescriptorType` 非法，`usb_get_descriptor()` 解析失败
- **地址分配失败**：总线上已有 127 个设备，或 Hub 端口故障

**RK3588 外设总线分配策略建议**：

```dts
// arch/arm64/boot/dts/rockchip/rk3588-evb.dtsi

/* I2C0: 保留给 PMIC (RK806) —— 不可变更 */
&i2c0 {
    status = "okay";
    pinctrl-0 = <&i2c0m1_xfer>;
    clock-frequency = <400000>;   /* Fast Mode，PMIC 足够 */

    rk806: pmic@42 {
        compatible = "rockchip,rk806";
        reg = <0x42>;
        interrupt-parent = <&gpio0>;
        interrupts = <RK_PB7 IRQ_TYPE_LEVEL_LOW>;
        // ...
    };
};

/* I2C1: 触摸屏 + 加速度计 */
&i2c1 {
    status = "okay";
    pinctrl-0 = <&i2c1m2_xfer>;
    clock-frequency = <400000>;

    touchscreen@5d {
        compatible = "goodix,gt911";
        reg = <0x5d>;
        interrupt-parent = <&gpio3>;
        interrupts = <RK_PC0 IRQ_TYPE_EDGE_RISING>;
    };

    accelerometer@18 {
        compatible = "invensense,mpu6050";
        reg = <0x68>;
    };
};

/* I2C2: 环境传感器集群 */
&i2c2 {
    status = "okay";
    clock-frequency = <100000>;   /* Standard Mode，降低干扰 */

    light@23 { compatible = "avago,apds9960"; reg = <0x39>; };
    temp@48 { compatible = "ti,tmp102"; reg = <0x48>; };
    humidity@40 { compatible = "ti,hdc1080"; reg = <0x40>; };
};

/* SPI0: Boot Flash (Quad SPI) */
&spi0 {
    status = "okay";
    pinctrl-0 = <&spi0m2_cs0 &spi0m2_clk &spi0m2_miso &spi0m2_mosi>;
    max-freq = <100000000>;       /* 100MHz，FSPI 模式 */

    flash@0 {
        compatible = "jedec,spi-nor";
        reg = <0>;
        spi-max-frequency = <50000000>;
        spi-rx-bus-width = <4>;
        spi-tx-bus-width = <4>;
    };
};

/* SPI1: 显示屏 + 高速 ADC */
&spi1 {
    status = "okay";

    display@0 {
        compatible = "ilitek,ili9341";
        reg = <0>;
        spi-max-frequency = <30000000>;
        spi-cpol;
        spi-cpha;
        dc-gpios = <&gpio0 RK_PB5 GPIO_ACTIVE_HIGH>;
        reset-gpios = <&gpio0 RK_PB6 GPIO_ACTIVE_LOW>;
    };
};

/* USB3.0: 摄像头 + 外接存储 */
&usbdrd3_0 {
    status = "okay";
    dr_mode = "host";
};

&usbhost3_0 {
    status = "okay";
};
```

**追问 1**：

"你的产品在高温环境下出现 I2C 随机 NACK 错误，而常温正常。请从信号完整性和协议层面分析可能原因，并给出排查和缓解方案。"

**追问 1 回答**：

**高温导致 I2C NACK 的根因分析**：

1. **信号完整性劣化**：
   - 高温增加 PCB 走线电阻和寄生电容，降低信号边沿速率。
   - I2C 是开漏输出，依赖上拉电阻。高温下上拉电阻阻值漂移（薄膜电阻温度系数约 50-200 ppm/°C），上升沿变缓。
   - 当上升沿超过 I2C 协议规定的最大上升时间（Standard Mode: 1000ns, Fast Mode: 300ns），从机采样时 SDA 未稳定，导致误读或 NACK。

2. **时钟拉伸超时**：
   - 某些从机（如传感器）在高温下内部处理速度下降，需要更长时间处理数据，延长 SCL 拉伸时间。
   - Rockchip I2C 控制器有硬件超时（`I2C_CON_ACT2NAK` 或内部超时计数器），超时后自动发送 STOP，从机未完成处理返回 NACK。

3. **电平阈值漂移**：
   - SOC 和从机的 VIL/VIH 阈值随温度变化。若 I2C 高电平接近 `VIL(max)=0.3VDD` 或低电平接近 `VIH(min)=0.7VDD`，高温下噪声容限减小。

**排查步骤**：

```bash
# 1. 降低 clock-frequency 测试
# 在设备树中将 400KHz 降到 100KHz，观察 NACK 是否消失
# 若消失 -> 确认是信号完整性/时序问题

# 2. 调整上拉电阻
# 计算上升时间：t_rise ≈ 0.8473 * R_pullup * C_bus
# 例如：R=4.7K, C=50pF -> t_rise ≈ 200ns（Fast Mode 合格）
# 高温下 C 可能增加到 80pF，t_rise ≈ 320ns（超标）
# 解决方案：降低 R_pullup 到 2.2K，或增加总线驱动器（如 PCA9515）

# 3. 内核日志分析
$ dmesg | grep i2c
# 关注 "timeout" 和 "error -110" (ETIMEDOUT)
```

**缓解方案**：

```dts
&i2c1 {
    clock-frequency = <100000>;   /* 降速到 Standard Mode */
};
```

```c
// 在驱动中增加重试机制
static int my_i2c_read_reg(struct i2c_client *client, u8 reg, u8 *val)
{
    int ret, retry = 3;

    while (retry--) {
        ret = i2c_smbus_read_byte_data(client, reg);
        if (ret >= 0) {
            *val = ret;
            return 0;
        }
        if (ret == -ENXIO || ret == -ETIMEDOUT) {
            dev_warn(&client->dev, "I2C NACK/timeout, retry %d\n", retry);
            usleep_range(1000, 2000);  // 等待从机恢复
            continue;
        }
        return ret;  // 其他错误不重试
    }
    return -EIO;
}
```

**追问 2**：

"你的 RK3588 产品使用 USB OTG 口连接 PC 做 ADB 调试，同时需要连接 USB 摄像头采集图像。用户抱怨切换 ADB 和摄像头时经常失败。请分析可能原因并给出稳定的切换方案。"

**追问 2 回答**：

**切换失败根因分析**：

1. **角色切换竞争（Role Switch Race）**：
   - OTG 口从 Device 模式（ADB）切换到 Host 模式（接摄像头）时，需要：
     - 断开 Gadget 驱动（`usb_gadget_disconnect()`）
     - 释放 DWC3 Device 端资源
     - 初始化 xHCI Host 端
     - 重新枚举外设
   - 如果切换时用户快速插拔，DWC3 状态机可能卡在中间状态，`current_role` 与硬件实际模式不一致。

2. **VBUS 供电时序**：
   - Host 模式需要向外供电（5V VBUS），而 Device 模式从 VBUS 取电。
   - 如果角色切换时 VBUS 未稳定（如电容放电时间不足），摄像头可能因电压跌落而复位，导致枚举失败。

3. **电源管理冲突**：
   - RK3588 的 `usbdrd3_0` 在 suspend 时可能关闭 PHY 时钟，唤醒后需要重新初始化。
   - 如果 ADB 在唤醒过程中被强制断开，Gadget 驱动的 `composite_disconnect()` 与 Host 枚举并行执行。

**稳定切换方案**：

```c
// 方案 1：软件锁定角色（推荐用于固定场景）
// 在设备树中分离 ADB 和摄像头到不同 USB 口

// 方案 2：延时防抖 + 状态同步
// drivers/usb/dwc3/drd.c 中增加防抖逻辑

static void dwc3_drd_work(struct work_struct *work)
{
    struct dwc3 *dwc = container_of(work, struct dwc3, drd_work);
    enum usb_role role;

    // 防抖：等待 500ms 确保连接稳定
    msleep(500);

    role = dwc3_get_role(dwc);

    mutex_lock(&dwc->lock);
    if (role != dwc->current_role) {
        // 强制断开当前模式
        if (dwc->current_role == USB_ROLE_DEVICE)
            usb_gadget_disconnect(dwc->gadget);
        else if (dwc->current_role == USB_ROLE_HOST)
            usb_remove_root_hub(dwc->xhci);

        // 延时等待硬件完成
        msleep(200);

        // 切换到新模式
        dwc3_otg_update_role(dwc);
    }
    mutex_unlock(&dwc->lock);
}
```

```dts
// 方案 3：硬件分离（最稳定）
// RK3588 有两个 USB3.0 DRD 控制器 (usbdrd3_0, usbdrd3_1)
// usbdrd3_0 固定为 Host，接摄像头 Hub
// usbdrd3_1 固定为 Device，接 PC ADB

&usbdrd3_0 {
    dr_mode = "host";       /* 固定 Host */
    status = "okay";
};

&usbdrd3_1 {
    dr_mode = "peripheral"; /* 固定 Device */
    status = "okay";
};
```

**ADB 与摄像头共存方案（软件 USB Gadget ConfigFS）**：

```bash
# 如果必须使用单口，使用 ConfigFS 动态配置 Gadget
# 挂载 configfs
mount -t configfs none /sys/kernel/config

# 创建 Gadget
mkdir /sys/kernel/config/usb_gadget/g1
cd /sys/kernel/config/usb_gadget/g1

# 配置 VID/PID
echo 0x2207 > idVendor   # Rockchip
echo 0x0010 > idProduct

# 创建配置
mkdir configs/c.1
mkdir functions/ffs.adb
ln -s functions/ffs.adb configs/c.1/

# 绑定 UDC
echo fc000000.usb > UDC   # 绑定 DWC3
```

---

**文档信息**：
- 所属系列：嵌入式 Linux 设备驱动开发面试完全指南
- 分册：Part 3d — I2C/SPI/USB 总线驱动面试题库
- 题目数量：4 道
- 每题配套：满分回答 + 2 个追问及回答
- 内核版本参考：Linux 5.10 / 6.1
- SoC 参考：Rockchip RK3588
- 源码路径：`drivers/i2c/`、`drivers/spi/`、`drivers/usb/core/`、`drivers/usb/dwc3/`

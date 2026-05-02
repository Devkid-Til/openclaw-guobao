# Linux 嵌入式 SPI + I2C 面试指南 — Part 2b：SPI 核心源码走读

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从内核源码级理解 SPI 核心机制，建立从 `spi_sync()` 到硬件寄存器的完整调用链认知
> **深度要求**：不仅讲"是什么"，更讲"内核在哪一行代码、为什么这样实现"
> **源码基线**：Linux 6.x 内核 `drivers/spi/spi.c`、`drivers/spi/spi-rockchip.c`、`drivers/spi/spidev.c`、`include/linux/spi/spi.h`

---

## 0. 本部分知识结构

```
Controller 注册
    │
    ▼
┌─────────────────────────────────────────┐
│  drivers/spi/spi.c                      │
│  spi_register_controller()              │  ← controller 生命周期
│  spi_unregister_controller()            │
│  __spi_register_driver()                │  ← driver 生命周期
│  spi_sync() / spi_async()               │  ← 同步/异步传输
│  spi_transfer_one_message()             │  ← 核心消息泵
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  drivers/spi/spi-rockchip.c             │  ← Rockchip SPI 控制器驱动
│  rockchip_spi_probe()                   │  ← 控制器初始化
│  rockchip_spi_transfer_one()            │  ← 单次传输入口
│  rockchip_spi_prepare_irq()             │  ← PIO 模式 + 中断
│  rockchip_spi_prepare_dma()             │  ← DMA 模式
│  rockchip_spi_isr()                     │  ← 中断：TX/RX FIFO
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  drivers/spi/spidev.c — 用户态接口      │
│  spidev_open() / spidev_release()       │
│  spidev_ioctl() → SPI_IOC_MESSAGE       │  ← ioctl 分发
│  spidev_message() → spi_sync()          │  ← 用户态 → 内核态调用链
└─────────────────────────────────────────┘
```

---

## 1. include/linux/spi/spi.h — 核心数据结构

**文件定位**：`include/linux/spi/spi.h`（~1545 行）

这是整个 SPI 子系统的头文件，定义了所有核心数据结构、内联 helper 和外部符号声明。理解这些结构体是阅读后续源码的前提。

---

### 1.1 struct spi_device — SPI 从设备代理

**源码位置**：`spi.h:176`

```c
struct spi_device {
	struct device		dev;
	struct spi_controller	*controller;
	struct spi_controller	*master;	/* Compatibility layer */
	u32			max_speed_hz;
	u8			chip_select;
	u8			bits_per_word;
	bool			rt;
	u32			mode;			/* CPOL/CPHA/CS_HIGH/LSB_FIRST... */
	int			irq;
	void			*controller_state;
	void			*controller_data;
	char			modalias[SPI_NAME_SIZE];
	const char		*driver_override;
	struct gpio_desc	*cs_gpiod;		/* Chip select gpio desc */
	struct spi_delay	word_delay;
	struct spi_delay	cs_setup;
	struct spi_delay	cs_hold;
	struct spi_delay	cs_inactive;
	struct spi_statistics __percpu	*pcpu_statistics;
};
```

**关键字段解析**：

| 字段 | 含义 | 面试考点 |
|------|------|----------|
| `controller` / `master` | 指向所属的 SPI 控制器，`master` 为兼容旧 API 的别名 | 为什么保留两个指针？向后兼容 |
| `chip_select` | 片选编号，区分同一控制器下的多个从设备 | 与 `num_chipselect` 的关系 |
| `mode` | CPOL/CPHA/CS_HIGH/LSB_FIRST/SPI_3WIRE 等模式位 | 面试高频：CPOL/CPHA 4 种组合 |
| `bits_per_word` | 每字位数（常见 8/16），0 表示默认 8bit | 与 `spi_transfer.bits_per_word` 的覆盖关系 |
| `cs_gpiod` | GPIO 片选线的描述符 | 当控制器原生 CS 不够时，用 GPIO 扩展 |
| `max_speed_hz` | 该设备支持的最大时钟频率 | 与 `spi_transfer.speed_hz` 的覆盖关系 |

**模式位定义**（`include/uapi/linux/spi/spi.h`）：

```c
#define SPI_CPHA		0x01		/* clock phase */
#define SPI_CPOL		0x02		/* clock polarity */
#define SPI_MODE_0		(0|0)		/* (original MicroWire) */
#define SPI_MODE_1		(0|SPI_CPHA)
#define SPI_MODE_2		(SPI_CPOL|0)
#define SPI_MODE_3		(SPI_CPOL|SPI_CPHA)
#define SPI_CS_HIGH		0x04		/* chipselect active high? */
#define SPI_LSB_FIRST		0x08		/* per-word bits-on-wire */
#define SPI_3WIRE		0x10		/* SI/SO signals shared */
#define SPI_LOOP		0x20		/* loopback */
#define SPI_NO_CS		0x40		/* 1 dev/bus, no chipselect */
#define SPI_READY		0x80		/* slave pulls low to pause */
```

> **面试考点**：`SPI_CS_HIGH` 的物理意义是什么？
> 默认 CS 是低电平有效（active-low），`SPI_CS_HIGH` 表示该设备需要高电平有效（active-high）的片选。内核在 `spi_set_cs()` 中会根据此标志反转 GPIO 输出逻辑。

---

### 1.2 struct spi_transfer — 单次数据传输描述

**源码位置**：`spi.h:950`

```c
struct spi_transfer {
	const void	*tx_buf;
	void		*rx_buf;
	unsigned	len;

	dma_addr_t	tx_dma;
	dma_addr_t	rx_dma;
	struct sg_table tx_sg;
	struct sg_table rx_sg;

	unsigned	dummy_data:1;
	unsigned	cs_off:1;
	unsigned	cs_change:1;
	unsigned	tx_nbits:3;
	unsigned	rx_nbits:3;
	u8		bits_per_word;
	struct spi_delay	delay;
	struct spi_delay	cs_change_delay;
	struct spi_delay	word_delay;
	u32		speed_hz;
	u32		effective_speed_hz;
	unsigned int	ptp_sts_word_pre;
	unsigned int	ptp_sts_word_post;
	struct ptp_system_timestamp *ptp_sts;
	bool		timestamped;
	struct list_head transfer_list;
	u16		error;
};
```

**关键字段解析**：

| 字段 | 含义 | 面试考点 |
|------|------|----------|
| `tx_buf` / `rx_buf` | 发送/接收缓冲区指针 | `tx_buf == rx_buf` 是否合法？合法，用于 loopback 测试 |
| `len` | 传输字节数 | 必须 > 0 才会触发中断完成（Rockchip 驱动中明确检查） |
| `tx_dma` / `rx_dma` | DMA 物理地址 | 当 `spi_message.is_dma_mapped` 为 true 时由调用者提供 |
| `cs_change` | 本次 transfer 结束后是否翻转 CS | 用于同一 message 内多段传输的 CS 控制 |
| `bits_per_word` / `speed_hz` | 覆盖 `spi_device` 的默认值 | 允许同一 message 中不同 transfer 使用不同参数 |
| `tx_nbits` / `rx_nbits` | DUAL/QUAD 模式位宽 | `SPI_NBITS_SINGLE`/`DUAL`/`QUAD` |

> **面试考点**：`tx_buf` 和 `rx_buf` 同时为 NULL 会怎样？
> 在 `rockchip_spi_transfer_one()` 中会检查并返回 `-EINVAL`。对于 MicroWire 协议，其中一个必须为 NULL。

---

### 1.3 struct spi_message — 多段 SPI 事务

**源码位置**：`spi.h:1025`

```c
struct spi_message {
	struct list_head	transfers;
	struct spi_device	*spi;
	unsigned		is_dma_mapped:1;
	void			(*complete)(void *context);
	void			*context;
	unsigned		frame_length;
	unsigned		actual_length;
	int			status;
	struct list_head	queue;
	void			*state;
	struct list_head	resources;
	bool			prepared;
};
```

**设计哲学**：

一个 `spi_message` 代表一个**原子性**的多段 SPI 事务。原子性体现在：
1. **总线独占**：该 message 执行期间，同一 SPI 总线上不能有其他 message 穿插
2. **CS 保持**：整个 message 期间 CS 保持有效（除非某 transfer 设置了 `cs_change`）
3. **FIFO 顺序**：发给同一 `spi_device` 的 message 严格按 FIFO 顺序执行

**关键字段**：

| 字段 | 含义 |
|------|------|
| `transfers` | `spi_transfer` 链表，按顺序执行 |
| `complete` / `context` | 异步完成回调（`spi_async()` 时使用） |
| `frame_length` | message 中所有 transfer 的总字节数 |
| `actual_length` | 实际成功传输的字节数 |
| `status` | 0 表示成功，负 errno 表示失败 |
| `is_dma_mapped` | 调用者已提供 DMA 地址，内核不再做 dma_map |

**Helper 宏**（`spi.h`）：

```c
static inline void spi_message_init(struct spi_message *m)
{
	memset(m, 0, sizeof *m);
	spi_message_init_no_memset(m);
}

static inline void
spi_message_add_tail(struct spi_transfer *t, struct spi_message *m)
{
	list_add_tail(&t->transfer_list, &m->transfers);
}
```

> **面试考点**：为什么 `spi_message` 是原子的，而 `spi_transfer` 不是？
> `spi_transfer` 只是 message 内的一个段，同一 message 的多个 transfer 之间 CS 可能保持（由 `cs_change` 控制），但不同 message 之间 CS 必定释放并重新断言。内核通过 `spi_message` 级别的排队保证总线独占。

---

### 1.4 struct spi_controller — SPI 控制器（Master/Slave）

**源码位置**：`spi.h:487`

```c
struct spi_controller {
	struct device	dev;
	struct list_head list;
	s16		bus_num;
	u16		num_chipselect;
	u16		dma_alignment;
	u32		mode_bits;
	u32		bits_per_word_mask;
	u32		min_speed_hz;
	u32		max_speed_hz;
	u16		flags;
	bool		slave;

	/* I/O mutex */
	struct mutex		io_mutex;
	struct mutex		add_lock;
	spinlock_t		bus_lock_spinlock;
	struct mutex		bus_lock_mutex;
	bool			bus_lock_flag;

	/* Controller methods */
	int	(*setup)(struct spi_device *spi);
	int	(*transfer)(struct spi_device *spi, struct spi_message *mesg);
	void	(*cleanup)(struct spi_device *spi);
	bool	(*can_dma)(struct spi_controller *ctlr, struct spi_device *spi,
			   struct spi_transfer *xfer);

	/* Queued transfer mechanism */
	bool				queued;
	struct kthread_worker		*kworker;
	struct kthread_work		pump_messages;
	spinlock_t			queue_lock;
	struct list_head		queue;
	struct spi_message		*cur_msg;

	int (*prepare_transfer_hardware)(struct spi_controller *ctlr);
	int (*transfer_one_message)(struct spi_controller *ctlr, struct spi_message *mesg);
	int (*unprepare_transfer_hardware)(struct spi_controller *ctlr);
	int (*prepare_message)(struct spi_controller *ctlr, struct spi_message *message);
	int (*unprepare_message)(struct spi_controller *ctlr, struct spi_message *message);
	void (*set_cs)(struct spi_device *spi, bool enable);
	int (*transfer_one)(struct spi_controller *ctlr, struct spi_device *spi,
			    struct spi_transfer *transfer);
	void (*handle_err)(struct spi_controller *ctlr, struct spi_message *message);

	/* DMA channels */
	struct dma_chan	*dma_tx;
	struct dma_chan	*dma_rx;

	/* GPIO chip select */
	struct gpio_desc	**cs_gpiods;
	bool			use_gpio_descriptors;
	...
};
```

**Controller 方法分类**：

| 方法 | 类型 | 说明 |
|------|------|------|
| `setup()` | 配置 | 设置设备的 mode、bits_per_word、speed_hz |
| `transfer()` | 旧 API | 直接处理 message（不睡眠，仅入队），已废弃 |
| `transfer_one_message()` | 新 API | 处理单个 message（可睡眠） |
| `transfer_one()` | 新 API | 处理单个 transfer（由 core 的 `spi_transfer_one_message()` 调用） |
| `prepare_message()` / `unprepare_message()` | 新 API | message 前后钩子 |
| `set_cs()` | 新 API | 控制片选信号 |
| `can_dma()` | 新 API | 判断某 transfer 是否适合用 DMA |
| `handle_err()` | 新 API | 传输错误恢复 |

> **面试考点**：`transfer()` 和 `transfer_one_message()` 的区别？
> `transfer()` 是旧 API，要求驱动自己实现消息队列管理，已标记为 deprecated。`transfer_one_message()` 是新 API，驱动只需实现单次 message 的处理，队列管理由 core 的 `spi_transfer_one_message()` 和 kthread worker 完成。

---

### 1.5 struct spi_driver — SPI 协议驱动

**源码位置**：`spi.h:293`

```c
struct spi_driver {
	const struct spi_device_id	*id_table;
	int				(*probe)(struct spi_device *spi);
	void				(*remove)(struct spi_device *spi);
	void				(*shutdown)(struct spi_device *spi);
	struct device_driver		driver;
};
```

**与 platform_driver 的对比**：

| 特性 | spi_driver | platform_driver |
|------|-----------|-----------------|
| 匹配机制 | `modalias` / `of_compatible` / `id_table` | `compatible` |
| 总线类型 | `spi_bus_type` | `platform_bus_type` |
| probe 参数 | `struct spi_device *` | `struct platform_device *` |
| 注册接口 | `spi_register_driver()` | `platform_driver_register()` |

> **面试考点**：为什么 SPI 驱动叫 "protocol driver"？
> 因为它通过 SPI message 与硬件交互，不直接操作 SPI 控制器寄存器。控制器寄存器操作由底层的 "controller driver"（如 `spi-rockchip.c`）负责。

---

## 2. drivers/spi/spi.c — SPI 核心层

**文件定位**：`drivers/spi/spi.c`（~4530 行）

这是 SPI 子系统的核心，负责 controller 注册、driver 注册、消息队列管理、同步/异步传输 API。

---

### 2.1 spi_register_controller() — Controller 注册

**源码位置**：`spi.c:3062`

```c
int spi_register_controller(struct spi_controller *ctlr)
{
	struct device		*dev = ctlr->dev.parent;
	struct boardinfo	*bi;
	int			status;
	int			id, first_dynamic;

	if (!dev)
		return -ENODEV;

	/* 检查 controller 是否实现了必要的 ops */
	status = spi_controller_check_ops(ctlr);
	if (status)
		return status;
```

**注册流程**（代码展开）：

```
spi_register_controller()
    │
    ├── 1. spi_controller_check_ops() — 检查 ops 合法性
    │      - 若 mem_ops 存在，必须有 exec_op
    │      - 否则必须有 transfer() / transfer_one() / transfer_one_message() 之一
    │
    ├── 2. 分配 bus_num（总线号）
    │      - 固定总线号：ctlr->bus_num >= 0，直接分配
    │      - 设备树 alias：of_alias_get_id(of_node, "spi")
    │      - 动态分配：idr_alloc(&spi_master_idr, ...)
    │
    ├── 3. device_add(&ctlr->dev) — 注册到设备模型
    │      - dev_name = "spi%u"（如 spi0、spi1）
    │
    ├── 4. 若使用 GPIO CS，调用 spi_get_gpio_descs()
    │      - 自动设置 SPI_CS_HIGH 支持
    │
    ├── 5. 初始化消息队列（queued driver）
    │      - 若 ctlr->transfer 存在 → deprecated，不初始化队列
    │      - 若 ctlr->transfer_one 或 transfer_one_message 存在
    │        → spi_controller_initialize_queue()
    │
    ├── 6. 注册 per-cpu statistics
    │
    ├── 7. 扫描并注册设备树/ACPI 中的 spi_device
    │      - of_register_spi_devices(ctlr)
    │      - acpi_register_spi_devices(ctlr)
    │
    └── 8. 匹配 boardinfo（遗留的 board file 方式）
           - spi_match_controller_to_boardinfo()
```

**spi_controller_check_ops()**（`spi.c:3019`）：

```c
static int spi_controller_check_ops(struct spi_controller *ctlr)
{
	if (ctlr->mem_ops) {
		if (!ctlr->mem_ops->exec_op)
			return -EINVAL;
	} else if (!ctlr->transfer && !ctlr->transfer_one &&
		   !ctlr->transfer_one_message) {
		return -EINVAL;
	}
	return 0;
}
```

> **面试考点**：为什么 `spi_register_controller()` 要求 `num_chipselect > 0`？
> 即使只有一个从设备，也至少需要 1 个 CS。内核在注册时会检查 `!ctlr->num_chipselect`，若为 0 则返回 `-EINVAL`。这是为了防止驱动忘记配置 CS 数量。

---

### 2.2 spi_unregister_controller() — Controller 注销

**源码位置**：`spi.c:3260`

```c
void spi_unregister_controller(struct spi_controller *ctlr)
{
	int id = ctlr->bus_num;

	/* 1. 注销所有子设备 */
	device_for_each_child(&ctlr->dev, NULL, __unregister);

	/* 2. 销毁消息队列 */
	if (ctlr->queued) {
		if (spi_destroy_queue(ctlr))
			dev_err(&ctlr->dev, "queue remove failed\n");
	}

	/* 3. 从全局列表移除 */
	mutex_lock(&board_lock);
	list_del(&ctlr->list);
	mutex_unlock(&board_lock);

	/* 4. 从设备模型注销 */
	device_del(&ctlr->dev);

	/* 5. 释放 bus id */
	mutex_lock(&board_lock);
	idr_remove(&spi_master_idr, id);
	mutex_unlock(&board_lock);
}
```

**关键设计**：注销顺序必须是 **先子设备后 controller**，否则子设备还在使用 controller 的资源会导致 use-after-free。

---

### 2.3 __spi_register_driver() — Driver 注册

**源码位置**：`spi.c:468`

```c
int __spi_register_driver(struct module *owner, struct spi_driver *sdrv)
{
	sdrv->driver.owner = owner;
	sdrv->driver.bus = &spi_bus_type;

	/* 检查 OF match table 与 id_table 的一致性 */
	if (sdrv->driver.of_match_table) {
		const struct of_device_id *of_id;
		for (of_id = sdrv->driver.of_match_table; of_id->compatible[0]; of_id++) {
			const char *of_name;
			of_name = strnchr(of_id->compatible, sizeof(of_id->compatible), ',');
			if (of_name)
				of_name++;
			else
				of_name = of_id->compatible;

			if (sdrv->id_table) {
				const struct spi_device_id *spi_id;
				spi_id = spi_match_id(sdrv->id_table, of_name);
				if (spi_id)
					continue;
			} else {
				if (strcmp(sdrv->driver.name, of_name) == 0)
					continue;
			}
			pr_warn("SPI driver %s has no spi_device_id for %s\n",
				sdrv->driver.name, of_id->compatible);
		}
	}

	return driver_register(&sdrv->driver);
}
```

**设计意图**：
- SPI 子系统使用 `spi:` 前缀的 modalias 进行模块自动加载
- 设备树中的 `compatible` 字符串需要与 `spi_device_id` 或 `driver.name` 匹配，否则模块自动加载会失败
- 内核在这里做一致性检查，提前 warn 开发者

**宏封装**（`spi.h`）：

```c
#define spi_register_driver(driver) \
	__spi_register_driver(THIS_MODULE, driver)

static inline void spi_unregister_driver(struct spi_driver *sdrv)
{
	if (sdrv)
		driver_unregister(&sdrv->driver);
}
```

---

### 2.4 spi_sync() — 同步传输

**源码位置**：`spi.c:4141`

```c
int spi_sync(struct spi_device *spi, struct spi_message *message)
{
	int ret;

	mutex_lock(&spi->controller->bus_lock_mutex);
	ret = __spi_sync(spi, message);
	mutex_unlock(&spi->controller->bus_lock_mutex);

	return ret;
}
EXPORT_SYMBOL_GPL(spi_sync);
```

**__spi_sync() 内部实现**（`spi.c:4087`）：

```c
static int __spi_sync(struct spi_device *spi, struct spi_message *message)
{
	DECLARE_COMPLETION_ONSTACK(done);
	int status;
	struct spi_controller *ctlr = spi->controller;

	status = __spi_validate(spi, message);
	if (status != 0)
		return status;

	message->spi = spi;

	/* 统计 */
	SPI_STATISTICS_INCREMENT_FIELD(ctlr->pcpu_statistics, spi_sync);
	SPI_STATISTICS_INCREMENT_FIELD(spi->pcpu_statistics, spi_sync);

	/*
	 * 优化路径：若队列为空且 controller 不要求强制异步，
	 * 直接在当前上下文执行，避免上下文切换开销
	 */
	if (READ_ONCE(ctlr->queue_empty) && !ctlr->must_async) {
		message->actual_length = 0;
		message->status = -EINPROGRESS;

		SPI_STATISTICS_INCREMENT_FIELD(..., spi_sync_immediate);

		__spi_transfer_message_noqueue(ctlr, message);
		return message->status;
	}

	/* 标准路径：入队 + 等待完成 */
	message->complete = spi_complete;
	message->context = &done;
	status = spi_async_locked(spi, message);
	if (status == 0) {
		wait_for_completion(&done);
		status = message->status;
	}
	message->context = NULL;

	return status;
}
```

**调用链**：

```
spi_sync(spi, msg)
    ├── __spi_sync()
    │      ├── __spi_validate() — 参数合法性检查
    │      ├── 快速路径：queue_empty && !must_async
    │      │      └── __spi_transfer_message_noqueue()
    │      │             └── ctlr->transfer_one_message() [驱动实现]
    │      └── 标准路径：spi_async_locked()
    │             └── __spi_async()
    │                    └── ctlr->transfer() [旧 API] 或 spi_queued_transfer() [新 API]
    │                           └── kthread worker → spi_pump_messages()
    │                                  └── spi_transfer_one_message()
    │                                         └── ctlr->transfer_one() [驱动实现]
    └── wait_for_completion() [标准路径]
```

> **面试考点**：`spi_sync()` 的 "immediate" 优化路径是什么场景？
> 当队列为空且 controller 没有设置 `must_async` 时，`spi_sync()` 直接在当前上下文调用 `__spi_transfer_message_noqueue()`，避免了 `spi_async()` → kthread worker → `wait_for_completion()` 的上下文切换开销。这对低延迟场景（如传感器轮询）非常重要。

---

### 2.5 spi_async() — 异步传输

**源码位置**：`spi.c:3967`

```c
int spi_async(struct spi_device *spi, struct spi_message *message)
{
	struct spi_controller *ctlr = spi->controller;
	int ret;
	unsigned long flags;

	ret = __spi_validate(spi, message);
	if (ret != 0)
		return ret;

	spin_lock_irqsave(&ctlr->bus_lock_spinlock, flags);

	if (ctlr->bus_lock_flag)
		ret = -EBUSY;
	else
		ret = __spi_async(spi, message);

	spin_unlock_irqrestore(&ctlr->bus_lock_spinlock, flags);

	return ret;
}
EXPORT_SYMBOL_GPL(spi_async);
```

**__spi_async() 内部实现**（`spi.c:3907`）：

```c
static int __spi_async(struct spi_device *spi, struct spi_message *message)
{
	struct spi_controller *ctlr = spi->controller;
	struct spi_transfer *xfer;

	/* 不支持常规 transfer 的 controller（仅支持 spi-mem）返回 ENOTSUPP */
	if (!ctlr->transfer)
		return -ENOTSUPP;

	message->spi = spi;

	/* 统计 */
	SPI_STATISTICS_INCREMENT_FIELD(ctlr->pcpu_statistics, spi_async);
	SPI_STATISTICS_INCREMENT_FIELD(spi->pcpu_statistics, spi_async);

	/* PTP 时间戳预处理 */
	if (!ctlr->ptp_sts_supported) {
		list_for_each_entry(xfer, &message->transfers, transfer_list) {
			xfer->ptp_sts_word_pre = 0;
			ptp_read_system_prets(xfer->ptp_sts);
		}
	}

	return ctlr->transfer(spi, message);
}
```

**关键设计点**：

1. **bus_lock_spinlock**：保护 `bus_lock_flag`，实现 SPI 总线独占锁
2. **`ctlr->transfer()`**：对于 queued driver，这是 `spi_queued_transfer()`，将 message 加入 kthread worker 的队列
3. **完成回调**：`message->complete` 在 kthread worker 或中断上下文中调用，**不能睡眠**

---

### 2.6 spi_transfer_one_message() — 核心消息泵

**源码位置**：`spi.c:1476`

这是内核为使用 `transfer_one()` API 的驱动提供的**默认 message 处理实现**。驱动只需实现 `transfer_one()`，队列管理和 CS 控制由 core 完成。

```c
static int spi_transfer_one_message(struct spi_controller *ctlr,
				    struct spi_message *msg)
{
	struct spi_transfer *xfer;
	bool keep_cs = false;
	int ret = 0;
	...

	/* 1. 断言 CS（第一个 transfer 的 cs_off 决定初始状态） */
	xfer = list_first_entry(&msg->transfers, struct spi_transfer, transfer_list);
	spi_set_cs(msg->spi, !xfer->cs_off, false);

	/* 2. 遍历所有 transfer */
	list_for_each_entry(xfer, &msg->transfers, transfer_list) {
		trace_spi_transfer_start(msg, xfer);

		if ((xfer->tx_buf || xfer->rx_buf) && xfer->len) {
			reinit_completion(&ctlr->xfer_completion);

fallback_pio:
			spi_dma_sync_for_device(ctlr, xfer);

			/* 3. 调用驱动的 transfer_one() */
			ret = ctlr->transfer_one(ctlr, msg->spi, xfer);
			if (ret < 0) {
				/* DMA fallback 到 PIO */
				if (ctlr->cur_msg_mapped &&
				   (xfer->error & SPI_TRANS_FAIL_NO_START)) {
					__spi_unmap_msg(ctlr, msg);
					ctlr->fallback = true;
					xfer->error &= ~SPI_TRANS_FAIL_NO_START;
					goto fallback_pio;
				}
				goto out;
			}

			/* 4. 若 transfer_one() 返回 >0，等待完成 */
			if (ret > 0) {
				ret = spi_transfer_wait(ctlr, msg, xfer);
				if (ret < 0)
					msg->status = ret;
			}

			spi_dma_sync_for_cpu(ctlr, xfer);
		}

		/* 5. 处理 transfer 间的 delay */
		if (msg->status != -EINPROGRESS)
			goto out;

		if (list_is_last(&xfer->transfer_list, &msg->transfers)) {
			/* 最后一个 transfer */
			keep_cs = !xfer->cs_change;
		} else {
			if (xfer->cs_change) {
				/* 翻转 CS */
				spi_set_cs(msg->spi, false, false);
				spi_delay_exec(&xfer->cs_change_delay, xfer);
				spi_set_cs(msg->spi, true, false);
			}
			spi_delay_exec(&xfer->delay, xfer);
		}

		trace_spi_transfer_stop(msg, xfer);
	}

out:
	/* 6. 释放 CS */
	spi_set_cs(msg->spi, keep_cs, true);
	...
	spi_finalize_current_message(ctlr);
	return ret;
}
```

**transfer_one() 返回值语义**：

| 返回值 | 含义 |
|--------|------|
| 0 | 传输已完成（同步完成，无需等待） |
| >0 | 传输已启动，需要等待完成（通过 `spi_transfer_wait()`） |
| <0 | 传输失败，错误码 |

> **面试考点**：`spi_transfer_one_message()` 中的 `fallback_pio` 是什么机制？
> 当 DMA 映射失败或 `transfer_one()` 返回 `SPI_TRANS_FAIL_NO_START` 时，core 会 unmap DMA buffer，设置 `ctlr->fallback = true`，然后重新用 PIO 模式执行同一次 transfer。这是内核的容错设计，确保传输最终能完成。

---

### 2.7 spi_controller_initialize_queue() — 队列初始化

**源码位置**：`spi.c:2163`

```c
static int spi_controller_initialize_queue(struct spi_controller *ctlr)
{
	int ret;

	/* 设置默认的 transfer 入口 */
	ctlr->transfer = spi_queued_transfer;

	/* 若驱动未提供 transfer_one_message，使用 core 的默认实现 */
	if (!ctlr->transfer_one_message)
		ctlr->transfer_one_message = spi_transfer_one_message;

	/* 初始化并启动 kthread worker */
	ret = spi_init_queue(ctlr);
	if (ret) { ... }
	ctlr->queued = true;

	ret = spi_start_queue(ctlr);
	if (ret) { ... }

	return 0;
}
```

**队列机制**：
- `kthread_worker` + `kthread_work`（`pump_messages`）实现后台消息泵
- `spi_queued_transfer()` 将 message 加入 `ctlr->queue`
- kthread 调用 `__spi_pump_messages()` → `ctlr->transfer_one_message()`

---

## 3. drivers/spi/spi-rockchip.c — Rockchip SPI 控制器驱动

**文件定位**：`drivers/spi/spi-rockchip.c`（~1086 行）

这是 RK3588 平台上 SPI 控制器的驱动实现。RK SPI IP 基于 Synopsys DesignWare SSI 核心，寄存器布局与 DW APB SSI 兼容。

---

### 3.1 寄存器定义

```c
/* SPI register offsets */
#define ROCKCHIP_SPI_CTRLR0		0x0000
#define ROCKCHIP_SPI_CTRLR1		0x0004
#define ROCKCHIP_SPI_SSIENR		0x0008
#define ROCKCHIP_SPI_SER		0x000c
#define ROCKCHIP_SPI_BAUDR		0x0010
#define ROCKCHIP_SPI_TXFTLR		0x0014
#define ROCKCHIP_SPI_RXFTLR		0x0018
#define ROCKCHIP_SPI_TXFLR		0x001c
#define ROCKCHIP_SPI_RXFLR		0x0020
#define ROCKCHIP_SPI_SR			0x0024
#define ROCKCHIP_SPI_IMR		0x002c
#define ROCKCHIP_SPI_ISR		0x0030
#define ROCKCHIP_SPI_RISR		0x0034
#define ROCKCHIP_SPI_ICR		0x0038
#define ROCKCHIP_SPI_DMACR		0x003c
#define ROCKCHIP_SPI_DMATDLR		0x0040
#define ROCKCHIP_SPI_DMARDLR		0x0044
#define ROCKCHIP_SPI_TXDR		0x0400	/* TX FIFO */
#define ROCKCHIP_SPI_RXDR		0x0800	/* RX FIFO */
```

**CTRLR0 位域**：

| 位域 | 偏移 | 说明 |
|------|------|------|
| DFS | 0 | 数据帧大小：4bit/8bit/16bit |
| CFS | 2 | 控制帧大小 |
| SCPH | 6 | 时钟相位（CPHA） |
| SCPOL | 7 | 时钟极性（CPOL） |
| CSM | 8 | CS 管理模式 |
| SSD | 10 | SS 激活到 SCLK 激活的延迟 |
| EM | 11 | 大小端 |
| FBM | 12 | 首 bit 方向（MSB/LSB） |
| BHT | 13 | AHB 传输位宽（16bit/8bit） |
| RSD | 14 | RX 采样延迟（0~3 个spiclk周期） |
| FRF | 16 | 帧格式（SPI/SSP/Microwire） |
| XFM | 18 | 传输模式（TX/RX/TXRX） |
| OPM | 20 | 操作模式（Master/Slave） |

> **面试考点**：`RSD`（RX Sample Delay）的作用是什么？
> 当 SPI 时钟频率很高时，从 MISO 引脚采样数据可能存在 setup/hold 时间不足的问题。`RSD` 允许将采样点延迟若干个 `spiclk` 周期，以补偿 PCB 走线延迟和从设备输出延迟。RK3588 上可通过设备树 `rx-sample-delay-ns` 属性配置。

---

### 3.2 rockchip_spi_probe() — 控制器初始化

**源码位置**：`spi-rockchip.c:750`

```c
static int rockchip_spi_probe(struct platform_device *pdev)
{
	int ret;
	struct rockchip_spi *rs;
	struct spi_controller *ctlr;
	struct resource *mem;
	struct device_node *np = pdev->dev.of_node;
	u32 rsd_nsecs, num_cs;
	bool slave_mode;

	/* 1. 判断 slave 模式 */
	slave_mode = of_property_read_bool(np, "spi-slave");

	/* 2. 分配 controller */
	if (slave_mode)
		ctlr = spi_alloc_slave(&pdev->dev, sizeof(struct rockchip_spi));
	else
		ctlr = spi_alloc_master(&pdev->dev, sizeof(struct rockchip_spi));

	/* 3. 获取并映射寄存器 */
	mem = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	rs->regs = devm_ioremap_resource(&pdev->dev, mem);

	/* 4. 获取并启用时钟 */
	rs->apb_pclk = devm_clk_get(&pdev->dev, "apb_pclk");
	rs->spiclk = devm_clk_get(&pdev->dev, "spiclk");
	clk_prepare_enable(rs->apb_pclk);
	clk_prepare_enable(rs->spiclk);

	/* 5. 获取中断 */
	ret = platform_get_irq(pdev, 0);
	devm_request_threaded_irq(&pdev->dev, ret, rockchip_spi_isr, NULL,
				  IRQF_ONESHOT, dev_name(&pdev->dev), ctlr);

	/* 6. 读取 FIFO 深度 */
	rs->fifo_len = get_fifo_len(rs);

	/* 7. 配置 controller 参数 */
	ctlr->auto_runtime_pm = true;
	ctlr->bus_num = pdev->id;
	ctlr->mode_bits = SPI_CPOL | SPI_CPHA | SPI_LOOP | SPI_LSB_FIRST;
	ctlr->bits_per_word_mask = SPI_BPW_MASK(16) | SPI_BPW_MASK(8) | SPI_BPW_MASK(4);
	ctlr->min_speed_hz = rs->freq / BAUDR_SCKDV_MAX;
	ctlr->max_speed_hz = min(rs->freq / BAUDR_SCKDV_MIN, MAX_SCLK_OUT);

	/* 8. 注册 controller 方法 */
	ctlr->setup = rockchip_spi_setup;
	ctlr->set_cs = rockchip_spi_set_cs;
	ctlr->transfer_one = rockchip_spi_transfer_one;
	ctlr->max_transfer_size = rockchip_spi_max_transfer_size;
	ctlr->handle_err = rockchip_spi_handle_err;

	/* 9. 申请 DMA 通道 */
	ctlr->dma_tx = dma_request_chan(rs->dev, "tx");
	ctlr->dma_rx = dma_request_chan(rs->dev, "rx");
	if (ctlr->dma_tx && ctlr->dma_rx) {
		rs->dma_addr_tx = mem->start + ROCKCHIP_SPI_TXDR;
		rs->dma_addr_rx = mem->start + ROCKCHIP_SPI_RXDR;
		ctlr->can_dma = rockchip_spi_can_dma;
	}

	/* 10. 注册 controller */
	ret = devm_spi_register_controller(&pdev->dev, ctlr);
}
```

**调用链**：

```
platform_driver_probe()
    └── rockchip_spi_probe()
            ├── spi_alloc_master() / spi_alloc_slave()
            │      └── 分配 spi_controller + 驱动私有数据 rockchip_spi
            ├── devm_ioremap_resource() — 映射寄存器
            ├── devm_clk_get() + clk_prepare_enable() — 时钟
            ├── platform_get_irq() + devm_request_threaded_irq() — 中断
            ├── get_fifo_len() — 探测 FIFO 深度
            ├── dma_request_chan() — DMA 通道
            └── devm_spi_register_controller()
                   └── spi_register_controller()
                          └── spi_controller_initialize_queue()
                                 └── 启动 kthread worker
```

> **面试考点**：`devm_spi_register_controller()` 和 `spi_register_controller()` 的区别？
> `devm_` 版本使用 devres 机制，controller 会在 `pdev` 被释放时自动注销。非 `devm_` 版本需要驱动在 `remove()` 中手动调用 `spi_unregister_controller()`。Rockchip 驱动使用 `devm_` 版本，简化了错误处理路径。

---

### 3.3 rockchip_spi_transfer_one() — 单次传输入口

**源码位置**：`spi-rockchip.c:666`

```c
static int rockchip_spi_transfer_one(struct spi_controller *ctlr,
				     struct spi_device *spi,
				     struct spi_transfer *xfer)
{
	struct rockchip_spi *rs = spi_controller_get_devdata(ctlr);
	int ret;
	bool use_dma;

	/* 零长度传输不会触发完成中断 */
	if (!xfer->len) {
		spi_finalize_current_transfer(ctlr);
		return 1;
	}

	/* 检查硬件是否空闲 */
	WARN_ON(readl_relaxed(rs->regs + ROCKCHIP_SPI_SSIENR) &&
		(readl_relaxed(rs->regs + ROCKCHIP_SPI_SR) & SR_BUSY));

	/* 必须有 tx_buf 或 rx_buf */
	if (!xfer->tx_buf && !xfer->rx_buf)
		return -EINVAL;

	/* 检查最大传输长度 */
	if (xfer->len > ROCKCHIP_SPI_MAX_TRANLEN)
		return -EINVAL;

	/* 计算每字字节数 */
	rs->n_bytes = xfer->bits_per_word <= 8 ? 1 : 2;
	rs->xfer = xfer;

	/* 判断是否使用 DMA */
	use_dma = ctlr->can_dma ? ctlr->can_dma(ctlr, spi, xfer) : false;

	/* 配置控制器寄存器 */
	ret = rockchip_spi_config(rs, spi, xfer, use_dma, ctlr->slave);
	if (ret)
		return ret;

	/* 选择 PIO 或 DMA 路径 */
	if (use_dma)
		return rockchip_spi_prepare_dma(rs, ctlr, xfer);

	return rockchip_spi_prepare_irq(rs, ctlr, xfer);
}
```

**返回值语义**：
- `1`：传输已启动，需要等待完成（中断/DMA 回调会调用 `spi_finalize_current_transfer()`）
- `0`：传输已完成（零长度特殊情况）
- `<0`：错误

---

### 3.4 rockchip_spi_can_dma() — DMA 适用性判断

**源码位置**：`spi-rockchip.c:708`

```c
static bool rockchip_spi_can_dma(struct spi_controller *ctlr,
				 struct spi_device *spi,
				 struct spi_transfer *xfer)
{
	struct rockchip_spi *rs = spi_controller_get_devdata(ctlr);
	unsigned int bytes_per_word = xfer->bits_per_word <= 8 ? 1 : 2;

	/*
	 * 若传输字数少于 FIFO 长度，直接填满 FIFO 等单次中断即可，
	 * 没必要设置 DMA
	 */
	return xfer->len / bytes_per_word >= rs->fifo_len;
}
```

**设计考量**：
- 小数据量用 PIO 更高效（避免 DMA 设置开销）
- 阈值 = FIFO 深度，确保 PIO 模式下只需一次中断即可完成

---

### 3.5 rockchip_spi_config() — 寄存器配置

**源码位置**：`spi-rockchip.c:525`

```c
static int rockchip_spi_config(struct rockchip_spi *rs,
			       struct spi_device *spi, struct spi_transfer *xfer,
			       bool use_dma, bool slave_mode)
{
	u32 cr0 = CR0_FRF_SPI << CR0_FRF_OFFSET
		| CR0_BHT_8BIT << CR0_BHT_OFFSET
		| CR0_SSD_ONE << CR0_SSD_OFFSET
		| CR0_EM_BIG << CR0_EM_OFFSET;
	u32 cr1;
	u32 dmacr = 0;

	/* 配置模式位 */
	if (slave_mode)
		cr0 |= CR0_OPM_SLAVE << CR0_OPM_OFFSET;
	cr0 |= rs->rsd << CR0_RSD_OFFSET;
	cr0 |= (spi->mode & 0x3U) << CR0_SCPH_OFFSET;
	if (spi->mode & SPI_LSB_FIRST)
		cr0 |= CR0_FBM_LSB << CR0_FBM_OFFSET;

	/* 配置传输方向 */
	if (xfer->rx_buf && xfer->tx_buf)
		cr0 |= CR0_XFM_TR << CR0_XFM_OFFSET;
	else if (xfer->rx_buf)
		cr0 |= CR0_XFM_RO << CR0_XFM_OFFSET;
	else if (use_dma)
		cr0 |= CR0_XFM_TO << CR0_XFM_OFFSET;

	/* 配置数据帧大小 */
	switch (xfer->bits_per_word) {
	case 4:
		cr0 |= CR0_DFS_4BIT << CR0_DFS_OFFSET;
		cr1 = xfer->len - 1;
		break;
	case 8:
		cr0 |= CR0_DFS_8BIT << CR0_DFS_OFFSET;
		cr1 = xfer->len - 1;
		break;
	case 16:
		cr0 |= CR0_DFS_16BIT << CR0_DFS_OFFSET;
		cr1 = xfer->len / 2 - 1;
		break;
	}

	/* 配置 DMA */
	if (use_dma) {
		if (xfer->tx_buf)
			dmacr |= TF_DMA_EN;
		if (xfer->rx_buf)
			dmacr |= RF_DMA_EN;
	}

	/* 写入寄存器 */
	writel_relaxed(cr0, rs->regs + ROCKCHIP_SPI_CTRLR0);
	writel_relaxed(cr1, rs->regs + ROCKCHIP_SPI_CTRLR1);
	writel_relaxed(dmacr, rs->regs + ROCKCHIP_SPI_DMACR);

	/* 配置波特率 */
	writel_relaxed(2 * DIV_ROUND_UP(rs->freq, 2 * xfer->speed_hz),
		       rs->regs + ROCKCHIP_SPI_BAUDR);

	return 0;
}
```

**波特率计算**：

```
BAUDR = 2 * DIV_ROUND_UP(spiclk, 2 * speed_hz)
```

- 硬件只支持**偶数分频**，所以向上取整到最近的偶数
- 实际频率 ≤ 请求频率（保守策略）
- `BAUDR` 最小值为 2，最大值为 65534

> **面试考点**：为什么 `CR0_BHT_8BIT` 固定为 8bit AHB 传输？
> 这是 DW APB SSI 的 AHB 总线接口配置。8bit 模式表示 AHB 总线以字节访问 FIFO，兼容性最好。16bit 模式用于优化吞吐量，但需要确保 buffer 对齐。

---

### 3.6 rockchip_spi_prepare_irq() — PIO 模式 + 中断

**源码位置**：`spi-rockchip.c:393`

```c
static int rockchip_spi_prepare_irq(struct rockchip_spi *rs,
				    struct spi_controller *ctlr,
				    struct spi_transfer *xfer)
{
	rs->tx = xfer->tx_buf;
	rs->rx = xfer->rx_buf;
	rs->tx_left = rs->tx ? xfer->len / rs->n_bytes : 0;
	rs->rx_left = xfer->len / rs->n_bytes;

	/* 清除所有中断状态 */
	writel_relaxed(0xffffffff, rs->regs + ROCKCHIP_SPI_ICR);

	/* 使能 SPI */
	spi_enable_chip(rs, true);

	/* 预填充 TX FIFO */
	if (rs->tx_left)
		rockchip_spi_pio_writer(rs);

	/* 使能中断 */
	if (rs->cs_inactive)
		writel_relaxed(INT_RF_FULL | INT_CS_INACTIVE, rs->regs + ROCKCHIP_SPI_IMR);
	else
		writel_relaxed(INT_RF_FULL, rs->regs + ROCKCHIP_SPI_IMR);

	return 1; /* 传输进行中 */
}
```

**PIO 写 FIFO**（`spi-rockchip.c:300`）：

```c
static void rockchip_spi_pio_writer(struct rockchip_spi *rs)
{
	u32 tx_free = rs->fifo_len - readl_relaxed(rs->regs + ROCKCHIP_SPI_TXFLR);
	u32 words = min(rs->tx_left, tx_free);

	rs->tx_left -= words;
	for (; words; words--) {
		u32 txw;
		if (rs->n_bytes == 1)
			txw = *(u8 *)rs->tx;
		else
			txw = *(u16 *)rs->tx;
		writel_relaxed(txw, rs->regs + ROCKCHIP_SPI_TXDR);
		rs->tx += rs->n_bytes;
	}
}
```

**PIO 读 FIFO**（`spi-rockchip.c:315`）：

```c
static void rockchip_spi_pio_reader(struct rockchip_spi *rs)
{
	u32 words = readl_relaxed(rs->regs + ROCKCHIP_SPI_RXFLR);
	u32 rx_left = (rs->rx_left > words) ? rs->rx_left - words : 0;

	/*
	 * 硬件不允许在 SPI 使能时修改 FIFO 阈值，
	 * 因此保留足够数据在 RX FIFO 中，确保最后一个中断
	 * 恰好发生在所有数据接收完毕时
	 */
	if (rx_left) {
		u32 ftl = readl_relaxed(rs->regs + ROCKCHIP_SPI_RXFTLR) + 1;
		if (rx_left < ftl) {
			rx_left = ftl;
			words = rs->rx_left - rx_left;
		}
	}

	rs->rx_left = rx_left;
	for (; words; words--) {
		u32 rxw = readl_relaxed(rs->regs + ROCKCHIP_SPI_RXDR);
		if (!rs->rx)
			continue;
		if (rs->n_bytes == 1)
			*(u8 *)rs->rx = (u8)rxw;
		else
			*(u16 *)rs->rx = (u16)rxw;
		rs->rx += rs->n_bytes;
	}
}
```

> **面试考点**：PIO 模式下 `rockchip_spi_pio_reader()` 的 "保留足够数据" 逻辑是什么意思？
> RX FIFO 阈值触发中断时，FIFO 中可能有超过阈值的数据。如果一次性全部读出，可能导致最后一次中断提前到来，而实际还有数据未接收。驱动通过计算 `rx_left >= ftl` 确保每次中断只读出"安全"数量的数据，保留至少 `ftl` 个 word 在 FIFO 中，直到真正全部接收完毕。

---

### 3.7 rockchip_spi_isr() — 中断处理

**源码位置**：`spi-rockchip.c:345`

```c
static irqreturn_t rockchip_spi_isr(int irq, void *dev_id)
{
	struct spi_controller *ctlr = dev_id;
	struct rockchip_spi *rs = spi_controller_get_devdata(ctlr);

	/* Slave 模式下 CS 变低表示 abort */
	if (rs->cs_inactive && readl_relaxed(rs->regs + ROCKCHIP_SPI_IMR) & INT_CS_INACTIVE) {
		ctlr->slave_abort(ctlr);
		writel_relaxed(0, rs->regs + ROCKCHIP_SPI_IMR);
		writel_relaxed(0xffffffff, rs->regs + ROCKCHIP_SPI_ICR);
		return IRQ_HANDLED;
	}

	/* 继续填充 TX FIFO */
	if (rs->tx_left)
		rockchip_spi_pio_writer(rs);

	/* 读取 RX FIFO */
	rockchip_spi_pio_reader(rs);

	/* 全部接收完毕 */
	if (!rs->rx_left) {
		spi_enable_chip(rs, false);
		writel_relaxed(0, rs->regs + ROCKCHIP_SPI_IMR);
		writel_relaxed(0xffffffff, rs->regs + ROCKCHIP_SPI_ICR);
		spi_finalize_current_transfer(ctlr);
	}

	return IRQ_HANDLED;
}
```

**中断触发条件**：
- `INT_RF_FULL`：RX FIFO 达到阈值（`RXFTLR`）
- `INT_CS_INACTIVE`：Slave 模式下 CS 变低（仅部分 IP 版本支持）

**完成信号**：
- `spi_finalize_current_transfer(ctlr)` → core 层标记当前 transfer 完成
- 若这是 message 的最后一个 transfer，core 会调用 `spi_finalize_current_message()` → 触发 `message->complete()` 回调

---

### 3.8 rockchip_spi_prepare_dma() — DMA 模式传输

**源码位置**：`spi-rockchip.c:430`

```c
static int rockchip_spi_prepare_dma(struct rockchip_spi *rs,
				    struct spi_controller *ctlr,
				    struct spi_transfer *xfer)
{
	struct dma_async_tx_descriptor *rxdesc, *txdesc;

	atomic_set(&rs->state, 0);
	rs->tx = xfer->tx_buf;
	rs->rx = xfer->rx_buf;

	/* 配置 RX DMA */
	rxdesc = NULL;
	if (xfer->rx_buf) {
		struct dma_slave_config rxconf = {
			.direction = DMA_DEV_TO_MEM,
			.src_addr = rs->dma_addr_rx,
			.src_addr_width = rs->n_bytes,
			.src_maxburst = rockchip_spi_calc_burst_size(xfer->len / rs->n_bytes),
		};
		dmaengine_slave_config(ctlr->dma_rx, &rxconf);
		rxdesc = dmaengine_prep_slave_sg(ctlr->dma_rx,
						 xfer->rx_sg.sgl, xfer->rx_sg.nents,
						 DMA_DEV_TO_MEM, DMA_PREP_INTERRUPT);
		rxdesc->callback = rockchip_spi_dma_rxcb;
		rxdesc->callback_param = ctlr;
	}

	/* 配置 TX DMA */
	txdesc = NULL;
	if (xfer->tx_buf) {
		struct dma_slave_config txconf = {
			.direction = DMA_MEM_TO_DEV,
			.dst_addr = rs->dma_addr_tx,
			.dst_addr_width = rs->n_bytes,
			.dst_maxburst = rs->fifo_len / 4,
		};
		dmaengine_slave_config(ctlr->dma_tx, &txconf);
		txdesc = dmaengine_prep_slave_sg(ctlr->dma_tx,
						 xfer->tx_sg.sgl, xfer->tx_sg.nents,
						 DMA_MEM_TO_DEV, DMA_PREP_INTERRUPT);
		txdesc->callback = rockchip_spi_dma_txcb;
		txdesc->callback_param = ctlr;
	}

	/*
	 * RX 必须先于 TX 启动——这是 SPI 的物理特性：
	 * 每发送一个 bit 就会同时接收一个 bit，
	 * 若 TX 先启动而 RX 未就绪，接收数据会丢失
	 */
	if (rxdesc) {
		atomic_or(RXDMA, &rs->state);
		ctlr->dma_rx->cookie = dmaengine_submit(rxdesc);
		dma_async_issue_pending(ctlr->dma_rx);
	}

	if (rs->cs_inactive)
		writel_relaxed(INT_CS_INACTIVE, rs->regs + ROCKCHIP_SPI_IMR);

	/* 使能 SPI */
	spi_enable_chip(rs, true);

	/* 启动 TX DMA */
	if (txdesc) {
		atomic_or(TXDMA, &rs->state);
		dmaengine_submit(txdesc);
		dma_async_issue_pending(ctlr->dma_tx);
	}

	return 1;
}
```

**DMA 完成回调**（`spi-rockchip.c:405`）：

```c
static void rockchip_spi_dma_rxcb(void *data)
{
	struct spi_controller *ctlr = data;
	struct rockchip_spi *rs = spi_controller_get_devdata(ctlr);
	int state = atomic_fetch_andnot(RXDMA, &rs->state);

	/* 若 TX DMA 还在运行，等待 */
	if (state & TXDMA && !rs->slave_abort)
		return;

	spi_enable_chip(rs, false);
	spi_finalize_current_transfer(ctlr);
}

static void rockchip_spi_dma_txcb(void *data)
{
	struct spi_controller *ctlr = data;
	struct rockchip_spi *rs = spi_controller_get_devdata(ctlr);
	int state = atomic_fetch_andnot(TXDMA, &rs->state);

	/* 若 RX DMA 还在运行，等待 */
	if (state & RXDMA && !rs->slave_abort)
		return;

	/* 等待 TX FIFO 排空 */
	wait_for_tx_idle(rs, ctlr->slave);

	spi_enable_chip(rs, false);
	spi_finalize_current_transfer(ctlr);
}
```

> **面试考点**：为什么 RX DMA 必须先于 TX DMA 启动？
> SPI 是**全双工**协议：SCLK 的每个边沿同时驱动 MOSI 和采样 MISO。如果 TX DMA 先启动，SPI 控制器开始发送时钟，但 RX DMA 尚未准备好接收，MISO 上的数据会丢失到 nowhere。因此必须确保 RX 端先就绪，再启动 TX。

> **面试考点**：`wait_for_tx_idle()` 在 `dma_txcb` 中的作用？
> DMA 完成回调表示 DMA 引擎已将所有数据从内存搬移到 TX FIFO，但 FIFO 中的数据可能尚未全部串行发出。`wait_for_tx_idle()` 轮询 `SR_BUSY` 位，确保最后一个 bit 已离开 TX shift register，然后才能关闭 SPI 引擎。

---

### 3.9 rockchip_spi_handle_err() — 错误恢复

**源码位置**：`spi-rockchip.c:273`

```c
static void rockchip_spi_handle_err(struct spi_controller *ctlr,
				    struct spi_message *msg)
{
	struct rockchip_spi *rs = spi_controller_get_devdata(ctlr);

	/* 停止 SPI 传输，刷新 TX/RX FIFO */
	spi_enable_chip(rs, false);

	/* 屏蔽所有中断，清除状态 */
	writel_relaxed(0, rs->regs + ROCKCHIP_SPI_IMR);
	writel_relaxed(0xffffffff, rs->regs + ROCKCHIP_SPI_ICR);

	/* 终止正在运行的 DMA */
	if (atomic_read(&rs->state) & TXDMA)
		dmaengine_terminate_async(ctlr->dma_tx);
	if (atomic_read(&rs->state) & RXDMA)
		dmaengine_terminate_async(ctlr->dma_rx);
}
```

**恢复策略**：
1. 立即停止 SPI 引擎（`SSIENR = 0`）——这会同时刷新 FIFO
2. 清除中断使能和状态，防止残留中断干扰后续传输
3. 异步终止 DMA（`dmaengine_terminate_async()` 不等待完成，适合中断上下文）

---

## 4. drivers/spi/spidev.c — 用户态接口

**文件定位**：`drivers/spi/spidev.c`（~882 行）

`spidev` 是 SPI 子系统的用户态字符设备接口，为每个 `spi_device` 创建 `/dev/spidevB.C` 节点（B=bus, C=chipselect）。

---

### 4.1 spidev_open() — 打开设备

**源码位置**：`spidev.c:570`

```c
static int spidev_open(struct inode *inode, struct file *filp)
{
	struct spidev_data	*spidev = NULL, *iter;
	int			status = -ENXIO;

	mutex_lock(&device_list_lock);

	/* 通过 minor 号查找对应的 spidev_data */
	list_for_each_entry(iter, &device_list, device_entry) {
		if (iter->devt == inode->i_rdev) {
			status = 0;
			spidev = iter;
			break;
		}
	}

	/* 分配 TX/RX bounce buffer */
	if (!spidev->tx_buffer) {
		spidev->tx_buffer = kmalloc(bufsiz, GFP_KERNEL);
		...
	}
	if (!spidev->rx_buffer) {
		spidev->rx_buffer = kmalloc(bufsiz, GFP_KERNEL);
		...
	}

	spidev->users++;
	filp->private_data = spidev;
	stream_open(inode, filp);

	mutex_unlock(&device_list_lock);
	return 0;
}
```

**设计要点**：
- `spidev_data` 在 `spi_device` probe 时创建，通过全局 `device_list` 管理
- `bufsiz` 默认 4096，可通过模块参数调整
- `stream_open()` 表示不支持 seek，符合流设备语义

---

### 4.2 spidev_release() — 释放设备

**源码位置**：`spidev.c:623`

```c
static int spidev_release(struct inode *inode, struct file *filp)
{
	struct spidev_data	*spidev;
	int			dofree;

	mutex_lock(&device_list_lock);
	spidev = filp->private_data;
	filp->private_data = NULL;

	/* 检查底层 spi_device 是否已 unbind */
	spin_lock_irq(&spidev->spi_lock);
	dofree = (spidev->spi == NULL);
	spin_unlock_irq(&spidev->spi_lock);

	spidev->users--;
	if (!spidev->users) {
		kfree(spidev->tx_buffer);
		spidev->tx_buffer = NULL;
		kfree(spidev->rx_buffer);
		spidev->rx_buffer = NULL;

		if (dofree)
			kfree(spidev);
		else
			spidev->speed_hz = spidev->spi->max_speed_hz;
	}

#ifdef CONFIG_SPI_SLAVE
	if (!dofree)
		spi_slave_abort(spidev->spi);
#endif
	mutex_unlock(&device_list_lock);
	return 0;
}
```

---

### 4.3 spidev_ioctl() — ioctl 分发

**源码位置**：`spidev.c:345`

```c
static long spidev_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
	struct spidev_data	*spidev;
	struct spi_device	*spi;
	u32			tmp;
	...

	spidev = filp->private_data;
	spin_lock_irq(&spidev->spi_lock);
	spi = spi_dev_get(spidev->spi);
	spin_unlock_irq(&spidev->spi_lock);

	mutex_lock(&spidev->buf_lock);

	switch (cmd) {
	/* 读请求 */
	case SPI_IOC_RD_MODE:
		retval = put_user(spi->mode & SPI_MODE_MASK, (__u8 __user *)arg);
		break;
	case SPI_IOC_RD_MODE32:
		retval = put_user(spi->mode & SPI_MODE_MASK, (__u32 __user *)arg);
		break;
	case SPI_IOC_RD_BITS_PER_WORD:
		retval = put_user(spi->bits_per_word, (__u8 __user *)arg);
		break;
	case SPI_IOC_RD_MAX_SPEED_HZ:
		retval = put_user(spidev->speed_hz, (__u32 __user *)arg);
		break;

	/* 写请求 */
	case SPI_IOC_WR_MODE:
	case SPI_IOC_WR_MODE32:
		...
		spi->mode = tmp & SPI_MODE_USER_MASK;
		retval = spi_setup(spi);
		break;
	case SPI_IOC_WR_BITS_PER_WORD:
		...
		spi->bits_per_word = tmp;
		retval = spi_setup(spi);
		break;
	case SPI_IOC_WR_MAX_SPEED_HZ:
		...
		spi->max_speed_hz = tmp;
		retval = spi_setup(spi);
		break;

	default:
		/* SPI_IOC_MESSAGE：分段/全双工传输 */
		ioc = spidev_get_ioc_message(cmd,
			(struct spi_ioc_transfer __user *)arg, &n_ioc);
		retval = spidev_message(spidev, ioc, n_ioc);
		kfree(ioc);
		break;
	}

	mutex_unlock(&spidev->buf_lock);
	spi_dev_put(spi);
	return retval;
}
```

**ioctl 命令分类**：

| 命令 | 方向 | 说明 |
|------|------|------|
| `SPI_IOC_RD_MODE` | 读 | 获取当前 SPI 模式（CPOL/CPHA/CS_HIGH...） |
| `SPI_IOC_WR_MODE` | 写 | 设置 SPI 模式 |
| `SPI_IOC_RD_BITS_PER_WORD` | 读 | 获取 bits_per_word |
| `SPI_IOC_WR_BITS_PER_WORD` | 写 | 设置 bits_per_word |
| `SPI_IOC_RD_MAX_SPEED_HZ` | 读 | 获取最大速度 |
| `SPI_IOC_WR_MAX_SPEED_HZ` | 写 | 设置最大速度 |
| `SPI_IOC_MESSAGE(N)` | 读写 | 执行 N 段 SPI 传输（核心命令） |

> **面试考点**：`SPI_IOC_MESSAGE` 与 `read()`/`write()` 的区别？
> `read()`/`write()` 是半双工操作：要么只读要么只写，且 CS 在操作边界翻转。`SPI_IOC_MESSAGE` 支持全双工（同时 TX/RX）、多段传输（同一 message 内 CS 可保持）、以及每段独立的 `speed_hz`/`bits_per_word`/`cs_change` 配置。这是 SPI 用户态接口的核心能力。

---

### 4.4 spidev_message() — 用户态 → 内核态调用链

**源码位置**：`spidev.c:200`

```c
static int spidev_message(struct spidev_data *spidev,
			  struct spi_ioc_transfer *u_xfers, unsigned n_xfers)
{
	struct spi_message	msg;
	struct spi_transfer	*k_xfers;
	u8			*tx_buf, *rx_buf;
	int			status = -EFAULT;
	unsigned		n, total, tx_total, rx_total;

	spi_message_init(&msg);
	k_xfers = kcalloc(n_xfers, sizeof(*k_xfers), GFP_KERNEL);

	tx_buf = spidev->tx_buffer;
	rx_buf = spidev->rx_buffer;
	total = 0;

	/* 遍历用户态 transfer 数组，构建内核 spi_message */
	for (n = n_xfers, k_tmp = k_xfers, u_tmp = u_xfers; n; n--, k_tmp++, u_tmp++) {
		unsigned int len_aligned = ALIGN(u_tmp->len, ARCH_KMALLOC_MINALIGN);

		k_tmp->len = u_tmp->len;
		total += k_tmp->len;

		if (u_tmp->rx_buf) {
			rx_total += len_aligned;
			if (rx_total > bufsiz) { status = -EMSGSIZE; goto done; }
			k_tmp->rx_buf = rx_buf;
			rx_buf += len_aligned;
		}
		if (u_tmp->tx_buf) {
			tx_total += len_aligned;
			if (tx_total > bufsiz) { status = -EMSGSIZE; goto done; }
			k_tmp->tx_buf = tx_buf;
			if (copy_from_user(tx_buf, (const u8 __user *)(uintptr_t)u_tmp->tx_buf,
					   u_tmp->len))
				goto done;
			tx_buf += len_aligned;
		}

		/* 复制用户态配置到内核态 */
		k_tmp->cs_change = !!u_tmp->cs_change;
		k_tmp->tx_nbits = u_tmp->tx_nbits;
		k_tmp->rx_nbits = u_tmp->rx_nbits;
		k_tmp->bits_per_word = u_tmp->bits_per_word;
		k_tmp->delay.value = u_tmp->delay_usecs;
		k_tmp->delay.unit = SPI_DELAY_UNIT_USECS;
		k_tmp->speed_hz = u_tmp->speed_hz;
		...
		spi_message_add_tail(k_tmp, &msg);
	}

	/* 调用同步传输 */
	status = spidev_sync(spidev, &msg);
	if (status < 0)
		goto done;

	/* 将接收数据拷贝回用户态 */
	for (n = n_xfers, k_tmp = k_xfers, u_tmp = u_xfers; n; n--, k_tmp++, u_tmp++) {
		if (u_tmp->rx_buf) {
			if (copy_to_user((u8 __user *)(uintptr_t)u_tmp->rx_buf,
					 k_tmp->rx_buf, u_tmp->len)) {
				status = -EFAULT;
				goto done;
			}
		}
	}
	status = total;

done:
	kfree(k_xfers);
	return status;
}
```

**完整调用链**：

```
用户态 ioctl(fd, SPI_IOC_MESSAGE(2), ioc)
    │
    ▼
spidev_ioctl()
    │
    ├── spidev_get_ioc_message() — 拷贝用户态 spi_ioc_transfer[] 到内核
    │
    └── spidev_message()
            │
            ├── 为每个 ioc 分配 spi_transfer
            ├── copy_from_user() — TX 数据
            ├── 构建 spi_message（链表连接所有 transfer）
            │
            └── spidev_sync(spidev, &msg)
                    │
                    ├── spin_lock → 获取 spi 指针
                    └── spi_sync(spi, message)
                            │
                            ├── __spi_sync()
                            │      ├── __spi_validate()
                            │      ├── 快速路径：__spi_transfer_message_noqueue()
                            │      └── 标准路径：spi_async_locked()
                            │             └── __spi_async()
                            │                    └── ctlr->transfer()
                            │                           └── spi_queued_transfer()
                            │                                  └── kthread_queue_work()
                            │                                         └── __spi_pump_messages()
                            │                                                └── ctlr->transfer_one_message()
                            │                                                       └── spi_transfer_one_message() [core 默认]
                            │                                                              └── ctlr->transfer_one()
                            │                                                                     └── rockchip_spi_transfer_one()
                            │                                                                            ├── rockchip_spi_config()
                            │                                                                            ├── rockchip_spi_prepare_dma() [大数据量]
                            │                                                                            │      └── dmaengine_submit() → DMA 完成回调
                            │                                                                            └── rockchip_spi_prepare_irq() [小数据量]
                            │                                                                                   └── rockchip_spi_isr() [中断]
                            │                                                                                          └── spi_finalize_current_transfer()
                            └── wait_for_completion() [同步路径]
```

> **面试考点**：`spidev` 的 bounce buffer 机制有什么限制？
> `tx_buffer`/`rx_buffer` 是 `open()` 时分配的固定大小 buffer（默认 4096）。所有用户态传输数据必须先 `copy_from_user()` 到 bounce buffer，再由 `spi_sync()` 传输。这意味着：
> 1. 单次 `SPI_IOC_MESSAGE` 的总数据量不能超过 `bufsiz`
> 2. 存在一次额外的内存拷贝开销
> 3. 对于大数据量传输，直接在内核写驱动比用 spidev 更高效

---

## 5. 面试高频考点总结

### 5.1 SPI 与 I2C 核心层对比

| 维度 | SPI | I2C |
|------|-----|-----|
| 核心文件 | `drivers/spi/spi.c` | `drivers/i2c/i2c-core-base.c` |
| 控制器注册 | `spi_register_controller()` | `i2c_add_adapter()` |
| 设备驱动注册 | `spi_register_driver()` | `i2c_register_driver()` |
| 传输单元 | `spi_message` + `spi_transfer` | `i2c_msg` |
| 同步传输 | `spi_sync()` | `i2c_transfer()` |
| 异步传输 | `spi_async()`（原生支持） | 无原生异步 API |
| 用户态接口 | `/dev/spidevB.C` + `ioctl` | `/dev/i2c-X` + `ioctl` |
| 设备探测 | 设备树静态定义（无自动探测） | `i2c_detect()` 地址扫描 |
| 全双工 | 原生支持 | 半双工 |
| 速率 | MHz 级 | kHz ~ MHz 级 |

### 5.2 spi_sync() vs spi_async() 选择

| 场景 | 推荐 API | 原因 |
|------|----------|------|
| 传感器单次读取 | `spi_sync()` | 简单、阻塞等待结果 |
| 传感器连续轮询 | `spi_sync()` + immediate 路径 | 队列为空时零上下文切换 |
| 显示刷新（大数据量） | `spi_async()` | 不阻塞调用者，可并行准备下一帧 |
| 中断上下文 | `spi_async()` | 不能睡眠 |
| 需要总线独占 | `spi_bus_lock()` + `spi_sync_locked()` | 防止其他设备穿插 |

### 5.3 PIO vs DMA 选择（Rockchip 驱动）

| 场景 | 模式 | 判断条件 |
|------|------|----------|
| `xfer->len / n_bytes < fifo_len` | PIO | `rockchip_spi_can_dma()` 返回 false |
| `xfer->len / n_bytes >= fifo_len` | DMA | `rockchip_spi_can_dma()` 返回 true |

> 阈值 = FIFO 深度（RK SPI 通常为 32 或 64 word）。小数据量 PIO 更高效，大数据量 DMA 减少 CPU 中断负载。

### 5.4 关键源码路径速查

| 功能 | 文件 | 函数 | 行号（约） |
|------|------|------|----------|
| Controller 注册 | `spi.c` | `spi_register_controller()` | 3062 |
| Controller 注销 | `spi.c` | `spi_unregister_controller()` | 3260 |
| Driver 注册 | `spi.c` | `__spi_register_driver()` | 468 |
| 同步传输 | `spi.c` | `spi_sync()` / `__spi_sync()` | 4141 / 4087 |
| 异步传输 | `spi.c` | `spi_async()` / `__spi_async()` | 3967 / 3907 |
| 消息泵 | `spi.c` | `spi_transfer_one_message()` | 1476 |
| 队列初始化 | `spi.c` | `spi_controller_initialize_queue()` | 2163 |
| RK probe | `spi-rockchip.c` | `rockchip_spi_probe()` | 750 |
| RK 单次传输 | `spi-rockchip.c` | `rockchip_spi_transfer_one()` | 666 |
| RK PIO 准备 | `spi-rockchip.c` | `rockchip_spi_prepare_irq()` | 393 |
| RK DMA 准备 | `spi-rockchip.c` | `rockchip_spi_prepare_dma()` | 430 |
| RK 中断处理 | `spi-rockchip.c` | `rockchip_spi_isr()` | 345 |
| RK 错误恢复 | `spi-rockchip.c` | `rockchip_spi_handle_err()` | 273 |
| spidev open | `spidev.c` | `spidev_open()` | 570 |
| spidev ioctl | `spidev.c` | `spidev_ioctl()` | 345 |
| spidev message | `spidev.c` | `spidev_message()` | 200 |

---

## 6. 后续部分预告

| 部分 | 内容 |
|------|------|
| **Part 2c** | RK3588 SPI 控制器设备树 + 实际驱动调试（`spi-rockchip.c` 在 RK3588 上的具体配置） |
| **Part 3a~c** | 面试题库：SPI 协议层、内核子系统层、驱动实战层 |
| **Part 4** | 实战链路：从 `spidev` 到传感器驱动的完整调试案例 |

---

> **文档信息**
> - 生成时间：2026-05-02
> - 源码基线：Linux 6.x `drivers/spi/spi.c`、`drivers/spi/spi-rockchip.c`、`drivers/spi/spidev.c`、`include/linux/spi/spi.h`
> - 目标平台：正点原子 ATK-RK3588
> - 作者：元一 🔮（dev Agent）

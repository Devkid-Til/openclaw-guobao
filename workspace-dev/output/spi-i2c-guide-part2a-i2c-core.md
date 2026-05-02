# Linux 嵌入式 SPI + I2C 面试指南 — Part 2a：I2C 核心源码走读

> **面向读者**：仙人（嵌入式 Linux 驱动开发工程师，正点原子 ATK-RK3588 平台）
> **目标**：从内核源码级理解 I2C 核心机制，建立从 `i2c_transfer()` 到硬件寄存器的完整调用链认知
> **深度要求**：不仅讲"是什么"，更讲"内核在哪一行代码、为什么这样实现"
> **源码基线**：Linux 6.x 内核 `drivers/i2c/`、`include/linux/i2c.h`、`include/uapi/linux/i2c.h`
>
> **注**：Linux 6.x 中 I2C 核心代码已拆分为 `i2c-core-base.c`、`i2c-core-smbus.c` 等模块，传统单文件 `i2c-core.c` 的功能已迁移至此。Rockchip I2C 主控驱动在主线内核中为 `drivers/i2c/busses/i2c-rk3x.c`。

---

## 0. 本部分知识结构

```
Adapter 注册
    │
    ▼
┌─────────────────────────────────────────┐
│  i2c-core-base.c                        │
│  i2c_add_adapter() / i2c_del_adapter()  │  ← adapter 生命周期
│  i2c_register_driver() / i2c_del_driver()│  ← driver 生命周期
│  i2c_transfer() / __i2c_transfer()      │  ← 核心传输
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  i2c-core-base.c                        │
│  i2c_device_probe()                     │  ← device 匹配与 probe
│  i2c_detect_address()                     │  ← 地址扫描探测
│  i2c_new_client_device()                  │  ← 动态创建设备
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  drivers/i2c/busses/i2c-rk3x.c          │  ← Rockchip 主控驱动
│  rk3x_i2c_probe()                       │  ← 控制器初始化
│  rk3x_i2c_xfer()                        │  ← 硬件传输实现
│  rk3x_i2c_irq()                         │  ← 中断：TX/RX FIFO、完成通知
└─────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────┐
│  i2c-dev.c — 用户态接口                 │
│  i2cdev_open() / i2cdev_release()       │
│  i2cdev_ioctl() → I2C_RDWR / I2C_SMBUS  │  ← ioctl 分发
│  i2cdev_ioctl_rdwr() → i2c_transfer()   │  ← 用户态 → 内核态调用链
└─────────────────────────────────────────┘
```

---

## 1. i2c-core-base.c — I2C 核心：adapter / driver / 传输

**文件定位**：`drivers/i2c/i2c-core-base.c`（~1900 行）

这是 Linux I2C 子系统的核心，负责：
- **adapter 管理**：注册/注销物理 I2C 总线
- **driver 管理**：注册/注销 I2C 设备驱动
- **device 绑定**：match → probe → remove 生命周期
- **传输调度**：`i2c_transfer()` → `master_xfer()` 调用链
- **地址扫描**：`i2c_detect()` 自动探测设备

---

### 1.1 i2c_add_adapter() — adapter 注册（动态总线号）

**源码位置**：`i2c-core-base.c:~1300`

```c
/**
 * i2c_add_adapter - declare i2c adapter, use dynamic bus number
 * @adapter: the adapter to add
 * Context: can sleep
 *
 * This routine is used to declare an I2C adapter when its bus number
 * doesn't matter or when its bus number is specified by an dt alias.
 */
int i2c_add_adapter(struct i2c_adapter *adapter)
{
	struct device *dev = &adapter->dev;
	int id;

	/* 优先从设备树 alias 获取总线号，如 i2c0 → alias id = 0 */
	if (dev->of_node) {
		id = of_alias_get_id(dev->of_node, "i2c");
		if (id >= 0) {
			adapter->nr = id;
			return __i2c_add_numbered_adapter(adapter);
		}
	}

	/* 动态分配总线号 */
	mutex_lock(&core_lock);
	id = idr_alloc(&i2c_adapter_idr, adapter,
		       __i2c_first_dynamic_bus_num, 0, GFP_KERNEL);
	mutex_unlock(&core_lock);
	if (WARN(id < 0, "couldn't get idr"))
		return id;

	adapter->nr = id;

	return i2c_register_adapter(adapter);
}
EXPORT_SYMBOL(i2c_add_adapter);
```

**源码走读要点**：

1. **第 2 步 `of_alias_get_id()`**：从设备树 alias 获取总线号。RK3588 设备树中 `&i2c1` 对应 alias `"i2c1"`，所以 `of_alias_get_id(np, "i2c")` 返回 1，最终 `/dev/i2c-1`。
2. **第 9 步 `idr_alloc()`**：使用 IDR（ID Radix Tree）动态分配总线号。`i2c_adapter_idr` 维护所有已注册 adapter 的映射，`adap->nr` 就是总线编号。
3. **最后调用 `i2c_register_adapter()`**：真正进入注册流程，初始化锁、设备模型、通知驱动等。

**调用链**（以 Rockchip 平台为例）：
```
rk3x_i2c_probe()          [i2c-rk3x.c]
  → i2c_add_adapter(&i2c->adap)
    → of_alias_get_id(np, "i2c")     ← 尝试从 dt alias 获取 bus num
    → idr_alloc(&i2c_adapter_idr, ...) ← 动态分配总线号
    → i2c_register_adapter(adapter)    [i2c-core-base.c:~1100]
      → dev_set_name(&adap->dev, "i2c-%d", adap->nr)
      → device_register(&adap->dev)    ← 注册到 i2c_bus_type
      → of_i2c_register_devices(adap)  ← 创建设备树中预定义的设备
      → bus_for_each_drv(..., __process_new_adapter) ← 通知所有 driver
```

---

### 1.2 i2c_del_adapter() — adapter 注销

**源码位置**：`i2c-core-base.c:~1360`

```c
/**
 * i2c_del_adapter - unregister I2C adapter
 * @adap: the adapter being unregistered
 * Context: can sleep
 */
void i2c_del_adapter(struct i2c_adapter *adap)
{
	struct i2c_adapter *found;

	/* 先从 idr 中确认这个 adapter 确实是注册过的 */
	mutex_lock(&core_lock);
	found = idr_find(&i2c_adapter_idr, adap->nr);
	mutex_unlock(&core_lock);
	if (found != adap) {
		pr_debug("attempting to delete unregistered adapter [%s]\n", adap->name);
		return;
	}

	/* 通知所有 driver：这个 adapter 要消失了 */
	mutex_lock(&core_lock);
	bus_for_each_drv(&i2c_bus_type, NULL, adap,
			       __process_removed_adapter);
	mutex_unlock(&core_lock);

	/* 移除用户态通过 sysfs 创建的 devices */
	mutex_lock_nested(&adap->userspace_clients_lock,
			  i2c_adapter_depth(adap));
	list_for_each_entry_safe(client, next, &adap->userspace_clients,
				 detected) {
		list_del(&client->detected);
		i2c_unregister_device(client);
	}
	mutex_unlock(&adap->userspace_clients_lock);

	/* 第一轮：解绑有真实 driver 的 client */
	device_for_each_child(&adap->dev, NULL, __unregister_client);
	/* 第二轮：解绑 dummy client（占地址用的虚拟设备） */
	device_for_each_child(&adap->dev, NULL, __unregister_dummy);

	pm_runtime_disable(&adap->dev);
	i2c_host_notify_irq_teardown(adap);

	/* 等待 device 引用计数归零 */
	init_completion(&adap->dev_released);
	device_unregister(&adap->dev);
	wait_for_completion(&adap->dev_released);

	/* 释放总线号 */
	mutex_lock(&core_lock);
	idr_remove(&i2c_adapter_idr, adap->nr);
	mutex_unlock(&core_lock);

	/* 清空 dev 结构，防止重复释放 */
	memset(&adap->dev, 0, sizeof(adap->dev));
}
EXPORT_SYMBOL(i2c_del_adapter);
```

**源码走读要点**：

1. **两轮 device_for_each_child**：
   - 第一轮 `__unregister_client`：解绑真实驱动绑定的 client（如 `gt911` 触摸驱动）
   - 第二轮 `__unregister_dummy`：解绑 dummy client（某些芯片占用多个 I2C 地址时创建的占位设备）
   - **为什么分两轮？** 某些真实设备在 remove 时需要访问 dummy client，如果先删 dummy 会导致真实设备 remove 时出错。
2. **`wait_for_completion(&adap->dev_released)`**：异步等待 `device_unregister()` 完成。所有持有 `struct device` 引用的代码释放后，`i2c_adapter_dev_release()` 被调用，`complete()` 唤醒这里。
3. **`memset(&adap->dev, 0, sizeof(adap->dev))`**：清零 dev 结构，防止这个 adapter 结构体被复用时出现残留状态。

---

### 1.3 i2c_register_driver() / i2c_del_driver() — driver 注册与注销

**源码位置**：`i2c-core-base.c:~1500`

```c
int i2c_register_driver(struct module *owner, struct i2c_driver *driver)
{
	int res;

	if (WARN_ON(!is_registered))
		return -EAGAIN;

	/* 填充 device_driver 结构体 */
	driver->driver.owner = owner;
	driver->driver.bus = &i2c_bus_type;
	INIT_LIST_HEAD(&driver->clients);

	/* 注册到 driver core，自动 probe 所有已存在且匹配的 device */
	res = driver_register(&driver->driver);
	if (res)
		return res;

	pr_debug("driver [%s] registered\n", driver->driver.name);

	/* 遍历所有已存在的 adapter，尝试 detect / match */
	i2c_for_each_dev(driver, __process_new_driver);

	return 0;
}
EXPORT_SYMBOL(i2c_register_driver);

void i2c_del_driver(struct i2c_driver *driver)
{
	i2c_for_each_dev(driver, __process_removed_driver);
	driver_unregister(&driver->driver);
	pr_debug("driver [%s] unregistered\n", driver->driver.name);
}
EXPORT_SYMBOL(i2c_del_driver);
```

**源码走读要点**：

1. **`driver_register()`**：调用内核 driver core 的标准注册接口。注册完成后，driver core 会自动遍历该 bus 上所有已存在但尚未绑定 driver 的 device，调用 `i2c_bus_type.match()` 进行匹配。
2. **`i2c_for_each_dev(driver, __process_new_driver)`**：再次遍历所有 adapter，对支持 `detect` 回调的驱动执行硬件探测（legacy 机制，现代设备树平台已很少用）。
3. **`__process_new_driver`**：对每个 adapter 调用 `i2c_do_add_adapter()` → `i2c_detect()`，遍历 `driver->address_list` 进行硬件扫描。
4. **i2c_del_driver 时先 `__process_removed_driver`**：先删除该 driver 通过 detect 机制创建的 client，再 `driver_unregister()` 解绑正常 probe 的设备。

**调用链**（以 `gt911` 触摸驱动为例）：
```
module_i2c_driver(gt911_driver)
  → i2c_add_driver(gt911_driver)
    → i2c_register_driver(THIS_MODULE, gt911_driver)
      → driver_register(&gt911_driver.driver)
        → driver core 遍历 i2c_bus_type 上所有 device
          → i2c_device_match(dev, drv)        [i2c-core-base.c:~100]
            → i2c_of_match_device(of_match_table, client) ← 设备树匹配
            → i2c_match_id(id_table, client)              ← id_table 匹配
          → 匹配成功 → i2c_device_probe(dev)  [i2c-core-base.c:~300]
            → driver->probe(client)             [gt911.c]
```

---

### 1.4 i2c_transfer() / __i2c_transfer() — 核心传输函数

**源码位置**：`i2c-core-base.c:~1650`

```c
/**
 * __i2c_transfer - unlocked flavor of i2c_transfer
 * @adap: Handle to I2C bus
 * @msgs: One or more messages to execute before STOP is issued
 * @num: Number of messages to be executed.
 *
 * Returns negative errno, else the number of messages executed.
 */
int __i2c_transfer(struct i2c_adapter *adap, struct i2c_msg *msgs, int num)
{
	unsigned long orig_jiffies;
	int ret, try;

	if (WARN_ON(!msgs || num < 1))
		return -EINVAL;

	ret = __i2c_check_suspended(adap);
	if (ret)
		return ret;

	/* 检查 adapter quirks（硬件限制） */
	if (adap->quirks && i2c_check_for_quirks(adap, msgs, num))
		return -EOPNOTSUPP;

	/* tracepoint：条件编译，仅当 trace_i2c_transfer 启用时执行 */
	if (static_branch_unlikely(&i2c_trace_msg_key)) {
		int i;
		for (i = 0; i < num; i++)
			if (msgs[i].flags & I2C_M_RD)
				trace_i2c_read(adap, &msgs[i], i);
			else
				trace_i2c_write(adap, &msgs[i], i);
	}

	/* 自动重试：仅在仲裁丢失 (-EAGAIN) 时重试 */
	orig_jiffies = jiffies;
	for (ret = 0, try = 0; try <= adap->retries; try++) {
		if (i2c_in_atomic_xfer_mode() && adap->algo->master_xfer_atomic)
			ret = adap->algo->master_xfer_atomic(adap, msgs, num);
		else
			ret = adap->algo->master_xfer(adap, msgs, num);

		if (ret != -EAGAIN)
			break;
		if (time_after(jiffies, orig_jiffies + adap->timeout))
			break;
	}

	/* tracepoint：记录结果 */
	if (static_branch_unlikely(&i2c_trace_msg_key)) {
		int i;
		for (i = 0; i < ret; i++)
			if (msgs[i].flags & I2C_M_RD)
				trace_i2c_reply(adap, &msgs[i], i);
		trace_i2c_result(adap, num, ret);
	}

	return ret;
}
EXPORT_SYMBOL(__i2c_transfer);

/**
 * i2c_transfer - execute a single or combined I2C message
 * @adap: Handle to I2C bus
 * @msgs: One or more messages to execute before STOP is issued
 * @num: Number of messages to be executed.
 */
int i2c_transfer(struct i2c_adapter *adap, struct i2c_msg *msgs, int num)
{
	int ret;

	if (!adap->algo->master_xfer) {
		dev_dbg(&adap->dev, "I2C level transfers not supported\n");
		return -EOPNOTSUPP;
	}

	/* 获取总线锁 */
	ret = __i2c_lock_bus_helper(adap);
	if (ret)
		return ret;

	ret = __i2c_transfer(adap, msgs, num);
	i2c_unlock_bus(adap, I2C_LOCK_SEGMENT);

	return ret;
}
EXPORT_SYMBOL(i2c_transfer);
```

**源码走读要点**：

1. **`i2c_transfer()` 是加锁版本**：先调用 `__i2c_lock_bus_helper()` 获取 `adap->bus_lock`（rt_mutex），防止并发传输冲突；再调用 `__i2c_transfer()`；最后解锁。
2. **`__i2c_transfer()` 不加锁**：供内部使用（如 SMBus 模拟层已经在更外层加锁）。
3. **`i2c_check_for_quirks()`**：检查 adapter 的硬件限制。例如某些 adapter 不支持：
   - 零长度消息 (`I2C_AQ_NO_ZERO_LEN_READ/WRITE`)
   - 超过 `max_read_len` / `max_write_len` 的消息
   - combined message（写后读）的限制
4. **自动重试机制**：仅在 `ret == -EAGAIN`（仲裁丢失）时重试，最多 `adap->retries` 次，受 `adap->timeout` 超时约束。
5. **原子传输**：`i2c_in_atomic_xfer_mode()` 判断是否在原子上下文（如关机前访问 PMIC），若是则调用 `master_xfer_atomic`（不可睡眠）。

**调用链**（以 I2C 读设备寄存器为例）：
```
driver: i2c_transfer(client->adapter, msgs, 2)   ← 写寄存器地址 + 读数据
  → __i2c_lock_bus_helper(adap)                    ← 获取 rt_mutex 总线锁
    → __i2c_transfer(adap, msgs, 2)
      → i2c_check_for_quirks(adap, msgs, 2)        ← 检查硬件限制
      → adap->algo->master_xfer(adap, msgs, 2)     ← 进入 adapter 驱动
        → rk3x_i2c_xfer()        [i2c-rk3x.c]     ← Rockchip 硬件实现
          → rk3x_i2c_xfer_common(..., false)       ← 中断驱动模式
            → rk3x_i2c_setup()                     ← 配置硬件寄存器
            → rk3x_i2c_start()                     ← 发送 START
            → wait_event_timeout(i2c->wait, ...)   ← 等待中断完成
  → i2c_unlock_bus(adap, I2C_LOCK_SEGMENT)         ← 释放总线锁
```

---

### 1.5 struct i2c_msg — 单次传输消息

**源码位置**：`include/uapi/linux/i2c.h`

```c
struct i2c_msg {
	__u16 addr;		/* slave address, 7bit or 10bit */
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

**关键字段解析**：

| 字段 | 含义 | 面试重点 |
|------|------|----------|
| `addr` | 从机地址（7bit 存低 7 位，10bit 需设 `I2C_M_TEN`） | 用户传入的是纯地址，内核在 `master_xfer` 中会左移 1 位并拼读写位 |
| `flags & I2C_M_RD` | 读操作（=1）或写操作（=0） | I2C 读操作必须分两个 msg：先写寄存器地址（WR），再读数据（RD） |
| `flags & I2C_M_TEN` | 10-bit 地址模式 | 需 adapter 支持 `I2C_FUNC_10BIT_ADDR` |
| `flags & I2C_M_DMA_SAFE` | buffer 可用于 DMA | 若 buffer 来自栈或 kmalloc(GFP_DMA)，driver 可直接用 |
| `flags & I2C_M_NOSTART` | 当前 msg 前不发送 START | 用于拼接多个 msg，中间用 Repeated START 而非 STOP+START |
| `len` | 数据长度（最大 65535，因 u16） | `i2c_transfer_buffer_flags()` 限制 count < 64K |
| `buf` | 数据缓冲区 | `i2cdev_ioctl_rdwr()` 中会从用户态拷贝到内核态临时 buffer |

**为什么 I2C 读寄存器必须分两个 `i2c_msg`？**

```c
struct i2c_msg msgs[2] = {
	{   /* msg[0]：写寄存器地址 */
		.addr = client->addr,
		.flags = 0,		/* 写方向 */
		.len = 1,
		.buf = &reg_addr,
	},
	{   /* msg[1]：读数据 */
		.addr = client->addr,
		.flags = I2C_M_RD,	/* 读方向 */
		.len = sizeof(read_buf),
		.buf = read_buf,
	},
};
i2c_transfer(client->adapter, msgs, 2);
```

时序上体现为：
```
START → addr+W → ACK → reg_addr → ACK → Repeated START → addr+R → ACK → data[0] → ACK → ... → data[N-1] → NACK → STOP
   ↑ msg[0] 开始                    ↑ msg[1] 开始（ Repeated START，非 STOP+START）
```

---

## 2. i2c-core-base.c — device 匹配、probe 与动态创建

---

### 2.1 i2c_device_match() — device 与 driver 的匹配规则

**源码位置**：`i2c-core-base.c:~90`

```c
static int i2c_device_match(struct device *dev, struct device_driver *drv)
{
	struct i2c_client	*client = i2c_verify_client(dev);
	struct i2c_driver	*driver;

	/* 1. 设备树 OF 风格匹配（现代平台最常用） */
	if (i2c_of_match_device(drv->of_match_table, client))
		return 1;

	/* 2. ACPI 风格匹配（x86 平台） */
	if (acpi_driver_match_device(dev, drv))
		return 1;

	/* 3. 传统 I2C id_table 匹配 */
	driver = to_i2c_driver(drv);
	if (i2c_match_id(driver->id_table, client))
		return 1;

	return 0;
}
```

**源码走读要点**：

1. **匹配优先级**：OF（设备树）> ACPI > id_table。RK3588 平台使用设备树，所以 `i2c_of_match_device()` 是主要匹配路径。
2. **`i2c_verify_client(dev)`**：安全检查，确认 `dev->type == &i2c_client_type`，防止把非 I2C device 误当成 i2c_client。
3. **`i2c_match_id()`**：遍历 `driver->id_table`，对比 `client->name`。`id_table` 是 legacy 机制，如 `{ "gt911", 0 }`。

---

### 2.2 i2c_device_probe() — 设备 probe 全流程

**源码位置**：`i2c-core-base.c:~300`

```c
static int i2c_device_probe(struct device *dev)
{
	struct i2c_client	*client = i2c_verify_client(dev);
	struct i2c_driver	*driver;
	bool do_power_on;
	int status;

	if (!client)
		return 0;

	/* 恢复 init_irq（设备树或 board_info 中指定的 IRQ） */
	client->irq = client->init_irq;

	/* 如果 init_irq 为空，从设备树/ACPI 解析中断 */
	if (!client->irq) {
		int irq = -ENOENT;

		if (client->flags & I2C_CLIENT_HOST_NOTIFY) {
			pm_runtime_get_sync(&client->adapter->dev);
			irq = i2c_smbus_host_notify_to_irq(client);
		} else if (dev->of_node) {
			irq = of_irq_get_byname(dev->of_node, "irq");
			if (irq == -EINVAL || irq == -ENODATA)
				irq = of_irq_get(dev->of_node, 0);
		} else if (ACPI_COMPANION(dev)) {
			bool wake_capable;
			irq = i2c_acpi_get_irq(client, &wake_capable);
			if (irq > 0 && wake_capable)
				client->flags |= I2C_CLIENT_WAKE;
		}
		if (irq == -EPROBE_DEFER)
			return irq;
		if (irq < 0)
			irq = 0;
		client->irq = irq;
	}

	driver = to_i2c_driver(dev->driver);

	/* 驱动必须提供至少一种匹配方式 */
	if (!driver->id_table &&
	    !acpi_driver_match_device(dev, dev->driver) &&
	    !i2c_of_match_device(dev->driver->of_match_table, client)) {
		status = -ENODEV;
		goto put_sync_adapter;
	}

	/* 配置唤醒中断 */
	if (client->flags & I2C_CLIENT_WAKE) {
		/* ... wakeirq setup ... */
	}

	/* 时钟默认配置 */
	status = of_clk_set_defaults(dev->of_node, false);

	/* 电源域 attach */
	do_power_on = !i2c_acpi_waive_d0_probe(dev);
	status = dev_pm_domain_attach(&client->dev, do_power_on);

	/* 打开 devres group，probe 中分配的资源统一归组 */
	client->devres_group_id = devres_open_group(&client->dev, NULL, GFP_KERNEL);

	/* 最终调用 driver 的 probe */
	if (driver->probe)
		status = driver->probe(client);
	else
		status = -EINVAL;

	if (status)
		goto err_release_driver_resources;

	return 0;

err_release_driver_resources:
	devres_release_group(&client->dev, client->devres_group_id);
	/* ... 清理路径 ... */
	return status;
}
```

**源码走读要点**：

1. **IRQ 解析顺序**：`init_irq`（静态指定）→ `I2C_CLIENT_HOST_NOTIFY`（SMBus 通知机制）→ `of_irq_get()`（设备树）→ `i2c_acpi_get_irq()`（ACPI）。RK3588 走设备树路径。
2. **`devres_open_group()`**：打开一个 devres group，driver probe 中通过 `devm_*` 分配的资源会挂在这个 group 下。probe 失败时 `devres_release_group()` 一键释放，避免资源泄漏。
3. **`dev_pm_domain_attach()`**： attach 电源域（power domain）。RK3588 的 I2C 控制器通常属于某个 power domain，需要在 probe 时上电。
4. **probe 失败后清理路径**：`err_release_driver_resources` → `err_detach_pm_domain` → `err_clear_wakeup_irq` → `put_sync_adapter`，层层回滚。

---

### 2.3 i2c_detect_address() — 设备地址扫描探测

**源码位置**：`i2c-core-base.c:~1750`

```c
static int i2c_detect_address(struct i2c_client *temp_client,
			      struct i2c_driver *driver)
{
	struct i2c_board_info info;
	struct i2c_adapter *adapter = temp_client->adapter;
	int addr = temp_client->addr;
	int err;

	/* 1. 地址合法性检查 */
	err = i2c_check_7bit_addr_validity_strict(addr);
	if (err) {
		dev_warn(&adapter->dev, "Invalid probe address 0x%02x\n", addr);
		return err;
	}

	/* 2. 跳过已占用地址 */
	if (i2c_check_addr_busy(adapter, addr))
		return 0;

	/* 3. 默认探测：发一个 SMBus Quick/Byte 看是否有 ACK */
	if (!i2c_default_probe(adapter, addr))
		return 0;

	/* 4. 调用 driver 自定义 detect 回调 */
	memset(&info, 0, sizeof(struct i2c_board_info));
	info.addr = addr;
	err = driver->detect(temp_client, &info);
	if (err) {
		/* -ENODEV 表示"没检测到"，不算错误 */
		return err == -ENODEV ? 0 : err;
	}

	/* 5. detect 成功，创建设备 */
	if (info.type[0] == '\0') {
		dev_err(&adapter->dev, "%s detection function provided no name\n",
			driver->driver.name);
	} else {
		struct i2c_client *client;
		client = i2c_new_client_device(adapter, &info);
		if (!IS_ERR(client))
			list_add_tail(&client->detected, &driver->clients);
	}
	return 0;
}
```

**源码走读要点**：

1. **三步探测**：地址合法性 → 地址是否已占用 → 默认探测（发 Quick/Byte 等短帧看是否 ACK）→ driver 自定义 detect。
2. **`i2c_default_probe()`**：根据 adapter 能力选择探测方式：
   - 优先 `I2C_FUNC_SMBUS_QUICK`（发 START+addr+STOP，看是否 ACK）
   - 次选 `I2C_FUNC_SMBUS_READ_BYTE`（读一个字节）
   - 对 EEPROM 地址范围（0x30-0x37, 0x50-0x5f）用 byte read 避免损坏数据
3. **Legacy detect 机制**：现代设备树平台（RK3588）已不依赖 `detect`，设备树中 `compatible` + `reg` 直接创建 client。但某些旧设备或热插拔场景仍可能用到。

---

### 2.4 i2c_new_client_device() — 动态创建 i2c_client

**源码位置**：`i2c-core-base.c:~700`

```c
/**
 * i2c_new_client_device - instantiate an i2c device
 * @adap: the adapter managing the device
 * @info: describes one I2C device; bus_num is ignored
 * Context: can sleep
 *
 * Create an i2c device. Binding is handled through driver model
 * probe()/remove() methods.
 */
struct i2c_client *
i2c_new_client_device(struct i2c_adapter *adap, struct i2c_board_info const *info)
{
	struct i2c_client	*client;
	int			status;

	client = kzalloc(sizeof *client, GFP_KERNEL);
	if (!client)
		return ERR_PTR(-ENOMEM);

	client->adapter = adap;
	client->dev.platform_data = info->platform_data;
	client->flags = info->flags;
	client->addr = info->addr;
	client->init_irq = info->irq;

	strscpy(client->name, info->type, sizeof(client->name));

	/* 地址合法性检查 */
	status = i2c_check_addr_validity(client->addr, client->flags);
	if (status)
		goto out_err_silent;

	/* 检查地址是否已被占用 */
	status = i2c_check_addr_busy(adap, i2c_encode_flags_to_addr(client));
	if (status)
		goto out_err;

	/* 设置 device model 属性 */
	client->dev.parent = &client->adapter->dev;
	client->dev.bus = &i2c_bus_type;
	client->dev.type = &i2c_client_type;
	client->dev.of_node = of_node_get(info->of_node);
	client->dev.fwnode = info->fwnode;

	i2c_dev_set_name(adap, client, info);

	/* 注册到 driver core */
	status = device_register(&client->dev);
	if (status)
		goto out_remove_swnode;

	return client;

out_remove_swnode:
	device_remove_software_node(&client->dev);
out_err_put_of_node:
	of_node_put(info->of_node);
out_err:
	dev_err(&adap->dev, "Failed to register i2c client %s at 0x%02x (%d)\n",
		client->name, client->addr, status);
out_err_silent:
	kfree(client);
	return ERR_PTR(status);
}
EXPORT_SYMBOL_GPL(i2c_new_client_device);
```

**源码走读要点**：

1. **`i2c_board_info` → `i2c_client`**：`i2c_board_info` 是模板（静态数据），`i2c_client` 是运行时对象（动态分配）。
2. **地址冲突检查**：`i2c_check_addr_busy()` 不仅检查当前 adapter，还递归检查 mux parent/children。对于 I2C mux/switch，同一个物理地址可能出现在多条虚拟总线上，但不能在同一条总线上重复。
3. **`i2c_dev_set_name()`**：生成设备名。格式为 `"i2c-%d-%04x"`，如 `"i2c-1-005d"`（总线 1，地址 0x5d）。ACPI 平台用 ACPI 设备名。
4. **`device_register()`**：注册到 `i2c_bus_type`，driver core 自动 match → probe。

---

## 3. i2c-rk3x.c — Rockchip I2C 主控驱动

**文件定位**：`drivers/i2c/busses/i2c-rk3x.c`

RK3588 的 I2C 控制器与 RK3399 使用相同 IP，因此在主线内核中由 `i2c-rk3x.c` 统一驱动，兼容 `rk3399-i2c` compatible。

---

### 3.1 rk3x_i2c_probe() — 控制器初始化

**源码位置**：`i2c-rk3x.c:~1000`

```c
static int rk3x_i2c_probe(struct platform_device *pdev)
{
	struct device_node *np = pdev->dev.of_node;
	const struct of_device_id *match;
	struct rk3x_i2c *i2c;
	int ret = 0;
	int bus_nr;
	u32 value;
	int irq;
	unsigned long clk_rate;

	i2c = devm_kzalloc(&pdev->dev, sizeof(struct rk3x_i2c), GFP_KERNEL);
	if (!i2c)
		return -ENOMEM;

	match = of_match_node(rk3x_i2c_match, np);
	i2c->soc_data = match->data;

	/* 从设备树解析 I2C 时序参数：clock-frequency, scl-rise-time 等 */
	i2c_parse_fw_timings(&pdev->dev, &i2c->t, true);

	/* 初始化 i2c_adapter */
	strscpy(i2c->adap.name, "rk3x-i2c", sizeof(i2c->adap.name));
	i2c->adap.owner = THIS_MODULE;
	i2c->adap.algo = &rk3x_i2c_algorithm;
	i2c->adap.retries = 3;
	i2c->adap.dev.of_node = np;
	i2c->adap.algo_data = i2c;
	i2c->adap.dev.parent = &pdev->dev;

	i2c->dev = &pdev->dev;
	spin_lock_init(&i2c->lock);
	init_waitqueue_head(&i2c->wait);

	/* IO 内存映射 */
	i2c->regs = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(i2c->regs))
		return PTR_ERR(i2c->regs);

	/* 从 alias 获取总线号 */
	bus_nr = of_alias_get_id(np, "i2c");

	/* 某些 SoC 需要通过 GRF 寄存器切换 I2C 接口版本 */
	if (i2c->soc_data->grf_offset >= 0) {
		struct regmap *grf;
		grf = syscon_regmap_lookup_by_phandle(np, "rockchip,grf");
		/* ... 写 GRF 切换控制位 ... */
	}

	/* 申请 IRQ */
	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;
	ret = devm_request_irq(&pdev->dev, irq, rk3x_i2c_irq,
			       0, dev_name(&pdev->dev), i2c);

	/* 获取时钟 */
	if (i2c->soc_data->calc_timings == rk3x_i2c_v0_calc_timings) {
		i2c->clk = devm_clk_get(&pdev->dev, NULL);
		i2c->pclk = i2c->clk;
	} else {
		i2c->clk = devm_clk_get(&pdev->dev, "i2c");
		i2c->pclk = devm_clk_get(&pdev->dev, "pclk");
	}

	ret = clk_prepare(i2c->clk);
	ret = clk_prepare(i2c->pclk);

	/* 注册时钟变更 notifier */
	i2c->clk_rate_nb.notifier_call = rk3x_i2c_clk_notifier_cb;
	ret = clk_notifier_register(i2c->clk, &i2c->clk_rate_nb);

	/* 使能时钟，计算分频 */
	clk_enable(i2c->clk);
	clk_rate = clk_get_rate(i2c->clk);
	rk3x_i2c_adapt_div(i2c, clk_rate);
	clk_disable(i2c->clk);

	/* 注册 adapter */
	ret = i2c_add_adapter(&i2c->adap);

	return 0;
}
```

**源码走读要点**：

1. **`i2c_parse_fw_timings()`**：从设备树读取 `clock-frequency`、`i2c-scl-rising-time-ns`、`i2c-scl-falling-time-ns` 等，用于后续计算分频值。RK3588 设备树中常见 `clock-frequency = <400000>;`。
2. **`rk3x_i2c_algorithm`**：adapter 的算法结构体，包含 `master_xfer`（中断模式）和 `master_xfer_atomic`（轮询模式，用于原子上下文）。
3. **GRF 切换**：部分旧 SoC（如 RK3066、RK3188）的 GRF（General Register Files）中有控制位切换 I2C 控制器版本。RK3399/RK3588 不需要。
4. **时钟 notifier**：当系统动态调整 I2C 时钟频率时，`rk3x_i2c_clk_notifier_cb()` 会重新计算分频值，保证 I2C 速率正确。
5. **先 `clk_enable` 算分频，再 `clk_disable`**：probe 阶段不需要持续使能时钟，等第一次传输时再使能。

---

### 3.2 rk3x_i2c_xfer() / rk3x_i2c_xfer_common() — 硬件传输实现

**源码位置**：`i2c-rk3x.c:~850`

```c
static int rk3x_i2c_xfer_common(struct i2c_adapter *adap,
				struct i2c_msg *msgs, int num, bool polling)
{
	struct rk3x_i2c *i2c = (struct rk3x_i2c *)adap->algo_data;
	unsigned long timeout, flags;
	u32 val;
	int ret = 0;
	int i;

	spin_lock_irqsave(&i2c->lock, flags);

	clk_enable(i2c->clk);
	clk_enable(i2c->pclk);

	i2c->is_last_msg = false;

	/* 逐条消息处理，rk3x_i2c_setup() 可能一次处理 2 条（combined write-read） */
	for (i = 0; i < num; i += ret) {
		ret = rk3x_i2c_setup(i2c, msgs + i, num - i);
		if (ret < 0)
			break;

		if (i + ret >= num)
			i2c->is_last_msg = true;

		spin_unlock_irqrestore(&i2c->lock, flags);

		rk3x_i2c_start(i2c);

		if (!polling) {
			/* 中断驱动：等待 waitqueue */
			timeout = wait_event_timeout(i2c->wait, !i2c->busy,
						     msecs_to_jiffies(WAIT_TIMEOUT));
		} else {
			/* 轮询模式：用于 atomic xfer */
			timeout = rk3x_i2c_wait_xfer_poll(i2c);
		}

		spin_lock_irqsave(&i2c->lock, flags);

		if (timeout == 0) {
			dev_err(i2c->dev, "timeout, ipd: 0x%02x, state: %d\n",
				i2c_readl(i2c, REG_IPD), i2c->state);
			/* 强制发送 STOP */
			i2c_writel(i2c, 0, REG_IEN);
			val = i2c_readl(i2c, REG_CON) & REG_CON_TUNING_MASK;
			val |= REG_CON_EN | REG_CON_STOP;
			i2c_writel(i2c, val, REG_CON);
			i2c->state = STATE_IDLE;
			ret = -ETIMEDOUT;
			break;
		}

		if (i2c->error) {
			ret = i2c->error;
			break;
		}
	}

	clk_disable(i2c->pclk);
	clk_disable(i2c->clk);

	spin_unlock_irqrestore(&i2c->lock, flags);

	return ret < 0 ? ret : num;
}

static int rk3x_i2c_xfer(struct i2c_adapter *adap,
			 struct i2c_msg *msgs, int num)
{
	return rk3x_i2c_xfer_common(adap, msgs, num, false);
}

static int rk3x_i2c_xfer_polling(struct i2c_adapter *adap,
				struct i2c_msg *msgs, int num)
{
	return rk3x_i2c_xfer_common(adap, msgs, num, true);
}
```

**源码走读要点**：

1. **传输主循环 `for (i = 0; i < num; i += ret)`**：
   - `rk3x_i2c_setup()` 返回本次处理了多少条 msg。对于 combined write-read（如 SMBus read），可能一次处理 2 条 msg。
   - 普通情况 `ret = 1`，逐条处理。
2. **`rk3x_i2c_start()` 发送 START**：使能中断，启动传输。之后 CPU 等待 `wait_event_timeout(i2c->wait, !i2c->busy, ...)`。
3. **超时处理**：`WAIT_TIMEOUT = 1000ms`。超时后强制发送 STOP，返回 `-ETIMEDOUT`。这是 I2C 调试中最常见的错误码之一。
4. **时钟管理**：传输前 `clk_enable()`，传输后 `clk_disable()`。RK3588 支持 runtime PM，不传输时关闭时钟省电。
5. **原子模式**：`rk3x_i2c_xfer_polling()` 不使用中断，而是忙等轮询 `rk3x_i2c_wait_xfer_poll()`，每 5us 读一次 IPD 寄存器。用于系统 suspend/shutdown 前访问 PMIC 等不能睡眠的场景。

---

### 3.3 rk3x_i2c_setup() — 传输前硬件配置

**源码位置**：`i2c-rk3x.c:~780`

```c
static int rk3x_i2c_setup(struct rk3x_i2c *i2c, struct i2c_msg *msgs, int num)
{
	u32 addr = (msgs[0].addr & 0x7f) << 1;
	int ret = 0;

	/*
	 * 硬件优化：如果满足 combined write-read（第1条写、长度<4、第2条读），
	 * 可用 MRXADDR/MRXRADDR 寄存器直接配置，省一次软件干预。
	 */
	if (num >= 2 && msgs[0].len < 4 &&
	    !(msgs[0].flags & I2C_M_RD) && (msgs[1].flags & I2C_M_RD)) {
		u32 reg_addr = 0;
		int i;

		for (i = 0; i < msgs[0].len; ++i) {
			reg_addr |= msgs[0].buf[i] << (i * 8);
			reg_addr |= REG_MRXADDR_VALID(i);
		}

		i2c->msg = &msgs[1];
		i2c->mode = REG_CON_MOD_REGISTER_TX;

		i2c_writel(i2c, addr | REG_MRXADDR_VALID(0), REG_MRXADDR);
		i2c_writel(i2c, reg_addr, REG_MRXRADDR);

		ret = 2;
	} else {
		/* 普通单条消息处理 */
		if (msgs[0].flags & I2C_M_RD) {
			addr |= 1;
			i2c->mode = REG_CON_MOD_REGISTER_TX;
			i2c_writel(i2c, addr | REG_MRXADDR_VALID(0), REG_MRXADDR);
			i2c_writel(i2c, 0, REG_MRXRADDR);
		} else {
			i2c->mode = REG_CON_MOD_TX;
		}

		i2c->msg = &msgs[0];
		ret = 1;
	}

	i2c->addr = msgs[0].addr;
	i2c->busy = true;
	i2c->state = STATE_START;
	i2c->processed = 0;
	i2c->error = 0;

	rk3x_i2c_clean_ipd(i2c);

	return ret;
}
```

**源码走读要点**：

1. **Combined write-read 硬件优化**：
   - 典型场景：写寄存器地址（1~3 字节）+ 读数据。如 `msgs[0]` 写 `0x01`（寄存器地址），`msgs[1]` 读 2 字节数据。
   - 硬件支持 `REGISTER_TX` 模式：把 slave addr 写入 `MRXADDR`，把寄存器地址写入 `MRXRADDR`，硬件自动发送 START → addr+W → reg_addr → Repeated START → addr+R → 读数据。
   - 省掉一次 CPU 中断干预，提高效率。
2. **普通读操作**：即使是单条读 msg，也需要先发送 slave addr（写方向），所以用 `REG_CON_MOD_REGISTER_TX`。
3. **写操作**：直接用 `REG_CON_MOD_TX`，把数据填入 TXBUFFER。
4. **`rk3x_i2c_clean_ipd()`**：清除所有中断 pending 位，防止旧中断干扰新传输。

---

### 3.4 中断处理：rk3x_i2c_irq()

**源码位置**：`i2c-rk3x.c:~500`

```c
static irqreturn_t rk3x_i2c_irq(int irqno, void *dev_id)
{
	struct rk3x_i2c *i2c = dev_id;
	unsigned int ipd;

	spin_lock(&i2c->lock);

	ipd = i2c_readl(i2c, REG_IPD);
	if (i2c->state == STATE_IDLE) {
		dev_warn(i2c->dev, "irq in STATE_IDLE, ipd = 0x%x\n", ipd);
		rk3x_i2c_clean_ipd(i2c);
		goto out;
	}

	/* 清除不关心的中断位：BTF（byte transmit finish）、BRF（byte receive finish） */
	ipd &= ~(REG_INT_BTF | REG_INT_BTF);

	/* 处理 NACK */
	if (ipd & REG_INT_NAKRCV) {
		i2c_writel(i2c, REG_INT_NAKRCV, REG_IPD);
		ipd &= ~REG_INT_NAKRCV;
		if (!(i2c->msg->flags & I2C_M_IGNORE_NAK))
			rk3x_i2c_stop(i2c, -ENXIO);
	}

	if ((ipd & REG_INT_ALL) == 0)
		goto out;

	/* 状态机分发 */
	switch (i2c->state) {
	case STATE_START:
		rk3x_i2c_handle_start(i2c, ipd);
		break;
	case STATE_WRITE:
		rk3x_i2c_handle_write(i2c, ipd);
		break;
	case STATE_READ:
		rk3x_i2c_handle_read(i2c, ipd);
		break;
	case STATE_STOP:
		rk3x_i2c_handle_stop(i2c, ipd);
		break;
	case STATE_IDLE:
		break;
	}

out:
	spin_unlock(&i2c->lock);
	return IRQ_HANDLED;
}
```

**源码走读要点**：

1. **状态机**：`STATE_START` → `STATE_WRITE/READ` → `STATE_STOP` → `STATE_IDLE`。每个状态只关心特定的中断位。
2. **NACK 处理**：`REG_INT_NAKRCV` 表示从机没有 ACK。如果没有设 `I2C_M_IGNORE_NAK`，直接调用 `rk3x_i2c_stop(i2c, -ENXIO)` 结束传输。这是 I2C 设备无响应时的典型错误路径。
3. **忽略 BTF/BRF**：Rockchip I2C 控制器以 "frame finish"（MBTF/MBRF）为主要通知点，而非单个 byte。BTF/BRF 是细粒度中断，这里不关心。
4. **`spin_lock()` 全程保护**：中断处理程序与 `rk3x_i2c_xfer_common()` 共享 `i2c` 结构体，必须关中断保护状态机和寄存器访问。

#### 各状态处理函数

**`rk3x_i2c_handle_start()`**：
```c
static void rk3x_i2c_handle_start(struct rk3x_i2c *i2c, unsigned int ipd)
{
	if (!(ipd & REG_INT_START)) {
		rk3x_i2c_stop(i2c, -EIO);
		return;
	}
	i2c_writel(i2c, REG_INT_START, REG_IPD);
	i2c_writel(i2c, i2c_readl(i2c, REG_CON) & ~REG_CON_START, REG_CON);

	if (i2c->mode == REG_CON_MOD_TX) {
		i2c_writel(i2c, REG_INT_MBTF | REG_INT_NAKRCV, REG_IEN);
		i2c->state = STATE_WRITE;
		rk3x_i2c_fill_transmit_buf(i2c);
	} else {
		i2c_writel(i2c, REG_INT_MBRF | REG_INT_NAKRCV, REG_IEN);
		i2c->state = STATE_READ;
		rk3x_i2c_prepare_read(i2c);
	}
}
```
- START 中断到达后，清除 START bit，根据模式切换到 WRITE 或 READ，使能对应中断（MBTF/MBRF）。

**`rk3x_i2c_handle_write()`**：
```c
static void rk3x_i2c_handle_write(struct rk3x_i2c *i2c, unsigned int ipd)
{
	if (!(ipd & REG_INT_MBTF)) {
		rk3x_i2c_stop(i2c, -EIO);
		return;
	}
	i2c_writel(i2c, REG_INT_MBTF, REG_IPD);

	if (i2c->processed == i2c->msg->len)
		rk3x_i2c_stop(i2c, i2c->error);
	else
		rk3x_i2c_fill_transmit_buf(i2c);
}
```
- MBTF（Master Byte Transmit Finish）到达后，若还有数据未发完，继续填 TXBUFFER；若发完则发送 STOP。

**`rk3x_i2c_handle_read()`**：
```c
static void rk3x_i2c_handle_read(struct rk3x_i2c *i2c, unsigned int ipd)
{
	if (!(ipd & REG_INT_MBRF))
		return;
	i2c_writel(i2c, REG_INT_MBRF | REG_INT_START, REG_IPD);

	unsigned int len = i2c->msg->len - i2c->processed;
	if (len > 32)
		len = 32;

	/* 从 RXBUFFER 读数据，每 32 字节一批 */
	for (i = 0; i < len; ++i) {
		if (i % 4 == 0)
			val = i2c_readl(i2c, RXBUFFER_BASE + (i / 4) * 4);
		byte = (val >> ((i % 4) * 8)) & 0xff;
		i2c->msg->buf[i2c->processed++] = byte;
	}

	if (i2c->processed == i2c->msg->len)
		rk3x_i2c_stop(i2c, i2c->error);
	else
		rk3x_i2c_prepare_read(i2c);  /* 准备读下一批（最多 32 字节） */
}
```
- MBRF（Master Byte Receive Finish）到达后，从 RXBUFFER 读取最多 32 字节。
- Rockchip I2C RXBUFFER 深度 32 字节，所以长消息要分多批读取。每批读完若未结束，再写 `MRXCNT` 触发下一批。

**`rk3x_i2c_stop()`**：
```c
static void rk3x_i2c_stop(struct rk3x_i2c *i2c, int error)
{
	i2c->processed = 0;
	i2c->msg = NULL;
	i2c->error = error;

	if (i2c->is_last_msg) {
		/* 最后一条 msg：发送 STOP 条件 */
		i2c_writel(i2c, REG_INT_STOP, REG_IEN);
		i2c->state = STATE_STOP;
		ctrl = i2c_readl(i2c, REG_CON);
		ctrl |= REG_CON_STOP;
		i2c_writel(i2c, ctrl, REG_CON);
	} else {
		/* 非最后一条：准备下一条 msg */
		i2c->busy = false;
		i2c->state = STATE_IDLE;
		/* 清除控制器状态，模拟 Repeated START */
		ctrl = i2c_readl(i2c, REG_CON) & REG_CON_TUNING_MASK;
		i2c_writel(i2c, ctrl, REG_CON);
		wake_up(&i2c->wait);  /* 唤醒 rk3x_i2c_xfer_common */
	}
}
```
- 若是最后一条 msg，发送 STOP 条件，等 STOP 中断到达后再唤醒等待者。
- 若不是最后一条（如 combined write-read 的两条 msg），直接唤醒 `rk3x_i2c_xfer_common` 中的 `wait_event_timeout`，继续处理下一条。

---

### 3.5 时钟分频计算：rk3x_i2c_v1_calc_timings()

**源码位置**：`i2c-rk3x.c:~600`

RK3399/RK3588 使用 v1 版本的时序计算，支持 Standard-mode（100K）、Fast-mode（400K）、Fast-mode Plus（1M）。

```c
static int rk3x_i2c_v1_calc_timings(unsigned long clk_rate,
				    struct i2c_timings *t,
				    struct rk3x_i2c_calced_timings *t_calc)
{
	/* 核心公式（来自源码注释）：
	 * l = divl + 1; h = divh + 1; T = Tclk_i2c;
	 * tHigh = 8 * h * T;
	 * tLow  = 8 * l * T;
	 * tHD;sda = (l * s + 1) * T;    // s = sda_update_config + 1
	 * tSU;sda = [(8 - s) * l + 1] * T;
	 * tSU;sta = (8h * u + 1) * T;    // u = start_setup_config + 1
	 * tSU;sto = (8h * p + 1) * T;    // p = stop_setup_config + 1
	 */

	/* 1. 根据目标频率选 I2C spec 参数 */
	spec = rk3x_i2c_get_spec(t->bus_freq_hz);

	/* 2. 计算最小分频 */
	clk_rate_khz = DIV_ROUND_UP(clk_rate, 1000);
	scl_rate_khz = t->bus_freq_hz / 1000;
	min_total_div = DIV_ROUND_UP(clk_rate_khz, scl_rate_khz * 8);

	/* 3. 分别计算 high/low 分频，满足 tHIGH/tLOW 规范 */
	min_high_ns = t->scl_rise_ns + spec->min_high_ns;
	min_high_div = DIV_ROUND_UP(clk_rate_khz * min_high_ns, 8 * 1000000);

	min_low_ns = t->scl_fall_ns + spec->min_low_ns;
	min_low_div = DIV_ROUND_UP(clk_rate_khz * min_low_ns, 8 * 1000000);

	/* 4. 分配多余的分频到 low/high */
	if (min_div_for_hold >= min_total_div) {
		t_calc->div_low = min_low_div;
		t_calc->div_high = min_high_div;
	} else {
		extra_div = min_total_div - min_div_for_hold;
		extra_low_div = DIV_ROUND_UP(min_low_div * extra_div,
					     min_div_for_hold);
		t_calc->div_low = min_low_div + extra_low_div;
		t_calc->div_high = min_high_div + (extra_div - extra_low_div);
	}

	/* 5. 计算 tuning 参数：sda_update / start_setup / stop_setup */
	for (sda_update_cfg = 3; sda_update_cfg > 0; sda_update_cfg--) {
		max_hold_data_ns = DIV_ROUND_UP((sda_update_cfg * t_calc->div_low + 1)
						* 1000000, clk_rate_khz);
		min_setup_data_ns = DIV_ROUND_UP(((8 - sda_update_cfg) * t_calc->div_low + 1)
						 * 1000000, clk_rate_khz);
		if (max_hold_data_ns < spec->max_data_hold_ns &&
		    min_setup_data_ns > spec->min_data_setup_ns)
			break;
	}

	/* 最终写入 REG_CON 的 tuning 字段 */
	t_calc->tuning = REG_CON_SDA_CFG(--sda_update_cfg) |
			 REG_CON_STA_CFG(--stp_sta_cfg) |
			 REG_CON_STO_CFG(--stp_sto_cfg);

	/* 硬件隐含 +1，所以写入寄存器时减 1 */
	t_calc->div_low--;
	t_calc->div_high--;
}
```

**源码走读要点**：

1. **分频基础**：Rockchip I2C 时钟先经过 `8 * (div + 1)` 分频得到 SCL。即 `SCL = clk_i2c / (8 * (div_low + 1 + div_high + 1))`。
2. **满足 I2C 规范**：`tHIGH` 和 `tLOW` 必须大于 spec 最小值（SM: 4μs/4.7μs，FM: 0.6μs/1.3μs，FM+: 0.26μs/0.5μs）。
3. **tuning 参数**：不只是分频，还有 `SDA_CFG`、`STA_CFG`、`STO_CFG` 三个微调参数，控制：
   - `SDA_CFG`：数据保持时间 tHD;DAT
   - `STA_CFG`：重复 START 的建立时间 tSU;STA
   - `STO_CFG`：STOP 的建立时间 tSU;STO
4. **实际写入**：`rk3x_i2c_adapt_div()` 把 `div_low/div_high` 写入 `REG_CLKDIV`，把 `tuning` 写入 `REG_CON`。

---

## 4. i2c-dev.c — 用户态接口

**文件定位**：`drivers/i2c/i2c-dev.c`

i2c-dev 为每个已注册的 `i2c_adapter` 创建一个字符设备 `/dev/i2c-N`，使用户态可以直接通过 `ioctl` 读写 I2C 总线上的任意设备。

---

### 4.1 i2cdev_open() / i2cdev_release()

**源码位置**：`i2c-dev.c:~500`

```c
static int i2cdev_open(struct inode *inode, struct file *file)
{
	unsigned int minor = iminor(inode);
	struct i2c_client *client;
	struct i2c_adapter *adap;

	adap = i2c_get_adapter(minor);
	if (!adap)
		return -ENODEV;

	/*
	 * 创建一个匿名的 i2c_client，**不注册到 driver core**。
	 * 后续通过 I2C_SLAVE / I2C_SLAVE_FORCE ioctl 设置目标地址。
	 */
	client = kzalloc(sizeof(*client), GFP_KERNEL);
	if (!client) {
		i2c_put_adapter(adap);
		return -ENOMEM;
	}
	snprintf(client->name, I2C_NAME_SIZE, "i2c-dev %d", adap->nr);

	client->adapter = adap;
	file->private_data = client;

	return 0;
}

static int i2cdev_release(struct inode *inode, struct file *file)
{
	struct i2c_client *client = file->private_data;

	i2c_put_adapter(client->adapter);
	kfree(client);
	file->private_data = NULL;

	return 0;
}
```

**源码走读要点**：

1. **匿名 client**：`i2cdev_open()` 创建的 `i2c_client` 没有调用 `device_register()`，纯粹作为地址和 adapter 引用的容器。
2. **`i2c_get_adapter(minor)`**：通过 `idr_find()` 根据 minor 号（= 总线号）查找 adapter，同时增加 module 引用计数。
3. **`i2c_put_adapter()`**：release 时递减引用计数，防止 adapter 模块被卸载时仍有用户态引用。
4. **open 时不绑定地址**：刚打开 `/dev/i2c-1` 时还没有目标设备地址，必须通过 `I2C_SLAVE` ioctl 设置。

---

### 4.2 i2cdev_ioctl() — 命令分发

**源码位置**：`i2c-dev.c:~400`

```c
static long i2cdev_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct i2c_client *client = file->private_data;
	unsigned long funcs;

	switch (cmd) {
	case I2C_SLAVE:
	case I2C_SLAVE_FORCE:
		/* 设置目标 slave 地址 */
		if ((arg > 0x3ff) ||
		    (((client->flags & I2C_M_TEN) == 0) && arg > 0x7f))
			return -EINVAL;
		if (cmd == I2C_SLAVE && i2cdev_check_addr(client->adapter, arg))
			return -EBUSY;
		client->addr = arg;
		return 0;

	case I2C_TENBIT:
		/* 切换 10-bit 地址模式 */
		if (arg)
			client->flags |= I2C_M_TEN;
		else
			client->flags &= ~I2C_M_TEN;
		return 0;

	case I2C_FUNCS:
		/* 查询 adapter 支持的功能 */
		funcs = i2c_get_functionality(client->adapter);
		return put_user(funcs, (unsigned long __user *)arg);

	case I2C_RDWR: {
		/* 核心：直接发送 i2c_msg 序列 */
		struct i2c_rdwr_ioctl_data rdwr_arg;
		struct i2c_msg *rdwr_pa;

		if (copy_from_user(&rdwr_arg, (void __user *)arg, sizeof(rdwr_arg)))
			return -EFAULT;
		if (!rdwr_arg.msgs || rdwr_arg.nmsgs == 0)
			return -EINVAL;
		if (rdwr_arg.nmsgs > I2C_RDWR_IOCTL_MAX_MSGS)
			return -EINVAL;

		rdwr_pa = memdup_user(rdwr_arg.msgs,
				      rdwr_arg.nmsgs * sizeof(struct i2c_msg));
		if (IS_ERR(rdwr_pa))
			return PTR_ERR(rdwr_pa);

		return i2cdev_ioctl_rdwr(client, rdwr_arg.nmsgs, rdwr_pa);
	}

	case I2C_SMBUS: {
		/* SMBus 协议传输 */
		struct i2c_smbus_ioctl_data data_arg;
		if (copy_from_user(&data_arg, (void __user *)arg, sizeof(data_arg)))
			return -EFAULT;
		return i2cdev_ioctl_smbus(client, data_arg.read_write,
					  data_arg.command, data_arg.size,
					  data_arg.data);
	}

	case I2C_RETRIES:
		client->adapter->retries = arg;
		break;
	case I2C_TIMEOUT:
		/* 单位：10ms */
		client->adapter->timeout = msecs_to_jiffies(arg * 10);
		break;
	default:
		return -ENOTTY;
	}
	return 0;
}
```

**源码走读要点**：

1. **`I2C_SLAVE` vs `I2C_SLAVE_FORCE`**：
   - `I2C_SLAVE`：检查目标地址是否已被内核驱动占用（`i2cdev_check_addr()`），若占用则返回 `-EBUSY`。安全。
   - `I2C_SLAVE_FORCE`：跳过地址检查，直接设置。危险：可能和内核驱动同时访问同一设备。
2. **`I2C_FUNCS`**：查询 adapter 能力掩码，如是否支持 10-bit 地址、SMBus、PEC 等。用户态库（如 `libi2c`）先查询再决定用哪种协议。
3. **`I2C_RDWR`**：最通用的接口，允许一次传输多个 `i2c_msg`。`i2cdetect`、`i2cget`、`i2cset` 都基于此。
4. **`I2C_SMBUS`**：专用于 SMBus 协议（quick、byte、byte_data、word_data、block_data 等），`sensors` 等工具使用。

---

### 4.3 i2cdev_ioctl_rdwr() — I2C_RDWR 实现

**源码位置**：`i2c-dev.c:~250`

```c
static noinline int i2cdev_ioctl_rdwr(struct i2c_client *client,
				      unsigned nmsgs, struct i2c_msg *msgs)
{
	u8 __user **data_ptrs;
	int i, res;

	data_ptrs = kmalloc_array(nmsgs, sizeof(u8 __user *), GFP_KERNEL);
	if (data_ptrs == NULL)
		return -ENOMEM;

	res = 0;
	for (i = 0; i < nmsgs; i++) {
		/* 限制单 msg 最大 8192 字节 */
		if (msgs[i].len > 8192) {
			res = -EINVAL;
			break;
		}

		data_ptrs[i] = (u8 __user *)msgs[i].buf;
		/* 把用户态 buffer 拷贝到内核 */
		msgs[i].buf = memdup_user(data_ptrs[i], msgs[i].len);
		if (IS_ERR(msgs[i].buf)) {
			res = PTR_ERR(msgs[i].buf);
			break;
		}
		/* memdup_user 用 GFP_KERNEL，对 DMA 安全 */
		msgs[i].flags |= I2C_M_DMA_SAFE;

		/* I2C_M_RECV_LEN：第 1 字节是后续长度 */
		if (msgs[i].flags & I2C_M_RECV_LEN) {
			if (!(msgs[i].flags & I2C_M_RD) ||
			    msgs[i].len < 1 || msgs[i].buf[0] < 1 ||
			    msgs[i].len < msgs[i].buf[0] + I2C_SMBUS_BLOCK_MAX) {
				res = -EINVAL;
				break;
			}
			msgs[i].len = msgs[i].buf[0];
		}
	}

	if (res < 0)
		goto cleanup;

	/* 调用核心传输函数 */
	res = i2c_transfer(client->adapter, msgs, nmsgs);

	/* 把读到的数据拷贝回用户态 */
	while (i-- > 0) {
		if (res >= 0 && (msgs[i].flags & I2C_M_RD)) {
			if (copy_to_user(data_ptrs[i], msgs[i].buf, msgs[i].len))
				res = -EFAULT;
		}
		kfree(msgs[i].buf);
	}

	/* ... cleanup ... */
	return res;
}
```

**源码走读要点**：

1. **用户态 → 内核态拷贝**：`memdup_user()` 把每个 msg 的 `buf` 从用户空间拷贝到内核空间。因为 `i2c_transfer()` 最终可能在中断上下文访问 buffer，不能直接用用户态指针。
2. **`I2C_M_DMA_SAFE`**：`memdup_user()` 使用 `GFP_KERNEL` 分配，对 DMA 安全。如果用户态已经提供了 DMA-safe buffer（如 mmap 的物理连续内存），理论上可以优化跳过拷贝，但 i2c-dev 当前不利用这一优化。
3. **`I2C_M_RECV_LEN`**：用于 SMBus block read。用户态传入的 buffer 第 0 字节预填 "额外字节数"，内核据此调整 `msgs[i].len`。如 `buf[0] = 32` 表示后续最多 32 字节数据。
4. **拷贝回用户态**：仅对读 msg（`I2C_M_RD`）执行 `copy_to_user()`。写 msg 的数据在传输前已拷贝到内核，传输后直接释放。

**完整调用链**（用户态 i2cget 工具）：
```
userspace: i2cget -y 1 0x5d 0x01
  → open("/dev/i2c-1", O_RDWR)
    → i2cdev_open()                     [i2c-dev.c]
      → i2c_get_adapter(1)              ← minor = 1 → /dev/i2c-1
      → kzalloc anonymous i2c_client
  → ioctl(fd, I2C_SLAVE, 0x5d)
    → i2cdev_ioctl()                    [i2c-dev.c]
      → client->addr = 0x5d
  → ioctl(fd, I2C_RDWR, &rdwr)
    → i2cdev_ioctl()                    [i2c-dev.c]
      → i2cdev_ioctl_rdwr(client, 2, msgs)
        → memdup_user() 拷贝用户 buffer
        → i2c_transfer(client->adapter, msgs, 2)   [i2c-core-base.c]
          → __i2c_lock_bus_helper(adap)
            → __i2c_transfer(adap, msgs, 2)
              → adap->algo->master_xfer(adap, msgs, 2)
                → rk3x_i2c_xfer()       [i2c-rk3x.c]
                  → rk3x_i2c_xfer_common(..., false)
                    → rk3x_i2c_setup()  ← 配置寄存器
                    → rk3x_i2c_start()  ← 发 START
                    → wait_event_timeout() ← 等中断完成
                    → rk3x_i2c_irq()    ← 中断处理
                      → rk3x_i2c_handle_start/write/read/stop
          → i2c_unlock_bus(adap, ...)
        → copy_to_user() 把读到的数据拷回用户态
        → kfree() 释放内核临时 buffer
```

---

### 4.4 i2cdev_ioctl_smbus() — SMBus 传输实现

**源码位置**：`i2c-dev.c:~320`

```c
static noinline int i2cdev_ioctl_smbus(struct i2c_client *client,
				       u8 read_write, u8 command, u32 size,
				       union i2c_smbus_data __user *data)
{
	union i2c_smbus_data temp = {};
	int datasize, res;

	/* 验证 size 参数合法性 */
	if ((size != I2C_SMBUS_BYTE) && ... &&
	    (size != I2C_SMBUS_I2C_BLOCK_DATA))
		return -EINVAL;

	if ((read_write != I2C_SMBUS_READ) &&
	    (read_write != I2C_SMBUS_WRITE))
		return -EINVAL;

	/* 不需要 data 的协议：QUICK、BYTE write */
	if ((size == I2C_SMBUS_QUICK) ||
	    ((size == I2C_SMBUS_BYTE) && (read_write == I2C_SMBUS_WRITE)))
		return i2c_smbus_xfer(client->adapter, client->addr,
				    client->flags, read_write,
				    command, size, NULL);

	if (data == NULL)
		return -EINVAL;

	/* 计算数据大小 */
	if ((size == I2C_SMBUS_BYTE_DATA) || (size == I2C_SMBUS_BYTE))
		datasize = sizeof(data->byte);
	else if ((size == I2C_SMBUS_WORD_DATA) || (size == I2C_SMBUS_PROC_CALL))
		datasize = sizeof(data->word);
	else
		datasize = sizeof(data->block);

	/* 写操作：从用户态拷贝数据 */
	if ((size == I2C_SMBUS_PROC_CALL) ||
	    (size == I2C_SMBUS_BLOCK_PROC_CALL) ||
	    (size == I2C_SMBUS_I2C_BLOCK_DATA) ||
	    (read_write == I2C_SMBUS_WRITE)) {
		if (copy_from_user(&temp, data, datasize))
			return -EFAULT;
	}

	/* 转换旧版 I2C_BLOCK_BROKEN 为新版 I2C_BLOCK_DATA */
	if (size == I2C_SMBUS_I2C_BLOCK_BROKEN) {
		size = I2C_SMBUS_I2C_BLOCK_DATA;
		if (read_write == I2C_SMBUS_READ)
			temp.block[0] = I2C_SMBUS_BLOCK_MAX;
	}

	/* 调用 SMBus 核心层 */
	res = i2c_smbus_xfer(client->adapter, client->addr, client->flags,
			     read_write, command, size, &temp);

	/* 读操作：把数据拷贝回用户态 */
	if (!res && ((size == I2C_SMBUS_PROC_CALL) ||
		     (size == I2C_SMBUS_BLOCK_PROC_CALL) ||
		     (read_write == I2C_SMBUS_READ))) {
		if (copy_to_user(data, &temp, datasize))
			return -EFAULT;
	}
	return res;
}
```

**源码走读要点**：

1. **`i2c_smbus_xfer()` 位置**：`drivers/i2c/i2c-core-smbus.c`。如果 adapter 有原生 `smbus_xfer`，直接调用；否则通过 `i2c_smbus_xfer_emulated()` 用 I2C msg 模拟 SMBus 协议。
2. **`I2C_SMBUS_I2C_BLOCK_BROKEN`**：兼容旧版接口。新版 `I2C_SMBUS_I2C_BLOCK_DATA` 要求 `block[0]` 存长度，旧版读操作不存长度，这里自动转换。
3. **SMBus 模拟层**：`i2c_smbus_xfer_emulated()`（`i2c-core-smbus.c:~400`）把 SMBus 操作拆分为 1~2 个 `i2c_msg`：
   - `SMBUS_BYTE_DATA`：写时拆为 1 个 msg（addr+W, command, data）；读时拆为 2 个 msg（写 command，读 1 字节）。
   - `SMBUS_BLOCK_DATA`：更复杂，涉及 `I2C_M_RECV_LEN`。

**SMBus → I2C 模拟调用链**：
```
i2cdev_ioctl_smbus()
  → i2c_smbus_xfer(adapter, addr, flags, read_write, command, size, &temp)
    [i2c-core-smbus.c]
    → __i2c_smbus_xfer()
      → 若 adapter->algo->smbus_xfer 存在 → 直接调用原生 SMBus
      → 否则 → i2c_smbus_xfer_emulated()
        → 根据 size 构造 1~2 个 i2c_msg
        → __i2c_transfer(adapter, msg, nmsgs)
          → adap->algo->master_xfer()
            → rk3x_i2c_xfer()
```

---

## 5. 关键数据结构汇总

### 5.1 struct i2c_adapter

```c
struct i2c_adapter {
	struct module *owner;
	unsigned int class;
	const struct i2c_algorithm *algo;  /* 核心：xfer() 实现 */
	void *algo_data;
	const struct i2c_lock_operations *lock_ops;
	struct rt_mutex bus_lock;          /* 总线并发锁 */
	int timeout;                       /* 传输超时（jiffies） */
	int retries;                       /* 仲裁丢失重试次数 */
	struct device dev;
	int nr;                            /* 总线号，对应 /dev/i2c-N */
	char name[48];
	struct i2c_bus_recovery_info *bus_recovery_info;
	const struct i2c_adapter_quirks *quirks;
	/* ... */
};
```

### 5.2 struct i2c_algorithm

```c
struct i2c_algorithm {
	int (*master_xfer)(struct i2c_adapter *adap, struct i2c_msg *msgs, int num);
	int (*master_xfer_atomic)(struct i2c_adapter *adap, struct i2c_msg *msgs, int num);
	int (*smbus_xfer)(struct i2c_adapter *adap, u16 addr, unsigned short flags,
			  char read_write, u8 command, int size,
			  union i2c_smbus_data *data);
	u32 (*functionality)(struct i2c_adapter *adap);
};
```

### 5.3 struct i2c_driver

```c
struct i2c_driver {
	unsigned int class;
	int (*probe)(struct i2c_client *client);
	void (*remove)(struct i2c_client *client);
	void (*shutdown)(struct i2c_client *client);
	struct device_driver driver;
	const struct i2c_device_id *id_table;
	int (*detect)(struct i2c_client *client, struct i2c_board_info *info);
	const unsigned short *address_list;
	struct list_head clients;
};
```

### 5.4 struct i2c_client

```c
struct i2c_client {
	unsigned short flags;       /* I2C_CLIENT_TEN, I2C_CLIENT_PEC 等 */
	unsigned short addr;        /* 7bit 地址存低 7 位 */
	char name[I2C_NAME_SIZE];
	struct i2c_adapter *adapter;
	struct device dev;
	int irq;
	/* ... */
};
```

---

## 6. 面试速查：关键调用链

### Adapter 注册与设备创建
```
rk3x_i2c_probe()
  → i2c_add_adapter(&i2c->adap)
    → i2c_register_adapter()
      → device_register()              ← 注册到 i2c_bus_type
      → of_i2c_register_devices()      ← 创建设备树中声明的设备
        → of_i2c_get_board_info()      ← 从 of_node 解析 addr/irq
        → i2c_new_client_device()
          → device_register()          ← 注册 client，触发 match → probe
```

### Driver 注册与设备匹配
```
module_i2c_driver(gt911_driver)
  → i2c_register_driver()
    → driver_register()
      → 对已存在的 device：i2c_device_match()
        → i2c_of_match_device() / i2c_match_id()
      → 匹配成功：i2c_device_probe()
        → driver->probe(client)
```

### I2C 传输（内核态）
```
driver: i2c_transfer(adapter, msgs, num)
  → __i2c_lock_bus_helper(adapter)       ← rt_mutex_lock
    → __i2c_transfer(adapter, msgs, num)
      → i2c_check_for_quirks()
      → adap->algo->master_xfer(adapter, msgs, num)
        → rk3x_i2c_xfer()
          → rk3x_i2c_xfer_common(..., false)
            → rk3x_i2c_setup()          ← 配置硬件
            → rk3x_i2c_start()          ← 发 START
            → wait_event_timeout()       ← 等待中断
            → rk3x_i2c_irq()
              → rk3x_i2c_handle_start/write/read/stop
  → i2c_unlock_bus(adapter, I2C_LOCK_SEGMENT)
```

### 用户态 I2C 读写
```
userspace: open("/dev/i2c-1") → i2cdev_open()
userspace: ioctl(I2C_SLAVE, addr) → client->addr = addr
userspace: ioctl(I2C_RDWR, &rdwr)
  → i2cdev_ioctl_rdwr()
    → memdup_user()              ← 用户 buffer → 内核 buffer
    → i2c_transfer()             ← 进入核心传输（同上）
    → copy_to_user()           ← 读结果 → 用户空间
    → kfree()                  ← 释放临时 buffer
```

### SMBus 模拟（无原生 SMBus 的 adapter）
```
i2c_smbus_read_byte_data(client, command)
  → i2c_smbus_xfer()
    → __i2c_smbus_xfer()
      → adapter->algo->smbus_xfer ? 直接调用 : i2c_smbus_xfer_emulated()
        → 构造 i2c_msg[2]（写 command + 读 1 byte）
        → __i2c_transfer() → master_xfer() → rk3x_i2c_xfer()
```

---

## 7. 调试命令与源码对应关系

| 命令 | 对应内核源码 | 说明 |
|------|-------------|------|
| `i2cdetect -l` | `i2c_dev_list` 遍历 | 列出所有 `/dev/i2c-N` |
| `i2cdetect -y 1` | `i2cdev_ioctl(I2C_SMBUS, QUICK/READ)` | 对每个地址发 SMBus Quick 探测 |
| `i2cget -y 1 0x5d 0x01` | `i2cdev_ioctl(I2C_RDWR)` | 构造 2 个 msg，调用 `i2c_transfer()` |
| `i2cset -y 1 0x5d 0x01 0xAA` | `i2cdev_ioctl(I2C_RDWR)` | 构造 1 个写 msg |
| `cat /sys/bus/i2c/devices/i2c-1/1-005d/name` | `i2c_client->name` | 查看设备名 |
| `echo gt911 0x5d > /sys/bus/i2c/devices/i2c-1/new_device` | `new_device_store()` | 动态创建 client |
| `dmesg \| grep i2c` | 各函数中的 `dev_dbg/err` | 查看驱动日志 |

---

> **下集预告**：Part 2b 将走读 SPI 核心源码（`spi.c`、`spi-rockchip.c`、`spidev.c`），建立 SPI 子系统的完整源码级认知。

# 嵌入式 Linux 设备驱动开发面试完全指南 — Part 1 基础理论

> **版本**: Linux 5.x / 6.x 内核源码级解析
> **平台**: RK3588 (ARM64, GICv3, Mali-G610)
> **适用**: 嵌入式驱动工程师、BSP 开发、内核子系统面试

---

## 目录

1. [Linux 设备模型](#1-linux-设备模型)
2. [设备分类与子系统](#2-设备分类与子系统)
3. [设备树 Device Tree](#3-设备树-device-tree)
4. [中断子系统](#4-中断子系统)
5. [内存管理与 DMA](#5-内存管理与-dma)
6. [并发控制](#6-并发控制)

---

## 1. Linux 设备模型

Linux 内核采用**总线-设备-驱动**（Bus-Device-Driver）模型来统一管理系统中所有硬件资源。该模型的核心目标是将硬件的描述（device）与驱动逻辑（driver）解耦，并通过总线（bus）完成匹配。整个体系建立在 `kobject` 基础设施之上，向外暴露为 sysfs 文件系统。

### 1.1 总线-设备-驱动模型

#### 核心数据结构

```c
// include/linux/device.h
struct bus_type {
    const char      *name;
    int (*match)(struct device *dev, struct device_driver *drv);
    int (*probe)(struct device *dev);
    int (*remove)(struct device *dev);
    void (*shutdown)(struct device *dev);
    struct device_driver *drv_bin    /* driver list */
    struct subsys_private *p;       /* 内部私有数据 */
};

struct device {
    struct kobject          kobj;
    struct device           *parent;
    struct bus_type         *bus;
    struct device_driver    *driver;
    void                    *platform_data;
    struct dev_pm_domain    *pm_domain;
    struct device_node      *of_node; /* device tree node */
    dev_t                   devt;     /* 设备号 */
    struct class            *class;
    // ...
};

struct device_driver {
    const char              *name;
    struct bus_type         *bus;
    struct module           *owner;
    const char              *mod_name;
    int (*probe)(struct device *dev);
    int (*remove)(struct device *dev);
    void (*shutdown)(struct device *dev);
    const struct of_device_id   *of_match_table;
    // ...
};
```

**源码调用链（platform 设备为例）**:
```
platform_device_register()          // drivers/base/platform.c
  → platform_device_add()
    → device_add()                    // drivers/base/core.c
      → bus_add_device()
        → kobject_add()
        → bus_probe_device()
          → device_attach()
            → bus_for_each_drv()
              → __device_attach()
                → driver_match_device()
                  → drv->bus->match() // platform_match()
                    → driver_probe_device()
                      → drv->probe()  // platform_drv_probe()
                        → drv->driver.probe() // 你的 probe 函数
```

#### match 机制

`platform_match()` 是 platform bus 的匹配函数，按优先级尝试以下匹配方式：

1. **of_match_table**（Device Tree 匹配）
2. **ACPI 表匹配**
3. **id_table 匹配**
4. **name 字符串匹配**（遗留方式）

```c
// drivers/base/platform.c
static int platform_match(struct device *dev, struct device_driver *drv)
{
    struct platform_device *pdev = to_platform_device(dev);
    struct platform_driver *pdrv = to_platform_driver(drv);

    /* 1. OF (Device Tree) 匹配 */
    if (of_driver_match_device(dev, drv))
        return 1;

    /* 2. ACPI 匹配 */
    if (acpi_driver_match_device(dev, drv))
        return 1;

    /* 3. id_table 匹配 */
    if (pdrv->id_table)
        return platform_match_id(pdrv->id_table, pdev) != NULL;

    /* 4. name 匹配 */
    return (strcmp(pdev->name, drv->name) == 0);
}
```

**面试要点**:
- `bus_type.match()` 返回 1 表示匹配成功，随后内核调用 `driver.probe()`
- `of_match_table` 是现代嵌入式驱动的首选匹配方式，兼容字符串列表定义在 `drivers/of/device.c`
- `platform_driver_register()` 和 `platform_driver_probe()` 的区别：前者支持热插拔/动态匹配，后者仅 probe 一次，用于启动阶段不可拆卸设备

### 1.2 kobject / kset / sysfs 核心机制

`kobject` 是设备模型的原子对象，本身不代表具体设备，但提供引用计数、 sysfs 目录项、 uevent 广播等基础设施。

#### 核心数据结构

```c
// include/linux/kobject.h
struct kobject {
    const char          *name;
    struct list_head    entry;
    struct kobject      *parent;
    struct kset         *kset;
    struct kobj_type    *ktype;
    struct kernfs_node  *sd;        /* sysfs directory entry */
    struct kref         kref;        /* 引用计数 */
};

struct kset {
    struct list_head    list;
    spinlock_t          list_lock;
    struct kobject      kobj;
    const struct kset_uevent_ops *uevent_ops;
};

struct kobj_type {
    void (*release)(struct kobject *kobj);
    const struct sysfs_ops *sysfs_ops;
    struct attribute **default_attrs;
};
```

#### sysfs 关联

sysfs 是一个内存文件系统（`fs/sysfs/`），将内核数据结构导出为用户空间文件：

```
/sys/devices/platform/         # device 实例
/sys/bus/platform/devices/     # bus 视角的符号链接
/sys/bus/platform/drivers/     # driver 实例
/sys/class/                    # 功能分类视角（字符/块/网络）
```

每个 `kobject` 对应 sysfs 中的一个目录，`attribute` 对应目录下的文件。

**源码调用链（device_add → sysfs）**:
```
device_add()
  → kobject_add(&dev->kobj, dev->parent ? &dev->parent->kobj : NULL, "%s", dev_name(dev))
    → kobject_add_internal()
      → create_dir()
        → sysfs_create_dir_ns()
          → kernfs_create_dir_ns()
```

**面试要点**:
- `kobject` 的 `release()` 由 `kobj_type` 提供，负责释放实际数据结构（如 `device` 或 `driver`）
- `kset` 是一组 `kobject` 的集合，并定义了 uevent 策略（`uevent_ops`）
- sysfs 中的文件本质是 `kernfs_node`，读写通过 `sysfs_ops.show/store` 回调映射到驱动代码
- `dev->of_node` 通过 sysfs 软链接暴露：`/sys/devices/.../of_node`

### 1.3 uevent 与热插拔机制

uevent 是内核向用户空间广播设备状态变化的通知机制，由 `kobject_uevent()` 触发。

```c
// lib/kobject_uevent.c
int kobject_uevent(struct kobject *kobj, enum kobject_action action)
{
    // action: KOBJ_ADD, KOBJ_REMOVE, KOBJ_CHANGE, KOBJ_MOVE, KOBJ_ONLINE, KOBJ_OFFLINE
    return kobject_uevent_env(kobj, action, NULL);
}
```

uevent 通过 netlink socket（`NETLINK_KOBJECT_UEVENT`）发送给用户空间守护进程（如 systemd-udevd 或 mdev）。消息格式为 ASCII 键值对：

```
ACTION=add
DEVPATH=/devices/platform/ff500000.serial
SUBSYSTEM=platform
OF_NAME=serial
OF_COMPATIBLE_0=rockchip,rk3588-uart
...
```

**源码调用链（uevent 广播）**:
```
device_add()
  → kobject_uevent(&dev->kobj, KOBJ_ADD)
    → kobject_uevent_env()
      → add_uevent_var()  // 填充环境变量
      → kobject_uevent_net_broadcast()
        → nlmsg_multicast()  // netlink 组播
```

**面试要点**:
- uevent 的 `MODALIAS` 环境变量包含设备标识信息，用于自动加载驱动模块（`modprobe` 依据此值查找 alias）
- 热插拔底层依赖 uevent，上层由 udev/mdev 规则处理（如创建设备节点、设置权限、加载 firmware）
- 调试 uevent 可用 `udevadm monitor --environment` 或 `cat /proc/kmsg` 抓 netlink 消息

### 1.4 devtmpfs / mdev / udev 关系

| 组件 | 层级 | 职责 | 适用场景 |
|------|------|------|----------|
| devtmpfs | 内核 (drivers/base/devtmpfs.c) | 启动时挂载，内核自动创建设备节点（`mount -t devtmpfs`），仅含基本设备文件 | 必须，initramfs/嵌入式根文件系统基础 |
| udev | 用户空间 (systemd-udevd) | 接收 uevent，执行规则（权限、符号链接、触发服务、firmware 加载），支持复杂策略 | 桌面/服务器发行版 |
| mdev | 用户空间 (busybox) | 轻量级 udev 替代，通过 `/etc/mdev.conf` 规则创建设备节点 | 嵌入式系统（BusyBox init） |

**关键源码路径**:
- `drivers/base/devtmpfs.c` — 内核自动创建设备节点
- `drivers/base/firmware_loader/` — firmware 加载（现在叫 `request_firmware()`）
- `lib/kobject_uevent.c` — uevent 内核端实现

**RK3588 启动流程中的设备节点创建**:
```
内核启动
  → devtmpfs_init()
    → mount devtmpfs 到 /dev
  → 驱动 probe 完成
    → device_add()
      → devtmpfs_create_node() // 内核直接创建设备节点
      → kobject_uevent(KOBJ_ADD) // 通知用户空间
  → 若 systemd/udev 存在：进一步处理权限、符号链接
  → 若 busybox/mdev：mdev -s 扫描 /sys 创建设备节点
```

**面试要点**:
- devtmpfs 解决了早期 initramfs 没有 `/dev/null`、`/dev/console` 的 chicken-egg 问题
- 嵌入式系统通常用 `devtmpfs + mdev` 组合，避免 systemd 开销
- `CONFIG_DEVTMPFS` 和 `CONFIG_DEVTMPFS_MOUNT` 两个配置项的区别：前者启用功能，后者让内核自动挂载

---

## 2. 设备分类与子系统

Linux 将设备按 I/O 特性分为三大类：字符设备、块设备、网络设备。它们的注册路径、核心结构体和用户空间接口完全不同。

### 2.1 字符设备

字符设备以字节流方式顺序访问，无缓存层，最基础、最灵活。

#### 核心数据结构

```c
// include/linux/cdev.h
struct cdev {
    struct kobject          kobj;
    struct module           *owner;
    const struct file_operations  *ops;
    struct list_head        list;
    dev_t                   dev;
    unsigned int            count;    // 次设备号数量
};

// include/linux/fs.h
struct file_operations {
    struct module           *owner;
    loff_t (*llseek)(struct file *, loff_t, int);
    ssize_t (*read)(struct file *, char __user *, size_t, loff_t *);
    ssize_t (*write)(struct file *, const char __user *, size_t, loff_t *);
    int (*mmap)(struct file *, struct vm_area_struct *);
    int (*open)(struct inode *, struct file *);
    int (*release)(struct inode *, struct file *);
    long (*unlocked_ioctl)(struct file *, unsigned int, unsigned long);
    // ...
};
```

#### 注册流程

```c
// 1. 分配/注册设备号
dev_t dev;
alloc_chrdev_region(&dev, 0, 1, "mydrv");  // 动态分配主设备号
// register_chrdev_region(dev, 1, "mydrv"); // 静态指定主设备号

// 2. 初始化 cdev
struct cdev *my_cdev = cdev_alloc();
cdev_init(my_cdev, &my_fops);
my_cdev->owner = THIS_MODULE;

// 3. 添加 cdev 到系统
cdev_add(my_cdev, dev, 1);

// 4. 创建设备类与节点（可选，但现代驱动标配）
struct class *my_class = class_create(THIS_MODULE, "myclass");
device_create(my_class, NULL, dev, NULL, "mydev%d", 0);
```

**源码调用链（cdev_add → sysfs → devtmpfs）**:
```
cdev_add()
  → kobj_map(cdev_map, dev, count, ...)  // 将 (主,次) 映射到 cdev
    → probe() 回调 → cdev_get()
  → kobject_add()  // sysfs 目录
```

打开设备时：`chrdev_open()` → `kobj_lookup(cdev_map, inode->i_rdev)` → 找到对应 `cdev` → `cdev->ops->open()`

#### 自动创建设备节点的现代写法

```c
static struct class *my_class;

static int __init my_init(void)
{
    dev_t dev = MKDEV(major, 0);
    register_chrdev_region(dev, 1, "mydrv");

    my_class = class_create("myclass");  // 创建 /sys/class/myclass
    device_create(my_class, NULL, dev, NULL, "mydev"); // 触发 uevent → devtmpfs 创节点
    // ...
}
```

**面试要点**:
- `register_chrdev()` 是旧接口（同时注册设备号和 cdev），新驱动应使用 `alloc_chrdev_region() + cdev_add()`
- `file_operations` 中的 `read/write` 操作的是用户空间缓冲区（`__user`），必须用 `copy_to_user()` / `copy_from_user()`，否则触发 oops
- `ioctl` 在 2.6.36 后变为 `unlocked_ioctl`（无 BKL），compat_ioctl 用于 32 位用户空间调用 64 位内核
- `class_create()` + `device_create()` 是现代驱动的标配，自动完成 sysfs 入口和 devtmpfs 节点创建

### 2.2 块设备

块设备以固定大小块（通常 512B/4KB）随机访问，内核提供复杂的缓存、调度、合并层。

#### 核心数据结构

```c
// include/linux/blkdev.h
struct block_device {
    dev_t                   bd_dev;
    struct inode            *bd_inode;   /* will die */
    struct super_block      *bd_super;
    int                     bd_openers;
    struct gendisk          *bd_disk;
    struct request_queue    *bd_queue;
    // ...
};

// include/linux/genhd.h
struct gendisk {
    int major;
    int first_minor;
    int minors;                         // 分区数
    char disk_name[DISK_NAME_LEN];
    struct block_device_operations *fops;
    struct request_queue *queue;
    void *private_data;
    // ...
};

// include/linux/blkdev.h
struct request_queue {
    struct request          *last_merge;
    struct elevator_queue   *elevator;  // I/O 调度器
    const struct blk_mq_ops *mq_ops;    // 多队列操作
    // ...
};
```

#### 注册流程（基于 blk-mq，现代方式）

```c
// 1. 分配 tag_set（blk-mq 硬件队列描述）
struct blk_mq_tag_set set = {
    .ops = &my_mq_ops,
    .nr_hw_queues = 1,
    .queue_depth = 32,
    .numa_node = NUMA_NO_NODE,
    .flags = BLK_MQ_F_SHOULD_MERGE,
};
blk_mq_alloc_tag_set(&set);

// 2. 初始化请求队列
struct request_queue *q = blk_mq_init_queue(&set);

// 3. 分配 gendisk
struct gendisk *disk = alloc_disk(1);  // 1 个分区表项
strcpy(disk->disk_name, "myblk");
disk->queue = q;
disk->fops = &my_bdops;
set_capacity(disk, sectors);

// 4. 注册到系统
add_disk(disk);  // 创建 sysfs，触发 uevent，生成 /dev/myblk
```

**源码调用链（add_disk）**:
```
add_disk()
  → register_disk()
    → device_add()        // sysfs
    → blk_register_region() // dev_t 映射
  → bdi_register_owner()  // backing dev info（回写）
  → devtmpfs 创建设备节点
```

**面试要点**:
- 旧 block 层使用 `request_queue` + `make_request_fn`（单队列），现代内核（4.x+）使用 blk-mq（多队列），`struct blk_mq_ops` 替代了旧回调
- `gendisk.minors` 决定最大分区数，值为 16 表示最多 15 个分区（`minors - 1` 个分区 + 1 个主设备）
- 块设备的 `read/write` 不由驱动的 `file_operations` 直接处理，而是通过 `submit_bio()` → `make_request_fn` / `queue_rq()` 下发
- 分区表扫描由 `add_disk()` 内部调用 `bdev_disk_changed()` → `rescan_partitions()` 完成

### 2.3 网络设备

网络设备不通过 VFS（open/read/write/ioctl）访问，而是通过 socket 接口和内核网络栈交互。

#### 核心数据结构

```c
// include/linux/netdevice.h
struct net_device {
    char                name[IFNAMSIZ];   // "eth0", "wlan0"
    struct netdev_ops   *netdev_ops;
    struct ethtool_ops  *ethtool_ops;
    const struct net_device_ops *extended;
    unsigned int        mtu;
    unsigned int        flags;
    unsigned char       dev_addr[MAX_ADDR_LEN]; // MAC
    struct device       dev;            // 底层 device 模型
    void                *priv;          // 驱动私有数据
    // ...
};

struct net_device_ops {
    int (*ndo_init)(struct net_device *dev);
    void (*ndo_uninit)(struct net_device *dev);
    int (*ndo_open)(struct net_device *dev);
    int (*ndo_stop)(struct net_device *dev);
    netdev_tx_t (*ndo_start_xmit)(struct sk_buff *skb, struct net_device *dev);
    int (*ndo_set_config)(struct net_device *dev, struct ifmap *map);
    int (*ndo_change_mtu)(struct net_device *dev, int new_mtu);
    void (*ndo_tx_timeout)(struct net_device *dev, unsigned int txqueue);
    struct net_device_stats *(*ndo_get_stats)(struct net_device *dev);
    // ...
};
```

#### 注册流程

```c
// 1. 分配 net_device（私有数据嵌入）
struct my_netdev_priv *priv;
struct net_device *ndev = alloc_etherdev(sizeof(*priv));
priv = netdev_priv(ndev);

// 2. 设置 ops 和硬件参数
ndev->netdev_ops = &my_netdev_ops;
ndev->ethtool_ops = &my_ethtool_ops;
ether_setup(ndev);
eth_hw_addr_set(ndev, mac_addr);

// 3. 注册
register_netdev(ndev);  // 或 register_netdevice(ndev)（需 rtnl_lock）
```

**源码调用链（register_netdev）**:
```
register_netdev()
  → register_netdevice()
    → dev_name_alloc()    // alloc "eth%d" 名称
    → netdev_register_kobject()  // sysfs: /sys/class/net/eth0
    → list_netdevice()    // 加入全局 netdev 链表
    → call_netdevice_notifiers(NETDEV_REGISTER) // 通知协议栈
```

#### NAPI（New API）机制

传统网络中断每包触发，高吞吐下中断风暴。NAPI 采用**中断 + 轮询**混合模式：

1. 首包触发硬中断
2. 硬中断 mask 进一步中断，调度 softirq（NET_RX_SOFTIRQ）
3. softirq 中轮询（`poll()`）批量收包，直到 budget 耗尽或队列为空
4. 重新启用中断

```c
// drivers/net/ethernet/rockchip/gmac-rockchip.c (RK3588 GMAC 示例)
static int rockchip_poll(struct napi_struct *napi, int budget)
{
    struct stmmac_priv *priv = container_of(napi, struct stmmac_priv, napi);
    int work_done = 0;

    work_done = stmmac_rx(priv, budget);

    if (work_done < budget) {
        napi_complete_done(napi, work_done);
        stmmac_enable_irq(priv);  // 重新开中断
    }
    return work_done;
}
```

**源码调用链（NAPI 收包）**:
```
硬中断 handler
  → napi_schedule(&priv->napi)   // 关中断，标记 NAPI 状态
    → __napi_schedule()
      → raise_softirq_irqoff(NET_RX_SOFTIRQ)

软中断 net_rx_action()
  → napi_poll() → dev->poll() → rockchip_poll()
    → stmmac_rx() → napi_complete_done() → 开中断
```

**面试要点**:
- 网络设备没有 `file_operations`，用户空间通过 `socket(AF_PACKET, ...)` 或协议栈（TCP/IP）访问
- `ndo_start_xmit()` 发包是异步的，驱动将 skb 填入 DMA ring，发送完成通过中断回收
- NAPI 的 `budget` 默认 64（可配），防止单个 CPU 被轮询占满
- `netif_rx()` 是旧接口（非 NAPI），现在驱动应使用 `napi_gro_receive()` 支持 GRO（Generic Receive Offload）

### 2.4 三类设备本质区别与注册流程对比

| 特性 | 字符设备 | 块设备 | 网络设备 |
|------|---------|--------|----------|
| 访问方式 | 顺序字节流 | 随机块（缓存+调度） | socket / 协议栈 |
| 核心结构体 | `cdev` | `gendisk` + `request_queue` | `net_device` |
| 操作结构体 | `file_operations` | `block_device_operations` | `net_device_ops` |
| 用户空间接口 | `/dev/xxx` open/read/write/ioctl | `/dev/xxx` mount 为文件系统 | `eth0` ifconfig/ip/ethtool |
| 缓存层 | 无（可自建） | 页缓存 + bio 合并 | sk_buff 队列 |
| 注册入口 | `cdev_add()` | `add_disk()` | `register_netdev()` |
| sysfs 路径 | `/sys/class/<class>/` | `/sys/block/` or `/sys/class/block/` | `/sys/class/net/` |
| 主设备号 | 独占 | 共享（分区用次设备号） | 无设备号概念 |
| RK3588 实例 | `/dev/i2c-0`, `/dev/video0` | `/dev/mmcblk0`, `/dev/nvme0n1` | `eth0` (gmac), `wlan0` |

**面试要点**:
- 字符设备最简单，块设备最复杂（缓存、调度、分区），网络设备最特殊（不走 VFS）
- `mknod` 手动创建设备节点已过时，现代驱动通过 `class_create()` + `device_create()` + devtmpfs/udev 自动完成
- 块设备的 `block_device_operations` 只处理 open/release/ioctl，真正的 I/O 由 blk-mq 队列层接管
- 网络设备的 `priv` 指针通过 `netdev_priv()` 获取，驱动数据应嵌入 `net_device` 末尾分配

---

## 3. 设备树 Device Tree

Device Tree 是 ARM 架构（包括 RK3588）替代 board file 的标准硬件描述方式，内核在启动时解析 DTB（Device Tree Blob）二进制，构建 `device_node` 树，驱动运行时通过 `of_xxx` API 查询硬件参数。

### 3.1 DTB 解析流程

#### 启动阶段调用链

```
_start (arch/arm64/kernel/head.S)
  → __primary_switched()
    → __fdt_pointer 保存 DTB 物理地址
      → setup_arch()                    // arch/arm64/kernel/setup.c
        → setup_machine_fdt()             // 早期解析
          → early_init_dt_scan()         // drivers/of/fdt.c
            → early_init_dt_verify()     // 验证 DTB magic (0xd00dfeed)
            → unflatten_device_tree()      // 关键：将扁平 DTB 转为树形 device_node
              → __unflatten_device_tree()
                → populate_properties()    // 解析 property
```

#### unflatten_device_tree 源码

```c
// drivers/of/fdt.c
void __init unflatten_device_tree(void)
{
    __unflatten_device_tree(initial_boot_params, &of_root,
        early_init_dt_alloc_memory_arch);

    /* Get pointer to "/chosen" and "/alias" nodes */
    of_alias_scan(early_init_dt_alloc_memory_arch);
}

static void * __init __unflatten_device_tree(
    const void *blob, struct device_node **mynodes,
    void *(*dt_alloc)(u64 size, u64 align))
{
    // 1. 计算展开后需要的总内存
    size = unflatten_dt_nodes(blob, NULL, mynodes, NULL);
    // 2. 分配内存
    mem = dt_alloc(size + 4, __alignof__(struct device_node));
    // 3. 真正展开，填充 device_node + property
    unflatten_dt_nodes(blob, mem, mynodes, dt_alloc);
}
```

#### device_node 结构体

```c
// include/linux/of.h
struct device_node {
    const char *name;
    const char *type;
    phandle phandle;
    const char *full_name;
    struct property *properties;
    struct property *deadprops;
    struct device_node *parent;
    struct device_node *child;
    struct device_node *sibling;
    struct kobject kobj;
    unsigned long _flags;
    void *data;
};

struct property {
    char *name;
    int length;
    void *value;
    struct property *next;
    unsigned long _flags;
    unsigned int unique_id;
};
```

**面试要点**:
- DTB 的 magic number 是 `0xd00dfeed`（大端），版本号在 header 中
- `unflatten_device_tree()` 在 SMP 初始化之前执行，使用 early memory allocator（memblock）
- 解析完成后，内核通过 `/proc/device-tree` 或 `/sys/firmware/devicetree/base/` 暴露原始 DTB 内容
- phandle 用于节点间引用（如 `interrupt-parent = <&gic>`），解析为 `phandle` 整型值

### 3.2 of_xxx API 族

驱动通过 `of_xxx` 系列函数查询设备树属性，定义在 `drivers/of/`。

#### 常用 API

```c
// include/linux/of.h

// 节点查找
struct device_node *of_find_node_by_name(struct device_node *from, const char *name);
struct device_node *of_find_node_by_path(const char *path);       // "/soc/uart@fe670000"
struct device_node *of_find_compatible_node(struct device_node *from,
    const char *type, const char *compatible);
struct device_node *of_get_parent(const struct device_node *node);
struct device_node *of_get_child_by_name(const struct device_node *node, const char *name);

// 属性读取
int of_property_read_u32(const struct device_node *np, const char *propname, u32 *out_value);
int of_property_read_u32_index(const struct device_node *np, const char *propname,
    u32 index, u32 *out_value);
int of_property_read_string(const struct device_node *np, const char *propname,
    const char **out_string);
int of_property_count_elems_of_size(const struct device_node *np, const char *propname,
    elem_size);

// 布尔/存在判断
bool of_property_read_bool(const struct device_node *np, const char *propname);

// 地址解析（reg -> CPU 物理地址）
int of_address_to_resource(struct device_node *dev, int index, struct resource *r);
void __iomem *of_iomap(struct device_node *np, int index);  // 等同于 request_mem_region + ioremap

// IRQ 解析
unsigned int irq_of_parse_and_map(struct device_node *dev, int index); // 返回 Linux IRQ 号
```

#### 源码级解析示例

```c
// drivers/tty/serial/8250/8250_dw.c — DesignWare UART 驱动（RK3588 使用）
static int dw8250_probe(struct platform_device *pdev)
{
    struct uart_8250_port up;
    struct resource *regs;

    // 1. 从 device_node 读取时钟频率
    of_property_read_u32(pdev->dev.of_node, "clock-frequency", &up.port.uartclk);

    // 2. 获取 reg 属性映射的 MMIO 资源
    regs = platform_get_resource(pdev, IORESOURCE_MEM, 0);
    up.port.membase = devm_ioremap_resource(&pdev->dev, regs);

    // 3. 获取中断号
    up.port.irq = platform_get_irq(pdev, 0);
    // 底层: platform_get_irq → irq_of_parse_and_map → of_irq_parse_one → gic_irq_domain_translate

    // 4. 读取自定义属性
    if (of_property_read_bool(pdev->dev.of_node, "dcd-override"))
        up.port.flags |= UPF_CD;
}
```

**面试要点**:
- `of_iomap()` 是设备树驱动的标配，替代了硬编码物理地址，内部调用 `of_address_to_resource()` + `ioremap()`
- `irq_of_parse_and_map()` 将设备树中断描述（`interrupts = <GIC_SPI 33 IRQ_TYPE_LEVEL_HIGH>`）转化为 Linux 全局 IRQ 号，涉及 irq_domain 转换
- `of_property_read_xxx` 返回 0 表示成功，`-EINVAL` 表示属性不存在
- 设备树节点在驱动 probe 期间有效，但长期持有引用需 `of_node_get()` / `of_node_put()` 管理引用计数

### 3.3 平台设备匹配机制

platform 驱动通过 `of_match_table` 与设备树节点关联，匹配字段为 `compatible` 字符串。

#### 驱动端定义

```c
// drivers/tty/serial/8250/8250_dw.c
static const struct of_device_id dw8250_of_match[] = {
    { .compatible = "snps,dw-apb-uart" },
    { .compatible = "rockchip,rk3588-uart" },  // RK3588 兼容串
    { }
};
MODULE_DEVICE_TABLE(of, dw8250_of_match);

static struct platform_driver dw8250_platform_driver = {
    .driver = {
        .name = "dw-apb-uart",
        .of_match_table = dw8250_of_match,
        .pm = &dw8250_pm_ops,
    },
    .probe = dw8250_probe,
    .remove = dw8250_remove,
};
module_platform_driver(dw8250_platform_driver);
```

#### 匹配流程源码

```
platform_match()                       // drivers/base/platform.c
  → of_driver_match_device()
    → of_match_device(drv->of_match_table, dev)
      → of_match_node(matches, dev->of_node)
        → __of_match_node()
          → of_prop_next_string()  // 遍历 compatible 字符串列表
            → score = of_device_is_compatible(dev_node, compatible)
              → __of_device_is_compatible()
                → of_property_read_string() // 读取 compatible 属性
                → strcmp() // 逐字符串比较
```

设备树的 `compatible` 是**有序列表**，内核从左到右匹配，越靠左越具体：

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi
serial@fe670000 {
    compatible = "rockchip,rk3588-uart", "snps,dw-apb-uart";
    reg = <0x0 0xfe670000 0x0 0x100>;
    interrupts = <GIC_SPI 33 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru SCLK_UART0>, <&cru PCLK_UART0>;
    clock-names = "baudclk", "apb_pclk";
    // ...
};
```

**面试要点**:
- `MODULE_DEVICE_TABLE(of, ...)` 生成 `.of_table` 段，供 depmod/modprobe 建立 alias，实现模块自动加载
- `compatible` 的"具体在前、通用在后"原则是设备树规范，确保新 SoC 能用旧驱动 fallback
- `of_match_ptr()` 宏用于区分内置（built-in）和模块编译，在 !CONFIG_OF 时替换为 NULL
- 多实例设备（如 UART0/UART1/UART2）通过设备树多次定义节点，驱动通过 `platform_device->id` 或 `alias` 区分

### 3.4 RK3588 设备树关键节点示例

RK3588 是 Rockchip 高端 SoC，其设备树定义在 `arch/arm64/boot/dts/rockchip/`。

#### 典型节点结构

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi
/ {
    compatible = "rockchip,rk3588";
    #address-cells = <2>;
    #size-cells = <2>;
    interrupt-parent = <&gic>;

    aliases {
        serial0 = &uart0;
        serial1 = &uart1;
        mmc0 = &sdmmc;
        mmc1 = &sdhci;
    };

    cpus {
        #address-cells = <1>;
        #size-cells = <0>;
        cpu0: cpu@0 {
            compatible = "arm,cortex-a76";
            reg = <0x0>;
            // ...
        };
        // cpu1-cpu7 ...
    };

    soc: soc {
        compatible = "simple-bus";
        #address-cells = <2>;
        #size-cells = <2>;
        ranges;

        gic: interrupt-controller@fe600000 {
            compatible = "arm,gic-v3";
            #interrupt-cells = <3>;
            interrupt-controller;
            reg = <0x0 0xfe600000 0x0 0x10000>,   /* GICD */
                  <0x0 0xfe680000 0x0 0x80000>;   /* GICR */
            interrupts = <GIC_PPI 9 IRQ_TYPE_LEVEL_HIGH>; /* GIC maintenance interrupt */
            // ...
        };

        uart0: serial@fe670000 {
            compatible = "rockchip,rk3588-uart", "snps,dw-apb-uart";
            reg = <0x0 0xfe670000 0x0 0x100>;
            interrupts = <GIC_SPI 33 IRQ_TYPE_LEVEL_HIGH>;
            clocks = <&cru SCLK_UART0>, <&cru PCLK_UART0>;
            clock-names = "baudclk", "apb_pclk";
            dmas = <&dmac0 0>, <&dmac0 1>;
            dma-names = "tx", "rx";
            pinctrl-0 = <&uart0_xfer>;
            pinctrl-names = "default";
            status = "disabled";
        };

        cru: clock-controller@fd7c0000 {
            compatible = "rockchip,rk3588-cru";
            reg = <0x0 0xfd7c0000 0x0 0x10000>;
            // ...
        };

        i2c0: i2c@fd880000 {
            compatible = "rockchip,rk3588-i2c", "rockchip,rk3399-i2c";
            reg = <0x0 0xfd880000 0x0 0x1000>;
            interrupts = <GIC_SPI 46 IRQ_TYPE_LEVEL_HIGH>;
            clocks = <&cru CLK_I2C0>, <&cru PCLK_I2C0>;
            clock-names = "i2c", "pclk";
            pinctrl-names = "default";
            pinctrl-0 = <&i2c0_xfer>;
            #address-cells = <1>;
            #size-cells = <0>;
            status = "disabled";
        };
    };
};

// 板级 DTS 覆盖（如 rk3588-evb.dts）
&uart0 {
    status = "okay";
};

&i2c0 {
    status = "okay";
    camera@1a {
        compatible = "sony,imx415";
        reg = <0x1a>;
        clocks = <&cru CLK_CAM0>;
        // ...
    };
};
```

**面试要点**:
- `ranges` 属性在 `simple-bus` 节点中表示子地址空间与父地址空间 1:1 映射，允许子设备直接使用 CPU 物理地址
- `status = "disabled"` 在 SoC 级 DTSI 中默认关闭设备，板级 DTS 用 `&label { status = "okay"; }` 覆盖启用
- `pinctrl-0` 引用 `&uart0_xfer` 定义在 `rk3588-pinctrl.dtsi`，由 pinctrl 子系统在 probe 时自动配置
- `#address-cells = <2>` 因为 RK3588 支持 LPAE，reg 需 `<高位 低位 大小高位 大小低位>` 四单元
- GICv3 在 RK3588 中的 `interrupts` 单元格式：`<中断类型 中断号 触发方式>`，GIC_SPI（共享外设中断）编号从 32 开始

---

## 4. 中断子系统

中断是外设与 CPU 通信的核心机制。Linux 中断子系统从硬件 GIC 到内核 irq_domain，再到驱动的 request_irq，形成完整抽象链。

### 4.1 中断注册流程

#### 核心 API

```c
// include/linux/interrupt.h
int request_irq(unsigned int irq, irq_handler_t handler, unsigned long flags,
    const char *name, void *dev);
int request_threaded_irq(unsigned int irq, irq_handler_t handler,
    irq_handler_t thread_fn, unsigned long flags, const char *name, void *dev);
void free_irq(unsigned int irq, void *dev_id);

// 使能/禁用（基于 irq_desc）
void enable_irq(unsigned int irq);
void disable_irq(unsigned int irq);
void disable_irq_nosync(unsigned int irq);  // 不等待当前 handler 完成
```

#### irq_handler_t 类型

```c
typedef irqreturn_t (*irq_handler_t)(int, void *);

enum irqreturn {
    IRQ_NONE        = (0 << 0),     // 不是本设备中断
    IRQ_HANDLED     = (1 << 0),     // 已处理
    IRQ_WAKE_THREAD = (1 << 1),     // 唤醒线程化 handler
};
typedef enum irqreturn irqreturn_t;
```

#### 注册流程源码

```
request_irq(irq, handler, flags, name, dev)
  → request_threaded_irq(irq, handler, NULL, flags, name, dev)
    → irq = irq_parse_one()  // 若 irq < 0
    → desc = irq_to_desc(irq)  // 获取 irq_desc
    → new = kzalloc(sizeof(struct irqaction))
    → new->handler = handler
    → new->flags = flags
    → new->name = name
    → new->dev_id = dev
    → __setup_irq(irq, desc, new)
      → irq_chip_set_defaults(desc->irq_data.chip)
      → irq_request_resources()  // pinctrl/gpio 资源
      → startup_irq() → desc->irq_data.chip->irq_startup()
```

**面试要点**:
- `request_irq()` 是 `request_threaded_irq()` 的特例（`thread_fn = NULL`）
- `IRQF_SHARED` 标志允许多个设备共享同一 IRQ，但所有共享者必须用该标志注册，且 dev_id 必须唯一（用于 free_irq 区分）
- `IRQF_TRIGGER_RISING/FALLING/HIGH/LOW` 设置触发方式，但现代 GIC 通常在设备树 `interrupts` 属性中定义，驱动不应重复设置
- `IRQ_NONE` vs `IRQ_HANDLED`：共享中断中，若所有 handler 都返回 IRQ_NONE，内核会记录 spurious interrupt

### 4.2 中断上半部 / 下半部

Linux 将中断处理分为两部分：
- **上半部（Top Half）**：硬中断上下文，快速响应，关本地中断
- **下半部（Bottom Half）**：延迟执行，开中断，允许嵌套

#### 三种下半部机制对比

| 机制 | 上下文 | 执行时机 | 同 CPU 串行 | 适用场景 |
|------|--------|----------|-------------|----------|
| softirq | 软中断上下文 | 硬中断返回 或 ksoftirqd | 是 | 网络/块设备核心路径（性能敏感） |
| tasklet | 基于 softirq | 同左 | 是（同一 tasklet 不会并发） | 简化版的 softirq，驱动常用 |
| workqueue | 进程上下文 | 调度器决定 | 否（可睡眠） | 需睡眠、长时间操作、访问用户空间 |

#### tasklet 源码

```c
// include/linux/interrupt.h
struct tasklet_struct {
    struct tasklet_struct *next;
    unsigned long state;        // TASKLET_STATE_SCHED / TASKLET_STATE_RUN
    atomic_t count;             // 禁用计数器
    void (*func)(unsigned long);
    unsigned long data;
};

// API
tasklet_init(struct tasklet_struct *t, void (*func)(unsigned long), unsigned long data);
tasklet_schedule(struct tasklet_struct *t);  // 调度到当前 CPU
tasklet_hi_schedule(struct tasklet_struct *t); // 高优先级 softirq
```

```c
// drivers/net/ethernet/rockchip/gmac-rockchip.c
static void rx_tasklet_fn(unsigned long data)
{
    struct stmmac_priv *priv = (struct stmmac_priv *)data;
    stmmac_rx(priv, budget);
}

// 硬中断中调度
tasklet_schedule(&priv->rx_tasklet);
```

#### workqueue 源码

```c
// include/linux/workqueue.h
struct work_struct {
    atomic_long_t data;
    struct list_head entry;
    work_func_t func;
};

struct delayed_work {
    struct work_struct work;
    struct timer_list timer;
};

// API
INIT_WORK(struct work_struct *work, work_func_t func);
schedule_work(struct work_struct *work);           // 系统默认队列
queue_work(struct workqueue_struct *wq, struct work_struct *work); // 自定义队列
flush_work(struct work_struct *work);             // 等待完成
```

```c
// 驱动使用示例
static void my_work_fn(struct work_struct *work)
{
    struct my_priv *priv = container_of(work, struct my_priv, my_work);
    // 进程上下文：可睡眠、可访问文件系统
    msleep(10);
    i2c_transfer(priv->client->adapter, msg, 1);
}

// 硬中断中调度
schedule_work(&priv->my_work);
```

**源码调用链（tasklet_schedule）**:
```
tasklet_schedule()
  → __tasklet_schedule()
    → raise_softirq_irqoff(TASKLET_SOFTIRQ)
      // 硬中断返回时执行 do_softirq()
        → __do_softirq()
          → h->action(TASKLET_SOFTIRQ) → tasklet_action()
            → t->func(t->data)
```

**源码调用链（schedule_work）**:
```
schedule_work()
  → queue_work(system_wq, work)
    → __queue_work()
      -> insert_work()
        -> wake_up_worker(pool)  // 唤醒 worker 线程

worker 线程: worker_thread()
  → process_one_work()
    → work->func()
```

**面试要点**:
- 上半部绝对不可睡眠（不可调用 `kmalloc(GFP_KERNEL)`、`mutex_lock`、`schedule` 等）
- tasklet 在同一 CPU 上串行执行，但不同 CPU 可并发执行不同 tasklet，需注意 SMP 安全
- workqueue 默认使用 `system_wq`（events），高并发场景应创建专用 `alloc_workqueue()`（控制并发数、WQ_UNBOUND 绑定 NUMA）
- 若下半部执行时间不确定且需精确控制，用 threaded irq（`request_threaded_irq`）将上半部减到最小（仅 ack），全部工作在线程中执行

### 4.3 GIC / irq_domain / irq_chip 架构

ARM64 平台使用 GIC（Generic Interrupt Controller），Linux 通过 `irq_domain` 将硬件中断号（hwirq）映射为 Linux 全局 IRQ 号。

#### GICv3 基础

| 中断类型 | 范围 | 说明 |
|----------|------|------|
| SGI (Software Generated Interrupt) | 0-15 | CPU 核间中断（IPI） |
| PPI (Private Peripheral Interrupt) | 16-31 | CPU 私有外设中断（如 timer） |
| SPI (Shared Peripheral Interrupt) | 32-1019 | 共享外设中断 |
| LPI (Locality-specific Peripheral Interrupt) | ≥8192 | GICv3 引入，基于 ITS（Interrupt Translation Service） |

#### irq_domain 映射

```c
// include/linux/irqdomain.h
struct irq_domain {
    struct list_head link;
    const char *name;
    const struct irq_domain_ops *ops;
    void *host_data;
    unsigned int flags;
    int hwirq_max;              // 最大硬件中断号
    unsigned int revmap_size;   // 线性映射表大小
    struct radix_tree_root revmap_tree; // 树映射
    struct mutex revmap_mutex;
    unsigned int *linear_revmap; // hwirq → Linux irq 线性表
    // ...
};

struct irq_domain_ops {
    int (*match)(struct irq_domain *d, struct device_node *node,
        enum irq_domain_bus_token bus_token);
    int (*map)(struct irq_domain *d, unsigned int virq, irq_hw_number_t hwirq);
    void (*unmap)(struct irq_domain *d, unsigned int virq);
    int (*xlate)(struct irq_domain *d, struct device_node *node,
        const u32 *intspec, unsigned int intsize,
        unsigned long *out_hwirq, unsigned int *out_type);
};
```

#### RK3588 GIC 初始化

```c
// drivers/irqchip/irq-gic-v3.c
static int __init gic_of_init(struct device_node *node, struct device_node *parent)
{
    struct gic_chip_data *gic_data;
    struct irq_domain *domain;

    // 1. 映射 GICD / GICR 寄存器
    dist_base = of_iomap(node, 0);    // GICD
    redist_regs = of_iomap(node, 1);  // GICR

    // 2. 创建 irq_domain
    domain = irq_domain_add_linear(node, GIC_IRQ_SPI_MAX,
        &gicv3_irq_domain_ops, gic_data);

    // 3. 设置 per-CPU  redistributor
    gic_cpu_init();
}
```

**源码调用链（hwirq → virq 映射）**:
```
irq_of_parse_and_map(dev_node, index)
  → of_irq_parse_one()              // 读取 interrupts 属性
    → of_irq_parse_raw()            // 解析 interrupt-controller 层级
      → irq_create_of_mapping()
        → irq_create_fwspec_mapping()
          → irq_find_matching_fwspec()  // 找到 irq_domain
            → gicv3_irq_domain_alloc()   // gic-v3 的 domain ops
              → irq_domain_alloc_descs() // 分配 Linux IRQ 号（virq）
                → irq_domain_associate()
                  → domain->ops->map()   // gic_irq_domain_map()
                    → irq_set_chip(virq, &gic_chip) // 绑定 irq_chip
```

#### irq_chip

```c
// include/linux/irq.h
struct irq_chip {
    const char *name;
    unsigned int (*irq_startup)(struct irq_data *data);
    void (*irq_shutdown)(struct irq_data *data);
    void (*irq_enable)(struct irq_data *data);
    void (*irq_disable)(struct irq_data *data);
    void (*irq_ack)(struct irq_data *data);        // 确认中断
    void (*irq_mask)(struct irq_data *data);       // 屏蔽
    void (*irq_unmask)(struct irq_data *data);     // 解除屏蔽
    void (*irq_eoi)(struct irq_data *data);        // End of Interrupt（GIC 用）
    int (*irq_set_affinity)(struct irq_data *data, const struct cpumask *dest, bool force);
    int (*irq_set_type)(struct irq_data *data, unsigned int flow_type); // 触发方式
    // ...
};
```

**面试要点**:
- `irq_domain` 解耦了硬件中断号与 Linux IRQ 号，同一 hwirq 可在不同 domain 中有不同 virq
- GICv3 的 `irq_eoi()` 向 EOIR 寄存器写入，表示 CPU 处理完成；`irq_ack()` 对 GIC 通常为空（EOI 即 ack）
- `irq_set_affinity()` 控制中断绑核，`smp_affinity` sysfs 文件底层调用此函数
- RK3588 使用 GICv3 + ITS 支持 MSI/MSI-X（PCIe 必需），ITS 将设备写中断包翻译为 LPI

### 4.4 中断线程化与实时性

#### request_threaded_irq

```c
int request_threaded_irq(unsigned int irq,
    irq_handler_t handler,      // 硬中断 handler（上半部），可为 NULL
    irq_handler_t thread_fn,    // 线程函数（下半部）
    unsigned long flags,
    const char *name, void *dev);
```

- `handler = NULL`：内核默认硬中断 handler（仅唤醒线程）
- `handler` 返回 `IRQ_WAKE_THREAD`：唤醒关联的内核线程执行 `thread_fn`
- `handler` 返回 `IRQ_HANDLED`：不唤醒线程

```c
// 示例：将慢速 I2C 操作放到线程
static irqreturn_t my_irq_handler(int irq, void *dev)
{
    struct my_priv *priv = dev;
    if (!irq_is_my_device(priv))
        return IRQ_NONE;

    disable_irq_nosync(irq);  // 可选：临时屏蔽
    return IRQ_WAKE_THREAD;   // 唤醒线程
}

static irqreturn_t my_irq_thread(int irq, void *dev)
{
    struct my_priv *priv = dev;
    process_data(priv);
    enable_irq(irq);          // 重新使能
    return IRQ_HANDLED;
}

request_threaded_irq(irq, my_irq_handler, my_irq_thread,
    IRQF_ONESHOT, "mydrv", priv);
```

**`IRQF_ONESHOT`** 标志：硬中断保持屏蔽直到线程执行完成，防止中断风暴。

#### 实时性：中断与 SCHED_FIFO

Linux RT-PREEMPT 补丁将中断 handler 转为线程（`CONFIG_IRQ_FORCED_THREADING=y`），配合 `irqaffinity` + `SCHED_FIFO` 实现硬实时：

```bash
# 将某中断绑定到 CPU2
echo 4 > /proc/irq/33/smp_affinity

# 提升中断线程优先级
echo 90 > /proc/irq/33/thread_policy  # 需 RT-PREEMPT
```

**面试要点**:
- 中断线程化将下半部移到可调度线程，支持优先级、CPU 亲和性、睡眠，是 RT-Linux 的基础
- `IRQF_ONESHOT` 用于共享中断不安全的设备，确保线程完成前不重复进入
- 原始 `tasklet` 不能睡眠，而线程化 irq 本质是内核线程（`kthread`），可调用完整内核 API
- RT-PREEMPT 下所有中断默认线程化（启动参数 `threadirqs`），硬中断只剩最小 stub

---

## 5. 内存管理与 DMA

嵌入式驱动直接操作物理内存和 DMA，必须理解内核页表、缓存一致性、DMA API。

### 5.1 mmap 实现

驱动通过 `mmap` 将设备内存（如帧缓冲区、PCI BAR）映射到用户空间，避免 `read/write` 数据拷贝。

#### 核心结构体与 API

```c
// include/linux/mm.h
struct vm_area_struct {
    unsigned long vm_start;         // 用户空间起始地址
    unsigned long vm_end;
    struct mm_struct *vm_mm;
    pgprot_t vm_page_prot;            // 页保护属性
    unsigned long vm_flags;           // VM_READ | VM_WRITE | VM_IO | VM_DONTEXPAND
    const struct vm_operations_struct *vm_ops;
    void *vm_private_data;            // 驱动私有数据
    // ...
};

struct vm_operations_struct {
    void (*open)(struct vm_area_struct *area);
    void (*close)(struct vm_area_struct *area);
    int (*fault)(struct vm_area_struct *vma, struct vm_fault *vmf);
    int (*page_mkwrite)(struct vm_area_struct *vma, struct vm_fault *vmf);
    // ...
};

// mmap 核心辅助函数
int remap_pfn_range(struct vm_area_struct *vma, unsigned long addr,
    unsigned long pfn, unsigned long size, pgprot_t prot);
```

#### 典型驱动 mmap 实现

```c
// drivers/media/v4l2-core/v4l2-dev.c / videobuf2
static int my_mmap(struct file *file, struct vm_area_struct *vma)
{
    struct my_device *dev = file->private_data;
    unsigned long offset = vma->vm_pgoff << PAGE_SHIFT;
    unsigned long pfn;

    if (offset >= dev->dma_size)
        return -EINVAL;

    // 计算物理页帧号
    pfn = __pa(dev->dma_addr + offset) >> PAGE_SHIFT;

    // 设置非缓存属性（设备内存）
    vma->vm_page_prot = pgprot_noncached(vma->vm_page_prot);
    vma->vm_flags |= VM_IO;

    return remap_pfn_range(vma, vma->vm_start, pfn,
        vma->vm_end - vma->vm_start, vma->vm_page_prot);
}

static const struct file_operations my_fops = {
    .mmap = my_mmap,
    // ...
};
```

**源码调用链（mmap 系统调用）**:
```
sys_mmap_pgoff()                    // arch/arm64/kernel/sys32.c (compat) / mm/mmap.c
  → vm_mmap_pgoff()
    → do_mmap()
      → mmap_region()
        → my_fops->mmap()           // 驱动回调
          → remap_pfn_range()
            → remap_p4_range()      // 页表填充
              → alloc_init_pte()      // 建立 PTE
                → pfn_pte(pfn, prot)  // 生成页表项
                → set_pte_at()        // 写入页表
```

#### vm_operations_struct 与缺页异常

对于按需映射（如大缓冲区），驱动可实现 `fault()` 替代 `remap_pfn_range`：

```c
static const struct vm_operations_struct my_vm_ops = {
    .open = my_vma_open,
    .close = my_vma_close,
    .fault = my_vma_fault,      // 处理缺页
};

static int my_mmap(struct file *file, struct vm_area_struct *vma)
{
    vma->vm_ops = &my_vm_ops;
    vma->vm_private_data = file->private_data;
    return 0;
}

static vm_fault_t my_vma_fault(struct vm_fault *vmf)
{
    struct my_device *dev = vmf->vma->vm_private_data;
    struct page *page = virt_to_page(dev->buffer + (vmf->pgoff << PAGE_SHIFT));
    get_page(page);
    vmf->page = page;
    return 0;
}
```

**面试要点**:
- `remap_pfn_range()` 直接将物理页帧映射到用户空间，适用于 MMIO 和 DMA 一致性缓冲区
- `pgprot_noncached()` 禁用 CPU 缓存，用于设备内存；普通 RAM 映射用 `pgprot_writecombine()`（写合并，显示缓冲区常用）
- `vma->vm_flags |= VM_IO` 告知内核这段 VMA 不是普通内存，不能 swap、不能 dump 到 core 文件
- `fault()` 模式适用于分散的物理页（如 videobuf2 的 sg-list），按需映射降低启动开销
- 用户空间 mmap 地址按 `PAGE_SIZE`（4KB/16KB/64KB）对齐，驱动需验证 `vma->vm_pgoff`

### 5.2 一致性 DMA / 流式 DMA

DMA（Direct Memory Access）允许外设直接读写内存，绕过 CPU。ARM 平台必须处理缓存一致性问题。

#### 一致性 DMA（Coherent DMA）

一致性内存区域由内核和 DMA 控制器共同视为无缓存，无需显式同步。

```c
// include/linux/dma-mapping.h
void *dma_alloc_coherent(struct device *dev, size_t size,
    dma_addr_t *dma_handle, gfp_t flag);
void dma_free_coherent(struct device *dev, size_t size,
    void *vaddr, dma_addr_t dma_handle);
```

**内部实现（ARM64）**:
```
dma_alloc_coherent()
  → arm64_dma_alloc()                 // arch/arm64/mm/dma-mapping.c
    → swiotlb_alloc_coherent()        // 若设备不支持 IOMMU
      → __alloc_pages()               // 分配物理页
      → set_memory_nc()               // 设置为 Non-cacheable
    → iommu_dma_alloc_remap()         // 若设备绑定 IOMMU（RK3588 常用）
      → iommu_map()                   // 建立 IOVA → PA 映射
```

RK3588 的显示控制器、NPU、VPU 通常挂载在 SMMU（IOMMU）之后，DMA 地址是 IOVA（I/O Virtual Address），非物理地址。

#### 流式 DMA（Streaming DMA）

用于已有内核缓冲区的单次 DMA 传输，必须显式同步缓存。

```c
// 映射（CPU → 设备）
dma_addr_t dma_map_single(struct device *dev, void *ptr, size_t size,
    enum dma_data_direction dir);

// 解除映射
dma_unmap_single(struct device *dev, dma_addr_t dma_addr, size_t size,
    enum dma_data_direction dir);

// 同步（CPU 访问已映射缓冲区前）
void dma_sync_single_for_cpu(struct device *dev, dma_addr_t dma_addr, size_t size,
    enum dma_data_direction dir);

// 同步（DMA 重新访问前）
void dma_sync_single_for_device(struct device *dev, dma_addr_t dma_addr, size_t size,
    enum dma_data_direction dir);
```

方向定义：
- `DMA_TO_DEVICE`：CPU 写，设备读（如发送数据）
- `DMA_FROM_DEVICE`：设备写，CPU 读（如接收数据）
- `DMA_BIDIRECTIONAL`：双向
- `DMA_NONE`：调试用

#### Scatter/Gather DMA

对于非连续物理页的缓冲区（如 `vmalloc` 或文件页缓存），使用 sg-list：

```c
int dma_map_sg(struct device *dev, struct scatterlist *sg, int nents,
    enum dma_data_direction dir);
void dma_unmap_sg(struct device *dev, struct scatterlist *sg, int nents,
    enum dma_data_direction dir);
```

**面试要点**:
- `dma_alloc_coherent()` 分配的是线性内核虚拟地址（`vaddr`）和 DMA 总线地址（`dma_handle`），两者对无 IOMMU 设备相同
- 有 IOMMU 时，`dma_handle` 是 IOVA，设备用此地址访问，`vaddr` 是 CPU 内核地址，物理页由 SMMU 映射
- `dma_map_single()` 要求缓冲区是物理连续的（kmalloc 或栈上分配），vmalloc 缓冲区必须用 `dma_map_sg()`
- 映射后、DMA 完成前，CPU 不应访问缓冲区；若必须访问，先 `dma_sync_single_for_cpu()`，完成后 `dma_sync_single_for_device()`
- RK3588 的 IOMMU 驱动在 `drivers/iommu/rockchip-iommu.c`，显示/NPU/VPU 通过 `drm_iommu_attach_device()` 绑定

### 5.3 缓存一致性（Cache Coherence）

dma_sync_xxx 的底层是缓存维护操作。

#### ARM64 缓存维护指令

```c
// arch/arm64/mm/cache.S
// 清理缓存（Clean）：写回脏数据到内存，缓存行保持有效
// 失效缓存（Invalidate）：丢弃缓存行
// 清理+失效（Flush）：写回后丢弃

void __flush_dcache_area(void *addr, size_t len);    // CIVAC
void __clean_dcache_area_poc(void *addr, size_t len); // CVAC
void __inval_dcache_area(void *addr, size_t len);     // IVAU/IVAC
```

#### dma_sync 源码

```
dma_sync_single_for_cpu()
  → dma_sync_single_for_cpu_attrs()
    → arm64_dma_sync_single_for_cpu()   // arch/arm64/mm/dma-mapping.c
      -> __inval_dcache_area()           // 设备 → CPU：CPU 读前失效缓存

dma_sync_single_for_device()
  → arm64_dma_sync_single_for_device()
    -> __clean_dcache_area_poc()        // CPU → 设备：DMA 读前清理缓存
```

**面试要点**:
- **Clean** = 写回（Writeback），保证内存中有最新数据；**Invalidate** = 丢弃，保证 CPU 不会读到旧数据
- ARM64 的 `dma_sync` 使用 PoC（Point of Coherency）操作，对多核共享缓存（如 RK3588 的 L3）广播
- 一致性 DMA 缓冲区（Non-cacheable）无需 sync，但性能差；流式 DMA 性能好但需手动 sync
- 现代 SoC（RK3588）支持硬件缓存一致性（CCI/CMN），DMA 可访问 cacheable 内存，但驱动仍需 `dma_sync` 作为安全 fallback

### 5.4 RK3588 DMA 控制器简介

RK3588 内置多个 DMA 控制器，服务于 UART、SPI、I2S、PDM 等外设。

#### RK3588 DMAC 节点

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi
dmac0: dma-controller@fea30000 {
    compatible = "arm,pl330", "arm,primecell";
    reg = <0x0 0xfea30000 0x0 0x4000>;
    interrupts = <GIC_SPI 13 IRQ_TYPE_LEVEL_HIGH>,
                 <GIC_SPI 12 IRQ_TYPE_LEVEL_HIGH>;
    #dma-cells = <1>;
    clocks = <&cru DCLK_BUS0_SRC>;
    clock-names = "apb_pclk";
};
```

PL330 是 ARM PrimeCell DMA 控制器，支持 Mem-to-Mem、Mem-to-Dev、Dev-to-Mem 传输。

#### DMA Engine API

```c
// include/linux/dmaengine.h
struct dma_chan *dma_request_chan(struct device *dev, const char *name);
int dmaengine_slave_config(struct dma_chan *chan, struct dma_slave_config *config);
struct dma_async_tx_descriptor *dmaengine_prep_slave_sg(
    struct dma_chan *chan, struct scatterlist *sgl, unsigned int sg_len,
    enum dma_data_direction dir, unsigned long flags);
dma_cookie_t dmaengine_submit(struct dma_async_tx_descriptor *desc);
void dma_async_issue_pending(struct dma_chan *chan);
```

```c
// 驱动使用示例（UART TX DMA）
struct dma_slave_config cfg = {
    .direction = DMA_MEM_TO_DEV,
    .src_addr_width = DMA_SLAVE_BUSWIDTH_1_BYTE,
    .dst_addr_width = DMA_SLAVE_BUSWIDTH_1_BYTE,
    .dst_addr = phys_base + UART_TX_REG_OFFSET,
};
dmaengine_slave_config(chan, &cfg);

desc = dmaengine_prep_slave_sg(chan, sg, sg_len, DMA_MEM_TO_DEV,
    DMA_PREP_INTERRUPT | DMA_CTRL_ACK);
desc->callback = my_dma_callback;
desc->callback_param = priv;
dmaengine_submit(desc);
dma_async_issue_pending(chan);
```

**面试要点**:
- RK3588 的 PL330 DMAC 使用 `dma_request_chan()` 通过设备树 `dmas` / `dma-names` 属性匹配通道
- DMA Engine 框架将硬件 DMA 抽象为 `dma_chan`，驱动不直接操作 PL330 寄存器
- `dma_cookie_t` 用于追踪传输完成状态，回调在中断上下文触发，通常调度 workqueue 做后续处理
- PL330 支持分散/聚集（scatter-gather），通过 Microcode 编程 DMA 流，减少 CPU 干预

---

## 6. 并发控制

多核 SMP 环境下，驱动必须保护共享状态。Linux 提供从原子操作到读写锁的完整层次。

### 6.1 spinlock / mutex / rwsem 适用场景与源码实现差异

#### spinlock

```c
// include/linux/spinlock.h
typedef struct raw_spinlock {
    arch_spinlock_t raw_lock;
} raw_spinlock_t;

typedef struct spinlock {
    union {
        struct raw_spinlock rlock;
    };
} spinlock_t;

// API
spin_lock_init(lock);
spin_lock(lock);            // 关抢占 + 关中断（UP）/ 自旋（SMP）
spin_unlock(lock);
spin_lock_irq(lock);        // 关本地硬中断 + 关抢占
spin_unlock_irq(lock);
spin_lock_irqsave(lock, flags); // 保存中断状态并关中断
spin_unlock_irqrestore(lock, flags);
```

**ARM64 spinlock 实现（队列锁，ticket lock）**:

```c
// arch/arm64/include/asm/spinlock.h
static inline void arch_spin_lock(arch_spinlock_t *lock)
{
    u32 tmp;
    arch_spinlock_t lockval, newval;

    asm volatile(
    "   prfm    pstl1strm, %3\n"
    "1: ldaxr   %w0, %3\n"           // 原子加载当前 ticket
    "   add     %w1, %w0, #%w4\n"     // next ticket + 1
    "   stxr    %w2, %w1, %3\n"       // 原子存储
    "   cbnz    %w2, 1b\n"            // 失败重试
    "   eor     %w2, %w0, %w0, ror #16\n" // 比较 owner vs next
    "   cbz     %w2, 3f\n"            // 相等则获得锁
    "2: wfe\n"                         // 等待事件
    "   ldaxrh  %w2, %5\n"             // 加载 owner
    "   eor     %w2, %w2, %w0, lsr #16\n"
    "   cbnz    %w2, 2b\n"             // 不相等继续等待
    "3:"
    : "=&r" (lockval), "=&r" (newval), "=&r" (tmp), "+Q" (*lock)
    : "Q" (1 << TICKET_SHIFT), "Q" (lock->owner)
    : "memory");
}
```

**适用场景**: 中断上下文、软中断上下文、不能睡眠的任何路径。临界区必须极短（通常 < 1ms）。

#### mutex

```c
// include/linux/mutex.h
struct mutex {
    atomic_long_t       owner;      // 持有线程指针 + 状态位
    spinlock_t          wait_lock;  // 保护等待队列
    struct list_head    wait_list;  // 等待线程队列
};

// API
mutex_init(mutex);
mutex_lock(mutex);          // 不可获取则睡眠，进程上下文
mutex_unlock(mutex);
mutex_trylock(mutex);       // 非阻塞尝试
mutex_lock_interruptible(mutex); // 可打断睡眠
```

**源码实现（快速路径）**:

```c
// kernel/locking/mutex.c
void __sched mutex_lock(struct mutex *lock)
{
    might_sleep();

    if (!__mutex_trylock_fast(lock))  // CAS: atomic_long_cmpxchg_acquire
        __mutex_lock_slowpath(lock);  // 失败：加入等待队列，调度出去
}
```

**适用场景**: 进程上下文，临界区可较长（可睡眠、访问文件系统、用户空间内存）。

#### rwsem（读写信号量）

```c
// include/linux/rwsem.h
struct rw_semaphore {
    atomic_long_t       count;      // 读者计数 + 写者标志
    atomic_long_t       owner;      // 写者 owner
    struct list_head    wait_list;
    raw_spinlock_t      wait_lock;
};

// API
down_read(&sem);    up_read(&sem);
down_write(&sem);   up_write(&sem);
down_read_trylock(&sem); down_write_trylock(&sem);
```

**适用场景**: 读多写少，读者可并发，写者独占。注意：rwsem 的读者不可递归获取（同线程再次 down_read 可能死锁）。

**三者对比**:

| 特性 | spinlock | mutex | rwsem |
|------|----------|-------|-------|
| 上下文 | 中断/软中断/tasklet | 仅进程 | 仅进程 |
| 睡眠 | 否（自旋） | 是 | 是 |
| 开销 | 低（忙等） | 中（调度） | 中（调度） |
| 持有者 | 无记录 | 记录线程 | 记录线程 |
| 递归 | 否 | 否（默认） | 否 |
| 读者并发 | 否 | 否 | 是 |
| 适用临界区 | < 1ms | 任意 | 读多写少 |

**面试要点**:
- `spin_lock()` 在 UP（单核）内核退化为 `preempt_disable()`，不实际自旋；SMP 下用原子指令自旋
- `spin_lock_irq()` vs `spin_lock_irqsave()`：前者无条件关中断，后者保存并恢复中断状态；中断嵌套场景必须用 `save/restore`
- `mutex_lock()` 不能在中断上下文调用，否则触发 `might_sleep()` 警告甚至死锁；tasklet/软中断中也不行
- `rwsem` 在 Linux 4.x 后引入乐观自旋（`rwsem_spin_on_owner`），短写操作不立即睡眠，减少调度开销

### 6.2 RCU 机制（Read-Copy-Update）

RCU 是读多写极少场景下的无锁同步机制，读者完全无开销（不执行原子操作、不刷缓存、不内存屏障）。

#### 核心原理

1. **读者**：通过 `rcu_read_lock()` / `rcu_read_unlock()` 标记临界区，期间可安全遍历 RCU 保护的数据结构，**禁止阻塞**
2. **写者**：复制一份数据修改，然后原子替换指针（`rcu_assign_pointer()`），旧数据延迟释放
3. **宽限期（Grace Period）**：等待所有已在 `rcu_read_lock()` 中的读者退出，通过 `synchronize_rcu()` 或 `call_rcu()` 确认

#### API

```c
// 读者
rcu_read_lock();
p = rcu_dereference(ptr);   // 解引用 RCU 指针，带内存屏障
// 安全访问 p...
rcu_read_unlock();

// 写者
struct my_data *new = kzalloc(sizeof(*new), GFP_KERNEL);
*new = *old;
new->field = new_value;
rcu_assign_pointer(ptr, new);   // 原子发布新指针，带 release 语义

// 同步等待宽限期结束后释放旧数据
synchronize_rcu();              // 阻塞等待
kfree(old);

// 或异步方式
call_rcu(&old->rcu, my_free_cb); // 宽限期结束后回调释放
```

#### 源码级实现

```c
// include/linux/rcupdate.h
static inline void rcu_read_lock(void)
{
    preempt_disable();          // 关抢占即标记 RCU 读端
    rcu_read_lock_held();       // debug 检查
}

// kernel/rcu/tree.c
void synchronize_rcu(void)
{
    // 等待所有 CPU 经历一次 quiescent state（用户态/idle/阻塞）
    // 或显式调用 rcu_read_unlock()
    wait_for_completion(&rcu.completion);
}
```

**源码调用链（call_rcu）**:
```
call_rcu(head, func)
  → __call_rcu()
    → 加入当前 CPU 的 nxtlist 批处理队列
      → RCU 软中断 / kthread 定期检查 grace period 完成
        → 执行回调 func()
```

**面试要点**:
- RCU 读者的零开销是谎言吗？不是。`rcu_read_lock()` = `preempt_disable()`，在不可抢占内核中确实是零指令开销；在可抢占内核中关抢占有少量开销，但无缓存行跳动
- RCU 适用于链表、树、哈希表等指针结构；不适用于简单整数（用 atomic_t）或需要写者立即生效的场景
- `rcu_assign_pointer()` 和 `rcu_dereference()` 配对使用，保证编译器和 CPU 不重排指针操作与数据访问
- RCU 的代价转移到写者和宽限期回收，若写频繁或数据结构大，内存占用激增，需权衡

### 6.3 原子操作与内存屏障

#### 原子操作

```c
// include/linux/atomic.h
atomic_t v = ATOMIC_INIT(0);
atomic_inc(&v);
atomic_dec_and_test(&v);      // 递减并测试是否为 0
atomic_add_return(int i, atomic_t *v);  // 返回新值
atomic_cmpxchg(atomic_t *v, int old, int new);  // CAS
cpu_relax();                  // 自旋等待时降低功耗
```

ARM64 实现（LDXR/STXR 循环）:
```c
// arch/arm64/include/asm/atomic_ll_sc.h
__LL_SC_INLINE int __ll_sc_atomic_add_return(int i, atomic_t *v)
{
    unsigned long tmp;
    int result;

    asm volatile(
    "   prfm    pstl1strm, %3\n"
    "1: ldxr    %w0, %3\n"
    "   add     %w0, %w0, %w4\n"
    "   stlxr   %w1, %w0, %3\n"
    "   cbnz    %w1, 1b\n"
    : "=&r" (result), "=&r" (tmp), "+Q" (v->counter)
    : "Ir" (i)
    : "memory");
    return result;
}
```

#### 内存屏障

```c
// include/asm-generic/barrier.h
smp_mb();       // 全内存屏障（MFENCE）
smp_rmb();      // 读屏障（LFENCE）
smp_wmb();      // 写屏障（SFENCE）
barrier();      // 编译器屏障，防止指令重排
```

**ARM64 屏障指令映射**:
- `smp_mb()` → `dmb ish`（Inner Shareable full barrier）
- `smp_rmb()` → `dmb ishld`（Load-Load/Load-Store）
- `smp_wmb()` → `dmb ishst`（Store-Store）

**使用场景**:
```c
// 无锁队列：确保数据写入在指针更新前完成
struct node *new = alloc_node();
new->data = value;
smp_wmb();                      // 保证 store 顺序
WRITE_ONCE(head->next, new);    // 原子写指针

// 读者
struct node *n = READ_ONCE(head->next);
smp_rmb();                      // 保证先读指针再读数据
use(n->data);
```

**面试要点**:
- `atomic_inc()` 本身不保证全局顺序，仅保证原子性；若需顺序语义，加 `smp_mb__after_atomic()`
- `READ_ONCE()` / `WRITE_ONCE()` 是内核推荐的非原子变量并发访问方式，阻止编译器优化和缓存，但不替代锁
- `volatile` 在内核中禁止使用（`include/linux/compiler_types.h` 有 ` volatile` 检查），应使用 `READ_ONCE/WRITE_ONCE`
- ARM64 是弱内存序架构，`dmb` / `dsb` 指令比 x86 的 `mfence` 更常用；`smp_mb()` 在 x86 下可能是空操作（因为 x86 TSO 已保证强序），但在 ARM64 下必须插入 `dmb`

### 6.4 死锁排查与 lockdep

#### lockdep 内核锁依赖验证器

```c
// kernel/locking/lockdep.c
// 启用 CONFIG_LOCKDEP=y CONFIG_DEBUG_LOCK_ALLOC=y
```

lockdep 维护锁的获取顺序图，检测：
1. **死锁（AB-BA）**：线程 1 获 A 等 B，线程 2 获 B 等 A
2. **递归死锁**：同一线程重复 `mutex_lock()` 同一 mutex
3. **irq-unsafe → irq-safe 嵌套**：`spin_lock()` 内部调用 `spin_lock_irqsave()`
4. **不一致的 irq 状态**：`spin_lock_irq()` 后用 `spin_unlock_irqrestore()` 配对错误

#### 典型 lockdep 报告

```
======================================================
WARNING: possible circular locking dependency detected
6.1.0-rc3 #1 Tainted: G        W
------------------------------------------------------
kworker/0:1/12345 is trying to acquire lock:
ffff88810a800000 (&dev->mutex){+.+.}, at: device_lock+0x20/0x30

but task is already holding lock:
ffff88810b900000 (&priv->lock){-...}, at: my_irq_handler+0x50/0x80

which lock already depends on the new lock.
```

**调试方法**:

```bash
# 查看锁依赖图
cat /proc/lockdep

# 查看当前持有锁
cat /proc/locks

# 触发 lockdep 报告后，栈跟踪在 dmesg
```

#### 死锁避免原则

1. **全局锁层级**：定义所有锁的获取顺序，任何路径严格遵循
2. **irq-safe 锁降级**：若代码可能在 irq 上下文执行，全程使用 `spin_lock_irqsave()`
3. **避免嵌套**：尽量单层锁，多层锁用 `lock_guard` 模式或细粒度拆分
4. ** trylock 回退**：非关键路径用 `spin_trylock()` / `mutex_trylock()`，失败则延迟重试

```c
// 推荐的 irq-safe 模式
unsigned long flags;
spin_lock_irqsave(&lock, flags);
// 临界区...
spin_unlock_irqrestore(&lock, flags);
```

**面试要点**:
- lockdep 有一定性能开销（约 10-30%），仅用于调试版本，生产内核关闭
- `lockdep_is_held(&lock)` 用于条件判断（如 RCU 锁保护下访问），告知 lockdep 当前已持有某锁
- `might_lock()` / `might_sleep()` 是静态分析辅助宏，提醒代码 reviewer 此处可能睡眠或上锁
- RK3588 驱动开发中，GPIO 中断 handler 与 workqueue 之间的锁层级最容易出现 AB-BA 死锁，需特别注意

---

## 附录：面试速查表

### 高频面试题与答案要点

**Q: platform_driver_register 和 platform_driver_probe 的区别？**
A: `register` 将驱动加入全局链表，支持热插拔和动态匹配；`probe` 仅对指定 device 执行一次 probe，用于启动阶段不可拆卸设备（如 early console），不匹配则不注册。

**Q: 为什么设备树需要 compatible = "rockchip,rk3588-uart", "snps,dw-apb-uart" 两个字符串？**
A: 具体在前、通用在后。内核优先匹配最具体的 compatible，若 RK3588 专用驱动不存在，fallback 到通用的 DesignWare UART 驱动。

**Q: spin_lock 和 mutex 在中断上下文的选择？**
A: 中断上下文（包括 tasklet、软中断）不能睡眠，必须用 spinlock（或 raw_spinlock）；仅进程上下文可用 mutex。

**Q: dma_alloc_coherent 和 dma_map_single 的本质区别？**
A: coherent 分配新内存并设为 Non-cacheable，全程一致；map_single 映射已有内存，需手动 sync。前者适合长期缓冲区（ring buffer），后者适合临时单次传输。

**Q: RCU 的宽限期大概多长？**
A: 取决于系统负载，典型 1-10ms。所有 CPU 必须经历一次 quiescent state（进入用户态、idle、阻塞、或显式 rcu_read_unlock）。实时系统可用 `CONFIG_PREEMPT_RT` 缩短。

**Q: 为什么 ARM64 需要内存屏障而 x86 不太需要？**
A: x86 是 TSO（Total Store Order），硬件保证强一致性；ARM64 是弱序架构，允许 Load/Store 重排，软件必须显式插入 `dmb`/`dsb`。

---

> **文档结束**
> 
> 本指南基于 Linux 5.15/6.1 内核源码，RK3588 设备树参考 `arch/arm64/boot/dts/rockchip/`。
> 建议结合 `drivers/base/`, `kernel/irq/`, `kernel/locking/`, `mm/` 目录源码深入阅读。

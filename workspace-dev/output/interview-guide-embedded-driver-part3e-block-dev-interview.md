# 嵌入式 Linux 设备驱动开发面试完全指南 — Part 3e
# 面试题库：块设备驱动（Block Device Driver）

> 适用内核版本：Linux 5.x / 6.x
> 目标平台：RK3588（ARM64）
> 难度：中高级驱动工程师

---

## Q1. 块设备子系统核心架构与 blk_mq 演进

**面试问题**：
> 请从内核源码角度，阐述 Linux 块设备子系统的核心数据结构 `gendisk`、`request_queue`、`block_device` 三者之间的关系，并说明从传统 `blk_init_queue()` 到 `blk_mq_init_queue()` 的演进动机。具体到 `bio` 结构体，请求合并（`bio_merge`）发生在哪一层？

**满分回答**：

Linux 块设备子系统的核心由三个数据结构构成，其关系可以用一句话概括：**`gendisk` 代表磁盘实体，`request_queue` 是 I/O 请求的汇聚与分发管道，`block_device` 是 VFS 与块层之间的桥梁**。

1. **gendisk — 磁盘抽象**
   定义于 `include/linux/genhd.h`：
   ```c
   struct gendisk {
       int major;
       int first_minor;
       int minors;
       char disk_name[DISK_NAME_LEN];
       struct request_queue *queue;      // ← 指向所属的 request_queue
       struct block_device *part0;       // ← 指向代表整块磁盘的 bdev
       const struct block_device_operations *fops;
       // ...
   };
   ```
   `gendisk` 通过 `alloc_disk(minors)` 分配（`block/genhd.c`），`minors` 决定支持的分区数量。`add_disk(gendisk)` 将其注册到系统中，触发 `block_device` 的创建和 sysfs 属性导出。

2. **request_queue — I/O 队列**
   定义于 `include/linux/blkdev.h`：
   ```c
   struct request_queue {
       struct elevator_queue *elevator;  // I/O 调度器（legacy）
       const struct blk_mq_ops *mq_ops;  // Multi-Queue 操作集
       struct blk_mq_ctx *queue_ctx;     // 每个 CPU 的 software queue
       unsigned int nr_hw_queues;        // hardware queue 数量
       // ...
   };
   ```
   在 blk-mq 架构中，`request_queue` 不再是单一全局队列，而是**一个逻辑队列，下辖多个 `blk_mq_ctx`（software queue，每 CPU 一个）和多个 `blk_mq_hw_ctx`（hardware queue，映射到设备硬件队列或 CPU 集合）**。

3. **block_device — 块设备实例**
   定义于 `include/linux/fs.h`：
   ```c
   struct block_device {
       dev_t bd_dev;
       struct inode *bd_inode;           // 提供 bdev 文件操作入口
       struct gendisk *bd_disk;          // ← 回指 gendisk
       struct request_queue *bd_queue;    // ← 通常等于 bd_disk->queue
       struct list_head bd_partitions;   // 分区链表
       // ...
   };
   ```
   当用户空间打开 `/dev/sda` 或 `/dev/nvme0n1p1` 时，VFS 通过 `bdget()`（`fs/block_dev.c`）查找或创建 `block_device`，最终 I/O 操作通过 `bdev->bd_disk->queue` 落入块层。

**从 `blk_init_queue` 到 `blk_mq_init_queue` 的演进**：

传统单队列模型（Linux < 3.13）中，驱动调用 `blk_init_queue(request_fn_proc, spinlock)` 注册一个全局 `request_fn`，所有 CPU 共享一个 `request_queue`，通过一个 `spinlock` 串行化。瓶颈在于：高并发 SSD（尤其是 NVMe）的 IOPS 可达百万级，单队列锁竞争成为性能天花板。

blk-mq（Multi-Queue Block Layer）在 3.13 引入，核心设计：
- **Software Queue (`blk_mq_ctx`)**：每个 CPU 一个，本地无锁提交 bio，避免缓存行 bouncing。
- **Hardware Queue (`blk_mq_hw_ctx`)**：映射到设备实际硬件队列（如 NVMe 的 Submission Queue），数量通常等于 CPU 核心数或 NUMA 节点数。
- **Tag 集 (`blk_mq_tag_set`)**：每个 hardware queue 管理一组 tag，用于请求标识与完成匹配。

驱动注册 blk-mq 队列的典型代码（以 NVMe 为例）：
```c
// drivers/nvme/host/pci.c
static const struct blk_mq_ops nvme_mq_ops = {
    .queue_rq    = nvme_queue_rq,      // 提交请求到硬件队列
    .complete    = nvme_complete_rq,   // 硬件完成回调
    .init_hctx   = nvme_init_hctx,     // 初始化 hardware queue context
    .exit_hctx   = nvme_exit_hctx,
};

static int nvme_setup_io_queues(struct nvme_dev *dev)
{
    struct blk_mq_tag_set *set = &dev->tag_set;
    set->ops        = &nvme_mq_ops;
    set->nr_hw_queues = dev->io_queues[HCTX_TYPE_DEFAULT];
    set->queue_depth  = NVME_CAP_MQES(dev->ctrl.cap) + 1;
    set->numa_node    = dev->ctrl.numa_node;
    blk_mq_alloc_tag_set(set);          // 分配 tag 集
    dev->disk->queue = blk_mq_init_queue(set);  // 创建 multi-queue
    // ...
}
```

**bio 请求合并（`bio_merge`）**：

`bio` 结构体定义于 `include/linux/bio.h`，代表一次块层 I/O 请求：
```c
struct bio {
    struct bio *bi_next;          // 用于链式组织
    struct block_device *bi_bdev;
    sector_t bi_sector;           // 起始扇区
    unsigned int bi_size;         // 总字节数
    struct bio_vec *bi_io_vec;    // 物理页片段数组
    unsigned short bi_vcnt;       // bio_vec 数量
    unsigned short bi_max_vecs;
    // ...
};
```

请求合并在块层的 **make_request 路径** 发生。传统单队列中，`make_request_fn`（如 `blk_queue_make_request()` 注册的函数）尝试将相邻扇区的 bio 合并到已有的 `request` 中。blk-mq 中，合并逻辑迁移到 `blk_mq_submit_bio()`（`block/blk-mq.c`）：

```c
// block/blk-mq.c
void blk_mq_submit_bio(struct bio *bio)
{
    struct request_queue *q = bio->bi_bdev->bd_disk->queue;
    struct blk_mq_ctx *ctx = blk_mq_get_ctx(q);      // 获取当前 CPU 的 sw queue
    struct blk_mq_hw_ctx *hctx = blk_mq_map_queue(q, bio->bi_opf, ctx);

    // 尝试合并到已有 request
    if (blk_mq_sched_bio_merge(q, bio, hctx)) {
        // 合并成功，直接返回
        return;
    }

    // 无法合并，分配新 request 并插入队列
    rq = blk_mq_get_request(q, bio, ctx, hctx);
    // ...
}
```

`blk_mq_sched_bio_merge()` 首先尝试与 **plug list**（进程私有的 bio 缓存链表，减少锁竞争）合并，再尝试与 software queue / hardware queue 中的已有 request 合并。合并条件包括：扇区连续、操作方向相同（读/写）、无 barrier/flush 语义冲突。

---

**追问 1**：
> `blk_mq_tag_set` 中的 tag 数量如何决定？如果硬件队列深度为 1024，但 tag 集只分配了 256 个 tag，会发生什么？请结合 `blk_mq_alloc_tag_set()` 和 `blk_mq_get_tag()` 的源码说明。

**追问 1 回答**：

`blk_mq_tag_set` 是 blk-mq 的核心资源池，定义于 `include/linux/blk-mq.h`：
```c
struct blk_mq_tag_set {
    const struct blk_mq_ops *ops;
    unsigned int nr_hw_queues;     // hardware queue 数量
    unsigned int queue_depth;      // 每个 hw queue 的 tag 数量（即队列深度）
    unsigned int reserved_tags;    // 保留给 PM / flush 等特殊请求的 tag
    struct blk_mq_tags **tags;     // 每个 hw queue 的 tag 数组
    int numa_node;
    // ...
};
```

`blk_mq_alloc_tag_set(set)`（`block/blk-mq-tag.c`）根据 `set->queue_depth` 为每个 hardware queue 分配 `blk_mq_tags` 结构，内部包含一个位图（bitmap）或数组来标记 tag 的占用状态。tag 数量直接决定了**同时可向硬件发送的未完成的请求上限**。

如果驱动声明 `queue_depth = 256`，但硬件实际支持 1024：
- **性能损失**：硬件队列的并行能力未被充分利用。NVMe 控制器本可并发处理 1024 个命令，但内核只提交了 256 个，IOPS 和吞吐量都会下降。
- **资源浪费**：硬件队列的 slot 空闲等待，CPU 白忙。

相反，如果 `queue_depth = 1024` 但硬件只支持 256：
- **`blk_mq_get_tag()` 会失败或等待**。该函数（`block/blk-mq-tag.c`）尝试从 `tags->bitmap` 分配一个空闲 tag：
  ```c
  // block/blk-mq-tag.c
  unsigned int blk_mq_get_tag(struct blk_mq_alloc_data *data)
  {
      struct blk_mq_tags *tags = data->hctx->tags;
      unsigned int tag_offset = data->hctx->tag_offset;
      // ...
      tag = __blk_mq_alloc_tags(data, tags);
      if (tag != BLK_MQ_TAG_FAIL)
          return tag_offset + tag;
      // 若分配失败且设置了 BLK_MQ_REQ_NOWAIT，返回失败
      // 否则阻塞等待（通过 wait_queue 唤醒）
  }
  ```
- 超过硬件深度的请求会被暂存在 software queue 的 `sched_list` 或 `ctx_list` 中，等待 tag 释放，形成**软件层排队**而非硬件并行处理，延迟上升。

**正确做法**：驱动应从硬件寄存器读取真实队列深度。以 NVMe 为例，`NVME_CAP_MQES(cap)` 读取 Controller Capabilities 寄存器的 Maximum Queue Entries Supported 字段：
```c
// drivers/nvme/host/pci.c
set->queue_depth = min_t(unsigned int, NVME_CAP_MQES(dev->ctrl.cap) + 1,
                         BLK_MQ_MAX_DEPTH);  // 通常 1024
```

---

**追问 2**：
> RK3588 平台上 eMMC 控制器使用的是 Synopsys DesignWare MMC IP（`dw_mmc`）。请描述该驱动如何基于 blk-mq 注册块设备，并给出设备树中影响块层行为的关键属性（如 `fifo-depth`、`bus-width` 如何关联到 `queue_depth` 或 `request_queue` 参数）。

**追问 2 回答**：

RK3588 eMMC/SD 控制器驱动位于 `drivers/mmc/host/dw_mmc-rockchip.c`，核心基于 `drivers/mmc/host/dw_mmc.c` 的 Synopsys DesignWare MMC IP 实现。

**blk-mq 注册链路**：

1. **设备树解析**（`dw_mmc-rockchip.c`）：
   ```c
   // drivers/mmc/host/dw_mmc-rockchip.c
   static const struct of_device_id dw_mci_rockchip_match[] = {
       { .compatible = "rockchip,rk3588-dw-mshc" },
       // ...
   };
   ```
   关键 DT 属性：
   - `fifo-depth`：内部 FIFO 深度，影响 DMA 传输的突发长度（burst length），但不直接影响 blk-mq `queue_depth`。
   - `bus-width`：总线位宽（1/4/8-bit），决定单次 DMA 传输的数据量，间接影响 bio 的合并策略和 `max_sectors`。
   - `cap-mmc-highspeed`、`mmc-ddr-1_8v`：时序模式，影响时钟频率和传输速率，但不直接关联块层参数。
   - `queue-depth`（若存在自定义属性）：某些平台驱动可能通过私有属性设置 MMC 队列深度，但标准 `dw_mmc` 使用 MMC 子系统默认值。

2. **MMC 子系统创建块设备**（`drivers/mmc/core/block.c`）：
   ```c
   // drivers/mmc/core/block.c
   static const struct blk_mq_ops mmc_mq_ops = {
       .queue_rq = mmc_blk_mq_queue_rq,
   };

   static int mmc_blk_alloc_req(struct mmc_queue *mq, struct device *dev,
                                spinlock_t *lock, unsigned int index)
   {
       struct mmc_card *card = mq->card;
       mq->tag_set.ops = &mmc_mq_ops;
       mq->tag_set.nr_hw_queues = 1;           // MMC 通常为单硬件队列
       mq->tag_set.queue_depth = card->queue_depth;  // 默认 128 或 256
       mq->tag_set.numa_node = NUMA_NO_NODE;
       blk_mq_alloc_tag_set(&mq->tag_set);
       mq->queue = blk_mq_init_queue(&mq->tag_set);
       // ...
   }
   ```

3. **gendisk 与 block_device 的关联**：
   ```c
   // drivers/mmc/core/block.c
   md->disk = alloc_disk(1 << MMC_SHIFT);     // minors = 256，支持多分区
   md->disk->queue = mq->queue;
   md->disk->fops = &mmc_bdops;
   add_disk(md->disk);                          // 注册到块层
   ```

**DT 属性到块层参数的映射链**：
- `fifo-depth` → `dw_mci_drv_data.fifo_depth` → DMA 传输时 `idmac` 或 `internal-dmac` 的突发配置 → 影响单次 `request` 的数据量上限，但 blk-mq 层面的 `max_segments` 和 `max_sectors_kb` 由 `mmc_blk` 子系统统一设置。
- `bus-width` → `host->ios.bus_width` → 控制器每次传输的数据宽度 → 影响吞吐量，块层通过 `queue_limits` 的 `max_hw_sectors` 限制单个请求扇区数。

RK3588 典型设备树节点：
```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi
sdmmc: mmc@fe2c0000 {
    compatible = "rockchip,rk3588-dw-mshc";
    reg = <0x0 0xfe2c0000 0x0 0x4000>;
    interrupts = <GIC_SPI 213 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru HCLK_SDMMC0>, <&cru CLK_SDMMC0>, <&cru SCLK_SDMMC0_DRV>, <&cru SCLK_SDMMC0_SAMPLE>;
    clock-names = "biu", "ciu", "ciu_drv", "ciu_sample";
    fifo-depth = <0x100>;          // 256 字 FIFO
    max-frequency = <150000000>;   // 150MHz
    bus-width = <4>;               // 4-bit 模式
    cap-sd-highspeed;
    sd-uhs-sdr104;
    vmmc-supply = <&vcc_sd>;
    // 无显式 queue-depth 属性，使用 MMC 子系统默认值
};
```

`dw_mmc` 驱动在 `dw_mci_init_slot()` 中根据 `bus-width` 配置 `host->mmc->max_segs`、`host->mmc->max_blk_size`（通常为 512 或 4096），这些值通过 `mmc_set_bus_width()` 和 `mmc_set_clock()` 更新，最终由 `mmc_blk` 层写入 `queue_limits`：
```c
// drivers/mmc/core/block.c
blk_queue_max_hw_sectors(mq->queue, card->max_seg_size / 512);
blk_queue_max_segments(mq->queue, card->max_segs);
```

---

## Q2. NVMe / SATA AHCI / SDIO-MMC 驱动框架对比

**面试问题**：
> 请分别说明 NVMe、SATA AHCI、SDIO/MMC 三种块设备在 Linux 内核中的驱动框架差异，重点描述从驱动初始化到块设备注册的完整调用链，并指出三者在 blk-mq 支持上的区别。具体到 NVMe，请说明 `drivers/nvme/host/pci.c` 中如何分配 IO 队列并关联到 `blk_mq_hw_ctx`。

**满分回答**：

三种协议的块设备驱动在内核中分属不同子系统，但在块层汇聚到 blk-mq（或 legacy request_queue）。以下是完整对比：

| 维度 | NVMe | SATA AHCI | SDIO/MMC |
|------|------|-----------|----------|
| **内核目录** | `drivers/nvme/host/` | `drivers/ata/` | `drivers/mmc/` |
| **核心文件** | `pci.c`, `core.c`, `multipath.c` | `ahci_platform.c`, `libahci.c` | `host/dw_mmc-rockchip.c`, `core.c`, `block.c` |
| **传输层** | PCIe + NVMe 命令集 | AHCI FIS + SATA | SD 命令 + DMA |
| **队列模型** | 原生多队列（64K SQ/CQ） | AHCI 支持 32 slot × port，但 legacy 单队列 | 单硬件队列 |
| **blk-mq 支持** | **原生设计**（blk-mq 为 NVMe 而生） | `libata-scsi` 桥接后走 blk-mq | 已迁移到 blk-mq（`mmc_mq_ops`） |
| **注册入口** | `nvme_probe()` | `ahci_probe()` | `dw_mci_rockchip_probe()` |

**1. NVMe 驱动注册链（`drivers/nvme/host/pci.c`）**：

```
nvme_probe(struct pci_dev *pdev, const struct pci_device_id *id)
  └─> nvme_dev_map()                 // 映射 BAR0（Controller Registers）
      └─> nvme_setup_io_queues()     // 创建 IO Submission/Completion Queues
          ├─> nvme_alloc_queue()     // 为每个 queue 分配 nvme_queue 结构
          ├─> blk_mq_alloc_tag_set() // 初始化 tag_set，nr_hw_queues = IO队列数
          ├─> blk_mq_init_queue()    // 创建 request_queue（blk-mq）
          └─> alloc_disk(0) → add_disk()  // 创建 gendisk 并注册
```

NVMe 控制器的寄存器定义遵循 NVMe 1.4 规范，BAR0 映射到 `dev->bar0`：
```c
// drivers/nvme/host/pci.c
static int nvme_setup_io_queues(struct nvme_dev *dev)
{
    // 读取 CAP 寄存器，确定 MQES（Max Queue Entries Supported）
    dev->ctrl.cap = lo_hi_readq(dev->bar0 + NVME_REG_CAP);
    nr_io_queues = num_possible_cpus();  // IO队列数 = CPU 核心数

    for (i = 0; i < nr_io_queues; i++) {
        nvme_alloc_queue(dev, i, NVME_Q_DEPTH);  // 分配 nvme_queue
    }

    // tag_set 配置
    dev->tag_set.ops = &nvme_mq_ops;
    dev->tag_set.nr_hw_queues = nr_io_queues;
    dev->tag_set.queue_depth = NVME_CAP_MQES(dev->ctrl.cap) + 1;
    dev->tag_set.timeout = NVME_IO_TIMEOUT;
    blk_mq_alloc_tag_set(&dev->tag_set);

    // 创建 blk-mq request_queue
    dev->disk->queue = blk_mq_init_queue(&dev->tag_set);
}
```

`blk_mq_hw_ctx` 与 NVMe SQ/CQ 的关联发生在 `nvme_init_hctx()`：
```c
// drivers/nvme/host/pci.c
static int nvme_init_hctx(struct blk_mq_hw_ctx *hctx, void *data,
                          unsigned int hctx_idx)
{
    struct nvme_dev *dev = data;
    struct nvme_queue *nvmeq = &dev->queues[hctx_idx + 1];  // +1 跳过 Admin Queue

    hctx->driver_data = nvmeq;      // 将 NVMe SQ/CQ 绑定到 hardware queue context
    // nvmeq->cq_vector 设置 MSI-X 中断向量
    return 0;
}
```

当 `blk_mq_sched_dispatch()` 派发请求时，`nvme_queue_rq()` 取出 `hctx->driver_data`（即 `nvme_queue`），将请求封装为 NVMe Command（64 字节）写入 Submission Queue Doorbell。

**2. SATA AHCI 驱动注册链（`drivers/ata/ahci_platform.c`）**：

```
ahci_probe(struct platform_device *pdev)
  └─> ahci_platform_get_resources()  // 获取 mmio、clks、resets
      └─> ahci_host_activate(host, sht)  // libata 核心激活
          ├─> ata_host_register()    // `drivers/ata/libata-core.c`
          │   └─> ata_scsi_add_hosts() // 注册 SCSI host adapter
          │       └─> scsi_add_host()  // SCSI 中层注册
          │           └─> scsi_scan_host() // 扫描 bus，创建 scsi_device
          │               └─> sd_probe()    // `drivers/scsi/sd.c`
          │                   └─> blk_mq_alloc_tag_set() // sd 使用 blk-mq
          │                   └─> blk_mq_init_queue()
          │                   └─> add_disk()
          └─> 每个 port 创建 ata_port → ata_link → ata_device
```

关键点：**AHCI 驱动本身不直接调用 blk-mq API**。它通过 `libata` 抽象层将 AHCI port 呈现为 SCSI host，最终由 `sd`（SCSI disk）驱动完成块设备注册。`sd` 驱动的 `scsi_disk` 结构使用 `sd_mq_ops`：
```c
// drivers/scsi/sd.c
static const struct blk_mq_ops sd_mq_ops = {
    .queue_rq = sd_queue_rq,
    .init_hctx = sd_init_hctx,
    .complete = sd_complete_rq,
};
```

AHCI 的 32-slot command list 由 `libata` 在 `ata_qc_issue()` 中管理，每个 `ata_queued_cmd` 对应一个 slot，不直接使用 blk-mq tag 集。

**3. SDIO/MMC 驱动注册链（`drivers/mmc/host/dw_mmc-rockchip.c`）**：

```
dw_mci_rockchip_probe(struct platform_device *pdev)
  └─> dw_mci_probe()              // `drivers/mmc/host/dw_mmc.c`
      ├─> devm_mmc_alloc_host()   // `drivers/mmc/core/host.c`
      │   └─> 分配 struct mmc_host
      ├─> dw_mci_init_slot()     // 初始化 slot（DMA、FIFO、中断）
      └─> mmc_add_host()         // `drivers/mmc/core/core.c`
          └─> mmc_start_host()
              └─> mmc_detect_change() → mmc_rescan()
                  └─> mmc_attach_bus() → mmc_init_card()
                      └─> mmc_blk_probe()  // `drivers/mmc/core/block.c`
                          ├─> blk_mq_alloc_tag_set()
                          ├─> blk_mq_init_queue()
                          └─> add_disk()
```

MMC 子系统与 NVMe 的关键差异：MMC 控制器（如 `dw_mmc`）通常**只有一个硬件数据通道**，因此 `tag_set.nr_hw_queues = 1`，无法像 NVMe 那样利用 per-CPU 多队列并行。

---

**追问 1**：
> NVMe 的 `multipath.c` 在什么场景下生效？请说明 I/O 路径选择策略以及 `nvme_mpath_init()` 如何与 `blk_mq_ops` 协作。

**追问 1 回答**：

`drivers/nvme/host/multipath.c` 实现的是 **ANA（Asymmetric Namespace Access）多路径** 功能，用于 NVMe-oF（NVMe over Fabrics）和本地双控制器场景。当命名空间（Namespace）通过多条路径（如两个 PCIe 端口或两个 Fabrics target）暴露时，multipath 层负责：
1. **路径发现**：扫描同一 NSID 的所有路径，建立 `nvme_ns` → `nvme_path` 映射。
2. **路径状态跟踪**：监听 ANA Change 通知，更新各路径的 `ana_state`（optimized / non-optimized / inaccessible）。
3. **I/O 路径选择**：优先选择 `ANA Optimized` 状态的路径，失败时透明切换。

`nvme_mpath_init()` 在 `nvme_init_ns()` 中调用：
```c
// drivers/nvme/host/multipath.c
void nvme_mpath_init_ns(struct nvme_ns *ns)
{
    if (!nvme_ctrl_use_ana(ns->ctrl))
        return;

    ns->head = nvme_alloc_ns_head(ns->ctrl, ns->head->ns_id);
    // 建立 namespace head，聚合所有路径的 nvme_ns
    INIT_LIST_HEAD(&ns->head->list);
    // ...
}
```

**与 blk-mq 的协作**：

多路径 I/O 路径选择不修改 `blk_mq_ops`，而是通过**自定义 `make_request` 或请求分发前的路径解析**实现。NVMe multipath 在 `nvme_ns_head_make_request()` 中拦截 bio：
```c
// drivers/nvme/host/multipath.c
static blk_qc_t nvme_ns_head_make_request(struct request_queue *q,
                                           struct bio *bio)
{
    struct nvme_ns_head *head = q->queuedata;
    struct nvme_ns *ns;

    // 根据 ANA 状态选择最优路径
    ns = nvme_find_path(head);  // 遍历 head->list，找 ANA Optimized 的 ns
    if (!ns) {
        bio_io_error(bio);      // 无可用路径，返回 I/O 错误
        return BLK_QC_T_NONE;
    }

    // 将 bio 转发到选中的 ns 的 request_queue
    bio->bi_bdev = ns->disk->part0;  // 切换到目标 path 的 block_device
    return submit_bio_noacct(bio);   // 重新提交到目标队列
}
```

这里的关键是 `submit_bio_noacct()`：它绕过了上层统计，直接将 bio 递交给目标 `request_queue` 的 `make_request_fn`，进入该队列的 blk-mq 处理流程。`nvme_queue_rq()` 对该 bio 的派发是无感知的，因为路径选择已在更高层完成。

---

**追问 2**：
> RK3588 的 eMMC 控制器（`fe2e0000` 区域）与 SD 卡控制器（`fe2c0000`）在驱动层面有何区别？`drivers/mmc/host/dw_mmc-rockchip.c` 如何区分这两种模式？请给出 probe 阶段的关键代码片段和设备树配置差异。

**追问 2 回答**：

RK3588 的 eMMC 和 SD 控制器虽然都是 Synopsys DesignWare MMC IP，但在**控制器特性、信号引脚、时钟源、驱动后缀**上存在差异。

**1. 设备树配置差异**：

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

// SDMMC0 — SD 卡槽
sdmmc: mmc@fe2c0000 {
    compatible = "rockchip,rk3588-dw-mshc";
    reg = <0x0 0xfe2c0000 0x0 0x4000>;
    clocks = <&cru HCLK_SDMMC0>, <&cru CLK_SDMMC0>, ...;
    bus-width = <4>;
    cap-sd-highspeed;
    sd-uhs-sdr104;
    vmmc-supply = <&vcc_sd>;
   vqmmc-supply = <&vccio_sd>;   // IO 电压域切换（3.3V / 1.8V）
};

// SDMMC2 — eMMC（板载存储）
sdmmc2: mmc@fe2e0000 {
    compatible = "rockchip,rk3588-dw-mshc";
    reg = <0x0 0xfe2e0000 0x0 0x4000>;
    clocks = <&cru HCLK_SDMMC2>, <&cru CLK_SDMMC2>, ...;
    bus-width = <8>;              // eMMC 用 8-bit 总线
    mmc-hs200-1_8v;               // HS200 模式（1.8V）
    mmc-hs400-1_8v;
    non-removable;                // 不可热插拔
    no-sd;                        // 禁用 SD 模式探测
    no-sdio;                      // 禁用 SDIO 探测
    vmmc-supply = <&vcc_3v3>;     // 固定 3.3V 供电
    // 无 vqmmc-supply，eMMC 通常固定 1.8V/3.3V
};
```

关键差异：
- `bus-width`：SD 卡槽通常 4-bit，eMMC 8-bit。
- `mmc-hs200-1_8v` / `mmc-hs400-1_8v`：eMMC 专属高速模式，SD 卡不支持。
- `non-removable` / `no-sd` / `no-sdio`：eMMC 为板载固定设备，无需卡检测（CD）引脚和 SD/SDIO 协议探测。
- `vqmmc-supply`：SD 卡需要动态切换 3.3V/1.8V 以支持 UHS-I 模式，eMMC 通常固定电压。

**2. 驱动层面的区分（`dw_mmc-rockchip.c`）**：

`dw_mci_rockchip_probe()` 通过 `of_device_id` 匹配 `compatible = "rockchip,rk3588-dw-mshc"`，此时不区分 eMMC/SD，统一进入 `dw_mci_probe()`。

真正的区分发生在 `dw_mci_init_slot()` 和 MMC 核心层：
```c
// drivers/mmc/host/dw_mmc.c
static int dw_mci_init_slot(struct dw_mci *host, unsigned int id)
{
    struct mmc_host *mmc = host->slot[id]->mmc;

    // 从设备树解析 cap 属性
    mmc->caps = MMC_CAP_4_BIT_DATA;
    if (host->pdata->caps & MMC_CAP_8_BIT_DATA)
        mmc->caps |= MMC_CAP_8_BIT_DATA;      // eMMC 8-bit

    if (host->pdata->caps2 & MMC_CAP2_HS200)
        mmc->caps2 |= MMC_CAP2_HS200;         // eMMC HS200
    if (host->pdata->caps2 & MMC_CAP2_HS400)
        mmc->caps2 |= MMC_CAP2_HS400;         // eMMC HS400

    // SD 卡槽通常有 cd-gpio（卡检测引脚）
    if (host->pdata->cd_type == DW_MCI_CD_GPIO)
        mmc->caps |= MMC_CAP_NEEDS_POLL;      // 需要轮询卡插入状态

    // eMMC 设置 non-removable，内核跳过卡检测逻辑
    if (host->pdata->quirks & DW_MCI_QUIRK_BROKEN_CARD_DETECTION)
        mmc->caps |= MMC_CAP_NONREMOVABLE;
}
```

**3. 时钟和 DMA 差异**：

RK3588 eMMC 控制器（`fe2e0000`）通常使用 **AHB + 内部 DMA**（`idmac` 或 `internal-dmac`），而 SD 卡控制器可能使用 **外部 DMA**（如 `rk-dma`）。`dw_mmc-rockchip.c` 通过 `rk3288_dwmmc_data`、`rk3588_dwmmc_data` 等平台数据区分：
```c
// drivers/mmc/host/dw_mmc-rockchip.c
static const struct dw_mci_drv_data rk3588_dwmmc_data = {
    .caps       = MMC_CAP_CMD23,
    .prepare_command = dw_mci_rockchip_prepare_command,
    .execute_tuning  = dw_mci_rk3288_execute_tuning,
    // .set_ios 中根据 slot 类型设置不同时钟分频
};
```

---

## Q3. 请求处理、I/O 调度与零拷贝机制

**面试问题**：
> 请从内核源码角度，对比传统 `make_request_fn` 与 blk-mq `mq_ops->queue_rq` 的请求处理路径差异。然后说明 blk-mq 支持的 I/O 调度器（none / mq-deadline / kyber / bfq）的适用场景。最后，详细描述 `O_DIRECT` 标志从用户空间 `read()` 到块层 `dio_submit()` 的完整调用链。

**满分回答**：

**1. `make_request_fn` vs `mq_ops->queue_rq` 演进**：

传统单队列模型中，文件系统通过 `submit_bio()` 将 I/O 提交到块层，`generic_make_request()` 调用 `q->make_request_fn`：
```c
// block/blk-core.c (legacy)
static inline void submit_bio_noacct(struct bio *bio)
{
    struct request_queue *q = bio->bi_bdev->bd_disk->queue;
    if (likely(blk_queue_enter(q, 0) == 0)) {
        q->make_request_fn(q, bio);   // ← 传统入口
        blk_queue_exit(q);
    }
}
```

`make_request_fn` 的典型实现（如 `__make_request()`）负责：
- bio 合并（`elv_merge()` 与电梯调度器交互）
- 分配 `struct request` 并插入电梯调度队列
- 在适当时候调用 `q->request_fn()` 下发请求到驱动

blk-mq 模型中，`make_request_fn` 被固定为 `blk_mq_make_request()`，实际派发由 `mq_ops->queue_rq` 完成：
```c
// block/blk-mq.c
blk_qc_t blk_mq_make_request(struct request_queue *q, struct bio *bio)
{
    // 1. plug merge（进程私有 bio 链表合并）
    if (blk_mq_plug_bio(q, bio))
        return BLK_QC_T_NONE;

    // 2. scheduler merge（与 sw/hw queue 中的 request 合并）
    if (blk_mq_sched_bio_merge(q, bio, hctx))
        return BLK_QC_T_NONE;

    // 3. 分配 request 并调用 queue_rq
    rq = blk_mq_get_request(q, bio, ctx, hctx);
    // ...
    ret = q->mq_ops->queue_rq(hctx, &bd);   // ← blk-mq 入口
}
```

**核心差异**：

| 维度 | `make_request_fn` (legacy) | `mq_ops->queue_rq` (blk-mq) |
|------|---------------------------|----------------------------|
| **锁模型** | 全局 `q->queue_lock` 自旋锁 | software queue 每 CPU 无锁，hardware queue 可选锁 |
| **调度器** | 内置 `elevator_queue`（cfq/deadline/noop） | 外接 `elevator_type`（mq-deadline/kyber/bfq/none） |
| **请求标识** | 无 tag，驱动自行管理完成匹配 | `blk_mq_tag` 位图分配，硬件中断通过 tag 定位 request |
| **并发度** | 单队列串行 | 多 hardware queue 并行，每个 queue 一个 `queue_rq` 调用 |
| **注册方式** | `blk_init_queue(request_fn, lock)` | `blk_mq_init_queue(tag_set)` + `blk_mq_alloc_tag_set()` |

**2. blk-mq I/O 调度器对比**：

定义于 `block/` 目录，`elevator_type` 结构体注册：

- **none**：
  ```c
  // block/mq-deadline.c (类比 none 的实现)
  static struct elevator_type mq_none = {
      .ops = {
          .queue_rq = none_queue_rq,   // 直通，不做排序
      },
      // ...
  };
  ```
  适用场景：NVMe SSD，硬件队列深度大、延迟低，软件调度反而增加开销。通过 `elevator=none` 挂载。

- **mq-deadline**：
  ```c
  // block/mq-deadline.c
  static struct elevator_type mq_deadline = {
      .ops = {
          .queue_rq   = dd_queue_rq,
          .dispatch   = dd_dispatch_request,
      },
  };
  ```
  维护读/写两个 FIFO 队列 + 排序队列，保证请求在 `read_expire` / `write_expire`（默认 500ms）内被处理。适用于 SATA SSD，平衡吞吐量与延迟。

- **kyber**：
  ```c
  // block/kyber-iosched.c
  static struct elevator_type kyber_type = {
      .ops = {
          .queue_rq = kyber_queue_rq,
      },
  };
  ```
  基于令牌桶的实时调度器，维护读同步、读异步、写三个队列，通过校准目标延迟动态调整分发数量。适用于低延迟 NVMe，追求确定性响应时间。

- **bfq（Budget Fair Queueing）**：
  ```c
  // block/bfq-iosched.c
  static struct elevator_type bfq_mq = {
      .ops = {
          .queue_rq = bfq_queue_rq,
      },
  };
  ```
  基于进程/ cgroup 的公平调度，模拟 CFQ 的带宽分配，避免后台大 I/O 饿死前台交互任务。适用于桌面/嵌入式交互场景。

调度器注册链：
```c
// block/elevator.c
int elevator_init_mq(struct request_queue *q, struct elevator_type *e)
{
    struct elevator_queue *eq = elevator_alloc(q, e);
    e->ops.init_sched(eq, q->mq_ops);   // 初始化调度器私有数据
    q->elevator = eq;
}
```

**3. `O_DIRECT` 调用链**：

用户空间 `read(fd, buf, count)` 带 `O_DIRECT` 标志时，VFS 绕过 page cache，直接构造 bio 提交块层。

```
sys_read()
  └─> vfs_read()
      └─> new_sync_read()              // 通用同步读
          └─> call_read_iter()         // file->f_op->read_iter()
              └─> ext4_file_read_iter()  // fs/ext4/file.c
                  └─> generic_file_read_iter()
                      ├─> 若 IOCB_DIRECT：
                      │   └─> ext4_dio_read_iter()
                      │       └─> filemap_read()   // 不，O_DIRECT 走 dio 路径
                      │           └─> __blkdev_direct_IO()  // fs/block_dev.c
                      │               └─> dio_submit()      // fs/direct-io.c
                      │                   ├─> do_blockdev_direct_IO()
                      │                   │   ├─> dio_bio_submit()  // 构造 bio
                      │                   │   │   └─> submit_bio()   // 进入块层
                      │                   │   └─> 等待 dio_complete()
                      │                   └─> 无 page cache 回写
                      └─> 若无 O_DIRECT：走 buffered I/O → page cache
```

`do_blockdev_direct_IO()`（`fs/direct-io.c`）核心逻辑：
```c
// fs/direct-io.c
static ssize_t do_blockdev_direct_IO(struct kiocb *iocb,
                                      struct iov_iter *iter,
                                      struct block_device *bdev)
{
    struct dio *dio = kmalloc(sizeof(*dio), GFP_KERNEL);

    // 1. 检查对齐：O_DIRECT 要求 buf、offset、count 按扇区对齐（512B）
    if ((offset & (bdev_logical_block_size(bdev) - 1)) ||
        (count & (bdev_logical_block_size(bdev) - 1)))
        return -EINVAL;

    // 2. 将用户 buffer 的每个 page 映射为 bio_vec
    while (iov_iter_count(iter)) {
        page = follow_page(vma, addr, FOLL_WRITE);  // 获取用户页
        bio_vec[seg].bv_page = page;
        bio_vec[seg].bv_offset = offset_in_page(addr);
        bio_vec[seg].bv_len = min(len, PAGE_SIZE - offset_in_page(addr));
        // ...
    }

    // 3. 提交 bio（绕过 page cache）
    dio_bio_submit(dio, submit_bio);
    // ...
}
```

`dio_bio_submit()` 构造的 bio 直接通过 `submit_bio()` 进入块层，不经过 `page cache` 的 `address_space` 层。完成时，`dio_complete()` 通过 `bio->bi_private` 关联的 `dio` 结构唤醒等待进程。

---

**追问 1**：
> 请求标签（tag）管理在 blk-mq 中如何实现？请说明 `blk_mq_tag_set` 的初始化、`blk_mq_get_tag()` 的分配策略，以及当 I/O 完成时 `blk_mq_put_tag()` 如何与硬件中断处理程序（如 NVMe 的 Completion Queue 中断）协作完成请求释放。

**追问 1 回答**：

**1. `blk_mq_tag_set` 初始化**：

```c
// block/blk-mq-tag.c
int blk_mq_alloc_tag_set(struct blk_mq_tag_set *set)
{
    unsigned int i;

    // 为每个 hardware queue 分配 blk_mq_tags
    for (i = 0; i < set->nr_hw_queues; i++) {
        set->tags[i] = blk_mq_alloc_rq_map(set, i, set->queue_depth,
                                            set->reserved_tags);
        // 初始化 tags->bitmap 或 tags->rqs[] 数组
    }
    // ...
}

static struct blk_mq_tags *blk_mq_alloc_rq_map(struct blk_mq_tag_set *set,
                                                unsigned int hctx_idx,
                                                unsigned int nr_tags,
                                                unsigned int reserved_tags)
{
    struct blk_mq_tags *tags = kzalloc_node(sizeof(*tags), GFP_KERNEL, set->numa_node);
    tags->nr_tags = nr_tags;
    tags->bitmap_tags = sbitmap_queue_init_node(nr_tags - reserved_tags, ...);
    // 使用 sbitmap（scalable bitmap）实现无锁 tag 分配
    return tags;
}
```

`sbitmap`（`lib/sbitmap.c`）是内核为 blk-mq 引入的可扩展位图，通过 per-CPU 的 word 数组减少 `alloc/free` 时的缓存行竞争。

**2. `blk_mq_get_tag()` 分配策略**：

```c
// block/blk-mq-tag.c
unsigned int blk_mq_get_tag(struct blk_mq_alloc_data *data)
{
    struct blk_mq_tags *tags = data->hctx->tags;
    unsigned int tag;

    // 1. 尝试从 sbitmap 分配空闲 tag（无锁快速路径）
    tag = __sbitmap_queue_get(tags->bitmap_tags);
    if (tag != SB_EMPTY_NODE)
        return data->hctx->tag_offset + tag;

    // 2. 若设置了 BLK_MQ_REQ_NOWAIT，立即失败（用于非阻塞 I/O）
    if (data->flags & BLK_MQ_REQ_NOWAIT)
        return BLK_MQ_TAG_FAIL;

    // 3. 阻塞路径：加入 wait_queue，等待 tag 释放后唤醒
    wait_event(tags->wait, (tag = __sbitmap_queue_get(...)) != SB_EMPTY_NODE);
    return data->hctx->tag_offset + tag;
}
```

**3. `blk_mq_put_tag()` 与中断协作**：

以 NVMe 为例，Completion Queue 中断处理程序：
```c
// drivers/nvme/host/pci.c
static irqreturn_t nvme_irq(int irq, void *data)
{
    struct nvme_queue *nvmeq = data;
    u16 head = nvmeq->cq_head;
    bool found = false;

    while ((nvmeq->cqes[head].status & 1) == phase) {
        struct nvme_completion *cqe = &nvmeq->cqes[head];
        u16 command_id = cqe->command_id;   // ← tag 即 command_id

        // 通过 command_id（tag）查找对应的 request
        req = blk_mq_tag_to_rq(nvmeq->tags, command_id);
        if (req) {
            blk_mq_complete_request(req);   // 标记请求完成
            found = true;
        }
        // ...
    }
    // ...
}
```

`blk_mq_complete_request()`（`block/blk-mq.c`）将 request 放入 per-CPU 的 completion batch 链表，通过软中断或 IPI 异步执行 `blk_mq_end_request()`：
```c
// block/blk-mq.c
void blk_mq_end_request(struct request *rq, blk_status_t error)
{
    // 1. 更新 I/O 统计（sectors、time）
    blk_account_io_done(rq);

    // 2. 释放 tag
    if (rq->tag != BLK_MQ_NO_TAG) {
        blk_mq_put_tag(rq->q, rq->mq_hctx, rq->mq_ctx, rq->tag);
        // 唤醒等待 tag 的进程/请求
    }

    // 3. 释放 request 结构体
    blk_mq_free_request(rq);
}
```

`blk_mq_put_tag()` 将 tag 位图对应位清零，并检查 `tags->wait` 队列，唤醒等待的 allocator：
```c
// block/blk-mq-tag.c
void blk_mq_put_tag(struct blk_mq_tags *tags, struct blk_mq_ctx *ctx,
                    unsigned int tag)
{
    sbitmap_queue_clear(tags->bitmap_tags, tag, ctx->cpu);
    // sbitmap_queue_clear 内部可能触发 wake_up(&tags->wait)
}
```

---

**追问 2**：
> 在嵌入式场景中，eMMC 的 `queue_depth` 通常设置为多少？如果将其从默认值 128 提升到 256，对 RK3588 的 eMMC HS400 模式下的 4K 随机读写 IOPS 有何影响？请结合 `dw_mmc` DMA 传输能力和 `blk-mq` tag 饱和机制分析。

**追问 2 回答**：

**1. eMMC `queue_depth` 默认值**：

MMC 子系统在 `drivers/mmc/core/mmc.c` 中通过 `mmc_init_card()` 读取 Card 的 EXT_CSD 寄存器，获取设备的队列深度能力：
```c
// drivers/mmc/core/mmc.c
static int mmc_init_card(struct mmc_host *host, u32 ocr)
{
    // 读取 EXT_CSD[EXT_CSD_CMDQ_DEPTH]（偏移 307）
    if (card->ext_csd.cmdq_support) {
        card->ext_csd.cmdq_depth = card->raw_ext_csd[EXT_CSD_CMDQ_DEPTH];
        // 典型值：32（eMMC 5.1 CMDQ）
    }
    // 非 CMDQ 模式，blk-mq queue_depth 由 host 驱动决定
}
```

对于非 CMDQ（Command Queue）模式的传统 eMMC，`drivers/mmc/core/block.c` 设置默认值：
```c
// drivers/mmc/core/block.c
#define MMC_QUEUE_DEPTH 128   // 或 256，取决于内核版本
```

RK3588 的 `dw_mmc` 控制器通过 **internal DMA（IDMAC）** 传输，其描述符环大小通常为 128 或 256（`DES0~DES3` 链式描述符）。这意味着：
- **DMA 描述符数量** 限制了单个请求的最大 `max_segments`（通常 128）。
- **`queue_depth`（tag 数量）** 限制并发请求数，与 DMA 描述符独立。

**2. queue_depth 从 128 → 256 的影响分析**：

eMMC HS400 模式特性：
- 8-bit bus width，200MHz DDR clock
- 理论带宽：200M × 8 × 2 = 400 MB/s（实际 ~350 MB/s 顺序读）
- **4K 随机读延迟**：典型 100~200μs（取决于 eMMC NAND 和控制器）

blk-mq tag 饱和度模型：
```
最大并发 IOPS = queue_depth / I/O 平均延迟
```

假设 4K 随机读平均延迟 150μs：
- `queue_depth = 128`：最大 IOPS = 128 / 150μs ≈ **853 KIOPS**（理论上限）
- `queue_depth = 256`：最大 IOPS = 256 / 150μs ≈ **1.7 MIOPS**（理论上限）

但实际嵌入式 eMMC 的 4K 随机读 IOPS 通常只有 **5~15 KIOPS**（NAND 物理限制），远低于 tag 数量的理论上限。因此：

- **从 128 提升到 256，对 4K 随机读 IOPS 几乎无提升**。因为瓶颈在 NAND 的擦/写/读物理延迟，而非块层并发度。
- **对 128K 顺序读/写可能有微弱提升**：更大的 `queue_depth` 允许 blk-mq 在驱动层预取更多请求，减少 CPU 调度开销，但 `dw_mmc` 的单硬件队列和 DMA 环限制了实际并行度。

**3. `dw_mmc` DMA 约束**：

```c
// drivers/mmc/host/dw_mmc.c
#define DW_MCI_DESC_CNT 128   // IDMAC 描述符环大小

static int dw_mci_idmac_init(struct dw_mci *host)
{
    // 分配 128 个 IDMAC 描述符
    host->sg_cpu = dmam_alloc_coherent(..., DW_MCI_DESC_CNT * sizeof(struct idmac_desc), ...);
    host->ring_size = DW_MCI_DESC_CNT;
}
```

单个 `request` 可能包含多个 `bio_vec`（scatter-gather 段），`dw_mmc` 的 `prepare_data()` 将每段映射到一个 IDMAC 描述符。如果 `queue_depth = 256` 但 `ring_size = 128`：
- 128 个未完成的请求若每个平均使用 1 个描述符，DMA 环刚好饱和。
- 若请求更大（如 128K = 32 个 4K 页），DMA 环先成为瓶颈，tag 数再多是浪费。

**结论**：RK3588 eMMC HS400 下，`queue_depth` 保持 128 即可；提升到 256 仅增加内存占用（每个 tag 对应一个 `struct request` 和 `struct mmc_queue_req`，约 ~1KB），无实际性能收益。真正的优化应聚焦于：
- 开启 eMMC 5.1 CMDQ（若硬件支持），将协议层队列深度提升到 32。
- 优化 `idmac` 描述符使用效率，减少 small I/O 的 DMA 开销。

---

## Q4. 分区识别、文件系统挂载与 flush 机制

**面试问题**：
> 请描述 Linux 内核识别磁盘分区表（GPT / MBR）的完整流程，从块设备注册到 `read_partitions()` 的调用链。然后说明 `ext4` 文件系统写入一个 4K 文件时，数据如何从页缓存（page cache）经过 `jbd2` 日志层到达块层 `block_write_full_page()`。最后，解释 `writeback` 线程、`sync()` 和 `fsync()` 的调用链差异，以及 RK3588 eMMC 驱动的 flush 语义如何通过 `CACHE_FLUSH` 命令实现。

**满分回答**：

**1. 分区表识别流程**：

当 `add_disk()` 注册 `gendisk` 后，内核通过 `block_device` 的打开触发分区扫描。

```
add_disk(struct gendisk *disk)
  └─> register_disk()              // block/genhd.c
      └─> bdev_add(dev, disk->first_minor)
          └─> blkdev_get()         // 首次打开 bdev
              └─> blkdev_get_part()
                  └─> check_disk_size_change()
                      └─> rescan_partitions()   // block/partitions/check.c
                          └─> read_partitions(disk, bdev)
                              ├─> 尝试 GPT：read_gpt_header()
                              │   └─> 检查 Protective MBR + GPT Signature ("EFI PART")
                              │   └─> 读取 GPT Entry Array（LBA 2~33）
                              │   └─> 为每个有效 partition entry 创建 struct hd_struct
                              ├─> 尝试 MBR：read_mbr_partition()
                              │   └─> 读取 LBA 0（512B MBR）
                              │   └─> 解析 Partition Table（4 个 primary + extended logical）
                              │   └─> 为每个有效 partition 创建 hd_struct
                              └─> 为每个 partition 调用 add_partition()
                                  └─> 创建 /dev/sdaN 或 /dev/mmcblk0pN 设备节点
```

`read_partitions()` 定义于 `block/partitions/check.c`：
```c
// block/partitions/check.c
int read_partitions(struct gendisk *disk, struct block_device *bdev)
{
    struct parsed_partitions *state = check_state;
    sector_t size = get_capacity(disk);   // 磁盘总扇区数

    // 1. 读取 LBA 0（GPT 的 Protective MBR 或传统 MBR）
    if (read_part_sector(state, 0, &sect))
        return -EIO;

    // 2. 尝试 GPT（优先于 MBR）
    if (!efi_partition(state)) {          // block/partitions/efi.c
        // GPT 解析成功，返回分区数量
        goto out;
    }

    // 3. 回退到 MBR
    memset(state, 0, sizeof(*state));
    if (!msdos_partition(state)) {        // block/partitions/msdos.c
        // MBR 解析成功
    }

out:
    for (i = 1; i <= state->limit; i++) {
        if (state->parts[i].size)
            add_partition(disk, i, state->parts[i].from, state->parts[i].size,
                          state->parts[i].flags);  // 创建 hd_struct
    }
}
```

GPT 数据结构（`block/partitions/efi.h`）：
```c
struct gpt_header {
    __le64 signature;          // "EFI PART" (0x5452415020494645)
    __le32 revision;
    __le32 header_size;
    __le32 header_crc32;
    __le64 my_lba;             // GPT Header 所在 LBA（通常为 1）
    __le64 alternate_lba;      // 备份 GPT Header LBA
    __le64 first_usable_lba;
    __le64 last_usable_lba;
    // ...
};
```

**2. ext4 写入调用链（4K 文件）**：

```
sys_write()
  └─> vfs_write()
      └─> new_sync_write()
          └─> ext4_file_write_iter()       // fs/ext4/file.c
              └─> ext4_buffered_write_iter()
                  ├─> generic_perform_write()  // mm/filemap.c
                  │   ├─> ext4_write_begin()   // 分配 page、启动事务
                  │   │   └─> ext4_journal_start(inode, EXT4_HT_WRITE_PAGE);
                  │   │       └─> jbd2_journal_start()   // fs/jbd2/transaction.c
                  │   │           └─> 分配 handle，关联 running transaction
                  │   ├─> iov_iter_copy_from_user_atomic()  // 拷贝数据到 page
                  │   └─> ext4_write_end()
                  │       └─> ext4_journal_stop(handle);  // 停止 handle
                  │           └─> 若 transaction 达到 commit 条件，触发 jbd2 提交
                  └─> 返回写入字节数

// 后续页缓存回写（异步）
ext4_writepages() 或 writeback 线程
  └─> mpage_prepare_extent_to_map()
      └─> ext4_io_submit()
          └─> submit_bio()                // 进入块层
              └─> block_write_full_page()  // fs/buffer.c（legacy 路径）
                  或 blk_mq_submit_bio()   // blk-mq 路径
```

`jbd2` 日志层核心机制：

```c
// fs/jbd2/transaction.c
handle_t *jbd2_journal_start(journal_t *journal, int nblocks)
{
    // 1. 获取当前 running transaction（或创建新的）
    transaction = journal->running_transaction;
    if (!transaction || transaction->t_state != T_RUNNING) {
        transaction = jbd2_journal_new_transaction(journal);
    }

    // 2. 分配 handle，绑定到 transaction
    handle->h_transaction = transaction;
    handle->h_total_credits = nblocks;   // 预留的日志块数
    // ...
}
```

当 `ext4_write_end()` 调用 `jbd2_journal_stop()` 时，如果当前 transaction 已累积足够多的 handle 或超时（默认 5 秒），`kjournald2` 内核线程将 transaction 状态从 `T_RUNNING` 推进到 `T_LOCKED` → `T_FLUSH` → `T_COMMIT` → `T_FINISHED`，期间：
- `T_LOCKED`：禁止新 handle 加入，等待现有 handle 完成。
- `T_FLUSH`：将日志描述符块和待 checkpoint 的数据块写入日志区域（journal）。
- `T_COMMIT`：写入 commit block，标记 transaction 原子完成。
- `T_FINISHED`：释放 transaction，唤醒等待 checkpoint 的文件系统数据回写。

**3. flush 机制对比**：

| 机制 | 触发方式 | 覆盖范围 | 调用链 |
|------|---------|---------|--------|
| **writeback** | 定时 / 脏页比例 | 全局页缓存脏页 | `wb_workfn()` → `writeback_sb_inodes()` → `ext4_writepages()` |
| **`sync()`** | 用户系统调用 | 全局文件系统 + 块设备 | `ksys_sync()` → `iterate_supers(sync_inodes)` → `sync_blockdev()` |
| **`fsync()`** | 用户文件调用 | 单个文件 + 其元数据 | `ext4_sync_file()` → `jbd2_complete_transaction()` → `blkdev_issue_flush()` |

`fsync()` 路径详解：
```c
// fs/ext4/fsync.c
int ext4_sync_file(struct file *file, loff_t start, loff_t end, int datasync)
{
    // 1. 等待该 inode 相关的 jbd2 transaction 完成
    ret = jbd2_complete_transaction(journal, inode->i_sb->s_es->s_journal_inum);

    // 2. 若 !datasync，同步文件元数据（inode、extent tree）
    if (!datasync)
        ext4_sync_inode(inode);

    // 3. 下发块层 flush 命令（确保易失性写缓存落盘）
    ret = blkdev_issue_flush(inode->i_sb->s_bdev, GFP_KERNEL, NULL);
}
```

`blkdev_issue_flush()`（`block/blk-flush.c`）构造一个带有 `REQ_PREFLUSH` 标志的空 bio，提交到块层：
```c
// block/blk-flush.c
int blkdev_issue_flush(struct block_device *bdev, gfp_t gfp_mask,
                       sector_t *error_sector)
{
    struct bio *bio = bio_alloc(gfp_mask, 0);   // 零向量 bio
    bio_set_dev(bio, bdev);
    bio->bi_opf = REQ_OP_WRITE | REQ_PREFLUSH;  // flush 命令
    ret = submit_bio_wait(bio);                  // 同步等待完成
}
```

---

**追问 1**：
> `jbd2` 日志的 `commit` 间隔默认是多少？如何调整？在嵌入式 eMMC 场景中，频繁的 `jbd2` commit 会导致什么问题？请结合 `kjournald2` 线程和 eMMC 的 write amplification 说明。

**追问 1 回答**：

**1. `jbd2` commit 间隔**：

默认参数定义于 `fs/jbd2/journal.c`：
```c
// fs/jbd2/journal.c
static int journal_commit_interval = JBD2_DEFAULT_MAX_COMMIT_AGE * HZ;  // 5 秒
```

通过 `/proc/sys/fs/jbd2/<device>-8/commit_interval` 或 mount 选项 `commit=30` 调整：
```bash
mount -o remount,commit=30 /dev/mmcblk0p1 /mnt
```

`kjournald2` 线程逻辑（`fs/jbd2/journal.c`）：
```c
static int kjournald2(void *arg)
{
    journal_t *journal = arg;
    while (!kthread_should_stop()) {
        // 等待触发条件：transaction 满、显式 commit、或 5 秒超时
        jbd2_might_wait_for_commit(journal);

        // 执行 commit 阶段
        jbd2_journal_commit_transaction(journal);
    }
}
```

**2. 嵌入式 eMMC 场景下的问题**：

eMMC 基于 NAND Flash，存在以下物理特性：
- **Page Size**：典型 4KB / 16KB。
- **Block Size**：典型 256KB / 512KB / 4MB（擦除单元）。
- **Write Amplification (WA)**：更新 4KB 数据可能触发整个 Block 的读-改-写（Read-Modify-Write），导致实际写入量远大于逻辑写入量。

频繁的 `jbd2` commit（如默认 5 秒或更短）导致：
1. **日志区域频繁写入**：每次 commit 至少写入 1 个描述符块 + N 个数据块 + 1 个 commit block。即使实际数据量很小，日志元数据开销固定。
2. **eMMC FTL 垃圾回收压力**：日志的环形覆盖写入导致日志区域 Block 被反复擦除，加速 wear-out。
3. **I/O 卡顿**：eMMC 的随机写延迟（~1~5ms）远高于读（~100μs），commit 期间的同步 flush 会阻塞后续写操作。

**优化策略**：
- 延长 commit 间隔到 30~60 秒（挂载选项 `commit=60`），牺牲掉电一致性换取吞吐量。
- 使用 `data=writeback` 挂载 ext4，跳过日志对数据块的保护（仅保护元数据）。
- 对嵌入式只读或日志无关场景，使用 `noload` 或 `ro` 挂载。

---

**追问 2**：
> RK3588 eMMC 驱动中，`CACHE_FLUSH` 命令如何与 `blkdev_issue_flush()` 交互？请说明 `dw_mmc` 发送 `CMD6`（`SWITCH`）设置 `POWER_OFF_NOTIFICATION` 和 `CMD13`（`SEND_STATUS`）查询缓存状态的调用链，以及 `EXT_CSD` 中哪个字节决定控制器是否支持 Enhanced Strobe / Cache / Barrier。

**追问 2 回答**：

**1. `blkdev_issue_flush()` 到 eMMC 驱动的路径**：

```
blkdev_issue_flush(bdev)
  └─> submit_bio_wait(bio)         // REQ_OP_WRITE | REQ_PREFLUSH
      └─> blk_mq_submit_bio(bio)
          └─> blk_mq_sched_bio_merge()  // 尝试合并
          └─> blk_mq_get_request()      // 分配 request + tag
          └─> q->mq_ops->queue_rq(hctx, bd)  // mmc_blk_mq_queue_rq()
              └─> drivers/mmc/core/block.c
                  └─> mmc_blk_issue_flush_rq()
                      └─> mmc_flush_cache(card)   // drivers/mmc/core/mmc_ops.c
```

`mmc_flush_cache()` 实现：
```c
// drivers/mmc/core/mmc_ops.c
int mmc_flush_cache(struct mmc_card *card)
{
    int err = 0;

    // 检查 EXT_CSD 是否支持 Cache
    if (card->ext_csd.cache_size > 0) {
        // 发送 CMD6 (SWITCH) 设置 POWER_OFF_NOTIFICATION = 1
        // 或发送 CMD6 设置 FLUSH_CACHE = 1（通过 EXT_CSD[EXT_CSD_FLUSH_CACHE]）
        err = mmc_switch(card, EXT_CSD_CMD_SET_NORMAL,
                         EXT_CSD_FLUSH_CACHE, 1, 0);
        if (err)
            pr_err("%s: cache flush error %d\n", mmc_hostname(card->host), err);
    }
    return err;
}
```

`CMD6`（`SWITCH`）是 eMMC 的标准模式切换命令，`EXT_CSD_FLUSH_CACHE` 偏移为 `32`（`0x20`）。写入 `1` 触发设备内部缓存刷写到 NAND。

**2. `EXT_CSD` 关键字段**：

```c
// drivers/mmc/core/mmc.c（EXT_CSD 偏移定义）
#define EXT_CSD_CACHE_SIZE      249  // [249:252] 4字节，Cache 大小（以 1KB 为单位）
#define EXT_CSD_FLUSH_CACHE     32   // 写入 1 触发 flush
#define EXT_CSD_POWER_OFF_NOTIFICATION  34  // 掉电通知
#define EXT_CSD_ENHANCED_STROBE 184  // HS400 Enhanced Strobe 支持
#define EXT_CSD_BARRIER_CTRL    31   // Barrier 支持（eMMC 5.1+）
#define EXT_CSD_CMDQ_DEPTH      307  // CMDQ 队列深度
```

`EXT_CSD_ENHANCED_STROBE`（偏移 184）决定 HS400 模式下是否支持 Enhanced Strobe（通过 DATASTROBE 引脚同步数据采样，替代传统边沿对齐）。RK3588 `dw_mmc` 驱动在 `dw_mci_set_ios()` 中根据该位配置 `CLK_SMPSEL` 寄存器。

**3. `dw_mmc` 的 flush 语义实现**：

`dw_mmc` 控制器本身不直接处理 flush 语义，flush 通过 MMC 核心层发送 eMMC 协议命令完成。但 `dw_mmc` 需确保：
- **CMD6 发送前**，所有 pending 的 DMA 传输已完成（`dw_mci_wait_dma_idle()`）。
- **flush 期间**，不提交新的数据请求，避免 cache coherency 问题。

`mmc_blk_mq_queue_rq()` 中的 flush 处理：
```c
// drivers/mmc/core/block.c
static blk_status_t mmc_blk_mq_queue_rq(struct blk_mq_hw_ctx *hctx,
                                        const struct blk_mq_queue_data *bd)
{
    struct request *req = bd->rq;
    struct mmc_queue_req *mq_rq = req_to_mmc_queue_req(req);

    switch (req_op(req)) {
    case REQ_OP_FLUSH:
        // 构造 flush request
        mq_rq->cmd_flags = MMC_REQ_SPECIAL;
        mq_rq->cmd_type = MMC_FLUSH_REQ;
        // 通过 mmc_cqe_issue_flush() 或 mmc_blk_issue_flush_rq() 下发
        break;
    // ...
    }
}
```

**4. RK3588 设备树中的 cache 相关配置**：

虽然 `CACHE_FLUSH` 由 eMMC 卡自身能力决定（通过 EXT_CSD），但 RK3588 设备树可通过 `mmc-hs400-enhanced-strobe` 启用 Enhanced Strobe：
```dts
sdmmc2: mmc@fe2e0000 {
    compatible = "rockchip,rk3588-dw-mshc";
    bus-width = <8>;
    mmc-hs400-1_8v;
    mmc-hs400-enhanced-strobe;   // 启用 DATASTROBE
    // 控制器自动检测 EXT_CSD[184] 是否支持
};
```

`dw_mmc-rockchip.c` 的 `execute_tuning()` 在 HS400 模式下配置 `DLL`（Delay Line）和 `SAMPCLK` 以匹配 Enhanced Strobe 时序：
```c
// drivers/mmc/host/dw_mmc-rockchip.c
static int dw_mci_rk3288_execute_tuning(struct dw_mci *host, u32 opcode)
{
    // HS400 模式下，根据 DATASTROBE 反馈调整采样相位
    if (host->pdata->flags & DW_MCI_FLAG_HS400ES) {
        // 启用 Enhanced Strobe 路径
        // 配置 SDMMC_DLL_CTRL 寄存器
    }
}
```

---

> **文件信息**
> - 路径：`workspace-dev/output/interview-guide-embedded-driver-part3e-block-dev-interview.md`
> - 题目数量：4 道
> - 每题结构：面试问题 + 满分回答 + 追问 1 + 追问 1 回答 + 追问 2 + 追问 2 回答
> - 内核版本引用：Linux 5.x / 6.x
> - 平台引用：RK3588 / `drivers/mmc/host/dw_mmc-rockchip.c`

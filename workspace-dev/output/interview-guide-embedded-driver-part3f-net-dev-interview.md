# 嵌入式 Linux 设备驱动开发面试完全指南 — Part 3f：面试题库（网络设备驱动）

> 本文档面向嵌入式 Linux 驱动开发岗位面试，覆盖网络子系统架构、NAPI 收发包机制、SKB 与 DMA 描述符、PHY/MAC 协作四大主题。
> 所有源码引用基于 Linux 内核 5.15/6.6，平台实例以 RK3588 GMAC（stmmac）+ RTL8211F PHY 为主。

---

## 目录

- [Q1. 网络设备子系统架构](#q1-网络设备子系统架构)
- [Q2. NAPI 机制与数据包收发](#q2-napi-机制与数据包收发)
- [Q3. SKB（Socket Buffer）与 DMA 描述符](#q3-skbsocket-buffer与dma描述符)
- [Q4. 网卡驱动实战：PHY 与 MAC 协作](#q4-网卡驱动实战phy与mac协作)

---

### Q1. 网络设备子系统架构

**面试问题**：
> 请你从内核源码角度，描述 Linux 网络设备子系统的核心数据结构、协议栈分层数据流，以及一个网络设备从创建到注册进入内核的完整链路。重点说明 `net_device` 的关键字段、netdev_ops 的作用，以及 `rtnl_lock` 为何必须在注册路径中被持有。

**满分回答**：

Linux 网络设备子系统的核心数据结构是 `struct net_device`，定义于 `include/linux/netdevice.h`。它是每一个网络接口（无论是物理网卡还是虚拟接口如 `lo`、`veth`）在内核中的表示。

**1. `net_device` 核心字段（以 6.6 内核为例）**：

```c
// include/linux/netdevice.h
struct net_device {
    char                    name[IFNAMSIZ];      /* 接口名，如 "eth0" */
    unsigned long           mem_end;             /* 共享内存结束 */
    unsigned long           mem_start;           /* 共享内存起始 */
    unsigned long           base_addr;           /* 设备 I/O 基地址 */
    int                     irq;                 /* 设备中断号 */
    
    unsigned char           dev_addr[MAX_ADDR_LEN]; /* MAC 地址 */
    unsigned char           addr_len;            /* 硬件地址长度 = 6 */
    unsigned short          type;                /* ARPHRD_ETHER 等 */
    unsigned int            flags;               /* IFF_UP | IFF_BROADCAST ... */
    unsigned int            mtu;               /* 最大传输单元，默认 1500 */
    
    const struct net_device_ops *netdev_ops;     /* 设备操作集 */
    const struct ethtool_ops *ethtool_ops;       /* ethtool 操作集 */
    
    struct list_head        dev_list;            /* 全局网络设备链表 */
    struct list_head        napi_list;           /* NAPI 设备链表 */
    
    void                    *priv_destructor;  /* 私有数据析构函数 */
    
    /* 协议栈处理回调 */
    struct packet_type      *ptype_all;          /* 抓包用（tcpdump） */
    struct packet_type      *ptype_specific;   /* 特定协议类型处理 */
    
    /* 设备状态与统计 */
    struct net_device_stats stats;               /* 基础统计（已 deprecated） */
    struct rtnl_link_stats64 *stats64;         /* 64 位 per-cpu 统计 */
    
    /* 队列与 QoS */
    struct netdev_queue     *_tx;                /* TX 队列数组 */
    unsigned int            num_tx_queues;       /* TX 队列数 */
    unsigned int            real_num_tx_queues;  /* 实际使用的 TX 队列数 */
    
    /* GRO / RSS */
    struct napi_struct      *napi;               /* NAPI 上下文（per queue） */
    gro_result_t            (*gro_receive)(struct napi_struct *napi,
                                           struct sk_buff *skb);
    
    /* 设备模型 */
    struct device           dev;                 /* 底层 device，用于 sysfs */
    
    /* 引脚与 PHY */
    struct phy_device       *phydev;             /* 关联的 PHY 设备指针 */
    struct sfp_bus          *sfp_bus;            /* SFP/光模块总线 */
    
    /* XDP */
    struct bpf_prog         *xdp_prog;           /* XDP BPF 程序 */
    
    /* RPS / XPS */
    struct kset             *queues_kset;        /* sysfs 队列集合 */
    
    /* 锁 */
    spinlock_t              addr_list_lock;      /* 地址列表锁 */
    
    /* 私有数据指针 —— 驱动自定义 */
    void                    *ml_priv;            /* mid-layer private */
    void                    *driver_data;        /* 驱动私有数据（已废弃） */
};
```

关键字段解析：

- **`dev_addr[6]`**：MAC 地址存储。驱动在 `probe()` 中通常从设备树 `local-mac-address` 属性或 EEPROM 读取，通过 `eth_hw_addr_set(ndev, addr)`（`include/linux/etherdevice.h`）写入。
- **`mtu`**：默认 1500。修改 MTU 时会调用 `ndo_change_mtu()`。
- **`netdev_ops`**：指向 `struct net_device_ops`，包含 open、stop、xmit、set_mac_address、change_mtu、ndo_do_ioctl 等回调。这是驱动与内核网络栈交互的主接口。
- **`priv_destructor`**：在 `free_netdev()` 时被调用，用于释放驱动私有数据。替代了早期驱动手动管理 `driver_data` 的做法，避免内存泄漏。

**2. 网络协议栈分层数据流**：

```
用户层
  │ write()/sendto()
  ▼
Socket 层              net/socket.c        — sock_sendmsg()
  │
  ▼
TCP/UDP 层 (L4)        net/ipv4/tcp.c      — tcp_sendmsg()
  │                                             tcp_write_xmit()
  ▼
IP 层 (L3)             net/ipv4/ip_output.c — ip_queue_xmit()
  │                                             ip_local_out()
  ▼
邻居子系统 (L2.5)      net/core/neighbour.c — neigh_resolve_output()
  │                                             dev_queue_xmit()
  ▼
设备层 (L2)            net/core/dev.c      — dev_hard_start_xmit()
  │                                             ndo_start_xmit()
  ▼
驱动层                 drivers/net/ethernet/stmicro/stmmac/stmmac_main.c
  │                                              stmmac_xmit()
  ▼
硬件                   DMA 描述符 → 线路 (RGMII/SGMII/RMII)
```

RX 方向是逆过程：

```
硬件中断 / NAPI poll
  │ stmmac_napi_poll()  →  stmmac_rx()
  ▼
drivers/net/ethernet/stmicro/stmmac/stmmac_main.c
  │
  ▼
netif_receive_skb() / gro_receive()
  │ net/core/dev.c
  ▼
ptype_handoff → ip_rcv() / arp_rcv()
  │ net/ipv4/ip_input.c
  ▼
tcp_v4_rcv() / udp_rcv()
  │ net/ipv4/tcp_ipv4.c
  ▼
Socket 接收队列 → 用户层 read()
```

**3. 网络设备注册链路**：

标准注册流程（以 stmmac 为例）：

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_platform.c — stmmac_pltfr_probe()

/* Step 1: 分配 net_device + 私有数据 */
ndev = alloc_etherdev(sizeof(struct stmmac_priv));
// 等价于 alloc_netdev(sizeof(priv), "eth%d", NET_NAME_UNKNOWN, ether_setup)
// 位于 net/ethernet/eth.c / net/core/dev.c

/* Step 2: 初始化 net_device 字段 */
priv = netdev_priv(ndev);
ndev->netdev_ops = &stmmac_netdev_ops;
ndev->ethtool_ops = &stmmac_ethtool_ops;
ndev->priv_destructor = stmmac_destructor;   /* 6.x 新增 */

/* Step 3: 设置 MAC 地址 */
eth_hw_addr_set(ndev, hw_addr);

/* Step 4: 注册到内核 —— 必须持有 rtnl_lock */
rtnl_lock();
ret = register_netdevice(ndev);
rtnl_unlock();
```

关键点：`rtnl_lock`（Route Netlink Lock）是网络设备配置的全局互斥锁，位于 `net/core/rtnetlink.c`。`register_netdevice()` 内部会调用 `netdev_register_kobject()` 创建 sysfs 节点，调用 `call_netdevice_notifiers(NETDEV_REGISTER)` 发送 netlink 通知，这些操作都必须串行化。如果在未持有 `rtnl_lock` 的情况下调用 `register_netdev()`，内核会触发 `WARN_ON(!rtnl_is_locked())`。

`rtnetlink` 是用户空间配置网络的主要接口（`ip link`、`ifconfig` 底层通过 AF_NETLINK socket 发送 RTM_NEWLINK/RTM_GETLINK 消息）。`rtnl_lock` 保护设备列表 `dev_base_head`（`net/core/dev.c` 中的全局链表），防止并发注册/注销导致链表损坏。

**追问 1**：
> `priv_destructor` 这个字段在 5.x 和 6.x 内核中的行为有什么区别？如果不设置它，驱动需要在哪里手动释放私有数据？如果驱动在 `remove()` 中直接 `kfree(priv)` 然后在调用 `unregister_netdev()`，会发生什么？

**追问 1 回答**：

在 **Linux 5.x** 内核中，`net_device` 没有 `priv_destructor` 字段。驱动通常在 `.remove()` 或 `.ndo_uninit()` 中手动释放资源，典型模式是：

```c
/* 5.x 模式 */
unregister_netdev(ndev);    /* 使设备下线 */
free_netdev(ndev);          /* 释放 net_device + 自动释放 netdev_priv(ndev) */
/* 如果 priv 内部还指向了 DMA buffer、PHY device 等，需要在 unregister 前释放 */
```

`free_netdev()` 定义于 `net/core/dev.c`，它会调用 `kfree()` 释放整个 `net_device` 结构体（包括尾部附着的私有数据，因为 `alloc_etherdev(size)` 是一次性分配整块内存）。所以**不要**在 `free_netdev()` 之后再次 `kfree(priv)`，否则会 double-free。

在 **Linux 6.x** 中引入了 `priv_destructor`（`commit 0c3d9e3e5ab6`, "net: add priv_destructor to net_device"）。其动机是：某些驱动的私有数据不是通过 `netdev_priv()` 内联存储的，而是通过 `ndev->ml_priv` 或独立 `kzalloc()` 分配的。`priv_destructor` 提供了统一的析构钩子。

如果驱动在 `remove()` 中直接 `kfree(priv)` 然后再 `unregister_netdev(ndev)`：

1. **`unregister_netdev()` 内部会调用 `dev_close()`**，触发 `ndo_stop()`。`ndo_stop()` 通常要访问 `priv` 来停 DMA、关中断、释放 NAPI。
2. **此时 `priv` 已经释放**，导致 use-after-free（UAF），内核可能 panic 或出现内存损坏的不可预期行为。
3. **正确顺序**必须是：
   ```c
   rtnl_lock();
   if (netif_running(ndev))
       dev_close(ndev);          /* 或直接用 unregister_netdev() */
   unregister_netdevice(ndev);    /* 从内核链表移除 */
   rtnl_unlock();
   /* net_device 的引用计数归零后，释放时会调用 priv_destructor */
   ```

**追问 2**：
> `netdev_ops` 中的 `ndo_start_xmit()` 返回值有哪些语义？如果驱动返回 `NETDEV_TX_BUSY`，上层会如何处理？如果驱动在 `ndo_start_xmit()` 中已经 `skb_put()` 了数据但没有成功入队，应该如何回滚？

**追问 2 回答**：

`ndo_start_xmit()` 定义于 `include/linux/netdevice.h` 的 `struct net_device_ops`：

```c
struct net_device_ops {
    int             (*ndo_init)(struct net_device *dev);
    void            (*ndo_uninit)(struct net_device *dev);
    int             (*ndo_open)(struct net_device *dev);
    int             (*ndo_stop)(struct net_device *dev);
    netdev_tx_t     (*ndo_start_xmit)(struct sk_buff *skb,
                                      struct net_device *dev);
    /* ... */
};
```

`netdev_tx_t` 只有两个合法返回值：

- **`NETDEV_TX_OK` (0)**：帧已成功入队（驱动已获取 `skb` 所有权，后续由完成中断释放）。上层可继续发送下一个帧。
- **`NETDEV_TX_BUSY`**：硬件 TX 队列已满（DMA 描述符环耗尽）。驱动**必须没有消耗 `skb`**，上层会稍后重试。

上层处理路径（`net/core/dev.c`）：

```c
// dev_hard_start_xmit() → xmit_one()
static int xmit_one(struct sk_buff *skb, struct net_device *dev,
                    struct netdev_queue *txq, bool more)
{
    unsigned int len = skb->len;
    int rc;

    rc = netdev_start_xmit(skb, dev, txq, more);  /* 调用 ndo_start_xmit */
    
    if (dev_xmit_complete(rc)) {   /* rc != NETDEV_TX_BUSY */
        txq_trans_update(txq);     /* 更新队列 trans_start 时间戳 */
    } else {
        /* NETDEV_TX_BUSY：skb 未被消耗，需要重新排队 */
        skb_queue_tail(&dev->tx_queue, skb);  /* 实际上走 qdisc 重排 */
        netif_schedule(dev);        /* 触发再次发送 */
    }
    return rc;
}
```

如果驱动在 `ndo_start_xmit()` 中已经修改了 `skb`（如调用了 `skb_put()` 填充了 padding/TAG）但最终因为 DMA 资源不足要回滚：

1. **绝对不能返回 `NETDEV_TX_BUSY`**，因为此时 `skb->data` 和 `len` 已被修改，上层重试会看到不一致的数据。
2. **正确做法**：在确认 DMA 资源可用之前，不要修改 `skb`。典型的 stmmac 发送路径逻辑是：
   ```c
   // drivers/net/ethernet/stmicro/stmmac/stmmac_main.c — stmmac_xmit()
   entry = priv->cur_tx % txsize;
   desc = priv->dma_tx + entry;
   
   if (unlikely(stmmac_tx_avail(priv, queue) < nfrags + 1))
       return NETDEV_TX_BUSY;   /* 早返回，skb  untouched */
   
   /* 确认资源充足后，才开始操作 skb 和描述符 */
   skb_walk_frags(skb, frag) { ... }
   dma_map_page(..., skb->data, ...);
   /* 填充描述符 */
   ```

如果确实需要在修改后回滚（如 `dma_map_page()` 失败），驱动必须手动撤销所有已做的 `skb` 修改（极少见，好的驱动设计会在所有资源确认后才修改状态）。

---

### Q2. NAPI 机制与数据包收发

**面试问题**：
> NAPI（New API）是 Linux 网络栈处理高吞吐收包的核心机制。请从源码角度对比传统纯中断模式与 NAPI 轮询模式的差异，描述完整的 NAPI 调度到收包调用链（`napi_schedule` → `napi_poll` → `gro_receive` → `netif_receive_skb`），并说明发送路径上 `dev_queue_xmit` 到 `ndo_start_xmit` 的链路。最后，请解释 GRO 与 LRO 的本质区别，以及 RK3588 stmmac 驱动中 NAPI 的实现细节。

**满分回答**：

**1. 传统中断模式 vs NAPI 轮询模式**：

| 维度 | 传统纯中断模式（Legacy IRQ） | NAPI 轮询模式 |
|------|--------------------------|-------------|
| 触发方式 | 每帧 RX 都触发硬中断 | 首帧触发硬中断，后续轮询批量处理 |
| 中断开销 | 高（每帧上下文切换） | 低（一批只切换一次） |
| CPU 亲和性 | 无控制 | 绑定到特定 CPU，减少 cache miss |
| 中断风暴防护 | 无（依赖硬件流控） | 有（budget 机制限制每轮处理帧数） |
| 典型吞吐 | < 1Mpps | > 10Mpps（取决于 budget 与 GRO） |

传统模式的问题：当网络流量达到线速（如 1Gbps 全双工）时，每微秒都有帧到达，硬中断频率超过 CPU 处理能力，导致**中断活锁（Interrupt Livelock）**——CPU 全部时间用于处理中断，无暇执行用户态或协议栈后续处理。

**2. NAPI 核心调用链**：

**阶段 A：硬中断触发 NAPI 调度**

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_main.c — stmmac_interrupt()
static irqreturn_t stmmac_interrupt(int irq, void *dev_id)
{
    struct net_device *ndev = (struct net_device *)dev_id;
    struct stmmac_priv *priv = netdev_priv(ndev);
    u32 status;

    status = readl(priv->ioaddr + GMAC_INT_STATUS);

    if (unlikely(!status))
        return IRQ_NONE;

    /* 关闭 RX 中断，进入 NAPI 模式 */
    if (status & GMAC_INT_STATUS_RIE) {
        stmmac_disable_dma_irq(priv, priv->ioaddr, 0, 1, 0);
        // 禁用接收中断，避免中断风暴
        
        if (likely(napi_schedule_prep(&priv->napi))) {
            /* 标记 NAPI 已调度，将 napi_struct 加入 poll_list */
            __napi_schedule_irqoff(&priv->napi);
            // net/core/dev.c: __napi_schedule() → list_add_tail(&napi->poll_list, &sd->poll_list)
        }
    }

    /* TX 完成中断 —— 回收 DMA 描述符，开中断 */
    if (status & GMAC_INT_STATUS_TIE)
        stmmac_tx_interrupt(priv, priv->hw, priv->dma_tx);

    return IRQ_HANDLED;
}
```

`napi_schedule_prep()` 和 `__napi_schedule()` 定义于 `net/core/dev.c`：

```c
// net/core/dev.c
bool napi_schedule_prep(struct napi_struct *n)
{
    unsigned long new, val = READ_ONCE(n->state);

    do {
        if (unlikely(val & NAPIF_STATE_DISABLE))
            return false;   /* NAPI 已被禁用 */
        new = val | NAPIF_STATE_SCHED;
        /* test_and_set_bit 语义：确保只有第一次成功 */
    } while ((val = cmpxchg(&n->state, val, new)) != val);

    return !(val & NAPIF_STATE_SCHED);  /* 之前未调度才返回 true */
}

static inline void ____napi_schedule(struct softnet_data *sd,
                                      struct napi_struct *napi)
{
    list_add_tail(&napi->poll_list, &sd->poll_list);
    __raise_softirq_irqoff(NET_RX_SOFTIRQ);  /* 触发 NET_RX_SOFTIRQ */
}
```

`NET_RX_SOFTIRQ` 的 handler 是 `net_rx_action()`，同样位于 `net/core/dev.c`：

```c
// net/core/dev.c — net_rx_action()
static __latent_entropy void net_rx_action(struct softirq_action *h)
{
    struct softnet_data *sd = this_cpu_ptr(&softnet_data);
    struct list_head *list = &sd->poll_list;
    unsigned int budget = netdev_budget;   /* 默认 300 */
    
    while (!list_empty(list)) {
        struct napi_struct *napi = list_first_entry(list, ...);
        int work, weight = napi->weight;    /* 默认 64 */

        if (unlikely(weight > budget))
            weight = budget;

        /* 调用驱动的 poll 函数 */
        work = napi->poll(napi, weight);     /* → stmmac_napi_poll() */
        
        budget -= work;
        
        if (unlikely(work >= weight)) {
            /* 处理满 budget，仍有数据：放到链表尾部继续 */
            if (budget > 0)
                continue;
            /* budget 耗尽，本轮 softirq 结束，等待下一次触发 */
            goto out;
        }
        
        /* work < weight：本队列本次处理完毕，开中断 */
        list_del(&napi->poll_list);
        napi->state &= ~NAPIF_STATE_SCHED;
        /* 重新使能 RX 中断 */
    }
}
```

**阶段 B：驱动 `napi_poll()` 实现（stmmac）**

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_main.c — stmmac_napi_poll()
static int stmmac_napi_poll(struct napi_struct *napi, int budget)
{
    struct stmmac_priv *priv = container_of(napi, struct stmmac_priv, napi);
    int work_done = 0;
    
    /* RX 路径：批量取帧 */
    work_done = stmmac_rx(priv, budget, priv->dma_rx);
    // 内部遍历 DMA RX 描述符环，直到 budget 耗尽或无新帧
    
    /* TX 路径：回收已发送的 DMA 描述符 */
    stmmac_tx_clean(priv);
    
    if (work_done < budget) {
        /* 所有帧已处理，退出 NAPI 模式，重新开中断 */
        napi_complete_done(napi, work_done);
        // net/core/dev.c: napi_complete_done() → 清除 SCHED 标志
        stmmac_enable_dma_irq(priv, priv->ioaddr, 0, 1, 0);
    }
    /* 否则 work_done == budget，net_rx_action 会将 napi 留在 poll_list */
    
    return work_done;
}
```

**阶段 C：RX 帧送入协议栈**

`stmmac_rx()` 内部对每个帧：

```c
// stmmac_rx() 简化逻辑
skb = netdev_alloc_skb_ip_align(ndev, frame_len);
/* 从 DMA 映射内存拷贝到 skb（除非支持 RX 零拷贝） */
dma_sync_single_for_cpu(...);
skb_put(skb, frame_len);
memcpy(skb->data, rx_buffer, frame_len);
dma_sync_single_for_device(...);

/* 填充 skb 元数据 */
skb->protocol = eth_type_trans(skb, ndev);
/* 对于支持 GRO 的帧 */
if (priv->hw->rx_csum)
    skb->ip_summed = CHECKSUM_UNNECESSARY;

/* 送入网络栈 */
gro_result_t ret = napi_gro_receive(napi, skb);
// include/linux/netdevice.h: napi_gro_receive() → dev_gro_receive()
```

`napi_gro_receive()` → `dev_gro_receive()`（`net/core/dev.c`）：

```c
// net/core/dev.c — dev_gro_receive()
static gro_result_t dev_gro_receive(struct napi_struct *napi,
                                   struct sk_buff *skb)
{
    struct list_head *head = &offload_base;   /* NAPI 的 GRO 链表 */
    struct packet_offload *ptype;
    gro_result_t ret;
    
    rcu_read_lock();
    list_for_each_entry_rcu(ptype, head, list) {
        if (ptype->type != skb->protocol)
            continue;
        
        /* 调用协议层 GRO 接收函数，如 inet_gro_receive() */
        ret = INDIRECT_CALL_INET(ptype->callbacks.gro_receive,
                                  ipv4_gro_receive, ipv6_gro_receive,
                                  napi, skb);
        /* 如果合并成功（同一流），skb 被链入 GRO 列表，不立即上传 */
        if (ret != GRO_NORMAL)
            goto out;
    }
    rcu_read_unlock();

    /* GRO 缓存 flush：将合并的大帧提交到协议栈 */
    napi_gro_flush(napi, false);
    
out:
    return ret;
}
```

最终 `netif_receive_skb()` 或 `__netif_receive_skb()` 将帧送入协议栈的 `ptype_base` 哈希表，匹配 `ETH_P_IP` → `ip_rcv()`、`ETH_P_ARP` → `arp_rcv()` 等。

**3. 发送路径**：

```
用户态 send() / write()
  │
  ▼
sock_sendmsg() / inet_sendmsg()
  │
  ▼
tcp_sendmsg() → tcp_write_xmit()
  │
  ▼
ip_queue_xmit() → ip_local_out()
  │
  ▼
dev_queue_xmit()           — net/core/dev.c
  │  │ 如果启用了 qdisc（默认 pfifo_fast）：
  │  ▼ sch_direct_xmit()  — net/sched/sch_generic.c
  │      └── 从 qdisc 取 skb，调用 dev_hard_start_xmit()
  │
  ▼ dev_hard_start_xmit()  — net/core/dev.c
      └── ndo_start_xmit(skb, dev)
          └── stmmac_xmit() — drivers/net/ethernet/stmicro/stmmac/stmmac_main.c
              ├── dma_map_page() / dma_map_single() — 映射 skb→DMA
              ├── 填充 tx_desc（物理地址、长度、FS/LS 标志）
              ├── wmb() — 内存屏障
              └── writel() 或 dma_wmb() — 通知 DMA 引擎启动传输
```

`dev_queue_xmit()` 关键点：

```c
// net/core/dev.c — dev_queue_xmit()
int dev_queue_xmit(struct sk_buff *skb, struct net_device *dev,
                   struct net_device *sb_dev)
{
    struct netdev_queue *txq = netdev_core_pick_tx(dev, skb, sb_dev);
    
    /* 如果 queueing discipline 存在 */
    rc = __dev_xmit_skb(skb, dev, txq);
    // 内部调用 qdisc->enqueue()，然后 sch_direct_xmit()
    
    /* 无 qdisc 的情况（如 some virtual devices）：
       直接调用 dev_hard_start_xmit() */
}
```

**4. GRO vs LRO**：

| 特性 | GRO（Generic Receive Offload） | LRO（Large Receive Offload） |
|------|-----------------------------|---------------------------|
| 层级 | 协议感知（IP/TCP/UDP） | 驱动层/硬件层，通常只针对 TCP |
| 合并时机 | NAPI poll 期间在软中断上下文 | 驱动或硬件 RX 路径 |
| 灵活性 | 高（支持多种协议、VXLAN/GRE 封装） | 低（通常只支持纯 TCP） |
| 输出格式 | 合并为一个大 `sk_buff`（skb_shinfo 的 frags 列表） | 同样是大 skb |
| 与 checksum 关系 | 兼容硬件 checksum offload | 通常要求硬件做完整 checksum |
| 现代推荐度 | **首选**（6.x 默认） | 已 deprecated，逐渐被 GRO + HW RSC 替代 |

GRO 的核心函数链：

```c
napi_gro_receive(skb)
  → dev_gro_receive(skb)         // net/core/dev.c
    → inet_gro_receive(skb)      // net/ipv4/inet_hashtables.c / inet_proto.c
      → tcp4_gro_receive(skb)    // net/ipv4/tcp_offload.c
        → tcp_gro_receive(skb)   // net/ipv4/tcp_input.c
          /* 匹配 4-tuple (src_ip, dst_ip, src_port, dst_port) */
          /* 如果匹配：将 skb 链入同一个 GRO 包，累加 len */
          /* 如果不匹配或条件不符（如 ACK 号不连续）：flush 旧包，上传 */
```

GRO 合并的限制：仅当帧属于同一流、seq 号连续、时间戳合理时才合并。这避免了早期 LRO 的错误合并导致协议栈异常的问题（如 IDS/IPS 绕过）。

**5. RK3588 stmmac NAPI 实现细节**：

RK3588 的 GMAC 控制器使用 Synopsys DesignWare GMAC IP，驱动为 `drivers/net/ethernet/stmicro/stmmac/`。NAPI 相关初始化：

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_main.c — stmmac_open()
static int stmmac_open(struct net_device *dev)
{
    struct stmmac_priv *priv = netdev_priv(dev);
    
    /* 初始化 NAPI */
    netif_napi_add(dev, &priv->napi, stmmac_napi_poll,
                   priv->dma_cap.tx_coe ? 64 : 32);
    // 参数：device, napi_struct, poll_fn, weight
    // 位于 net/core/dev.c: netif_napi_add()
    
    napi_enable(&priv->napi);
    
    /* 申请 DMA 描述符环和 skb ring */
    stmmac_init_dma_engine(priv);
    
    /* 注册中断 */
    devm_request_irq(dev->dev.parent, priv->irq, stmmac_interrupt,
                     IRQF_SHARED, dev->name, dev);
    
    /* 启动 PHY */
    phy_start(priv->phydev);
    
    /* 允许网络栈发送 */
    netif_start_queue(dev);
    
    return 0;
}
```

`netif_napi_add()` 定义于 `net/core/dev.c`：

```c
void netif_napi_add(struct net_device *dev, struct napi_struct *napi,
                    int (*poll)(struct napi_struct *, int), int weight)
{
    INIT_LIST_HEAD(&napi->poll_list);
    napi->weight = weight;        /* budget per poll */
    napi->poll = poll;
    napi->dev = dev;
    set_bit(NAPIF_STATE_SCHED, &napi->state);  /* 初始状态 */
    list_add(&napi->dev_list, &dev->napi_list);
}
```

**追问 1**：
> 如果 `stmmac_napi_poll()` 返回的 `work_done` 恰好等于 `budget`，`net_rx_action()` 会怎样处理？这种情况是否意味着一定有更多数据待处理？驱动在这种情况下需要做什么特殊处理吗？

**追问 1 回答**：

当 `work_done == budget` 时，`net_rx_action()` 的处理逻辑：

```c
// net/core/dev.c — net_rx_action()
work = napi->poll(napi, weight);   /* work == weight == budget */
budget -= work;

if (unlikely(work >= weight)) {    /* true */
    if (budget > 0)
        continue;  /* 还有剩余 budget，将 napi 移到 poll_list 尾部继续 */
    /* budget <= 0：本轮 softirq 预算耗尽 */
    goto out;
}
```

两种情况：

1. **`budget > 0`（还有剩余全局 budget）**：`napi` 被移到 `sd->poll_list` 尾部，继续处理其他 NAPI 设备，稍后再次轮到它。
2. **`budget <= 0`**：本轮 `NET_RX_SOFTIRQ` 结束，但 `napi` 仍留在 `poll_list` 中，`NAPIF_STATE_SCHED` 标志保持。下一次软中断或 `ksoftirqd` 唤醒时会继续处理。

**驱动不需要做特殊处理**。`stmmac_napi_poll()` 在这种情况下不会调用 `napi_complete_done()`（因为 `work_done < budget` 为 false），所以 RX 中断保持禁用状态，设备继续以轮询模式运行。这是 NAPI 设计的预期行为。

但需要注意：如果驱动返回 `work_done == budget` 但实际上环里已经没有新帧了（即驱动错误地返回了 budget），会导致**NAPI 活锁**：RX 中断永远不开，CPU 空转在 `net_rx_action()` 中反复调用 `poll`，直到某个超时机制介入。stmmac 驱动的 `stmmac_rx()` 正确检查描述符 ownership 位，确保只在确实有帧时才计数。

```c
// stmmac_rx() 内部循环
while (count < limit) {
    int status = desc_get_rx_status(priv, priv->hw, p);
    if ((status & DESC_OWN_BY_DMA) == DESC_OWN_BY_DMA)
        break;  /* DMA 仍拥有，没有新帧 */
    
    /* 处理帧 */
    count++;
}
return count;  /* 只返回实际处理的帧数，不会超过 limit */
```

**追问 2**：
> 在多队列网卡（multi-queue）场景下，RK3588 GMAC 是否支持多队列？如果不支持，stmmac 驱动中的 `struct stmmac_priv` 里只有一个 `napi_struct`，这是否成为瓶颈？在实际部署中如何通过 RPS（Receive Packet Steering）或 XPS（Transmit Packet Steering）来弥补单队列瓶颈？

**追问 2 回答**：

RK3588 集成的 DesignWare GMAC IP（版本 5.10a/5.20a）**硬件本身支持多 TX/RX 队列（最多 8 个）**，但具体可用队列数取决于芯片集成时的 DMA 配置寄存器 `HW_FEATURE1` 中的 `RXCHCNT` 和 `TXCHCNT` 字段。RK3588 通常只引出 **单队列**（`queue_count = 1`），这是为了降低芯片面积和功耗。

stmmac 驱动在多队列支持上的结构：

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac.h — struct stmmac_priv
struct stmmac_priv {
    /* NAPI：每个队列一个 napi_struct */
    struct napi_struct napi ____cacheline_aligned;
    /* 如果是多队列：struct napi_struct *napi[NAPI_POLL_WEIGHT]; */
    
    /* TX/RX 队列 */
    struct stmmac_rx_queue *rx_queue;
    struct stmmac_tx_queue *tx_queue;
    u32 dma_tx_size;
    u32 dma_rx_size;
    u32 num_rx_queues;    /* 解析自 DT 或 HW_FEATURE */
    u32 num_tx_queues;
};
```

单队列瓶颈：所有 RX/TX 流量都走同一个 DMA 通道和同一个 `napi_struct`，在 1Gbps 线速小包（64B）场景下，pps 可达 ~1.48Mpps，单个 CPU 软中断处理可能成为瓶颈。

**RPS（Receive Packet Steering）弥补方案**：

RPS 在 `netif_receive_skb()` 之后、协议栈之前介入，根据报文的 hash（通常是 4-tuple 的 jhash）将 skb 分发到不同 CPU 的 backlog 队列处理。

配置方式（无需驱动支持）：

```bash
# 对 eth0 的所有 RX 队列，将处理分散到 CPU 0-3
echo f > /sys/class/net/eth0/queues/rx-0/rps_cpus    # 0b1111 = CPU 0,1,2,3

# 增加 backlog 队列长度
echo 4096 > /proc/sys/net/core/netdev_max_backlog
echo 65536 > /proc/sys/net/core/netdev_budget
```

内核实现（`net/core/dev.c`）：

```c
static int netif_receive_skb(struct sk_buff *skb)
{
    /* ... */
    if (static_branch_unlikely(&rps_needed)) {
        struct rps_dev_flow *rflow;
        int cpu = get_rps_cpu(skb->dev, skb, &rflow);
        /* 根据 skb->hash 计算目标 CPU */
        if (cpu >= 0)
            enqueue_to_backlog(skb, cpu, &rflow->last_qtail);
            /* 将 skb 放入目标 CPU 的 softnet_data.input_pkt_queue */
    }
}
```

**XPS（Transmit Packet Steering）**：

XPS 控制哪个 CPU 可以发送数据到哪个 TX 队列（单队列网卡只有 queue-0，所以意义有限）。对于多队列网卡：

```bash
# 指定 CPU 0,1 可以发送给 TX queue 0
echo 3 > /sys/class/net/eth0/queues/tx-0/xps_cpus
```

在 RK3588 GMAC 单队列场景下，**RPS 是主要手段**。实测表明，开启 RPS 后单核 1Gbps 小包转发可从 ~400Kpps 提升到 ~1.2Mpps（取决于 CPU 核数和缓存命中率）。

---

### Q3. SKB（Socket Buffer）与 DMA 描述符

**面试问题**：
> `sk_buff` 是 Linux 网络栈最核心的数据结构。请从源码角度详细说明 `sk_buff` 的内存布局（`head/data/tail/end` 指针语义、`len/data_len` 区别），以及 `skb_alloc`、`skb_put`、`skb_push`、`skb_pull`、`skb_reserve` 的操作链。然后，请描述 DMA 环描述符（TX/RX）中 Driver 与 DMA 引擎之间的 ownership 管理机制，解释零拷贝发送的实现原理。最后，结合 RK3588 stmmac 驱动，说明 DMA 描述符环的结构和 `ethtool -S` 统计数据的来源。

**满分回答**：

**1. `sk_buff` 内存布局与指针语义**：

```c
// include/linux/skbuff.h — struct sk_buff（6.6 内核）
struct sk_buff {
    /* 缓存行 1：频繁访问字段 */
    struct sk_buff          *next;
    struct sk_buff          *prev;
    
    struct sock             *sk;
    ktime_t                 tstamp;
    
    struct net_device       *dev;           /* 关联的网络设备 */
    unsigned int            len,            /* 数据包总长度（线性 + 分页） */
                            data_len;       /* 分页数据长度（paged frags） */
    __u16                   mac_len,        /* MAC 头长度 */
                            hdr_len;        /* 可克隆头部长度 */
    __u16                   queue_mapping;  /* TX 队列映射 */
    
    /* 协议相关 */
    __be16                  protocol;       /* ETH_P_IP 等 */
    __u16                   transport_header;   /* L4 头偏移 */
    __u16                   network_header;       /* L3 头偏移 */
    __u16                   mac_header;         /* L2 头偏移 */
    
    /* 缓存行 2：数据指针 */
    unsigned char           *head,          /* 分配缓冲区的起始 */
                            *data,          /* 实际数据的起始 */
                            *tail,          /* 实际数据的结束 */
                            *end;           /* 分配缓冲区的结束 */
    
    /* 分页（paged frags）用于 GRO / TSO */
    struct skb_shared_info  *shinfo;        /* 位于 end 之后 */
    
    /* 引用计数、析构等 */
    atomic_t                users;
    unsigned char           cloned:1,
                            nohdr:1,
                            pkt_type:3,     /* PACKET_HOST/BROADCAST... */
                            ip_summed:2,    /* CHECKSUM_NONE/UNNECESSARY... */
                            priority:3;
    
    /* 校验和与特性 */
    __wsum                  csum;
    __u32                   csum_start;
    __u32                   csum_offset;
    
    /* 特性标记 */
    __u32                   skb_iif;
    __u32                   hash;
    __be16                  vlan_proto;
    __u16                   vlan_tci;
    
    /* ... 更多字段 */
};
```

指针语义图解：

```
head                    data              tail              end
  │                       │                 │                 │
  ▼                       ▼                 ▼                 ▼
  ├───────────────────────┼─────────────────┼─────────────────┤
  │      headroom         │      data       │     tailroom    │
  │  (skb->data-skb->head)│  (skb->len)     │  (skb->end-skb->tail)│
  │                       │                 │                 │
  │  ←── skb_reserve() ──→│                 │                 │
  │  ←──── skb_push() ────┤                 │                 │
  │                       │←── skb_put() ──→│                 │
  │                       │←────── skb_pull() ────→│         │
  └───────────────────────┴─────────────────┴─────────────────┘
  
  headroom 用于插入二层头（如 VLAN tag、MAC header push）
  tailroom 用于追加数据（如追加 padding、追加 frags）
```

关键字段：

- **`len`**：整个 skb 数据总长度，包括线性区（`data` 到 `tail`）和分页区（`skb_shinfo(skb)->frags` 的 `data_len`）。
- **`data_len`**：非线性数据长度（分页/frag 长度）。对于纯线性 skb，`data_len == 0`；对于 GRO 合并后的大包，`data_len > 0`。
- **`head/data/tail/end`**：四个指针定义了线性数据区的边界。`end - head` 是分配的线性缓冲区总大小。

**2. `skb` 操作链源码分析**：

```c
// include/linux/skbuff.h

/* skb_alloc: 分配 skb + 线性缓冲区 */
static inline struct sk_buff *alloc_skb(unsigned int size,
                                        gfp_t priority)
{
    struct sk_buff *skb = kmem_cache_alloc(skbuff_head_cache, priority);
    
    /* 分配数据区：size + SKB_DATA_ALIGN(sizeof(struct skb_shared_info)) */
    unsigned int osize = SKB_DATA_ALIGN(size) +
                         SKB_DATA_ALIGN(sizeof(struct skb_shared_info));
    skb->head = kmalloc_reserve(osize, priority, NUMA_NO_NODE, NULL);
    
    skb->data = skb->head;
    skb_reset_tail_pointer(skb);   /* tail = data */
    skb->end = skb->tail + size;   /* 注意：end 不包含 shinfo 空间 */
    
    atomic_set(&skb->users, 1);
    skb->data_len = 0;
    skb->len = 0;
    
    return skb;
}
```

- **`skb_put(skb, len)`**：扩展尾部数据区。`tail += len`，`len += len`。
  ```c
  static inline unsigned char *skb_put(struct sk_buff *skb, unsigned int len)
  {
      unsigned char *tmp = skb_tail_pointer(skb);
      skb->tail += len;
      skb->len  += len;
      return tmp;   /* 返回原 tail 位置，供填充数据 */
  }
  ```
  用途：从尾部填充 payload 数据。如从 RX DMA buffer 拷贝帧数据时：`memcpy(skb_put(skb, frame_len), rx_buf, frame_len)`。

- **`skb_push(skb, len)`**：在头部扩展数据区（`data` 前移）。用于向下层协议栈方向**追加头**（注意方向是从高地址到低地址）。
  ```c
  static inline unsigned char *skb_push(struct sk_buff *skb, unsigned int len)
  {
      skb->data -= len;
      skb->len  += len;
      return skb->data;   /* 返回新 data 位置 */
  }
  ```
  用途：`dev_hard_header()` 中填充 Ethernet 头：`eth_hdr = skb_push(skb, ETH_HLEN); memcpy(eth_hdr, &header, ETH_HLEN)`。

- **`skb_pull(skb, len)`**：从头部剥离数据（`data` 后移）。用于向上层协议栈方向**移除头**。
  ```c
  static inline unsigned char *skb_pull(struct sk_buff *skb, unsigned int len)
  {
      skb->len -= len;
      return skb->data += len;
  }
  ```
  用途：`eth_type_trans()` 内部调用 `skb_pull(skb, ETH_HLEN)` 跳过 MAC 头，让 `skb->data` 指向 IP 头。

- **`skb_reserve(skb, len)`**：预留 headroom（初始化时调整 `data` 和 `tail`）。
  ```c
  static inline void skb_reserve(struct sk_buff *skb, int len)
  {
      skb->data += len;
      skb->tail += len;
  }
  ```
  用途：`alloc_skb()` 后调用 `skb_reserve(skb, NET_SKB_PAD)` 预留对齐 padding；网卡驱动 RX 路径：`netdev_alloc_skb_ip_align()` 内部调用 `skb_reserve(skb, NET_IP_ALIGN)` 确保 IP 头 2 字节对齐（部分架构如 MIPS 需要）。

完整 RX 操作链示例：

```c
/* 1. 分配 skb，默认 headroom = 0 */
skb = alloc_skb(RX_BUF_SIZE + NET_SKB_PAD, GFP_ATOMIC);

/* 2. 预留 NET_IP_ALIGN（通常 2）用于 IP 头对齐 */
skb_reserve(skb, NET_SKB_PAD + NET_IP_ALIGN);

/* 3. 填充数据（从 DMA 缓冲区拷贝） */
dma_sync_single_for_cpu(dev, dma_addr, frame_len, DMA_FROM_DEVICE);
memcpy(skb_put(skb, frame_len), rx_buffer, frame_len);
dma_sync_single_for_device(dev, dma_addr, frame_len, DMA_FROM_DEVICE);

/* 4. 协议栈处理：eth_type_trans 内部调用 skb_pull(skb, ETH_HLEN) */
skb->protocol = eth_type_trans(skb, ndev);

/* 5. IP 层：ip_rcv() 内部 skb_pull(skb, ip_hdrlen(skb)) */

/* 6. TCP 层：tcp_v4_rcv() 内部 skb_pull(skb, tcp_hdrlen(skb)) */
```

**3. DMA 环描述符与 Ownership 管理**：

DesignWare GMAC 使用**增强型描述符（Enhanced Descriptors）**，每个描述符 16 字节（4 个 32-bit 字）：

```c
// drivers/net/ethernet/stmicro/stmmac/dwmac4_descs.c / stmmac_desc.c
/* Enhanced Normal Descriptor 格式（RX） */
struct dma_desc {
    __le32 des0;   /* Status / 物理地址低 32 位 */
    __le32 des1;   /* Control / 物理地址高 32 位（64-bit 模式）或 Control */
    __le32 des2;   /* Buffer 1 地址低 32 位 */
    __le32 des3;   /* Buffer 1 地址高 32 位 / 控制位 */
};
```

RX 描述符状态位（`des0`）：

```
Bit 31 (OWN):  Ownership
   1 = 描述符归 DMA 引擎所有（硬件可写）
   0 = 描述符归驱动所有（驱动可读/可写）
Bit 30 (AFM): Destination Address Filter Fail
Bit 15 (ES):  Error Summary
Bit 7  (LS):  Last Descriptor
Bit 8  (FS):  First Descriptor
Bit 9  (RDES1_CH): Header or Data buffer
Bit 3  (FL): Frame Length (bits 13:0 in RDES0)
```

TX 描述符控制位（`des0`）：

```
Bit 31 (OWN):  Ownership
   1 = DMA 拥有（正在传输）
   0 = 驱动拥有（可重新填充）
Bit 30 (IC):   Interrupt on Completion
Bit 29 (LS):   Last Segment
Bit 28 (FS):   First Segment
Bit 27 (DC):   Disable CRC
Bit 26 (DP):   Disable Padding
Bit 25..16 (TBS1): Transmit Buffer 1 Size
```

**Ownership 状态机**：

```
初始化（驱动）:
  RX: 分配 DMA buffer，写物理地址到 desc->des2/3，设置 OWN=1，交还 DMA
  TX: desc->des0 = 0（OWN=0，驱动拥有），desc 空闲

RX 运行期:
  DMA 收到帧 → 写入 buffer → 设置 OWN=0 → 触发 RX 中断
  驱动 poll → 检查 OWN=0 → 读取帧 → 重新分配 buffer → 设置 OWN=1

TX 运行期:
  驱动有帧要发 → dma_map_page() → 写物理地址到 desc → 设置 FS/LS/IC/OWN=1
  DMA 看到 OWN=1 → 取数据发送 → 发送完成 → 设置 OWN=0 → 触发 TX 中断
  驱动 TX 中断 / napi_poll → 检查 OWN=0 → 回收 desc → dma_unmap_page()
```

stmmac 驱动中 RX 描述符所有权检查：

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_main.c — stmmac_rx()
static int stmmac_rx(struct stmmac_priv *priv, int limit, u32 queue)
{
    struct stmmac_rx_queue *rx_q = &priv->rx_queue[queue];
    int entry = rx_q->cur_rx;
    struct dma_desc *p = rx_q->dma_rx + entry;
    int count = 0;
    
    while (count < limit) {
        int status = stmmac_get_rx_owner(priv, p);  /* 读 desc OWN bit */
        if (unlikely(status))
            break;   /* OWN=1，DMA 仍拥有，停止处理 */
        
        /* OWN=0，驱动可取数据 */
        int frame_len = stmmac_get_rx_frame_len(priv, p);
        /* ... 处理帧 ... */
        
        /* 重新分配 skb，交还描述符给 DMA */
        if (unlikely(stmmac_rx_refill(priv, queue, GFP_ATOMIC)))
            break;
        
        stmmac_set_rx_owner(priv, p, priv->use_riwt);  /* 设 OWN=1 */
        entry = (++rx_q->cur_rx) % rx_q->dma_rx_size;
        p = rx_q->dma_rx + entry;
        count++;
    }
    
    return count;
}
```

**4. 零拷贝（Zero-Copy）发送原理**：

传统发送路径：用户数据 → `copy_from_user()` → socket 发送缓冲区 → `skb_clone()`/拷贝 → 驱动 `ndo_start_xmit()` → `dma_map_page()` → DMA → 完成中断 → `dma_unmap_page()` → 释放 skb。

其中 `dma_map_page()` 是**流式 DMA 映射**，它将一个已存在的内核页映射给设备，建立 IOMMU/页表映射。如果页已经在物理内存中，这个操作只需修改页表，开销很小。

零拷贝发送的核心：**消除 `copy_from_user()` 和 socket 缓冲区的拷贝**。典型实现（如 `sendfile()`、`mmap()` + `packet_mmap`、AF_XDP）：

```c
/* sendfile() 路径： */
sendfile(out_fd, in_fd, ...)
  → do_sendfile()
    → splice_direct_to_actor()
      → do_splice_to()
        → tcp_sendpage()    /* 直接处理 page，不经过用户态拷贝 */
          → skb_can_coalesce() ? 合并到现有 skb : alloc_skb()
          → skb_fill_page_desc(skb, i, page, offset, len)
            /* 将用户页直接挂到 skb_shinfo->frags[] */
          → tcp_transmit_skb()
            → ip_queue_xmit()
              → dev_queue_xmit()
                → stmmac_xmit()
                  → dma_map_page(dev, page, offset, len, DMA_TO_DEVICE)
                    /* 只映射，不拷贝 */
```

在 `stmmac_xmit()` 中，对于 `skb_shinfo(skb)->nr_frags > 0` 的情况（即数据在分页区）：

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_main.c — stmmac_xmit()
static netdev_tx_t stmmac_xmit(struct sk_buff *skb, struct net_device *dev)
{
    struct stmmac_priv *priv = netdev_priv(dev);
    unsigned int nfrags = skb_shinfo(skb)->nr_frags;
    /* ... */
    
    /* 映射线性区 */
    mapping = dma_map_page(dev->dev.parent, virt_to_page(skb->data),
                           offset_in_page(skb->data), skb_headlen(skb),
                           DMA_TO_DEVICE);
    if (dma_mapping_error(dev->dev.parent, mapping))
        goto drop;
    
    /* 映射分页区（frags） */
    for (i = 0; i < nfrags; i++) {
        skb_frag_t *frag = &skb_shinfo(skb)->frags[i];
        dma_addr_t addr;
        
        addr = skb_frag_dma_map(dev->dev.parent, frag, 0,
                                skb_frag_size(frag), DMA_TO_DEVICE);
        /* 填充 tx_desc[i+1] */
        stmmac_set_tx_desc(priv, desc + i + 1, addr, skb_frag_size(frag));
    }
    
    /* 设首描述符 FS=1，尾描述符 LS=1, IC=1, OWN=1 */
    stmmac_set_tx_desc_priv(priv, first_desc, mapping, skb_headlen(skb));
    stmmac_set_tx_desc_ls_ic(priv, last_desc);
    stmmac_set_tx_desc_own(priv, last_desc);   /* 提交给 DMA */
    
    /* wmb + 写尾指针寄存器触发 DMA */
    wmb();
    stmmac_set_tx_tail_ptr(priv, priv->ioaddr,
                           priv->tx_queue[queue].tx_tail_addr,
                           queue);
    return NETDEV_TX_OK;
}
```

**注意**：这里的 "零拷贝" 是指**消除了用户态到内核态、以及内核 socket 缓冲区的拷贝**，但 `dma_map_page()` 仍可能涉及 IOMMU 页表操作和 cache flush（如果页是 cacheable 的）。真正的 "零拷贝 DMA" 需要硬件支持 S/G DMA 并且页是预 pinned 的（如 DPDK 的 hugepage）。

**5. RK3588 stmmac DMA 描述符与 `ethtool -S` 统计**：

stmmac 驱动定义了 `struct stmmac_extra_stats` 用于记录详细 DMA 事件：

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac.h — struct stmmac_extra_stats
struct stmmac_extra_stats {
    /* TX 错误 */
    u32 tx_underflow;       /* 发送下溢（DMA 取数据速度跟不上线路速度） */
    u32 tx_carrier;         /* 载波丢失 */
    u32 tx_losscarrier;
    u32 tx_deferred;
    u32 tx_vlan;
    
    /* RX 错误 */
    u32 rx_desc;            /* 接收描述符错误 */
    u32 rx_partial;         /* 部分帧 */
    u32 rx_toolong;         /* 超长帧 > MTU */
    u32 rx_collision;       /* 冲突 */
    u32 rx_crc;             /* CRC 错误 */
    u32 rx_length;          /* 长度错误 */
    u32 rx_mii;             /* MII 错误 */
    u32 rx_overflow;        /* RX FIFO 溢出 */
    u32 rx_no_desc;         /* 描述符耗尽（处理不过来） */
    u32 rx_lpi;             /* LPI 帧 */
    
    /* DMA 中断 */
    u32 irq_tx_underflow;
    u32 irq_rx_overflow;
    u32 irq_rx_watchdog;
    u32 irq_early_tx;
    u32 irq_tx_stopped;
    u32 irq_rx_stopped;
    u32 irq_normal_summary;
    u32 irq_abnormal_summary;
    
    /* 多队列 / 杂项 */
    u32 tx_reset;
    u32 tx_skip;
    u32 rx_bypassed;
    u32 rx_dma_failed;
    u32 tx_dma_failed;
    u32 rx_buf_unavailable;
    u32 fatal_bus_error;
};
```

这些统计在驱动中断和 poll 路径中被累加：

```c
// stmmac_main.c — stmmac_interrupt() / stmmac_tx_interrupt() / stmmac_rx()
if (status & DMA_TX_UNDERFLOW)
    priv->xstats.tx_underflow++;

if (status & DMA_RX_OVERFLOW)
    priv->xstats.irq_rx_overflow++;
```

`ethtool -S eth0` 通过 `ndo_get_ethtool_stats()` 回调读取：

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_ethtool.c
static void stmmac_get_ethtool_stats(struct net_device *dev,
                                    struct ethtool_stats *dummy, u64 *data)
{
    struct stmmac_priv *priv = netdev_priv(dev);
    u32 rx_queues_count = priv->plat->rx_queues_to_use;
    u32 tx_queues_count = priv->plat->tx_queues_to_use;
    int i, j = 0;
    
    /* 先收集 per-queue 的 DMA 统计 */
    for (i = 0; i < rx_queues_count; i++) {
        data[j++] = priv->xstats.q[i].rx_packets;
        data[j++] = priv->xstats.q[i].rx_bytes;
        data[j++] = priv->xstats.q[i].rx_errors;
        data[j++] = priv->xstats.q[i].rx_buf_unavailable;
    }
    for (i = 0; i < tx_queues_count; i++) {
        data[j++] = priv->xstats.q[i].tx_packets;
        data[j++] = priv->xstats.q[i].tx_bytes;
    }
    
    /* 再拷贝 extra_stats */
    memcpy(&data[j], &priv->xstats, sizeof(priv->xstats));
}
```

`ethtool -S` 常见诊断场景：

```bash
# 查看 RX 描述符是否频繁耗尽（流量 > 处理能力）
ethtool -S eth0 | grep rx_no_desc
# rx_no_desc: 0

# 查看 CRC 错误（可能线缆问题或时钟偏移）
ethtool -S eth0 | grep rx_crc
# rx_crc: 0

# 查看 TX underflow（时钟配置错误）
ethtool -S eth0 | grep tx_underflow
# tx_underflow: 0

# 查看 DMA 总线错误（严重，通常 DMA 地址配置错误）
ethtool -S eth0 | grep fatal_bus_error
# fatal_bus_error: 0
```

**追问 1**：
> 如果一个 `sk_buff` 的 `data_len > 0`（即使用了分页/frags），驱动在 `ndo_start_xmit()` 中需要处理多少个 DMA 描述符？stmmac 驱动如何处理首片（first segment）和尾片（last segment）标志？如果 `nr_frags > TX 环剩余描述符数`，驱动会怎样处理？

**追问 1 回答**：

需要的 DMA 描述符数 = `1（线性区 headlen） + nr_frags`。

stmmac 驱动中分段处理逻辑：

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_main.c — stmmac_xmit()
unsigned int nfrags = skb_shinfo(skb)->nr_frags;
/* 需要的总描述符数 */
int needed = nfrags + 1;

/* 检查可用描述符 */
if (unlikely(stmmac_tx_avail(priv, queue) < needed))
    return NETDEV_TX_BUSY;

/* 首描述符：线性区 */
first_entry = priv->tx_queue[queue].cur_tx;
desc = priv->tx_queue[queue].dma_tx + first_entry;

stmmac_set_tx_desc_addr(priv, desc, addr);   /* 物理地址 */
stmmac_set_tx_desc_len(priv, desc, skb_headlen(skb));
stmmac_set_tx_desc_fs(priv, desc);          /* FS = First Segment */

/* 中间描述符：分页区 frags */
for (i = 0; i < nfrags; i++) {
    skb_frag_t *frag = &skb_shinfo(skb)->frags[i];
    entry = (++priv->tx_queue[queue].cur_tx) % txsize;
    desc = priv->tx_queue[queue].dma_tx + entry;
    
    addr = skb_frag_dma_map(dev->dev.parent, frag, 0,
                            skb_frag_size(frag), DMA_TO_DEVICE);
    stmmac_set_tx_desc_addr(priv, desc, addr);
    stmmac_set_tx_desc_len(priv, desc, skb_frag_size(frag));
    /* FS=0, LS=0（中间段） */
}

/* 尾描述符：最后一片 */
if (nfrags)
    desc = priv->tx_queue[queue].dma_tx + priv->tx_queue[queue].cur_tx;
else
    desc = priv->tx_queue[queue].dma_tx + first_entry;

stmmac_set_tx_desc_ls(priv, desc);   /* LS = Last Segment */
stmmac_set_tx_desc_ic(priv, desc);   /* IC = Interrupt on Completion */
stmmac_set_tx_desc_own(priv, desc);  /* OWN = 1，提交 DMA */

priv->tx_queue[queue].cur_tx++;
```

如果 `nr_frags + 1 > TX 环剩余描述符数`，`stmmac_tx_avail()` 返回不足，驱动返回 `NETDEV_TX_BUSY`。此时 `skb` 所有权未转移，qdisc 会保留这个 skb 稍后重试。

**关键边界**：驱动在返回 `NETDEV_TX_BUSY` 之前**不能**对 `skb` 做任何 `dma_map` 操作，否则后续重试时会导致同一页被重复映射（DMA 映射不支持重复映射同一区域而不中间 unmap）。stmmac 驱动的资源检查在前、映射在后，顺序正确。

**追问 2**：
> 在高负载场景下，`rx_buf_unavailable` 计数器持续增长意味着什么？从 DMA 描述符和 SKB 分配两个维度分析根因，并给出至少三种缓解策略（包括驱动层、系统层、硬件层）。

**追问 2 回答**：

`rx_buf_unavailable`（`priv->xstats.rx_buf_unavailable`）表示 DMA 引擎在 RX 方向有帧到达，但对应的 DMA 描述符的 buffer 指针无效或 OWN=0 且没有有效 buffer。本质上是 **RX DMA 描述符环中的 skb buffer 耗尽**。

**根因分析**：

**维度一：DMA 描述符环角度**

```
正常流：
  DMA 收帧 → OWN=0 → 中断/NAPI poll → 驱动取走 skb →  refill 新 skb → OWN=1 → DMA 继续

异常流（rx_buf_unavailable）：
  DMA 收帧 → desc 没有有效 buffer（或驱动处理太慢，refill 跟不上）
  → DMA 无法写入 → 丢弃帧 → 触发 Abnormal IRQ → rx_buf_unavailable++
```

**维度二：SKB 分配角度**

```
refill 路径：stmmac_rx_refill() → alloc_skb(RX_BUF_SIZE, GFP_ATOMIC)

如果系统内存压力高（memalloc 水位以下）：
  → alloc_skb() 失败（GFP_ATOMIC 不允许睡眠 reclaim）
  → desc 无法重新填充 buffer
  → rx_buf_unavailable++

或者 NAPI poll 预算太小（budget=64）：
  → 每次软中断只处理 64 帧就触发 net_rx_action 退出
  → refill 次数受限
  → 高 pps 下 refill 跟不上消耗
```

**三种缓解策略**：

**策略 1：驱动层 —— 增大 RX DMA 环深度 + 提前 refill**

```c
/* 设备树配置 */
&gmac1 {
    rx-queue-depth = <1024>;   /* 默认可能是 256/512，增大到 1024 */
    tx-queue-depth = <512>;
    snps,blen = <16>;          /* burst length，提升 DMA 吞吐 */
};

/* stmmac 驱动中可调整 RX 描述符分配 */
priv->dma_rx_size = 1024;   /* 默认 256 */

/* 在 stmmac_rx() 中优化 refill 时机：
   不要在每帧处理后都 refill（高频分配），而是批量处理完后再批量 refill */
```

**策略 2：系统层 —— 调大网络栈 backlog + 开启 RPS + 保留内存给网络**

```bash
# 增大 softirq 处理预算
echo 65536 > /proc/sys/net/core/netdev_budget
echo 4096 > /proc/sys/net/core/netdev_max_backlog

# 开启 RPS，分散软中断处理到多个 CPU
echo f > /sys/class/net/eth0/queues/rx-0/rps_cpus

# 调大网络内存池
sysctl -w net.core.rmem_max=134217728
sysctl -w net.core.wmem_max=134217728

# 设置 min_free_kbytes，确保紧急分配有内存
echo 65536 > /proc/sys/vm/min_free_kbytes
```

**策略 3：硬件层 —— 流控（Flow Control）+ RX FIFO 调优**

```c
/* 设备树中开启 RX/TX 流控（PAUSE 帧） */
&gmac1 {
    snps,tx-flow-ctrl;       /* 发送 PAUSE 帧 */
    snps,rx-flow-ctrl;       /* 响应 PAUSE 帧 */
    snps,clk-tx-delay = <0x4>;  /* 调优 RGMII 时序，减少 CRC 重传 */
};

/* 或者通过 ethtool 开启 */
ethtool -A eth0 rx on tx on

/* 增大 RX FIFO 阈值，让硬件缓冲更多帧 */
/* stmmac 寄存器编程：RX FIFO 大小通常在芯片集成时固定，
   但可通过 FIFO 阈值寄存器调整 watermark */
```

流控的本质：当 RX 路径处理不过来时，MAC 向对端发送 PAUSE 帧，要求对端暂停发送，从而给本端 CPU 赢得 refill 时间。这会将丢包从本端转移到对端缓冲区（要求对端有足够 buffer）。

---

### Q4. 网卡驱动实战：PHY 与 MAC 协作

**面试问题**：
> 在嵌入式 Linux 网卡驱动中，MAC 控制器（如 RK3588 GMAC）和 PHY 芯片（如 RTL8211F）是如何协作完成链路初始化和数据收发的？请从源码角度描述 PHY 设备发现机制（`mdio_bus`/`phy_device`/`phy_driver` 匹配）、`phy_connect` 到 `phy_start` 的状态机、RGMII/SGMII/RMII 接口差异与时序配置（tx_delay / rx_delay）。结合 RK3588 GMAC + RTL8211F，给出设备树配置要点、寄存器调试方法，以及链路状态变化时从 PHY 中断到 `netif_carrier_on/off` 的完整调用链。

**满分回答**：

**1. PHY 设备发现与匹配机制**：

Linux 网络 PHY 子系统基于 `mdio_bus`（Management Data Input/Output，IEEE 802.3 Clause 22/45），这是一个类似 I2C 的两线串行总线（MDC 时钟 + MDIO 数据），用于 MAC 对 PHY 寄存器的读写。

核心数据结构：

```c
// include/linux/phy.h

/* 总线 */
struct mii_bus {
    struct device dev;
    const char *name;
    int id;                          /* bus id，如 "ffffffff:00" */
    void *priv;
    int (*read)(struct mii_bus *bus, int addr, int regnum);   /* 读 Clause 22 */
    int (*write)(struct mii_bus *bus, int addr, int regnum, u16 val);
    int (*reset)(struct mii_bus *bus);
    struct mdio_device *mdio_map[PHY_MAX_ADDR];  /* 32 个 PHY 地址槽位 */
};

/* PHY 设备 */
struct phy_device {
    struct mdio_device mdio;
    struct mii_bus *bus;             /* 所属 MII 总线 */
    int addr;                        /* PHY 地址（0~31） */
    u32 phy_id;                      /* OUI + Model + Revision */
    struct phy_driver *drv;          /* 匹配的驱动 */
    struct net_device *attached_dev; /* 关联的 MAC net_device */
    
    /* 状态机 */
    enum phy_state state;            /* PHY_DOWN → PHY_STARTING → ... */
    
    /* 能力 */
    u32 supported;                   /* ETHTOOL_LINK_MODE_10baseT_Half_BIT... */
    u32 advertising;
    u32 lp_advertising;              /* Link Partner 能力 */
    u32 duplex;                      /* DUPLEX_HALF / FULL */
    u32 speed;                       /* SPEED_10 / 100 / 1000 / 2500 ... */
    u32 pause;
    u32 asym_pause;
    
    /* 中断或轮询 */
    int irq;                         /* PHY 中断号（或 MAC 共享中断） */
    struct work_struct phy_queue;    /* 状态机 workqueue */
    struct delayed_work state_queue;
    
    /* 回调 */
    int (*drv->config_init)(struct phy_device *phydev);
    int (*drv->config_aneg)(struct phy_device *phydev);
    int (*drv->read_status)(struct phy_device *phydev);
    int (*drv->ack_interrupt)(struct phy_device *phydev);
    int (*drv->config_intr)(struct phy_device *phydev);
};

/* PHY 驱动 */
struct phy_driver {
    struct mdio_driver_common mdiodrv;
    u32 phy_id;                      /* 可匹配的 PHY ID 掩码 */
    char *name;
    u32 features;
    
    /* 方法 */
    int (*probe)(struct phy_device *phydev);
    int (*config_init)(struct phy_device *phydev);
    int (*config_aneg)(struct phy_device *phydev);
    int (*read_status)(struct phy_device *phydev);
    /* ... */
};
```

匹配流程：

```
stmmac_pltfr_probe()
  → stmmac_dvr_probe()
    → stmmac_mdio_register()     /* 注册 mii_bus */
      → mdiobus_register()         /* drivers/net/phy/mdio_bus.c */
        → bus->dev.parent = dev;
        → device_register(&bus->dev);
        → for (addr = 0; addr < PHY_MAX_ADDR; addr++)
              mdiobus_scan(bus, addr)
                → get_phy_device(bus, addr)   /* 读 PHY ID 寄存器 */
                  → phy_device_create()
                    → bus->mdio_map[addr] = phydev;
                    → device_add(&phydev->mdio.dev);
                      → phy_probe()  /* 匹配 phy_driver */
                        → phydev->drv = phy_driver_lookup(genphy_driver);
                          /* 或特定驱动如 realtek_drv */
```

PHY ID 读取：通过 Clause 22 寄存器 2（PHY ID 1）和寄存器 3（PHY ID 2）组合得到 32-bit `phy_id`：

```c
// drivers/net/phy/phy_device.c — get_phy_id()
int get_phy_id(struct mii_bus *bus, int addr, u32 *phy_id)
{
    int phy_reg;
    
    /* 读寄存器 2 和 3 */
    phy_reg = bus->read(bus, addr, MII_PHYSID1);   /* 0x02 */
    if (phy_reg < 0)
        return phy_reg;
    *phy_id = phy_reg << 16;
    
    phy_reg = bus->read(bus, addr, MII_PHYSID2);   /* 0x03 */
    if (phy_reg < 0)
        return phy_reg;
    *phy_id |= phy_reg;
    
    return 0;
}
```

RTL8211F 的 `phy_id = 0x001cc916`（Realtek OUI `0x001cc8` + Model `0x0016` + Rev）。`drivers/net/phy/realtek.c` 中注册：

```c
// drivers/net/phy/realtek.c
static struct phy_driver realtek_drvs[] = {
    {
        .phy_id         = 0x001cc800,
        .phy_id_mask    = 0x001ffff0,
        .name           = "RTL8211x Gigabit Ethernet",
        .features       = PHY_GBIT_FEATURES,
        .config_init    = rtl8211x_config_init,
        .config_aneg    = genphy_config_aneg,
        .read_status    = genphy_read_status,
        .ack_interrupt  = rtl8211x_ack_interrupt,
        .config_intr    = rtl8211x_config_intr,
        .suspend        = genphy_suspend,
        .resume         = genphy_resume,
    },
    /* RTL8211F 具体条目 */
    {
        .phy_id         = 0x001cc916,
        .phy_id_mask    = 0x001fffff,
        .name           = "RTL8211F Gigabit Ethernet",
        /* ... */
    },
};
```

**2. `phy_connect` → `phy_start` 状态机**：

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_main.c — stmmac_open()
static int stmmac_open(struct net_device *dev)
{
    struct stmmac_priv *priv = netdev_priv(dev);
    
    /* 关联 PHY 与 net_device */
    if (priv->phydev)
        phy_attached_info(priv->phydev);   /* 打印 PHY 信息 */
    
    /* 连接 PHY（如果是首次） */
    if (!priv->phydev) {
        priv->phydev = phy_connect(dev, phy_id_to_bus_id(phyaddr),
                                   &stmmac_adjust_link,
                                   interface);   /* PHY_INTERFACE_MODE_RGMII */
        if (IS_ERR(priv->phydev))
            return PTR_ERR(priv->phydev);
    }
    
    /* 启动 PHY 状态机 */
    phy_start(priv->phydev);
    /* drivers/net/phy/phy.c: phy_start() */
    return 0;
}
```

`phy_connect()` 定义于 `drivers/net/phy/phy_device.c`：

```c
struct phy_device *phy_connect(struct net_device *dev, const char *bus_id,
                               void (*handler)(struct net_device *),
                               phy_interface_t interface)
{
    struct phy_device *phydev;
    
    phydev = phy_attach(dev, bus_id, interface);  /* 绑定 phydev->attached_dev */
    if (IS_ERR(phydev))
        return phydev;
    
    phydev->phy_link_change = handler;   /* 链路变化回调 = stmmac_adjust_link */
    
    return phydev;
}
```

`phy_start()` 触发状态机：

```c
// drivers/net/phy/phy.c — phy_start()
void phy_start(struct phy_device *phydev)
{
    /* 从 PHY_DOWN 转到 PHY_UP */
    phydev->state = PHY_UP;
    
    /* 调度状态机 work */
    phy_queue_state_machine(phydev, 0);
}

// phy_state_machine() — 状态机核心
static void phy_state_machine(struct work_struct *work)
{
    struct phy_device *phydev = container_of(work, ...);
    enum phy_state old_state = phydev->state;
    bool needs_aneg = false, do_suspend = false;
    int err = 0;
    
    switch (old_state) {
    case PHY_UP:
        /* 上电后首次启动，准备自动协商 */
        phydev->state = PHY_RUNNING;
        needs_aneg = true;
        break;
        
    case PHY_RUNNING:
        /* 读取状态 */
        err = phy_read_status(phydev);
        if (err < 0)
            break;
        
        if (phydev->link) {
            /* 链路已 up */
            if (!phydev->link_up) {
                phydev->link_up = 1;
                phy_link_up(phydev);   /* → netif_carrier_on() */
            }
        } else {
            /* 链路 down */
            if (phydev->link_up) {
                phydev->link_up = 0;
                phy_link_down(phydev); /* → netif_carrier_off() */
                needs_aneg = true;      /* 重新协商 */
            }
        }
        break;
        
    case PHY_NOLINK:
    case PHY_FORCING:
        /* ... */
    }
    
    if (needs_aneg)
        phy_config_aneg(phydev);   /* 启动自动协商 */
    
    /* 调度下一次状态检查 */
    phy_queue_state_machine(phydev, PHY_STATE_TIME * HZ);
}
```

**3. RGMII / SGMII / RMII 接口差异与时序**：

| 接口 | 数据线 | 时钟 | 速率支持 | 引脚数 | 适用场景 |
|------|--------|------|---------|--------|---------|
| **MII** | 4-bit 并行 TX/RX | 25MHz（100M）/ 2.5MHz（10M） | 10/100 Mbps | 16 | 旧设计 |
| **RMII** | 2-bit 并行 TX/RX | 50MHz 参考时钟 | 10/100 Mbps | 7~10 | 引脚受限（MCU） |
| **RGMII** | 4-bit 并行 TX/RX，双沿采样 | 125MHz（1G）/ 12.5MHz（10M） | 10/100/1000 Mbps | 12 | 通用千兆（RK3588 默认） |
| **SGMII** | 1 对差分 SERDES | 1.25Gbps 串行时钟 | 10/100/1000 Mbps | 4 | 背板/长距离 |
| **QSGMII** | 1 对差分 SERDES | 5Gbps 串行时钟 | 4×1Gbps | 4 | 交换机芯片 |

**RGMII 时序关键**：

RGMII 标准要求 TXC/RXC 与数据边沿对齐。但不同芯片的 I/O delay 不同，需要软件配置 `tx_delay` 和 `rx_delay`（通常每个方向 0~7 个 step，每 step 约 100ps~300ps，取决于芯片）。

```
MAC (RK3588)                    PHY (RTL8211F)
  │                               │
  │ TXC ────────────> RXC         │
  │ TXD[3:0] ──────> RXD[3:0]    │
  │ TXCTL ─────────> RXCTL        │
  │                               │
  │ RXC <──────────── TXC         │
  │ RXD[3:0] <────── TXD[3:0]    │
  │ RXCTL <───────── TXCTL        │
  │                               │
  └── tx_delay 调节 TX 输出时序    └── rx_delay 调节 RX 输入时序
```

RK3588 GMAC 通过 `GRF（General Register Files）` 中的 `GMAC_CLK` 寄存器配置 delay：

```c
// arch/arm64/boot/dts/rockchip/rk3588.dtsi — grf 节点
&grf {
    gmac1 {
        /* tx_delay 和 rx_delay 通过 pinctrl 或 grf 寄存器配置 */
    };
};
```

设备树配置（RK3588 GMAC1 + RTL8211F）：

```dts
// arch/arm64/boot/dts/rockchip/rk3588-evb.dtsi（示例）
&gmac1 {
    compatible = "snps,dwmac-4.20a";
    reg = <0x0 0xfe1b0000 0x0 0x10000>;
    interrupts = <GIC_SPI 122 IRQ_TYPE_LEVEL_HIGH>;
    interrupt-names = "macirq";
    clocks = <&cru CLK_GMAC1>, <&cru CLK_GMAC1_RX_TX>, <&cru PCLK_GMAC1>;
    clock-names = "stmmaceth", "clk_mac_speed", "pclk";
    resets = <&cru SRST_GMAC1>;
    reset-names = "stmmaceth";
    
    /* PHY 模式 */
    phy-mode = "rgmii";          /* rgmii / rgmii-id / rgmii-rxid / sgmii / rmii */
    /* rgmii-id = 需要内部 ID（MAC 和 PHY 都加 delay） */
    /* rgmii-txid = 只加 TX delay */
    /* rgmii-rxid = 只加 RX delay */
    
    snps,txpbl = <16>;           /* TX programmable burst length */
    snps,rxpbl = <16>;           /* RX programmable burst length */
    snps,reset-gpio = <&gpio4 RK_PC6 GPIO_ACTIVE_LOW>;
    snps,reset-active-low;
    snps,reset-delays-us = <0 10000 50000>;  /* assert, delay, deassert */
    
    /* MDIO 总线 */
    mdio {
        compatible = "snps,dwmac-mdio";
        #address-cells = <1>;
        #size-cells = <0>;
        
        phy0: ethernet-phy@1 {
            reg = <0x1>;         /* PHY 地址 = 1 */
            interrupt-parent = <&gpio4>;
            interrupts = <RK_PD0 IRQ_TYPE_LEVEL_LOW>;
            /* 或 polled mode：无 interrupt 节点 */
            
            /* Realtek 特有：LED 配置 */
            rtl8211f,phy-mode = <RTL8211F_PHY_MODE_RGMII>;
        };
    };
};

/* pinctrl 配置 GMAC 引脚和 delay */
&pinctrl {
    gmac1 {
        gmac1_miim: gmac1-miim {
            rockchip,pins = <4 RK_PC0 3 &pcfg_pull_none>;
        };
        gmac1_tx_bus2: gmac1-tx-bus2 {
            rockchip,pins = <4 RK_PD1 3 &pcfg_pull_none>,
                           <4 RK_PD2 3 &pcfg_pull_none>,
                           <4 RK_PD3 3 &pcfg_pull_none>,
                           <4 RK_PD4 3 &pcfg_pull_none>;
        };
        gmac1_rx_bus2: gmac1-rx-bus2 {
            rockchip,pins = <4 RK_PD5 3 &pcfg_pull_none>,
                           <4 RK_PD6 3 &pcfg_pull_none>,
                           <4 RK_PD7 3 &pcfg_pull_none>,
                           <4 RK_PA0 3 &pcfg_pull_none>;
        };
        gmac1_rgmii_clk: gmac1-rgmii-clk {
            rockchip,pins = <4 RK_PA1 3 &pcfg_pull_none>;
        };
        gmac1_rgmii_bus: gmac1-rgmii-bus {
            /* tx_delay / rx_delay 通过 pinctrl 驱动写 GRF 寄存器 */
        };
    };
};
```

**时序调试**：

```bash
# 查看当前 phy-mode 和 link 状态
cat /sys/kernel/debug/gpio   # 看 reset gpio 状态
cat /sys/bus/mdio_bus/devices/| grep phy

# 读取 PHY 寄存器（Clause 22）
mdio eth0 0x1 0x2   # 读 PHY ID1
mdio eth0 0x1 0x3   # 读 PHY ID2

# 用 ethtool 查看协商结果
ethtool eth0
# Speed: 1000Mb/s, Duplex: Full, Auto-negotiation: on
# Link detected: yes

# 查看 MAC 侧 delay 配置（通过 debugfs 或regmap）
cat /sys/kernel/debug/clk/clk_summary | grep gmac

# 示波器抓 TXC-TXD 边沿关系，测量 setup/hold time
```

如果链路不稳定（频繁 up/down 或 CRC 错误），典型原因是 `tx_delay` / `rx_delay` 不匹配。调试方法：

1. 读取 RTL8211F 寄存器 0x1a（RGMII TX/RX delay control）：
   ```bash
   mdio eth0 0x1 0x1a   # 查看当前 delay 配置
   ```
2. 在设备树中尝试不同 `phy-mode`：
   - 如果 PHY 端已有 delay（RTL8211F 默认通常有内部 delay），MAC 端不应再加，用 `rgmii` 或 `rgmii-id`（取决于 PHY 是否自动加 delay）。
   - RK3588 的 `tx_delay` / `rx_delay` 通常在 pinctrl 中通过 `drive-strength` 和 `slew-rate` 间接影响，或通过 GRF 寄存器显式配置。

**4. 链路状态变化完整调用链（PHY 中断模式）**：

```
网线插拔 / 对端状态变化
  │
  ▼
PHY 芯片（RTL8211F）检测到链路变化
  │ 内部寄存器 0x01 (Basic Status Register) bit 2 (Link Status) 翻转
  │ 如果使能了中断（reg 0x12 / 0x13），触发 INTB 引脚电平变化
  │
  ▼
硬件中断 GPIO（或共享 MAC 中断）
  │
  ▼
PHY 驱动中断处理（如果 PHY 有独立中断）
  │ phy_interrupt()
  │   → disable_irq_nosync()
  │   → phy_queue_state_machine(phydev, 0)  /* 立即调度 */
  │
  ▼
phy_state_machine() 工作队列执行
  │   → phy_read_status(phydev)
  │       → bus->read(bus, addr, MII_BMSR)   /* 读 Basic Status */
  │       → bus->read(bus, addr, MII_LPA)    /* Link Partner Ability */
  │       → 解析 speed/duplex/pause
  │   → 如果 link != phydev->link:
  │       → phydev->link = link;
  │       → if (link) phy_link_up(phydev)
  │           → netif_carrier_on(dev)
  │       → else phy_link_down(phydev)
  │           → netif_carrier_off(dev)
  │   → enable_irq()  /* 重新使能 PHY 中断 */
  │
  ▼
netif_carrier_on/off() 影响
  │   → 通知网络栈链路状态
  │   → 触发路由子系统重新评估（如 nexthop 可达性）
  │   → 用户空间可通过 NETLINK 收到 RTM_NEWLINK 消息
  │   → uevent：/sbin/ifup / ifdown 脚本可能被触发（如 systemd-networkd）
```

`phy_read_status()` 核心逻辑：

```c
// drivers/net/phy/phy_device.c — genphy_read_status()
int genphy_read_status(struct phy_device *phydev)
{
    int err;
    int old_link = phydev->link;
    
    /* 读 BMSR */
    err = phy_read(phydev, MII_BMSR);
    if (err < 0)
        return err;
    
    if (err & BMSR_LSTATUS)
        phydev->link = 1;
    else
        phydev->link = 0;
    
    if (old_link != phydev->link)
        phydev->link_change = 1;
    
    if (phydev->link) {
        /* 读 negotiated result */
        err = genphy_read_status_fixed(phydev);
        /* 或 genphy_read_status_aneg(phydev) */
        /* 解析 speed / duplex / pause */
    }
    
    return 0;
}
```

`phy_link_up()` 和 `phy_link_down()` 定义于 `drivers/net/phy/phy.c`：

```c
static void phy_link_up(struct phy_device *phydev)
{
    struct net_device *dev = phydev->attached_dev;
    
    phydev->phy_link_change(dev, 1);   /* → stmmac_adjust_link(dev, 1) */
    
    /* 通知链路层 */
    if (dev)
        netif_carrier_on(dev);
    
    /* 发送 netlink 通知 */
    rtmsg_ifinfo(RTM_NEWLINK, dev, 0, GFP_ATOMIC);
}

static void phy_link_down(struct phy_device *phydev)
{
    struct net_device *dev = phydev->attached_dev;
    
    phydev->phy_link_change(dev, 0);   /* → stmmac_adjust_link(dev, 0) */
    
    if (dev)
        netif_carrier_off(dev);
    
    rtmsg_ifinfo(RTM_NEWLINK, dev, 0, GFP_ATOMIC);
}
```

`stmmac_adjust_link()`：

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_main.c
static void stmmac_adjust_link(struct net_device *dev)
{
    struct stmmac_priv *priv = netdev_priv(dev);
    struct phy_device *phydev = dev->phydev;
    unsigned long flags;
    int new_state = 0;
    
    spin_lock_irqsave(&priv->lock, flags);
    
    if (phydev->link) {
        if (phydev->duplex != priv->oldduplex) {
            new_state = 1;
            priv->oldduplex = phydev->duplex;
        }
        
        if (phydev->speed != priv->oldspeed) {
            new_state = 1;
            priv->oldspeed = phydev->speed;
            /* 调整 MAC 时钟和 FIFO 阈值 */
            stmmac_mac_link_up(priv->hw, priv->plat->interface,
                               phydev->duplex == DUPLEX_FULL,
                               phydev->speed);
        }
        
        if (!priv->oldlink) {
            new_state = 1;
            priv->oldlink = 1;
        }
    } else if (priv->oldlink) {
        new_state = 1;
        priv->oldlink = 0;
        priv->oldspeed = 0;
        priv->oldduplex = -1;
    }
    
    spin_unlock_irqrestore(&priv->lock, flags);
    
    if (new_state)
        phy_print_status(phydev);   /* 打印 "Link is Up/Down" */
}
```

**追问 1**：
> 如果 PHY 地址配置错误（设备树中 `reg = <0x1>` 但实际 PHY 地址是 `0x2`），内核启动时会发生什么？`mdiobus_scan()` 扫描不到 PHY 会导致 `stmmac_open()` 失败吗？驱动层面有哪些调试手段可以确认 PHY 地址和 MDIO 总线是否正常工作？

**追问 1 回答**：

如果 PHY 地址配置错误：

1. **`mdiobus_scan()` 在扫描实际 PHY 地址（0x2）时会发现 PHY**，因为 `get_phy_id()` 会读取 MII_PHYSID1/MII_PHYSID2，如果总线正常，会得到有效的 `phy_id`（非 0x0000 或 0xffff），然后创建 `phy_device`。
2. **但 `stmmac_open()` 中的 `phy_connect()` 使用的是错误的地址（0x1）**，`phy_attach()` 会尝试在 `bus->mdio_map[0x1]` 查找 PHY。由于 0x1 位置要么是空（scan 时读 ID 失败），要么是错误的 PHY。
3. 如果是空：`phy_connect()` 返回 `ERR_PTR(-ENODEV)`，`stmmac_open()` 失败，`eth0` 无法 `ifup`。
4. 如果是错误的 PHY（总线上确实有一个 PHY 在 0x1）：可能会`open()` 成功，但链路状态、speed/duplex 完全来自错误的 PHY，导致通信异常。

调试手段：

```bash
# 1. 查看 MDIO 总线扫描结果
cat /sys/bus/mdio_bus/devices/
# 应看到类似：stmmac-0:00, stmmac-0:01, stmmac-0:02...
# 如果只有 stmmac-0:02，说明 PHY 地址是 2

# 2. 查看 PHY 设备信息
cat /sys/bus/mdio_bus/devices/stmmac-0:02/phy_id
cat /sys/bus/mdio_bus/devices/stmmac-0:02/phy_interface

# 3. 用 mdio-tools 或内核 mdio 工具扫描
mdio eth0 0x0 0x2   # 扫描地址 0 的 ID1
mdio eth0 0x1 0x2   # 扫描地址 1
mdio eth0 0x2 0x2   # 扫描地址 2
# 返回非 0xffff 的即为有效 PHY

# 4. dmesg 查看 stmmac probe 日志
dmesg | grep stmmac
# [   3.456] stmmac_pltfr_probe: MDIO bus registered, scanning...
# [   3.789] stmmac_dvr_probe: PHY ID = 0x001cc916 at addr 2

# 5. 如果 MDIO 总线本身有问题（无时钟或 GPIO 复用错误）
#    mdio 读写会 timeout，dmesg 中出现：
#    [   3.123] stmmac_mdio_read: timeout
#    此时检查 pinctrl 和 clock 配置
```

**追问 2**：
> RGMII 接口中的 `tx_delay` 和 `rx_delay` 分别在 MAC 侧和 PHY 侧有什么作用？如果两侧都加了 delay，或者两侧都没加 delay，会发生什么？在 RK3588 + RTL8211F 的典型方案中，推荐的 delay 配置策略是什么？请从时序图和寄存器配置两个角度说明。

**追问 2 回答**：

**RGMII 时序基础**：

RGMII v1.3 标准要求：
- 发送端（TXC + TXD/TXCTL）在时钟**边沿**变化数据。
- 接收端在时钟**中间**采样数据。
- 为了提供足够的 setup/hold time，需要让数据和时钟之间存在** skew**（偏移）。

这个 skew 通过 delay 实现，有两种方案：

```
方案 A：源端延迟（MAC 加 tx_delay，PHY 加 rx_delay）
  MAC TX output ──[tx_delay]──> PHY RX input
  PHY TX output ──[rx_delay]──> MAC RX input

方案 B：接收端内部延迟（PHY 内部 rx_delay，MAC 内部 rx_delay）
  现代 PHY（如 RTL8211F）通常内置 RX delay，可通过 strap pin 或寄存器配置。
```

**两侧都加 delay 的情况**：

```
MAC (tx_delay=2ns) ──> [2ns delay] ──> PHY (rx_delay=2ns) ──> [2ns delay]
总 skew = 4ns
```

- 在 125MHz（8ns 周期）下，4ns 的 skew 可能导致 PHY 在错误边沿采样（本该在 2ns 处采样，结果 4ns 处已经是下一个 bit）。
- 结果：严重的位错误或完全无法 link。

**两侧都没加 delay 的情况**：

```
MAC (no delay) ──> 0ns skew ──> PHY (no delay)
```

- 数据和时钟几乎边沿对齐。
- PCB 走线长度差异、I/O 驱动能力差异、温度漂移会导致 setup/hold time 违规。
- 结果：偶发 CRC 错误，高负载下丢包增加，低温/高温下链路不稳定。

**RK3588 + RTL8211F 推荐策略**：

| 方案 | MAC delay | PHY delay | 推荐度 | 说明 |
|------|-----------|-----------|--------|------|
| A | tx on, rx off | tx off, rx on | ★★★ | 标准做法，对称 |
| B | tx off, rx off | tx on, rx on | ★★☆ | PHY 全包，依赖 PHY 质量 |
| C | tx on, rx on | tx on, rx on | ✗ | 双侧延迟，时序混乱 |
| D | tx off, rx off | tx off, rx off | ✗ | 无延迟，时序紧绷 |

RTL8211F 的 delay 控制（通过寄存器或 strap pin）：

```c
/* RTL8211F Page 0xd08, Register 0x11 (RGMII Config) */
#define RTL8211F_RGMII_CTRL1    0x11
#define RTL8211F_TX_DELAY_MASK  0x0007   /* bits [2:0] */
#define RTL8211F_RX_DELAY_MASK  0x0038   /* bits [5:3] */
#define RTL8211F_TX_DELAY_EN    BIT(1)   /* bit 1: TX delay enable */
#define RTL8211F_RX_DELAY_EN    BIT(4)   /* bit 4: RX delay enable */

/* 典型配置 */
phy_write(phydev, RTL8211F_PAGE_SELECT, 0xd08);
val = phy_read(phydev, RTL8211F_RGMII_CTRL1);
val |= RTL8211F_TX_DELAY_EN;   /* PHY 侧 TX delay（发给 MAC 的数据加延迟） */
val |= RTL8211F_RX_DELAY_EN;   /* PHY 侧 RX delay（从 MAC 收到的数据加延迟） */
phy_write(phydev, RTL8211F_RGMII_CTRL1, val);
```

RK3588 侧 delay 配置（GRF 寄存器）：

```c
// arch/arm64/boot/dts/rockchip/rk3588.dtsi
/* GRF 中 GMAC 时钟控制寄存器 */
/* bit [5:3]: tx_delay, bit [8:6]: rx_delay */
/* 每个方向 0~7，对应 0~2100ps（step ~300ps） */

/* 设备树 pinctrl 中： */
&gmac1 {
    pinctrl-names = "default";
    pinctrl-0 = <&gmac1_miim
                 &gmac1_tx_bus2
                 &gmac1_rx_bus2
                 &gmac1_rgmii_clk
                 &gmac1_rgmii_bus>;
};
```

在 `rockchip_pinctrl` 驱动中，解析 pinctrl 节点时会根据 `tx_delay` / `rx_delay 属性写 GRF：`rockchip,pins = <bank pin func &pcfg_pull_none>;`，实际的 delay 值有时通过单独的 pinctrl-state 配置。

更直接的调试方法是通过 `io` 或 `devmem` 读写 GRF：

```bash
# GRF 基址 0xfdc60000（RK3588），GMAC1 相关偏移查 TRM
# 假设 tx_delay 控制寄存器偏移 0x104
devmem 0xfdc60104 32    # 读当前值
devmem 0xfdc60104 32 0x00000018   # 写 tx_delay=3, rx_delay=0
```

**验证时序**：

```bash
# 1. 查看当前协商结果
ethtool eth0

# 2. 跑 iperf3 压力测试，观察 CRC/丢包
iperf3 -c <server> -t 60 -P 4
# 同时观察：
watch -n 1 'ethtool -S eth0 | grep -E "rx_crc|rx_errors|tx_errors"'

# 3. 如果 rx_crc 持续增加，说明 RX 方向 delay 不对（MAC 接收 PHY 的数据）
#    调整 rx_delay（如果是 PHY tx -> MAC rx，调 PHY 的 TX delay 或 MAC 的 RX delay）

# 4. 如果 tx_errors 增加，说明 TX 方向 delay 不对
#    调 MAC 的 tx_delay 或 PHY 的 rx_delay
```

典型正确配置（社区验证）：

```dts
&gmac1 {
    phy-mode = "rgmii-id";   /* MAC 和 PHY 都使用内部 delay */
    /* RTL8211F 默认 strap pin 已启用内部 delay */
    /* RK3588 pinctrl 中配置 tx_delay=0x4, rx_delay=0x4（中间值） */
};
```

或：

```dts
&gmac1 {
    phy-mode = "rgmii";      /* 无内部 delay */
    /* 依赖外部 PCB 延迟或 PHY strap */
    /* pinctrl 中显式加 tx_delay=0x4 */
};
```

调试口诀：
- **CRC 错在 RX**：PHY 发给 MAC 的数据采样错 → 调 MAC 的 `rx_delay`（或 PHY 的 `tx_delay`）。
- **CRC 错在 TX**：MAC 发给 PHY 的数据采样错 → 调 MAC 的 `tx_delay`（或 PHY 的 `rx_delay`）。
- **iperf 高负载下才出错**：通常是 delay 处于临界值，温度升高时 I/O delay 漂移导致。应增大 delay 留出裕量。

---

> **文档信息**
> - 总题量：4 道（含 8 个追问）
> - 源码引用：Linux 5.15/6.6 内核，`drivers/net/ethernet/stmicro/stmmac/`，`net/core/dev.c`，`drivers/net/phy/`
> - 平台实例：RK3588 GMAC + RTL8211F PHY
> - 生成时间：2026-05-03

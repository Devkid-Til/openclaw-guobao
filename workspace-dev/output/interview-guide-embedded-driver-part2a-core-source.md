# 嵌入式 Linux 设备驱动开发面试完全指南 — Part 2a：核心源码走读

> **版本**: Linux 5.10/6.1（RK3588 常用内核版本）  
> **目标**: 源码级逐行分析，面试常问点精讲  
> **配套**: Part 1（理论框架）→ Part 2a（本文，源码走读）→ Part 2b（进阶机制）→ Part 3（实战调试）

---

## 目录

1. [字符设备框架源码](#1-字符设备框架源码)
2. [sysfs / kobject 核心源码](#2-sysfs--kobject-核心源码)
3. [Platform Bus 源码](#3-platform-bus-源码)
4. [Device Tree 解析源码](#4-device-tree-解析源码)
5. [中断子系统核心源码](#5-中断子系统核心源码)

---

## 1. 字符设备框架源码

### 1.1 alloc_chrdev_region / register_chrdev_region 源码分析

**入口函数**：`alloc_chrdev_region()` / `register_chrdev_region()`

**源码文件**: `fs/char_dev.c:246-275`

```c
/**
 * alloc_chrdev_region() - register a range of char device numbers
 * @dev: output parameter for first assigned number
 * @baseminor: first of the requested range of minor numbers
 * @count: the number of minor numbers required
 * @name: the name of the associated device or driver
 *
 * Allocates a range of char device numbers. The major number will be
 * chosen dynamically, and returned (along with the first minor number)
 * in @dev. Returns zero or a negative error code.
 */
int alloc_chrdev_region(dev_t *dev, unsigned baseminor, unsigned count,
                        const char *name)
{
    struct char_device_struct *cd;
    
    // 核心：委托 __register_chrdev_region 进行实际注册
    // major=0 表示动态分配主设备号
    cd = __register_chrdev_region(0, baseminor, count, name);
    if (IS_ERR(cd))
        return PTR_ERR(cd);
    
    // 将分配到的主次设备号组合成 dev_t
    // MKDEV(major, minor) = ((major) << MINORBITS) | (minor)
    *dev = MKDEV(cd->major, cd->baseminor);
    
    return 0;
}
```

```c
// fs/char_dev.c:121-245
static struct char_device_struct *__register_chrdev_region(
    unsigned int major, unsigned int baseminor,
    int minorct, const char *name)
{
    struct char_device_struct *cd, **cp;
    dev_t curr = MKDEV(major, baseminor);
    unsigned int major_num = major;
    int ret = 0;
    
    // 申请 char_device_struct 内存
    cd = kzalloc(sizeof(struct char_device_struct), GFP_KERNEL);
    if (cd == NULL)
        return ERR_PTR(-ENOMEM);
    
    // 初始化链表节点
    INIT_LIST_HEAD(&cd->list);
    cd->baseminor = baseminor;
    cd->minorct = minorct;
    strlcpy(cd->name, name, sizeof(cd->name));
    
    // 获取全局 chardevs 哈希表锁
    mutex_lock(&chrdevs_lock);
    
    if (major == 0) {
        // ========== 动态分配主设备号 ==========
        // 从 chrdevs[CHRDEV_MAJOR_HASH_SIZE] 哈希表中找一个空闲的 major
        for (major_num = ARRAY_SIZE(chrdevs)-1; 
             major_num > 0; major_num--) {
            if (chrdevs[major_num] == NULL)
                break;
        }
        if (major_num == 0) {
            ret = -EBUSY;
            goto out;
        }
        major = major_num;
        curr = MKDEV(major, baseminor);
    }
    
    // 遍历该 major 对应的链表，检查 minor 区间是否冲突
    for (cp = &chrdevs[major_num(major)]; *cp; cp = &(*cp)->next) {
        if ((*cp)->baseminor < baseminor)
            continue;
        if ((*cp)->baseminor == baseminor) {
            ret = -EBUSY;
            goto out;  // minor 冲突
        }
        break;
    }
    
    // 检查当前 minor 区间是否与已有区间重叠
    if (*cp && (*cp)->baseminor < baseminor + minorct)
        ret = -EBUSY;
    
out:
    if (ret == 0) {
        cd->major = major;
        // 插入到有序链表
        cd->next = *cp;
        *cp = cd;
    }
    mutex_unlock(&chrdevs_lock);
    
    if (ret < 0) {
        kfree(cd);
        cd = ERR_PTR(ret);
    }
    return cd;
}
```

**调用链**：
```
driver_init() [初始化时]
  → chrdev_init()
    → chrdevs[CHRDEV_MAJOR_HASH_SIZE] 初始化

模块加载
  → alloc_chrdev_region()
    → __register_chrdev_region(major=0)
      → 遍历 chrdevs[] 哈希表找空闲 major
      → 检查 minor 区间不冲突 → 插入链表
```

**关键结构体**：
```c
// fs/char_dev.c:55-65
// 内核源码文件: include/linux/fs.h (相关声明)
struct char_device_struct {
    struct char_device_struct *next;    // 链表指针，处理同一 major 多个 minor 区间
    unsigned int major;                 // 主设备号
    unsigned int baseminor;             // 起始次设备号
    int minorct;                        // 次设备号数量
    char name[64];                      // 设备名（/proc/devices 显示）
    struct cdev *cdev;                  // 指向对应的 cdev 结构（可选）
    struct list_head list;              // 全局链表（用于遍历）
};

// 全局哈希表，索引是 major % CHRDEV_MAJOR_HASH_SIZE(255)
static struct char_device_struct *chrdevs[CHRDEV_MAJOR_HASH_SIZE];
static DEFINE_MUTEX(chrdevs_lock);
```

**面试常问点**：

- **Q1: alloc_chrdev_region 与 register_chrdev_region 的区别？**
  - `alloc_chrdev_region`: major=0，内核遍历 `chrdevs[]` 哈希表找第一个空闲 major（从 254 往下找），动态分配
  - `register_chrdev_region`: major 由调用者指定，内核只检查该 major+minor 区间是否已被占用，不动态分配
  - 面试要点：动态分配优先使用 `alloc_chrdev_region`，避免硬编码 major 号冲突

- **Q2: 多个驱动都用 alloc_chrdev_region，会不会分配冲突？**
  - 不会。`__register_chrdev_region` 持有 `chrdevs_lock` 互斥锁，遍历和插入是原子操作。且检查 `baseminor` 区间重叠时，`(*cp)->baseminor < baseminor + minorct` 这个条件确保了区间不重叠

- **Q3: 为什么 major 从 254 往下找，而不是从 1 开始？**
  - 源码逻辑 `ARRAY_SIZE(chrdevs)-1` 往下遍历。原因：低编号 major 通常被传统设备占用（如 tty 用 4，mem 用 1），从高往低找更容易命中空闲区间，减少冲突概率

---

### 1.2 cdev_init / cdev_add 内部机制

**入口函数**：`cdev_init()` / `cdev_add()`

**源码文件**: `fs/char_dev.c:396-454`

```c
// fs/char_dev.c:396-408
/**
 * cdev_init() - initialize a cdev structure
 * @cdev: the structure to initialize
 * @fops: the file_operations for this device
 *
 * Initializes @cdev, remembering @fops, making it ready to add to the
 * system with cdev_add().
 */
void cdev_init(struct cdev *cdev, const struct file_operations *fops)
{
    memset(cdev, 0, sizeof *cdev);
    
    // 初始化 kobject（字符设备本质上是一个 kobject）
    INIT_LIST_HEAD(&cdev->list);
    kobject_init(&cdev->kobj, &cdev_ktype);
    
    // 绑定 file_operations
    cdev->ops = fops;
}
```

```c
// fs/char_dev.c:410-454
/**
 * cdev_add() - add a char device to the system
 * @p: the cdev structure for the device
 * @dev: the first device number for this device
 * @count: the number of consecutive minor numbers corresponding to this device
 *
 * cdev_add() adds the device, making it live immediately. A negative
 * error code is returned on failure.
 */
int cdev_add(struct cdev *p, dev_t dev, unsigned count)
{
    int error;
    
    // 设置设备号范围
    p->dev = dev;
    p->count = count;
    
    // ========== 核心：添加到全局 kobj_map ==========
    // kobj_map 是一个 255 桶的哈希表，管理所有字符设备
    // 索引 = major % 255
    error = kobj_map(cdev_map, dev, count, NULL, 
                     exact_match, exact_lock, p);
    if (error)
        return error;
    
    // 标记设备可用
    // cdev_get() 增加引用计数
    // kobject_get() 增加 kobject 引用
    cdev_get(p);
    
    return 0;
}
```

**调用链**：
```
xxx_driver_probe()
  → alloc_chrdev_region()     // 分配设备号
  → cdev_init(&xxx_cdev, &xxx_fops)  // 初始化 cdev
  → cdev_add(&xxx_cdev, dev, count)  // 注册到内核
    → kobj_map(cdev_map, dev, count, ...)
      → probe(major, minor) → exact_match() → 找到对应 cdev
```

**关键结构体**：
```c
// include/linux/cdev.h
struct cdev {
    struct kobject kobj;           // 内嵌 kobject，支持 sysfs
    struct module *owner;          // 模块引用计数
    const struct file_operations *ops;  // 文件操作函数集
    struct list_head list;         // 链表（用于同一设备多个实例）
    dev_t dev;                     // 起始设备号
    unsigned int count;            // 连续次设备号数量
} __randomize_layout;

// fs/char_dev.c:全局变量
cdev_map 是一个 struct kobj_map * 指针
static struct kobj_map *cdev_map;
```

**面试常问点**：

- **Q1: cdev_init 和 cdev_add 为什么分开？**
  - `cdev_init`: 初始化内存、绑定 fops，设备尚未"上线"
  - `cdev_add`: 将 cdev 插入全局哈希表 `cdev_map`，此时设备对用户空间可见，open() 可以匹配到
  - 分离设计允许驱动先初始化所有资源，再一次性上线，避免半初始化状态被访问

- **Q2: cdev_add 后，用户空间 open("/dev/xxx") 如何找到我们的驱动？**
  - open 系统调用 → `vfs_open()` → `lookup_chrdev_region()` → `kobj_lookup(cdev_map, inode->i_rdev)`
  - `cdev_map` 是哈希表，`kobj_lookup` 根据 `major % 255` 索引找到对应 `cdev` → `cdev->ops`

- **Q3: 为什么要 cdev_get(p) 增加引用计数？**
  - 防止在设备正被使用时模块被卸载。`cdev_get` 内部增加 `cdev->kobj` 引用，而 `kobject` 的生命周期管理会阻止模块过早卸载

---

### 1.3 file_operations 注册与调用链

**入口函数**：`open → read → write → ioctl → mmap → release`

**源码文件**: `fs/open.c:819-908`, `fs/read_write.c:562-614`, `fs/ioctl.c:842-874`, `fs/mmap.c:157-231`

```c
// fs/open.c:819-882 (简化)
static int do_dentry_open(struct file *f,
                          struct inode *inode,
                          int (*open)(struct inode *, struct file *))
{
    // ... 前置检查 ...
    
    // ========== 核心：从 inode 获取 fops ==========
    // inode->i_fop 在 mknod/注册时由 cdev->ops 赋值
    f->f_op = fops_get(inode->i_fop);
    if (!f->f_op)
        return -ENXIO;
    
    // 调用驱动的 open()
    if (!open)
        open = f->f_op->open;
    if (open) {
        error = open(inode, f);
        if (error)
            goto cleanup;
    }
    
    f->f_mode |= FMODE_OPENED;
    return 0;
}
```

```c
// fs/read_write.c:562-588 (read 调用链)
ssize_t vfs_read(struct file *file, char __user *buf, size_t count, 
                 loff_t *pos)
{
    ssize_t ret;
    
    // 检查文件是否可读
    if (!(file->f_mode & FMODE_READ))
        return -EBADF;
    if (!file->f_op->read && !file->f_op->read_iter)
        return -EINVAL;
    
    // ========== 核心：调用驱动的 read 或 read_iter ==========
    if (count) {
        ret = rw_verify_area(READ, file, pos, count);
        if (!ret) {
            if (file->f_op->read)
                ret = file->f_op->read(file, buf, count, pos);
            else
                ret = new_sync_read(file, buf, count, pos);
        }
    }
    
    return ret;
}
```

```c
// fs/read_write.c:590-614 (write 调用链)
ssize_t vfs_write(struct file *file, const char __user *buf, size_t count,
                  loff_t *pos)
{
    ssize_t ret;
    
    if (!(file->f_mode & FMODE_WRITE))
        return -EBADF;
    if (!file->f_op->write && !file->f_op->write_iter)
        return -EINVAL;
    
    if (count) {
        ret = rw_verify_area(WRITE, file, pos, count);
        if (!ret) {
            if (file->f_op->write)
                ret = file->f_op->write(file, buf, count, pos);
            else
                ret = new_sync_write(file, buf, count, pos);
        }
    }
    
    return ret;
}
```

```c
// fs/ioctl.c:842-874 (ioctl 调用链，以 unlocked_ioctl 为例)
static long vfs_ioctl(struct file *filp, unsigned int cmd,
                      unsigned long arg)
{
    int error = -ENOTTY;
    
    // ========== 优先调用驱动的 unlocked_ioctl ==========
    if (filp->f_op->unlocked_ioctl) {
        error = filp->f_op->unlocked_ioctl(filp, cmd, arg);
        if (error == -ENOIOCTLCMD)
            error = -ENOTTY;
    } else if (filp->f_op->ioctl) {
        // 旧版 ioctl（已废弃，持有 BKL）
        lock_kernel();
        error = filp->f_op->ioctl(filp->f_path.dentry->d_inode,
                                   filp, cmd, arg);
        unlock_kernel();
    }
    
    return error;
}
```

```c
// fs/mmap.c:157-231 (mmap 调用链核心)
unsigned long do_mmap(struct file *file, unsigned long addr,
                      unsigned long len, unsigned long prot,
                      unsigned long flags, vm_pgoff_t pgoff,
                      unsigned long *populate, struct list_head *uf)
{
    // ... 大量参数检查 ...
    
    // ========== 核心：调用 file->f_op->mmap ==========
    addr = file->f_op->mmap(file, vma);
    if (!ret) {
        // mmap 成功后的 vma 配置
        vma->vm_file = get_file(file);
    }
    
    return addr;
}
```

```c
// fs/open.c:882-908 (release 调用链)
int filp_close(struct file *filp, fl_owner_t id)
{
    int retval = 0;
    
    if (!file_count(filp)) {
        printk(KERN_ERR "VFS: Close: file count is 0\n");
        return 0;
    }
    
    // 调用驱动的 release()
    if (filp->f_op->release)
        retval = filp->f_op->release(filp->f_path.dentry->d_inode, filp);
    
    // 释放 file 结构引用
    fput(filp);
    
    return retval;
}
```

**调用链**：
```
用户空间 syscall
  → sys_open() → do_sys_open() → do_dentry_open()
    → inode->i_fop->open()          // 驱动的 xxx_open()
  → sys_read() → vfs_read()
    → file->f_op->read() / read_iter()   // 驱动的 xxx_read()
  → sys_write() → vfs_write()
    → file->f_op->write() / write_iter()  // 驱动的 xxx_write()
  → sys_ioctl() → do_vfs_ioctl() → vfs_ioctl()
    → file->f_op->unlocked_ioctl()  // 驱动的 xxx_ioctl()
  → sys_mmap_pgoff() → do_mmap()
    → file->f_op->mmap()            // 驱动的 xxx_mmap()
  → sys_close() → filp_close()
    → file->f_op->release()         // 驱动的 xxx_release()
```

**关键结构体**：
```c
// include/linux/fs.h:1888-1958 (file_operations 核心字段)
struct file_operations {
    struct module *owner;
    loff_t (*llseek) (struct file *, loff_t, int);
    ssize_t (*read) (struct file *, char __user *, size_t, loff_t *);
    ssize_t (*write) (struct file *, const char __user *, size_t, loff_t *);
    ssize_t (*read_iter) (struct kiocb *, struct iov_iter *);
    ssize_t (*write_iter) (struct kiocb *, struct iov_iter *);
    int (*iopoll)(struct kiocb *kiocb, bool spin);
    int (*iterate) (struct file *, struct dir_context *);
    int (*iterate_shared) (struct file *, struct dir_context *);
    __poll_t (*poll) (struct file *, struct poll_table_struct *);
    long (*unlocked_ioctl) (struct file *, unsigned int, unsigned long);
    long (*compat_ioctl) (struct file *, unsigned int, unsigned long);
    int (*mmap) (struct file *, struct vm_area_struct *);
    unsigned long mmap_supported_flags;
    int (*open) (struct inode *, struct file *);
    int (*flush) (struct file *, fl_owner_t id);
    int (*release) (struct inode *, struct file *);
    int (*fsync) (struct file *, loff_t, loff_t, int datasync);
    // ... 更多字段
} __randomize_layout;
```

**面试常问点**：

- **Q1: unlocked_ioctl 与 compat_ioctl 的区别？**
  - `unlocked_ioctl`: 不持有 BKL（Big Kernel Lock），64位/32位进程都可以调用，现代驱动的首选
  - `compat_ioctl`: 专门处理 32位用户空间程序在 64位内核上的 ioctl 兼容，参数可能需要转换（如指针大小差异）
  - 面试要点：新驱动只实现 `unlocked_ioctl` 即可，`compat_ioctl` 只在需要兼容 32位应用时实现

- **Q2: read 和 read_iter 的区别？什么时候用哪个？**
  - `read`: 传统接口，参数是 `buf + count + pos`，适合简单设备
  - `read_iter`: 异步/向量IO接口，参数是 `kiocb + iov_iter`，支持 `io_uring`、`preadv` 等高级IO
  - 面试要点：5.10+ 内核建议实现 `read_iter`，内核会自动用 `new_sync_read` 包装兼容旧版 `read`

- **Q3: mmap 系统调用如何与驱动配合实现零拷贝？**
  - `vma->vm_page_prot` 设置物理页属性，`remap_pfn_range()` 将用户空间虚拟地址映射到驱动指定的物理页帧号
  - 面试要点：摄像头/显卡驱动常用，避免 `copy_to_user()` 开销。但要注意 `vma` 权限（`VM_IO | VM_DONTEXPAND | VM_DONTDUMP`）

---

### 1.4 miscdevice 简化注册流程

**入口函数**：`misc_register()` / `misc_deregister()`

**源码文件**: `drivers/char/misc.c:255-291`

```c
/**
 * misc_register() - register a miscellaneous device
 * @misc: device structure
 *
 * Register a miscellaneous device with the kernel. If the minor
 * number is set to %MISC_DYNAMIC_MINOR a minor number is assigned
 * and placed in the minor field of the structure. For other cases
 * the specified minor number is used.
 */
int misc_register(struct miscdevice *misc)
{
    dev_t dev;
    int err;
    
    // 初始化等待队列（用于异步通知）
    INIT_LIST_HEAD(&misc->list);
    
    // ========== 自动分配 minor（如果指定为 MISC_DYNAMIC_MINOR）==========
    if (misc->minor == MISC_DYNAMIC_MINOR) {
        // misc_minors[] 是一个位图，管理 0-255 的 minor
        int i = find_first_zero_bit(misc_minors, DYNAMIC_MINORS);
        if (i >= DYNAMIC_MINORS) {
            mutex_unlock(&misc_mtx);
            return -EBUSY;
        }
        misc->minor = DYNAMIC_MINORS - i - 1;  // 倒序分配
    }
    
    // 组合设备号，misc 固定使用 major=10
    dev = MKDEV(MISC_MAJOR, misc->minor);
    
    // 创建设备节点 /dev/xxx
    misc->this_device = device_create_with_groups(
        misc_class, misc->parent, dev, misc, misc->groups,
        "%s", misc->name);
    if (IS_ERR(misc->this_device)) {
        mutex_unlock(&misc_mtx);
        err = PTR_ERR(misc->this_device);
        goto out;
    }
    
    // 设置设备号，绑定 fops
    // 如果 misc->fops 为空，使用默认的 misc_fops
    if (misc->fops)
        misc->this_device->class->devnode = misc_devnode;
    
    // 标记位图已占用
    set_bit(misc->minor, misc_minors);
    
    // 添加到 misc_list 链表
    list_add(&misc->list, &misc_list);
    
    mutex_unlock(&misc_mtx);
    return 0;
}
```

**调用链**：
```
misc_register()
  → 检查 minor（动态分配或固定）
  → device_create() → 在 /dev/ 下创建设备节点
  → set_bit() 标记 misc_minors 位图
  → list_add() 加入 misc_list 链表

用户空间访问
  → open("/dev/xxx")
    → vfs_open() → misc_fops.open()
      → 遍历 misc_list 找匹配的 minor
      → 调用 misc->fops->open()
```

**关键结构体**：
```c
// include/linux/miscdevice.h
struct miscdevice {
    int minor;                      // 次设备号，或 MISC_DYNAMIC_MINOR
    const char *name;               // 设备名（出现在 /dev/ 和 /sys/class/misc/）
    const struct file_operations *fops;  // 文件操作
    struct list_head list;          // misc_list 链表节点
    struct device *parent;          // 父设备
    struct device *this_device;     // 创建的设备节点
    const struct attribute_group **groups;  // sysfs 属性组
    const struct class *class;      // 设备类
    devmode_t mode;                 // 权限模式
};

#define MISC_MAJOR      10          // misc 固定主设备号
#define MISC_DYNAMIC_MINOR  255     // 动态分配标记
```

**面试常问点**：

- **Q1: miscdevice 为什么简化了注册？底层做了什么？**
  - 固定 major=10，无需调用 `alloc_chrdev_region()`
  - 自动管理 minor 位图 `misc_minors[]`，无需自己分配
  - 自动调用 `device_create()` 创建设备节点，无需手动调用 `class_create()` + `device_create()`
  - 但限制：只能注册单个 minor 设备，不适合需要多个 minor 的复杂驱动

- **Q2: miscdevice 和 cdev 的区别，什么时候选哪个？**
  - miscdevice: 适合简单字符设备（如看门狗、LED、随机数生成器），一行 `misc_register()` 搞定
  - cdev: 适合需要多个设备实例、复杂设备号管理的驱动（如串口、摄像头），灵活但代码量大
  - 面试要点：快速原型用 miscdevice，产品级驱动用 cdev + class + device_create

---

## 2. sysfs / kobject 核心源码

### 2.1 kobject_init_and_add / kobject_create_and_add

**入口函数**：`kobject_init_and_add()` / `kobject_create_and_add()`

**源码文件**: `lib/kobject.c:134-432`

```c
// lib/kobject.c:400-432
/**
 * kobject_init_and_add - initialize a kobject structure and add it to the kobject hierarchy
 * @kobj: pointer to the kobject to initialize
 * @ktype: pointer to the ktype for this kobject.
 * @parent: pointer to the parent of this kobject.
 * @fmt: the name of the kobject.
 *
 * This function combines the call to kobject_init() and kobject_add().
 */
int kobject_init_and_add(struct kobject *kobj, 
                         struct kobj_type *ktype,
                         struct kobject *parent, 
                         const char *fmt, ...)
{
    va_list args;
    int retval;
    
    // 初始化 kobject（设置 ktype、引用计数为1）
    kobject_init(kobj, ktype);
    
    va_start(args, fmt);
    // 添加到 sysfs 层次结构
    retval = kobject_add_varg(kobj, parent, fmt, args);
    va_end(args);
    
    return retval;
}
```

```c
// lib/kobject.c:196-246
/**
 * kobject_add - the main kobject add function
 * @kobj: the kobject to add
 * @parent: pointer to the parent of the kobject.
 * @fmt: the name of the kobject.
 */
int kobject_add(struct kobject *kobj, struct kobject *parent,
                const char *fmt, ...)
{
    va_list args;
    int retval;
    
    va_start(args, fmt);
    retval = kobject_add_varg(kobj, parent, fmt, args);
    va_end(args);
    
    return retval;
}

static int kobject_add_varg(struct kobject *kobj, 
                            struct kobject *parent,
                            const char *fmt, 
                            va_list vargs)
{
    int retval;
    
    // 设置 kobject 名称
    retval = kobject_set_name_vargs(kobj, fmt, vargs);
    if (retval) {
        printk(KERN_ERR "kobject: can not set name properly!\n");
        return retval;
    }
    
    // 设置父 kobject（形成层次结构）
    kobj->parent = parent;
    
    // ========== 核心：添加到 sysfs ==========
    return kobject_add_internal(kobj);
}
```

```c
// lib/kobject.c:134-194 (kobject_add_internal 核心)
static int kobject_add_internal(struct kobject *kobj)
{
    int error = 0;
    struct kobject *parent;
    
    // 检查 name 是否为空（/sys/ 下目录必须有名字）
    if (!kobj)
        return -ENOENT;
    if (!kobj->name || !kobj->name[0])
        return -EINVAL;
    
    // 获取父 kobject，如果没有指定则使用 kset（如果有）
    parent = kobject_get(kobj->parent);
    
    // 如果有 kset，将 kobject 加入 kset 链表
    if (kobj->kset) {
        if (!parent)
            parent = kobject_get(&kobj->kset->kobj);
        
        // 将 kobj 加入 kset 的 entry 链表
        kset_enqueue(kobj->kset, kobj);
        kobj->kset = kobj->kset;  // 标记归属
    }
    
    // ========== 核心：创建 sysfs 目录 ==========
    // sysfs 使用 kernfs 后端，create_dir 创建 /sys/xxx/yyy 目录
    error = sysfs_create_dir_ns(kobj, kobject_namespace(kobj));
    if (error) {
        // 失败则回退：从 kset 链表移除
        if (kobj->kset)
            kset_remove_from_kset(kobj);
        kobject_put(parent);
        kobj->parent = NULL;
        return error;
    }
    
    // 创建 kernfs 链接（关联 parent）
    sysfs_create_groups(kobj, kobj->ktype->default_groups);
    
    // 创建 symlink 到 parent（如果 kset 有指示）
    if (kobj->kset && kobj->kset->uevent_ops)
        kobject_uevent(kobj, KOBJ_ADD);
    
    return 0;
}
```

```c
// lib/kobject.c:591-619 (kobject_create_and_add - 更简化的封装)
struct kobject *kobject_create_and_add(const char *name, 
                                        struct kobject *parent)
{
    struct kobject *kobj;
    int retval;
    
    // 动态分配 kobject 内存
    kobj = kobject_create();
    if (!kobj)
        return NULL;
    
    // 初始化并添加到 sysfs
    retval = kobject_add(kobj, parent, "%s", name);
    if (retval) {
        printk(KERN_WARNING "%s: kobject_add error: %d\n",
               __func__, retval);
        kobject_put(kobj);
        return NULL;
    }
    
    return kobj;
}
```

**调用链**：
```
driver_probe()
  → kobject_init_and_add(&dev->kobj, &device_ktype, parent, "name")
    → kobject_init()            // 设置 ktype, kref=1
    → kobject_add_varg()        // 设置 name 和 parent
      → kobject_add_internal()  // 核心：sysfs_create_dir_ns()
        → kernfs_create_dir()   // 创建 /sys/ 目录节点
        → sysfs_create_groups() // 创建默认属性组

或更简化：
  → kobject_create_and_add("name", parent)
    → kobject_create()          // kzalloc + kobject_init()
    → kobject_add()             // 同上
```

**关键结构体**：
```c
// include/linux/kobject.h
struct kobject {
    const char              *name;           // sysfs 中显示的目录名
    struct list_head        entry;           // 用于插入 kset 链表
    struct kobject          *parent;         // 父 kobject（层次结构）
    struct kset             *kset;           // 所属 kset（集合管理）
    struct kobj_type        *ktype;          // kobject 类型（含 sysfs_ops, release）
    struct kernfs_node      *sd;             // sysfs 目录节点（kernfs 内部结构）
    struct kref             kref;            // 引用计数
    
#ifdef CONFIG_DEBUG_KOBJECT_RELEASE
    struct delayed_work     release;
#endif
    unsigned int state_initialized:1;        // 是否已初始化
    unsigned int state_in_sysfs:1;           // 是否已在 sysfs 中
    unsigned int state_add_uevent_sent:1;    // 是否发送过 add uevent
    unsigned int state_remove_uevent_sent:1; // 是否发送过 remove uevent
    unsigned int uevent_suppress:1;          // 是否抑制 uevent
};

struct kobj_type {
    void (*release)(struct kobject *kobj);   // 引用计数归零时调用
    const struct sysfs_ops *sysfs_ops;       // sysfs 文件读写操作
    struct attribute **default_attrs;        // 默认属性（旧接口）
    const struct attribute_group **default_groups;  // 默认属性组（新接口）
    // ...
};
```

**面试常问点**：

- **Q1: kobject_init_and_add 与 kobject_create_and_add 的区别？**
  - `kobject_init_and_add`: 调用者提供已分配的 `kobject` 内存（适合嵌入到更大结构中，如 `struct device` 内嵌 `kobject`）
  - `kobject_create_and_add`: 内部 `kzalloc` 分配 `kobject`，适合独立 sysfs 节点（如 `/sys/kernel/debug` 下的自定义节点）
  - 面试要点：前者是"嵌入"模式，后者是"独立"模式

- **Q2: kobject 的 parent 为 NULL 会怎样？**
  - 如果 `parent` 为 NULL 但设置了 `kset`，则 `kset->kobj` 会成为 parent
  - 如果两者都为 NULL，则在 sysfs 根目录下创建目录（极少见，通常是内核顶级目录）
  - `kobject_add_internal` 中有 `parent = kobject_get(kobj->parent)`，增加 parent 引用防止被释放

- **Q3: 为什么 kobject 需要 release 函数？**
  - `kobject` 使用引用计数（`kref`），当最后一个持有者调用 `kobject_put()` 且引用归零时，通过 `ktype->release()` 释放内存
  - 这是内核的"自动垃圾回收"机制。面试要点：`release` 不能直接 `kfree(kobj)`，因为 `kobj` 通常嵌入在其他结构中，需要释放的是外层结构

---

### 2.2 sysfs_create_group / sysfs_create_file

**入口函数**：`sysfs_create_group()` / `sysfs_create_file()`

**源码文件**: `fs/sysfs/group.c:79-123`, `fs/sysfs/file.c:566-594`

```c
// fs/sysfs/group.c:79-123
/**
 * sysfs_create_group - given a directory kobject, create an attribute group
 * @kobj: The kobject to create the group on
 * @grp: The attribute group to create
 *
 * This function creates a group sysfs-file for the attribute group.
 */
int sysfs_create_group(struct kobject *kobj, 
                       const struct attribute_group *grp)
{
    int error = 0;
    struct kernfs_node *kn;
    
    // 检查 kobject 是否已在 sysfs 中
    if (kobj->state_in_sysfs) {
        // 获取对应的 kernfs_node
        kn = kobj->sd;
        
        // ========== 核心：遍历属性数组，逐个创建 sysfs 文件 ==========
        // 先创建普通属性
        if (grp->attrs) {
            error = sysfs_create_files(kn, grp->attrs);
            if (error)
                goto err_out;
        }
        
        // 创建二进制属性（blob）
        if (grp->bin_attrs) {
            error = sysfs_create_bin_files(kn, grp->bin_attrs);
            if (error)
                goto err_out;
        }
        
        // 创建子组（嵌套属性组）
        if (grp->sub_groups) {
            // ... 递归处理 ...
        }
    }
    
    return 0;
}

static int sysfs_create_files(struct kernfs_node *parent, 
                              struct attribute **attrs)
{
    int error = 0;
    int i;
    
    for (i = 0; attrs[i]; i++) {
        error = sysfs_add_file_mode_ns(parent, attrs[i], false,
                                       attrs[i]->mode, NULL);
        if (error)
            break;
    }
    return error;
}
```

```c
// fs/sysfs/file.c:566-594 (sysfs_create_file 简化路径)
int sysfs_create_file_ns(struct kobject *kobj, 
                         const struct attribute *attr,
                         const void *ns)
{
    kuid_t uid;
    kgid_t gid;
    
    // 检查权限
    BUG_ON(!kobj || !kobj->sd || !attr);
    
    // ========== 核心：创建 kernfs 文件节点 ==========
    return sysfs_add_file_mode_ns(kobj->sd, attr, false, attr->mode, ns);
}

static int sysfs_add_file_mode_ns(struct kernfs_node *parent,
                                   const struct attribute *attr,
                                   bool is_bin, umode_t mode,
                                   const void *ns)
{
    struct lock_class_key *key = NULL;
    const struct kernfs_ops *ops;
    
    // 根据 attr 类型选择 kernfs_ops
    if (!is_bin) {
        // 普通属性：使用 kobj_sysfs_ops（show/store）
        ops = &sysfs_file_kfops;
        if (attr->mode & 0200)  // 可写
            ops = &sysfs_prealloc_kfops;
    } else {
        // 二进制属性
        ops = &sysfs_bin_kfops;
    }
    
    // 创建 kernfs_node，绑定 ops
    return kernfs_create_file_ns(parent, attr->name, mode, 
                                  (void *)attr, ops, 
                                  (void *)ns, key);
}
```

**调用链**：
```
driver_probe()
  → sysfs_create_group(&dev->kobj, &xxx_attr_group)
    → sysfs_create_files()
      → sysfs_add_file_mode_ns()
        → kernfs_create_file_ns()
          → kernfs_new_node()       // 分配 kernfs_node
          → kernfs_add_one()        // 插入 kernfs 树
    → sysfs_create_bin_files() [如果有]

用户空间访问
  → cat /sys/.../xxx
    → kernfs_fop_read()
      → sysfs_kf_seq_show()       // 调用 attr->show()
  → echo > /sys/.../xxx
    → kernfs_fop_write()
      → sysfs_kf_seq_write()       // 调用 attr->store()
```

**关键结构体**：
```c
// include/linux/sysfs.h
struct attribute {
    const char *name;              // 文件名
    umode_t mode;                  // 权限（如 0644）
#ifdef CONFIG_DEBUG_LOCK_ALLOC
    struct lock_class_key *key;
    struct lock_class_key skey;
#endif
};

struct attribute_group {
    const char *name;              // 子目录名（可选，NULL 则在当前目录创建）
    umode_t (*is_visible)(struct kobject *, struct attribute *, int);
    struct attribute **attrs;      // 普通属性数组（以 NULL 结尾）
    struct bin_attribute **bin_attrs;  // 二进制属性数组
    struct attribute_group **sub_groups;  // 嵌套子组
};

// 驱动的典型定义
static struct attribute *xxx_attrs[] = {
    &dev_attr_enable.attr,
    &dev_attr_status.attr,
    NULL,
};

static struct attribute_group xxx_attr_group = {
    .attrs = xxx_attrs,
};
```

**面试常问点**：

- **Q1: sysfs_create_group 和 sysfs_create_file 的区别？**
  - `sysfs_create_group`: 批量创建一组属性，支持嵌套子组、二进制属性，适合驱动 probe 时一次性注册所有 sysfs 节点
  - `sysfs_create_file`: 单个创建，适合运行时动态添加属性（如热插拔事件后新增状态节点）
  - 面试要点：`group` 是注册，`sysfs_remove_group` 是逆操作，必须成对使用

- **Q2: attribute_group 的 name 字段有什么用？**
  - 如果 `name` 非 NULL，内核会在当前 kobject 目录下创建一个子目录，将 `attrs` 放入该子目录
  - 典型应用：`struct attribute_group xxx_group = { .name = "power", .attrs = power_attrs }` 创建 `/sys/.../power/` 子目录

- **Q3: 为什么 sysfs 文件大小是 4096 字节？**
  - sysfs 通过 `seq_file` 接口读写，默认 PAGE_SIZE（4K）。`show()` 回调需要返回写入 buffer 的字节数，不能超过 PAGE_SIZE-1（留一字节给 '\0'）
  - 面试陷阱：试图在 sysfs 传大数据是错误的，应该用 `bin_attribute` 或 `debugfs`

---

### 2.3 kobj_sysfs_ops 结构体分析

**入口结构体**：`kobj_sysfs_ops`

**源码文件**: `lib/kobject.c:742-777`, `drivers/base/core.c:1960-1995`

```c
// lib/kobject.c:742-777
// kobject 的默认 sysfs_ops，处理所有基于 kobject 的 sysfs 文件读写
const struct sysfs_ops kobj_sysfs_ops = {
    .show   = kobj_attr_show,       // 读操作回调
    .store  = kobj_attr_store,      // 写操作回调
};

static ssize_t kobj_attr_show(struct kobject *kobj, 
                               struct attribute *attr,
                               char *buf)
{
    struct kobj_attribute *kattr;
    ssize_t ret = -EIO;
    
    // 将通用 attribute 转换为 kobj_attribute
    // container_of 宏：从 attr 指针反推 kattr 指针
    kattr = container_of(attr, struct kobj_attribute, attr);
    
    // 调用驱动的 show 回调
    if (kattr->show)
        ret = kattr->show(kobj, kattr, buf);
    
    return ret;
}

static ssize_t kobj_attr_store(struct kobject *kobj,
                                struct attribute *attr,
                                const char *buf, size_t count)
{
    struct kobj_attribute *kattr;
    ssize_t ret = -EIO;
    
    kattr = container_of(attr, struct kobj_attribute, attr);
    
    // 调用驱动的 store 回调
    if (kattr->store)
        ret = kattr->store(kobj, kattr, buf, count);
    
    return ret;
}
```

```c
// drivers/base/core.c:1960-1995 (device_attribute 的 show/store)
// 设备的 attribute 使用 device_sysfs_ops，原理类似
static ssize_t dev_attr_show(struct kobject *kobj, 
                              struct attribute *attr,
                              char *buf)
{
    struct device_attribute *dev_attr = to_dev_attr(attr);
    struct device *dev = kobj_to_dev(kobj);
    ssize_t ret = -EIO;
    
    // 调用 device 的 show 回调
    if (dev_attr->show)
        ret = dev_attr->show(dev, dev_attr, buf);
    
    return ret;
}

static ssize_t dev_attr_store(struct kobject *kobj,
                               struct attribute *attr,
                               const char *buf, size_t count)
{
    struct device_attribute *dev_attr = to_dev_attr(attr);
    struct device *dev = kobj_to_dev(kobj);
    ssize_t ret = -EIO;
    
    if (dev_attr->store)
        ret = dev_attr->store(dev, dev_attr, buf, count);
    
    return ret;
}
```

**调用链**：
```
用户空间 cat /sys/.../xxx
  → vfs_read()
    → kernfs_fop_read()
      → seq_read()
        → sysfs_kf_seq_show()
          → kobj_attr_show()           // 或 dev_attr_show()
            → container_of(attr, struct xxx_attribute, attr)
              → kattr->show(kobj, kattr, buf)  // 驱动回调

用户空间 echo > /sys/.../xxx
  → vfs_write()
    → kernfs_fop_write()
      → sysfs_kf_seq_write()
        → kobj_attr_store()            // 或 dev_attr_store()
          → kattr->store(kobj, kattr, buf, count)  // 驱动回调
```

**关键结构体**：
```c
// include/linux/sysfs.h
struct sysfs_ops {
    ssize_t (*show)(struct kobject *, struct attribute *, char *);
    ssize_t (*store)(struct kobject *, struct attribute *, 
                     const char *, size_t);
};

// include/linux/kobject.h
struct kobj_attribute {
    struct attribute attr;
    ssize_t (*show)(struct kobject *kobj, 
                    struct kobj_attribute *attr, char *buf);
    ssize_t (*store)(struct kobject *kobj,
                     struct kobj_attribute *attr,
                     const char *buf, size_t count);
};

// include/linux/device.h
struct device_attribute {
    struct attribute attr;
    ssize_t (*show)(struct device *dev, 
                    struct device_attribute *attr, char *buf);
    ssize_t (*store)(struct device *dev,
                     struct device_attribute *attr,
                     const char *buf, size_t count);
};
```

**面试常问点**：

- **Q1: sysfs_ops 的 show/store 和 attribute 里直接定义的 show/store 有什么关系？**
  - `sysfs_ops` 是"分发器"，从 `attribute` 指针通过 `container_of` 找到具体的 `kobj_attribute` 或 `device_attribute`，再调用其中的 `show/store`
  - 面试要点：这是 C 语言的多态模拟——基类 `attribute` 含 name/mode，派生类 `kobj_attribute` 含 show/store 回调

- **Q2: container_of 宏在这个场景中的作用？**
  - `container_of(ptr, type, member)` 根据结构体成员指针反推结构体首地址
  - 这里 `attr` 是 `kobj_attribute` 的第二个字段，通过 `attr` 地址减去偏移量得到 `kobj_attribute` 首地址
  - 面试要点：这是 Linux 内核实现面向对象的核心技巧，sysfs、device、list 等子系统大量使用

- **Q3: 为什么 show/store 返回 ssize_t，而不是 int？**
  - `ssize_t` 是有符号指针差值类型，可以表示负的错误码（如 `-EINVAL`），也可以表示正的写入/读取字节数
  - 面试陷阱：返回 `-ENOMEM` 等错误码时，vfs 层会正确转换为用户空间看到的错误

---

### 2.4 属性文件读写回调实现机制

**入口函数**：驱动的 `xxx_show()` / `xxx_store()`

**源码文件**: `drivers/leds/led-class.c`（简化示例）

```c
// 典型驱动实现示例（内核源码风格）
// drivers/leds/led-class.c 简化版

static ssize_t brightness_show(struct device *dev,
                                struct device_attribute *attr,
                                char *buf)
{
    struct led_classdev *led_cdev = dev_get_drvdata(dev);
    
    // ========== 核心：从设备私有数据读取状态，格式化为字符串 ==========
    // sprintf 写入 buf，buf 大小为 PAGE_SIZE
    return sprintf(buf, "%u\n", led_cdev->brightness);
}

static ssize_t brightness_store(struct device *dev,
                                 struct device_attribute *attr,
                                 const char *buf, size_t size)
{
    struct led_classdev *led_cdev = dev_get_drvdata(dev);
    unsigned long state;
    ssize_t ret;
    
    // ========== 核心：解析用户输入字符串，转换为内部值 ==========
    ret = kstrtoul(buf, 10, &state);  // 字符串转 unsigned long
    if (ret)
        return ret;
    
    // 调用底层亮度设置函数
    led_set_brightness(led_cdev, state);
    
    return size;  // 必须返回处理的字节数
}

// 宏定义 attribute（自动填充 name/mode）
static DEVICE_ATTR_RW(brightness);   // 生成 dev_attr_brightness
```

```c
// include/linux/device.h (DEVICE_ATTR 宏展开)
#define DEVICE_ATTR(_name, _mode, _show, _store) \
    struct device_attribute dev_attr_##_name = __ATTR(_name, _mode, _show, _store)

#define __ATTR(_name, _mode, _show, _store) {              \
    .attr = {.name = __stringify(_name),                   \
             .mode = VERIFY_OCTAL_PERMISSIONS(_mode) },    \
    .show   = _show,                                       \
    .store  = _store,                                      \
}

// DEVICE_ATTR_RW 宏（读写权限 0644，自动生成 show/store 名）
#define DEVICE_ATTR_RW(_name) \
    struct device_attribute dev_attr_##_name = __ATTR_RW(_name)
#define __ATTR_RW(_name) __ATTR(_name, 0644, _name##_show, _name##_store)
```

**调用链**：
```
用户空间
  → cat /sys/class/leds/xxx/brightness
    → brightness_show()
      → dev_get_drvdata() → 获取 led_cdev
      → sprintf(buf, "%u\n", led_cdev->brightness)
      → 返回字符串长度

  → echo 100 > /sys/class/leds/xxx/brightness
    → brightness_store()
      → kstrtoul(buf, 10, &state)  // "100\n" → 100
      → led_set_brightness()      // 设置硬件
      → return size               // 必须返回处理字节数
```

**面试常问点**：

- **Q1: show() 返回什么？store() 返回什么？**
  - `show`: 返回写入 `buf` 的字节数（不含终止符），如果失败返回负的错误码（如 `-EINVAL`）
  - `store`: 返回消耗的字节数（通常是 `size`），如果失败返回负的错误码
  - 面试陷阱：`show` 忘记 `\n` 会导致用户空间 cat 不换行；`store` 返回 0 会被 vfs 视为 EOF

- **Q2: kstrtoul vs simple_strtoul 的区别？**
  - `kstrtoul`: 现代接口，处理 `\n` 等空白符，有严格的错误检查，推荐在新驱动中使用
  - `simple_strtoul`: 旧接口，仅做简单解析，不处理错误，已标记为 deprecated
  - 面试要点：5.10+ 内核 `store()` 中应使用 `kstrto*()` 系列函数

- **Q3: 多个进程同时读写同一个 sysfs 文件，驱动如何保护？**
  - sysfs 本身不保证互斥，驱动需要在 `show`/`store` 中自己加锁（如 `mutex_lock(&dev->lock)`）
  - 面试要点：通常用 `mutex`，因为 sysfs 操作本身是可睡眠的

---

## 3. Platform Bus 源码

### 3.1 platform_driver_register / platform_driver_probe

**入口函数**：`platform_driver_register()` / `platform_driver_probe()`

**源码文件**: `drivers/base/platform.c:552-664`

```c
// drivers/base/platform.c:598-622
/**
 * platform_driver_register() - register a driver for platform-level devices
 * @drv: platform driver structure
 */
int platform_driver_register(struct platform_driver *drv)
{
    // ========== 核心：初始化 platform_driver 内嵌的 driver 结构 ==========
    // 设置 bus 为 platform_bus_type
    drv->driver.bus = &platform_bus_type;
    
    // 如果提供了 probe/remove，则绑定到 driver 结构
    if (drv->probe)
        drv->driver.probe = platform_drv_probe;
    if (drv->remove)
        drv->driver.remove = platform_drv_remove;
    if (drv->shutdown)
        drv->driver.shutdown = platform_drv_shutdown;
    
    // 调用底层 driver_register()，注册到 driver core
    return driver_register(&drv->driver);
}
```

```c
// drivers/base/platform.c:552-596
static int platform_drv_probe(struct device *_dev)
{
    struct platform_device *dev = to_platform_device(_dev);
    int ret;
    
    // 如果平台驱动提供了直接 probe 回调
    if (drv->probe) {
        ret = drv->probe(dev);  // 调用驱动的 probe()
        if (ret)
            return ret;
    }
    
    // ACPI 设备特殊的 probe 处理
    if (device_property_present(_dev, "acpi-probe"))
        acpi_dev_clear_dependencies(ACPI_COMPANION(_dev));
    
    return 0;
}

static int platform_drv_remove(struct device *_dev)
{
    struct platform_device *dev = to_platform_device(_dev);
    struct platform_driver *drv = to_platform_driver(_dev->driver);
    
    if (drv->remove)
        drv->remove(dev);  // 调用驱动的 remove()
    
    return 0;
}
```

```c
// drivers/base/platform.c:624-664
/**
 * platform_driver_probe() - register driver for non-hotpluggable device
 * @drv: platform driver structure
 * @probe: the probe function to call
 *
 * This function issues a probe for a driver that can't do hotplug.
 */
int __init_or_module platform_driver_probe(struct platform_driver *drv,
                                           int (*probe)(struct platform_device *))
{
    int ret;
    
    // 设置 probe 回调
    drv->probe = probe;
    
    // 注册到 platform bus
    ret = platform_driver_register(drv);
    if (ret)
        return ret;
    
    // ========== 非热插拔设备：主动遍历已有设备，尝试匹配并 probe ==========
    // 手动触发一次 match/probe，而非等待热插拔事件
    ret = driver_for_each_device(&drv->driver, NULL, drv,
                                  __platform_driver_probe);
    if (ret) {
        // probe 失败则注销驱动
        platform_driver_unregister(drv);
        return ret;
    }
    
    // 禁止热插拔再 probe（防止重复 probe）
    drv->driver.probe = NULL;
    
    return 0;
}
```

**调用链**：
```
module_platform_driver(xxx_driver)  // 宏，模块加载时自动调用
  → platform_driver_register(&xxx_driver)
    → drv->driver.bus = &platform_bus_type
    → drv->driver.probe = platform_drv_probe  // 包装函数
    → driver_register(&drv->driver)
      → bus_add_driver()          // 添加到 platform_bus_type
        → driver_attach()           // 遍历 bus 上所有 device，尝试 match
          → bus_for_each_dev()
            → __device_attach()
              → device_driver_attach()
                → driver_match_device()
                  → bus->match()    // platform_match()
                    → 匹配成功 → device_bind_driver()
                      → driver_probe_device()
                        → platform_drv_probe()
                          → drv->probe(dev)  // 真正调用 xxx_probe()
```

**关键结构体**：
```c
// include/linux/platform_device.h
struct platform_driver {
    int (*probe)(struct platform_device *);           // 设备匹配后的初始化
    int (*remove)(struct platform_device *);        // 设备移除时的清理
    void (*shutdown)(struct platform_device *);     // 系统关机时调用
    int (*suspend)(struct platform_device *, pm_message_t state);
    int (*resume)(struct platform_device *);
    struct device_driver driver;                       // 内嵌通用 driver
    const struct platform_device_id *id_table;         // 非设备树匹配表
    bool prevent_deferred_probe;
};

struct platform_device {
    const char *name;                    // 设备名（用于匹配）
    int id;                             // 设备实例 ID（-1 表示唯一）
    struct device dev;                   // 内嵌通用 device
    u32 num_resources;                   // 资源数量
    struct resource *resource;           // 资源数组（IO内存、中断等）
    const struct platform_device_id *id_entry;  // 匹配的 id_table 项
    char *driver_override;               // 强制绑定指定驱动名
};
```

**面试常问点**：

- **Q1: platform_driver_register 和 platform_driver_probe 的区别？**
  - `platform_driver_register`: 标准注册，驱动进入"等待匹配"状态，新设备插入时会自动 match+probe（热插拔支持）
  - `platform_driver_probe`: 用于非热插拔设备（如早期初始化设备），注册后立即主动遍历已有设备 probe，然后关闭热插拔 probe 能力
  - 面试要点：`platform_driver_probe` 内部调用 `driver_for_each_device()` 主动触发匹配，最后将 `drv->driver.probe` 设为 NULL 防止重复 probe

- **Q2: module_platform_driver 宏做了什么？**
  - 展开为 `module_driver(xxx_driver, platform_driver_register, platform_driver_unregister)`
  - 再展开为静态的 `__init` 和 `__exit` 函数，在模块加载/卸载时自动调用 register/unregister
  - 面试要点：这是内核推荐的简洁写法，替代手写 `module_init()` / `module_exit()`

- **Q3: 为什么 platform_drv_probe 要包装驱动的 probe？**
  - 统一处理：调用 `drv->probe(dev)` 之前/之后可以做平台通用处理（如 ACPI 依赖清理）
  - 错误处理：如果 probe 失败，包装层可以做统一的错误日志或资源回退
  - 面试要点：这是驱动框架的"装饰器模式"，所有 bus 类型（platform、pci、i2c）都有类似的包装层

---

### 3.2 platform_match 函数

**入口函数**：`platform_match()`

**源码文件**: `drivers/base/platform.c:116-246`

```c
// drivers/base/platform.c:141-246
/**
 * platform_match - bind platform device to platform driver.
 * @dev: device.
 * @drv: driver.
 *
 * Platform device IDs are assumed to be encoded like this:
 * "<name><instance>", where <name> is a short description of the type of
 * device, like "pci" or "floppy", and <instance> is the enumerated
 * instance of the device, like '0' or '42'.  Driver IDs are simply
 * "<name>".  So, extract the <name> from the platform_device structure,
 * and compare it against the name of the driver. Return whether they match
 * or not.
 */
static int platform_match(struct device *dev, struct device_driver *drv)
{
    struct platform_device *pdev = to_platform_device(dev);
    struct platform_driver *pdrv = to_platform_driver(drv);
    
    // ========== 匹配策略 1: driver_override 强制绑定 ==========
    if (pdev->driver_override)
        return !strcmp(pdev->driver_override, drv->name);
    
    // ========== 匹配策略 2: OF (Device Tree) 匹配 ==========
    // 优先级最高：of_match_table 中的 compatible 字符串
    if (of_driver_match_device(dev, drv))
        return 1;
    
    // ========== 匹配策略 3: ACPI 匹配 ==========
    if (acpi_driver_match_device(dev, drv))
        return 1;
    
    // ========== 匹配策略 4: id_table 匹配（非设备树，传统板级文件）==========
    if (pdrv->id_table)
        return platform_match_id(pdrv->id_table, pdev) != NULL;
    
    // ========== 匹配策略 5: name 字符串匹配（最原始的方式）==========
    return (strcmp(pdev->name, drv->name) == 0);
}
```

```c
// drivers/base/platform.c:116-139 (platform_match_id 辅助函数)
static const struct platform_device_id *platform_match_id(
    const struct platform_device_id *id,
    struct platform_device *pdev)
{
    while (id->name[0]) {
        // 比较 pdev->name 与 id_table 中的 name
        if (strcmp(pdev->name, id->name) == 0) {
            pdev->id_entry = id;  // 保存匹配项指针
            return id;
        }
        id++;
    }
    return NULL;
}
```

```c
// drivers/of/device.c:52-79 (of_driver_match_device 核心)
const struct of_device_id *of_match_device(
    const struct of_device_id *matches,
    const struct device *dev)
{
    if (!matches || !dev->of_node)
        return NULL;
    
    // 遍历驱动的 of_match_table，与设备的 of_node 匹配
    return of_match_node(matches, dev->of_node);
}

// drivers/of/base.c:901-921 (of_match_node 核心)
const struct of_device_id *of_match_node(
    const struct of_device_id *matches,
    const struct device_node *node)
{
    const struct of_device_id *match;
    
    // 遍历匹配表，检查 compatible/property/name/type
    match = __of_match_node(matches, node);
    
    // 如果匹配成功，复制 data 指针到 device_node
    if (match && !node->data)
        node->data = (void *)match->data;
    
    return match;
}
```

**调用链**：
```
设备注册（设备树解析后）
  → platform_device_register()
    → device_add()
      → bus_probe_device()
        → device_attach()
          → bus_for_each_drv()
            → __device_attach_driver()
              → driver_match_device()
                → dev->bus->match()  // platform_match()
                  → of_driver_match_device()    // 策略1: 设备树匹配
                    → of_match_node()
                      → __of_match_node()
                        → of_device_is_compatible()
                  → acpi_driver_match_device()  // 策略2: ACPI匹配
                  → platform_match_id()          // 策略3: id_table匹配
                  → strcmp(pdev->name, drv->name) // 策略4: name匹配
```

**关键结构体**：
```c
// include/linux/mod_devicetable.h
struct platform_device_id {
    char name[PLATFORM_NAME_SIZE];   // 设备名（如 "serial8250"）
    kernel_ulong_t driver_data;    // 驱动私有数据（可存放配置参数）
};

// include/linux/of.h
struct of_device_id {
    char name[32];           // 设备节点名（少用）
    char type[32];           // 设备类型（少用）
    char compatible[128];    // ===== 核心：compatible 字符串 =====
    const void *data;        // 驱动私有数据
};

// 驱动中的典型定义
static const struct of_device_id xxx_of_match[] = {
    { .compatible = "vendor,xxx-v1", .data = &xxx_cfg_v1 },
    { .compatible = "vendor,xxx-v2", .data = &xxx_cfg_v2 },
    { }  // 必须以空项结尾
};
MODULE_DEVICE_TABLE(of, xxx_of_match);

static struct platform_driver xxx_driver = {
    .driver = {
        .name = "xxx",
        .of_match_table = xxx_of_match,  // 绑定设备树匹配表
    },
    .probe = xxx_probe,
    .remove = xxx_remove,
};
```

**面试常问点**：

- **Q1: platform_match 的匹配优先级是什么？**
  1. `driver_override`: 强制绑定，最高优先级（调试/测试用）
  2. `of_match_table` (Device Tree): 现代 ARM 平台最常用
  3. `acpi_match_table`: x86/ACPI 平台使用
  4. `id_table`: 传统板级文件（arch/arm/mach-xxx）时代使用
  5. `name` 字符串匹配：最原始方式，现在基本不用
  - 面试要点：一旦某个策略匹配成功，立即返回，不继续后续策略

- **Q2: 设备树中 compatible = "vendor,xxx-v2"，驱动的 of_match_table 写了 "vendor,xxx-v1"，能匹配吗？**
  - 不能。`of_device_is_compatible()` 严格字符串匹配，"vendor,xxx-v1" 和 "vendor,xxx-v2" 不相等
  - 但可以用通配符吗？不可以，compatible 匹配是全字符串匹配。但设备节点可以写多个 compatible：`compatible = "vendor,xxx-v2", "vendor,xxx-v1";`，内核会依次匹配

- **Q3: id_table 和 of_match_table 可以同时存在吗？一个驱动如何同时支持设备树和非设备树平台？**
  - 可以同时存在。platform_match 会依次检查：先尝试 OF 匹配，失败再尝试 id_table，再尝试 name
  - 典型写法：`.of_match_table = xxx_of_match` 用于设备树平台，`.id_table = xxx_ids` 用于旧板级平台
  - 面试要点：`MODULE_DEVICE_TABLE(of, ...)` 用于用户空间 depmod 生成模块依赖，自动加载匹配的设备树驱动

---

### 3.3 platform_device_register / platform_device_alloc

**入口函数**：`platform_device_register()` / `platform_device_alloc()`

**源码文件**: `drivers/base/platform.c:330-525`

```c
// drivers/base/platform.c:387-416
/**
 * platform_device_register - add a platform-level device
 * @pdev: platform device we're adding
 *
 * This function registers a platform device with the system.
 */
int platform_device_register(struct platform_device *pdev)
{
    // 初始化 device 结构
    device_initialize(&pdev->dev);
    
    // ========== 核心：添加到 platform bus ==========
    return platform_device_add(pdev);
}
```

```c
// drivers/base/platform.c:330-385
/**
 * platform_device_add - add a platform device to device hierarchy
 * @pdev: platform device we're adding
 *
 * This is part 2 of platform_device_register(), though may be called
 * separately if the pdev was allocated with platform_device_alloc().
 */
int platform_device_add(struct platform_device *pdev)
{
    int i, ret;
    
    // 如果还没设置 parent，默认挂到 platform_bus（/sys/devices/platform/）
    if (!pdev->dev.parent)
        pdev->dev.parent = &platform_bus;
    
    // 设置 bus 类型为 platform_bus_type
    pdev->dev.bus = &platform_bus_type;
    
    // 如果有 id（且不是 -1），修改设备名为 "name.id"（如 "serial.0"）
    if (pdev->id != PLATFORM_DEVID_NONE) {
        ret = dev_set_name(&pdev->dev, "%s.%d", pdev->name, pdev->id);
    } else {
        ret = dev_set_name(&pdev->dev, "%s", pdev->name);
    }
    if (ret)
        return ret;
    
    // 注册资源（IO内存、中断等）
    for (i = 0; i < pdev->num_resources; i++) {
        struct resource *p = &pdev->resource[i];
        
        // 标记资源为激活状态
        if (p->name == NULL)
            p->name = dev_name(&pdev->dev);
    }
    
    // ========== 核心：调用 device_add()，进入 driver core ==========
    ret = device_add(&pdev->dev);
    if (ret == 0)
        return ret;
    
    // 触发平台设备的 uevent（通知用户空间，如 mdev/udev）
    if (pdev->id != PLATFORM_DEVID_NONE)
        ret = device_create_file(&pdev->dev, &dev_attr_modalias);
    
    return ret;
}
```

```c
// drivers/base/platform.c:488-525 (platform_device_alloc + 注册)
/**
 * platform_device_alloc - create a platform device
 * @name: base name of the device we're adding
 * @id: instance id
 *
 * Create a platform device object which can be registered with
 * platform_device_add().
 */
struct platform_device *platform_device_alloc(const char *name, int id)
{
    struct platform_resource_entry *res_entry;
    struct platform_device *pdev;
    int num_resources = 0;
    int retval;
    
    // ========== 核心：分配 platform_device + device + 资源数组 ==========
    pdev = kzalloc(sizeof(struct platform_device) + 
                   sizeof(struct platform_resource_entry), GFP_KERNEL);
    if (!pdev)
        return NULL;
    
    // 初始化内嵌 device
    device_initialize(&pdev->dev);
    
    // 设置基本参数
    pdev->name = name;
    pdev->id = id;
    
    return pdev;
}

/**
 * platform_device_add_resources - add resources to a platform device
 */
int platform_device_add_resources(struct platform_device *pdev,
                                  const struct resource *res,
                                  unsigned int num)
{
    struct resource *r;
    
    // 复制资源数组
    r = kmemdup(res, sizeof(struct resource) * num, GFP_KERNEL);
    if (!r)
        return -ENOMEM;
    
    pdev->resource = r;
    pdev->num_resources = num;
    
    return 0;
}
```

**调用链**：
```
// 方式1: 静态定义后注册
static struct platform_device xxx_pdev = {
    .name = "xxx",
    .id = 0,
    .resource = xxx_resources,
    .num_resources = ARRAY_SIZE(xxx_resources),
};
platform_device_register(&xxx_pdev)
  → device_initialize()
  → platform_device_add()
    → dev_set_name()          // 设置 sysfs 目录名
    → device_add()
      → bus_add_device()      // 添加到 bus 的设备链表
      → bus_probe_device()    // 触发 match + probe

// 方式2: 动态分配后注册
pdev = platform_device_alloc("xxx", 0)
  → kzalloc()               // 分配 platform_device
  → device_initialize()     // 初始化内嵌 device
platform_device_add_resources(pdev, res, num)
  → kmemdup()               // 复制资源
platform_device_add(pdev)
  → device_add()            // 同上
```

**关键结构体**：
```c
// include/linux/ioport.h
struct resource {
    resource_size_t start;          // 资源起始地址
    resource_size_t end;            // 资源结束地址
    const char *name;               // 资源名
    unsigned long flags;            // 资源类型标志
    unsigned long desc;             // 资源描述
    struct resource *parent, *sibling, *child;  // 资源树链表
};

// 资源类型标志
#define IORESOURCE_IO       0x00000100  // IO 端口（x86）
#define IORESOURCE_MEM      0x00000200  // IO 内存（ARM 常用）
#define IORESOURCE_IRQ      0x00000400  // 中断资源
#define IORESOURCE_DMA      0x00000800  // DMA 通道

// include/linux/platform_device.h
#define PLATFORM_DEVID_NONE   (-1)      // 无 ID，设备名不加后缀
#define PLATFORM_DEVID_AUTO   (-2)      // 自动分配 ID
```

**面试常问点**：

- **Q1: platform_device_register 和 platform_device_alloc + platform_device_add 的区别？**
  - `platform_device_register`: 一步注册，适合静态定义的 `platform_device`（资源已预定义）
  - `platform_device_alloc`: 两步注册（先 alloc 再 add），适合动态创建设备（如从设备树解析后动态生成），可以中途修改资源
  - 面试要点：设备树时代，`platform_device` 通常由内核自动从 DT 生成，驱动很少手动调用这些 API

- **Q2: platform_device 的 resource 中，IORESOURCE_MEM 和 IORESOURCE_IRQ 的区别？**
  - `IORESOURCE_MEM`: 物理内存地址范围，驱动需要用 `platform_get_resource(pdev, IORESOURCE_MEM, 0)` 获取后用 `devm_ioremap_resource()` 映射
  - `IORESOURCE_IRQ`: 中断号，用 `platform_get_irq(pdev, 0)` 获取后调用 `request_irq()`
  - 面试要点：`resource` 只是描述信息，真正的映射/注册需要驱动在 probe 中手动完成

- **Q3: 为什么设备树时代还需要 platform_device？**
  - 设备树（DT）描述的是硬件拓扑和配置，而 `platform_device` 是内核内部的数据结构，是 driver core 的统一抽象
  - 内核在启动时解析 DT，为每个 compatible 节点创建 `platform_device`，然后 platform bus 负责 match 和 probe
  - 面试要点：DT 是"声明式配置"，platform_device 是"运行时对象"，二者是配置与实现的关系

---

### 3.4 设备树匹配流程：of_match_device → of_device_is_compatible

**入口函数**：`of_match_device()` → `of_device_is_compatible()`

**源码文件**: `drivers/of/device.c:41-79`, `drivers/of/base.c:223-921`

```c
// drivers/of/device.c:41-50
/**
 * of_match_device - Tell if a device matches an of_device_id list
 * @matches: array of of device match structures to search in
 * @dev: the of device structure to match against
 */
const struct of_device_id *of_match_device(
    const struct of_device_id *matches,
    const struct device *dev)
{
    if (!matches || !dev->of_node)
        return NULL;
    
    // 委托给 of_match_node
    return of_match_node(matches, dev->of_node);
}
```

```c
// drivers/of/base.c:865-900
const struct of_device_id *of_match_node(
    const struct of_device_id *matches,
    const struct device_node *node)
{
    const struct of_device_id *match;
    void *data;
    
    // 遍历匹配表
    for (; matches->name[0] || matches->type[0] || 
           matches->compatible[0]; matches++) {
        match = __of_match_node(matches, node);
        if (match)
            return match;
    }
    
    return NULL;
}

static const struct of_device_id *__of_match_node(
    const struct of_device_id *matches,
    const struct device_node *node)
{
    // 1. 检查 name 匹配（如果 matches->name 非空）
    if (matches->name[0]) {
        if (!node->name || 
            of_node_cmp(node->name, matches->name))
            return NULL;
    }
    
    // 2. 检查 type 匹配（如果 matches->type 非空）
    if (matches->type[0]) {
        if (!node->type || 
            of_node_cmp(node->type, matches->type))
            return NULL;
    }
    
    // 3. 检查 compatible 匹配（最常用）
    if (matches->compatible[0]) {
        if (!of_device_is_compatible(node, matches->compatible))
            return NULL;
    }
    
    // 4. 特殊匹配（vendor-specific）
    if (matches->data)
        return matches;
    
    return matches;
}
```

```c
// drivers/of/base.c:223-271 (of_device_is_compatible 核心)
bool of_device_is_compatible(const struct device_node *device,
                              const char *compat)
{
    unsigned long flags;
    bool res = false;
    
    raw_spin_lock_irqsave(&devtree_lock, flags);
    // 检查设备的 compatible 属性中的每个字符串
    res = __of_device_is_compatible(device, compat);
    raw_spin_unlock_irqrestore(&devtree_lock, flags);
    
    return res;
}

static bool __of_device_is_compatible(const struct device_node *device,
                                       const char *compat)
{
    const char *cp;
    int index = 0, score = 0;
    
    // 读取 compatible 属性（包含多个以 \0 分隔的字符串）
    // 例如 compatible = "vendor,xxx-v2", "generic,xxx";
    while ((cp = of_get_property(device, "compatible", NULL)) != NULL) {
        // 逐条比较
        if (of_compat_cmp(cp, compat, strlen(compat)) == 0)
            return true;
        
        // 跳转到下一个 compatible 字符串
        index++;
        cp += strlen(cp) + 1;
    }
    
    return false;
}
```

**调用链**：
```
platform_match()
  → of_driver_match_device(dev, drv)
    → of_match_device(drv->of_match_table, dev)
      → of_match_node(matches, dev->of_node)
        → __of_match_node()
          → of_device_is_compatible(node, match->compatible)
            → __of_device_is_compatible()
              → of_get_property(device, "compatible")
                → 遍历 compatible 列表（逗号分隔的字符串数组）
                → of_compat_cmp() 逐条比较
                  → 匹配成功 → return true
```

**关键结构体**：
```c
// include/linux/of.h
struct device_node {
    const char *name;              // 节点名（如 "serial@fe680000"）
    const char *type;              // 设备类型（如 "serial"）
    phandle phandle;               // 跨节点引用句柄
    const char *full_name;         // 完整路径名
    struct fwnode_handle fwnode;
    
    struct property *properties;    // 属性链表头
    struct property *deadprops;    // 已删除属性
    struct device_node *parent;    // 父节点
    struct device_node *child;     // 子节点
    struct device_node *sibling;   // 兄弟节点
    struct kobject kobj;           // sysfs 表示（可选）
    unsigned long _flags;          // 节点标志
    void *data;                    // 驱动私有数据（of_match_node 设置）
};

struct property {
    char *name;                    // 属性名（如 "compatible"）
    int length;                    // 属性值字节长度
    void *value;                   // 属性值（二进制块）
    struct property *next;         // 下一个属性
    unsigned long _flags;          // 标志
};
```

**面试常问点**：

- **Q1: 设备树节点的 compatible 属性为什么可以有多个字符串？**
  - 兼容列表设计：`compatible = "specific,device-v2", "generic,device";`
  - 匹配逻辑：从左到右优先级递减。驱动可以同时匹配 specific 和 generic，实现版本兼容
  - 面试要点：RK3588 的 DTS 常见写法 `"rockchip,rk3588-uart", "snps,dw-apb-uart"`，前者是 Rockchip 特定配置，后者是 Synopsis 通用驱动

- **Q2: of_device_is_compatible 的返回值是 bool，但 platform_match 返回 int，如何对应？**
  - `of_device_is_compatible` 返回 true/false
  - `of_driver_match_device` 内部调用 `of_match_device`，返回 `const struct of_device_id *` 指针（NULL 表示不匹配）
  - `platform_match` 中 `if (of_driver_match_device(dev, drv)) return 1;`——非 NULL 即真
  - 面试要点：理解 C 语言中指针转 bool 的语义（NULL=假，非NULL=真）

- **Q3: 设备树中同一个 compatible 字符串被多个驱动的 of_match_table 匹配，会发生什么？**
  - 内核按驱动注册顺序遍历，`platform_match` 匹配第一个就会绑定
  - 如果有多个驱动都匹配同一个设备，先注册的驱动"抢到"设备
  - 面试要点：内核不禁止这种冲突，但设计时应避免。可以用更具体的 compatible（如加版本号）或 `driver_override` 强制指定

---

## 4. Device Tree 解析源码

### 4.1 unflatten_device_tree 流程

**入口函数**：`unflatten_device_tree()`

**源码文件**: `drivers/of/fdt.c:150-280`

```c
// drivers/of/fdt.c:232-280
/**
 * unflatten_device_tree - create tree of device_nodes from flat blob
 *
 * This function creates the device_node structure from the flattened
 * device tree (FDT) blob.
 */
void __init unflatten_device_tree(void)
{
    __unflatten_device_tree(initial_boot_params, &of_root,
                            early_init_dt_alloc_memory_arch);
}

static void __unflatten_device_tree(const void *blob,
                                     struct device_node **mynodes,
                                     void * (*dt_alloc)(u64 size, u64 align))
{
    struct device_node *root;
    unsigned long size;
    void *mem;
    
    // ========== 步骤1: 计算需要的总内存大小 ==========
    // 遍历整个 FDT，统计节点和属性数量，计算总内存需求
    size = unflatten_dt_size(blob);
    if (size <= 0)
        return;
    
    // ========== 步骤2: 分配连续内存块 ==========
    // 一次性分配所有 device_node 和 property 内存
    // dt_alloc 在 early boot 时使用 memblock_alloc
    mem = dt_alloc(size + 4, __alignof__(struct device_node));
    if (!mem)
        return;
    
    memset(mem, 0, size);
    
    // ========== 步骤3: 递归解析 FDT，构建 device_node 树 ==========
    // 返回根节点指针
    root = unflatten_dt_node(blob, NULL, mem, NULL, 0, false);
    if (root) {
        // 设置全局 of_root（设备树根）
        *mynodes = root;
        
        // 创建 /chosen 节点的属性镜像（bootargs 等）
        of_alias_scan(early_init_dt_alloc_memory_arch);
    }
}
```

```c
// drivers/of/fdt.c:150-230 (unflatten_dt_node 核心递归函数)
static void *unflatten_dt_node(const void *blob,
                                struct device_node *dad,
                                void *mem,
                                struct device_node **nodepp,
                                unsigned long fpsize,
                                bool dryrun)
{
    struct device_node *np;
    struct property *pp, **prev_pp = NULL;
    const char *pathp;
    unsigned int l;
    int has_later_children = 0;
    
    // 从 FDT 读取节点名和路径
    pathp = fdt_get_name(blob, offset, &l);
    if (!pathp)
        return mem;
    
    // ========== 分配 device_node 内存（如果非 dryrun）==========
    if (!dryrun) {
        np = mem;  // 从预分配的大块内存中切分
        mem += sizeof(*np) + ALIGN(strlen(pathp) + 1, 4);
        
        // 初始化节点
        np->full_name = pathp;
        np->name = separator + 1;  // 如 "serial@fe680000" 中的 "serial"
        
        // 链接到父节点
        np->parent = dad;
        if (dad) {
            // 插入到父节点的 child 链表
            np->sibling = dad->child;
            dad->child = np;
        }
    }
    
    // ========== 解析节点属性 ==========
    while (1) {
        uint32_t tag = be32_to_cpup((__be32 *)(blob + offset));
        
        if (tag == FDT_NOP) {
            offset += 4;
            continue;
        }
        if (tag != FDT_PROP)
            break;
        
        // 解析属性
        offset = unflatten_dt_alloc(blob, &mem, sizeof(struct property),
                                     __alignof__(struct property));
        pp = mem;
        mem += sizeof(struct property);
        
        // 读取属性名和值
        pp->name = fdt_string(blob, be32_to_cpup(...));
        pp->length = be32_to_cpup(...);
        pp->value = mem;
        mem += ALIGN(pp->length, 4);
        
        // 复制属性值
        memcpy(pp->value, blob + offset, pp->length);
        
        // 添加到节点属性链表
        pp->next = np->properties;
        np->properties = pp;
    }
    
    // ========== 递归解析子节点 ==========
    while (1) {
        uint32_t tag = be32_to_cpup((__be32 *)(blob + offset));
        
        if (tag == FDT_END_NODE) {
            offset += 4;
            break;
        }
        if (tag == FDT_NOP) {
            offset += 4;
            continue;
        }
        if (tag != FDT_BEGIN_NODE)
            return NULL;
        
        // 递归处理子节点
        offset = unflatten_dt_node(blob, np, mem, NULL, new_fpsize, dryrun);
        if (!offset)
            return NULL;
    }
    
    return mem;
}
```

**调用链**：
```
start_kernel() [init/main.c]
  → setup_arch() [arch/arm64/kernel/setup.c]
    → setup_machine_fdt() [arch/arm64/kernel/devtree.c]
      → early_init_dt_scan() [drivers/of/fdt.c]
        → unflatten_device_tree()
          → unflatten_dt_size()       // 计算内存需求
          → dt_alloc(size)            // memblock_alloc 分配
          → unflatten_dt_node()       // 递归解析
            → 为每个 FDT 节点创建 device_node
            → 解析属性 → 填充 property 链表
            → 递归处理子节点 → 构建 parent/child/sibling 树
          → of_alias_scan()           // 创建 /aliases 映射
```

**关键结构体**：
```c
// FDT (Flattened Device Tree) 二进制格式
struct fdt_header {
    uint32_t magic;              // 0xd00dfeed (big-endian)
    uint32_t totalsize;          // 整个 DTB 大小
    uint32_t off_dt_struct;      // 结构块偏移
    uint32_t off_dt_strings;     // 字符串块偏移
    uint32_t off_mem_rsvmap;     // 内存保留映射偏移
    uint32_t version;
    uint32_t last_comp_version;
    uint32_t boot_cpuid_phys;
    uint32_t size_dt_strings;    // 字符串块大小
    uint32_t size_dt_struct;     // 结构块大小
};

// 内存布局（DTB 文件）:
// +------------------+
// | fdt_header       |
// +------------------+
// | 内存保留块        |
// +------------------+
// | 结构块（节点/属性）|
// +------------------+
// | 字符串块（属性名） |
// +------------------+
```

**面试常问点**：

- **Q1: unflatten_device_tree 为什么叫 "unflatten"？**
  - 设备树 blob（DTB）是"扁平"的二进制格式（FDT），所有节点和属性顺序排列在一个数组中
  - "unflatten" 就是将其转换为内核中"树形"的 `device_node` 结构（parent/child/sibling 指针）
  - 面试要点：DTB 是启动加载器传给内核的格式，内核需要解析成可操作的数据结构

- **Q2: unflatten 过程为什么先计算 size 再分配内存？**
  - 早期启动时内存管理简单（`memblock`），没有成熟的 `kmalloc`。先计算总大小，一次性 `memblock_alloc`，避免多次分配的开销和碎片
  - 面试要点：`dt_alloc` 在 early boot 时是 `memblock_alloc`，在热插拔重新解析时可能是 `kmalloc`

- **Q3: device_node 的内存是在哪里分配的？什么时候释放？**
  - early boot 解析：使用 `memblock_alloc`，内存位于直接映射区，永不释放（因为设备树是系统全局配置）
  - overlay（动态叠加）解析：使用 `kmalloc`，可以通过卸载 overlay 释放
  - 面试要点：静态设备树节点生命周期跟随内核，overlay 节点可以动态卸载

---

### 4.2 of_platform_populate / of_platform_default_populate_init

**入口函数**：`of_platform_populate()` / `of_platform_default_populate_init()`

**源码文件**: `drivers/of/platform.c:178-740`

```c
// drivers/of/platform.c:653-712
/**
 * of_platform_populate() - Populate platform_devices from device tree data
 * @root: parent node to start from (NULL = of_root)
 * @matches: match table (NULL = use default)
 * @lookup: auxdata table for matching device nodes with devices
 * @parent: parent device to hook onto (NULL = platform_bus)
 *
 * This function walks the device tree and creates platform_devices
 * for nodes that have a compatible property.
 */
int of_platform_populate(struct device_node *root,
                         const struct of_device_id *matches,
                         const struct of_dev_auxdata *lookup,
                         struct device *parent)
{
    struct device_node *child;
    int rc = 0;
    
    // 获取根节点
    root = root ? of_node_get(root) : of_find_node_by_path("/");
    if (!root)
        return -EINVAL;
    
    // ========== 遍历根节点的所有子节点 ==========
    for_each_child_of_node(root, child) {
        // 为每个有 compatible 属性的节点创建 platform_device
        rc = of_platform_bus_create(child, matches, lookup, parent, true);
        if (rc) {
            of_node_put(child);
            break;
        }
    }
    
    of_node_put(root);
    return rc;
}
```

```c
// drivers/of/platform.c:548-651 (of_platform_bus_create 核心)
static int of_platform_bus_create(struct device_node *node,
                                   const struct of_device_id *matches,
                                   const struct of_dev_auxdata *lookup,
                                   struct device *parent, bool strict)
{
    struct device_node *child;
    struct platform_device *dev;
    const char *bus;
    bool match = false;
    
    // 检查节点是否是 bus 节点（含有 #address-cells 和 #size-cells）
    bus = of_get_property(node, "compatible", NULL);
    
    // ========== 严格模式：只有 compatible 匹配的节点才创建设备 ==========
    if (strict && (!bus || !of_match_node(matches, node)))
        return 0;
    
    // ========== 核心：为当前节点创建 platform_device ==========
    dev = of_platform_device_create(node, bus, parent);
    if (!dev || !dev->dev.of_node)
        return -EINVAL;
    
    // ========== 递归处理子节点 ==========
    // 如果当前节点是 bus 节点（有 #address-cells），则递归
    if (of_get_property(node, "#address-cells", NULL) &&
        of_get_property(node, "#size-cells", NULL)) {
        
        for_each_child_of_node(node, child) {
            // 递归为子节点创建 platform_device
            of_platform_bus_create(child, matches, lookup, &dev->dev, strict);
        }
    }
    
    return 0;
}
```

```c
// drivers/of/platform.c:178-245 (of_platform_device_create 核心)
static struct platform_device *of_platform_device_create(
    struct device_node *node,
    const char *bus_id,
    struct device *parent)
{
    struct platform_device *dev;
    const char *name;
    int ret;
    
    // 检查节点状态（status = "disabled" 的节点跳过）
    if (of_node_check_flag(node, OF_POPULATED))
        return NULL;
    
    // 获取节点名称或 ID
    name = bus_id ? bus_id : node->name;
    
    // ========== 核心：分配并初始化 platform_device ==========
    dev = platform_device_alloc(name, -1);
    if (!dev)
        return NULL;
    
    // 绑定 device_node
    dev->dev.of_node = of_node_get(node);
    dev->dev.fwnode = &node->fwnode;
    
    // 设置 parent
    dev->dev.parent = parent;
    
    // 解析并填充资源（IO内存、中断、DMA等）
    ret = of_device_add_resources(dev, node);
    if (ret)
        goto err;
    
    // 解析并填充 platform_data（如果有）
    ret = of_device_add_platform_data(dev, node);
    if (ret)
        goto err;
    
    // ========== 注册到 platform bus ==========
    ret = platform_device_add(dev);
    if (ret)
        goto err;
    
    // 标记节点已填充
    of_node_set_flag(node, OF_POPULATED);
    of_node_set_flag(node, OF_POPULATED_BUS);
    
    return dev;
}
```

```c
// drivers/of/platform.c:714-740 (of_platform_default_populate_init)
static int __init of_platform_default_populate_init(void)
{
    struct device_node *node;
    
    // 检查是否已经手动 populate 过（避免重复）
    if (of_have_populated_devices())
        return -EBUSY;
    
    // ========== 默认匹配表：匹配所有常见 bus controller ==========
    // 如 simple-bus, simple-mfd, isa, arm,amba-bus 等
    node = of_find_node_by_path("/");
    if (node)
        of_platform_populate(node, of_default_bus_match_table, NULL, NULL);
    
    return 0;
}
arch_initcall_sync(of_platform_default_populate_init);
```

**调用链**：
```
start_kernel()
  → rest_init()
    → kernel_init()
      → kernel_init_freeable()
        → do_basic_setup()
          → driver_init()
            → of_platform_default_populate_init()  // arch_initcall_sync
              → of_platform_populate(of_root, of_default_bus_match_table)
                → for_each_child_of_node()
                  → of_platform_bus_create()
                    → of_platform_device_create()
                      → platform_device_alloc()
                      → of_device_add_resources()   // 解析 reg/interrupts
                      → platform_device_add()
                        → device_add()
                          → bus_probe_device()  // 触发 driver match+probe
                    → 递归处理子节点（如果是 bus 节点）
```

**关键结构体**：
```c
// drivers/of/platform.c:默认匹配表
static const struct of_device_id of_default_bus_match_table[] = {
    { .compatible = "simple-bus", },      // 简单总线（ARM 常见）
    { .compatible = "simple-mfd", },     // 多功能设备
    { .compatible = "isa", },            // ISA 总线
    { .compatible = "arm,amba-bus", },   // AMBA 总线
    { .compatible = "arm,primecell", }, // ARM PrimeCell
    {},  // 结尾
};

// 设备树中典型的 bus 节点
// soc {
//     compatible = "simple-bus";
//     #address-cells = <2>;
//     #size-cells = <2>;
//     ranges;
//     
//     uart0: serial@fe680000 {
//         compatible = "rockchip,rk3588-uart";
//         reg = <0x0 0xfe680000 0x0 0x100>;
//         interrupts = <GIC_SPI 333 IRQ_TYPE_LEVEL_HIGH>;
//     };
// };
```

**面试常问点**：

- **Q1: of_platform_populate 和 of_platform_default_populate_init 的关系？**
  - `of_platform_default_populate_init`: 内核自动调用（`arch_initcall_sync`），遍历所有默认 bus 类型（`simple-bus` 等），为它们的所有子节点创建 `platform_device`
  - `of_platform_populate`: 通用 API，驱动或子系统可以手动调用，传入自定义 `matches` 表
  - 面试要点：大多数驱动不需要手动调用，`arch_initcall_sync` 阶段已经自动完成

- **Q2: 为什么 simple-bus 下的节点会被递归创建 platform_device，而其他节点不会？**
  - 因为 `simple-bus` 节点含有 `#address-cells` 和 `#size-cells`，表示它是地址总线，子节点需要独立创建设备
  - 非 bus 节点（如 LED、GPIO）通常直接挂接到父 bus 下，不需要递归
  - 面试要点：`#address-cells` 和 `#size-cells` 是判断 bus 节点的标志

- **Q3: 设备树中 status = "disabled" 的节点会怎样？**
  - `of_platform_device_create` 中会检查 `status` 属性，如果为 `"disabled"` 或 `"fail"`，则跳过创建设备
  - 这些节点的 `device_node` 仍然存在（可以被其他节点引用），但不会创建对应的 `platform_device`，驱动不会 probe
  - 面试要点：`status` 是控制设备是否启用的开关，常用于同一 DTS 支持多个硬件变体

---

### 4.3 of_parse_phandle / of_find_property 源码逻辑

**入口函数**：`of_parse_phandle()` / `of_find_property()`

**源码文件**: `drivers/of/base.c:293-520`

```c
// drivers/of/base.c:470-520 (of_parse_phandle 核心)
/**
 * of_parse_phandle - Resolve a phandle reference to a device_node pointer
 * @np: pointer to device node holding phandle property
 * @phandle_name: name of property holding a phandle value
 * @index: for properties holding a table of phandles, the index into the table
 */
struct device_node *of_parse_phandle(const struct device_node *np,
                                      const char *phandle_name,
                                      int index)
{
    struct of_phandle_args args;
    
    // 委托给 of_parse_phandle_with_args
    if (of_parse_phandle_with_args(np, phandle_name, NULL, 0, index, &args))
        return NULL;
    
    // 返回解析到的 device_node
    return args.np;
}

int of_parse_phandle_with_args(const struct device_node *np,
                                const char *list_name,
                                const char *cells_name,
                                int cell_count,
                                int index,
                                struct of_phandle_args *out_args)
{
    struct device_node *node = NULL;
    const __be32 *list;
    int size, cur_index = 0;
    u32 count = 0;
    
    // 读取 phandle 列表属性（如 clocks = <&cru CLK_UART0>）
    list = of_get_property(np, list_name, &size);
    if (!list)
        return -ENOENT;
    
    // 遍历列表，找到第 index 个 phandle
    while (size > 0) {
        int rc;
        
        // 解析一个 phandle 条目（含 phandle + args）
        rc = of_parse_phandle_with_args_map(np, list_name, cells_name,
                                             cell_count, cur_index, out_args);
        if (rc)
            return rc;
        
        if (cur_index == index) {
            // 找到目标 index
            return 0;
        }
        
        // 跳过当前条目，继续下一个
        of_node_put(out_args->np);
        cur_index++;
        // 更新 list 指针和 size
        // ...
    }
    
    return -ENOENT;
}
```

```c
// drivers/of/base.c:293-343 (of_find_property 核心)
struct property *of_find_property(const struct device_node *np,
                                   const char *name,
                                   int *lenp)
{
    struct property *pp;
    unsigned long flags;
    
    raw_spin_lock_irqsave(&devtree_lock, flags);
    // 遍历节点的属性链表
    pp = __of_find_property(np, name, lenp);
    raw_spin_unlock_irqrestore(&devtree_lock, flags);
    
    return pp;
}

static struct property *__of_find_property(const struct device_node *np,
                                            const char *name,
                                            int *lenp)
{
    struct property *pp;
    
    if (!np)
        return NULL;
    
    // 遍历 np->properties 链表
    for (pp = np->properties; pp; pp = pp->next) {
        if (of_prop_cmp(pp->name, name) == 0) {
            // 找到匹配属性
            if (lenp)
                *lenp = pp->length;
            return pp;
        }
    }
    
    return NULL;
}
```

**调用链**：
```
driver_probe()
  → of_parse_phandle(pdev->dev.of_node, "clocks", 0)
    → of_parse_phandle_with_args()
      → of_get_property(np, "clocks", &size)
        → of_find_property(np, "clocks")
          → __of_find_property()    // 遍历 properties 链表
      → 解析 phandle 值（如 0x04）
      → of_find_node_by_phandle(phandle)
        → 遍历全局 device_node 树，找 phandle 匹配的节点
      → 返回目标 device_node（如 &cru）
  → of_find_property(np, "compatible", &len)
    → __of_find_property()        // 遍历 properties 链表
      → 返回 property 结构（含 name/length/value）
```

**关键结构体**：
```c
// include/linux/of.h
struct of_phandle_args {
    struct device_node *np;       // 解析到的目标节点
    int args_count;               // 参数数量
    uint32_t args[MAX_PHANDLE_ARGS];  // 参数值（如 clock ID）
};

// 设备树中的 phandle 引用示例
// node1: controller@1000 {
//     #clock-cells = <1>;       // 引用时带1个参数
// };
// 
// node2: consumer@2000 {
//     clocks = <&node1 42>;      // phandle + 参数
// };
```

**面试常问点**：

- **Q1: of_parse_phandle 和 of_find_property 的使用场景区别？**
  - `of_find_property`: 读取节点的属性值（如 `compatible`、`reg`、`status`），返回 `struct property *`
  - `of_parse_phandle`: 解析跨节点引用（如 `clocks = <&cru CLK_UART0>`），返回目标 `struct device_node *`
  - 面试要点：phandle 是设备树的"指针"机制，实现节点间关联

- **Q2: of_parse_phandle_with_args 的 cells_name 和 cell_count 参数是什么意思？**
  - `cells_name`: 指向目标节点的一个属性名（如 `"#clock-cells"`），内核读取该属性值确定 phandle 后面跟几个参数
  - `cell_count`: 如果 `cells_name` 为 NULL，则使用此固定值
  - 面试要点：`#clock-cells = <1>` 表示引用 clock 时需要带 1 个参数（如 CLK_ID），`#gpio-cells = <2>` 表示引用 GPIO 时需要带 2 个参数（bank + offset）

- **Q3: 设备树属性查找为什么用链表而不是哈希表？**
  - 设备树节点属性数量通常很少（<20个），链表遍历的 O(N) 开销很小
  - 哈希表需要额外的内存和管理，对于属性访问这种低频操作不划算
  - 面试要点：内核设计遵循"简单即美"原则，只有当 profiling 证明有瓶颈时才优化

---

### 4.4 DTB 到 device_node 的内存布局

**内存布局分析**：

```
DTB 文件（bootloader 加载到内存）:
+------------------+ 0x0000
| fdt_header       |  (40 bytes)
|   magic=0xd00dfeed|
|   totalsize      |
|   off_dt_struct  | --> 结构块偏移
|   off_dt_strings | --> 字符串块偏移
+------------------+
| 内存保留块        |
+------------------+ off_dt_struct
| 结构块            |
|   FDT_BEGIN_NODE | 节点开始标记
|   node_name      | 节点名（如 "soc"）
|   FDT_PROP       | 属性标记
|   prop_len       | 属性值长度
|   nameoff        | 属性名在字符串块偏移
|   prop_value     | 属性值（如 <0x1>）
|   FDT_END_NODE   | 节点结束标记
|   FDT_NOP        | 填充
|   FDT_END        | 整个DTB结束
+------------------+ off_dt_strings
| 字符串块          |
|   "compatible\0" |
|   "reg\0"        |
|   "status\0"     |
+------------------+

内核解析后（device_node 树）:
+------------------+
| of_root          | --> 根 device_node
|   .name = ""     |
|   .child ----+    |
+-------------|----+
              v
+-------------|----+
| device_node |<--"soc"
|   .name="soc"    |
|   .properties -> |-> property["compatible"] = "simple-bus"
|   .child ----+   |-> property["#address-cells"] = <2>
|   .sibling --+   |-> property["ranges"]
+-------------|---+
              v
+-------------|----+
| device_node |<--"serial@fe680000"
|   .name="serial" |
|   .full_name=... |
|   .properties -> |-> property["compatible"] = "rockchip,rk3588-uart"
|   .parent      | |-> property["reg"] = <0x0 0xfe680000 0x0 0x100>
|   .sibling --+   |-> property["interrupts"] = <...>
+-------------|---+
              v
            NULL
```

**面试常问点**：

- **Q1: DTB 和 device_node 的内存占用比大概是多少？**
  - DTB 是紧凑二进制格式，通常几十 KB
  - 解析后的 device_node + property + 字符串在内核中展开，通常数倍于 DTB（因为指针、链表 overhead）
  - 面试要点：设备树大小不影响运行时性能，只影响 boot 时间（解析一次）

- **Q2: 为什么 device_node 树需要保留在内存中？不能解析完就释放吗？**
  - 运行时驱动需要通过 `of_find_node_by_path()`、`of_parse_phandle()` 查询设备树信息
  - 热插拔、overlay、runtime PM 都需要动态查询节点属性
  - 面试要点：设备树是"硬件数据库"，内核运行期间持续访问

- **Q3: FDT 中的 phandle 值（如 0x04）是如何映射到 device_node 指针的？**
  - `unflatten` 过程中，内核为每个节点分配 `device_node` 结构，并用一个全局数组/哈希表记录 `phandle → device_node *` 映射
  - `of_find_node_by_phandle()` 查询这个映射表，实现 phandle 到指针的快速转换
  - 面试要点：这个映射表是解析时构建的，O(1) 查询

---

## 5. 中断子系统核心源码

### 5.1 request_irq / request_threaded_irq 内部流程

**入口函数**：`request_irq()` / `request_threaded_irq()`

**源码文件**: `kernel/irq/manage.c:530-680`, `kernel/irq/manage.c:200-528`

```c
// kernel/irq/manage.c:530-570 (request_irq 封装)
/**
 * request_irq - Add a handler for an interrupt line
 * @irq: Interrupt line to allocate
 * @handler: Function to be called when the IRQ occurs.
 *           Primary handler for threaded interrupts
 * @flags: Interrupt type flags
 * @name: An ascii name for the claiming device
 * @dev_id: A cookie passed back to the handler function
 */
int request_irq(unsigned int irq, irq_handler_t handler,
                unsigned long flags, const char *name, void *dev_id)
{
    // request_irq 是 request_threaded_irq 的包装，没有 thread_fn
    return request_threaded_irq(irq, handler, NULL, flags, name, dev_id);
}
```

```c
// kernel/irq/manage.c:572-680 (request_threaded_irq 核心)
int request_threaded_irq(unsigned int irq, irq_handler_t handler,
                          irq_handler_t thread_fn,
                          unsigned long irqflags,
                          const char *devname, void *dev_id)
{
    struct irqaction *action;
    struct irq_desc *desc;
    int retval;
    
    // ========== 步骤1: 检查参数合法性 ==========
    if (!irq)
        return -EINVAL;
    if (!handler && !thread_fn)
        return -EINVAL;  // 必须至少提供一个 handler
    
    // ========== 步骤2: 获取 irq_desc ==========
    // irq_desc 是中断描述符，每个 HW IRQ 对应一个
    desc = irq_to_desc(irq);
    if (!desc)
        return -EINVAL;
    
    // ========== 步骤3: 分配 irqaction ==========
    action = kzalloc(sizeof(struct irqaction), GFP_KERNEL);
    if (!action)
        return -ENOMEM;
    
    // 填充 irqaction
    action->handler = handler;          // 主 handler（硬中断上下文）
    action->thread_fn = thread_fn;      // 线程化 handler（进程上下文）
    action->flags = irqflags;
    action->name = devname;
    action->dev_id = dev_id;
    
    // ========== 步骤4: 安装 irqaction 到 irq_desc ==========
    retval = __setup_irq(irq, desc, action);
    if (retval)
        kfree(action);
    
    return retval;
}
```

```c
// kernel/irq/manage.c:200-528 (__setup_irq 核心)
static int __setup_irq(unsigned int irq, struct irq_desc *desc,
                        struct irqaction *new)
{
    struct irqaction *old, **old_ptr;
    unsigned long flags, thread_mask = 0;
    int ret, nested, shared = 0;
    
    // 获取 irq_desc 锁
    raw_spin_lock_irqsave(&desc->lock, flags);
    
    // 检查是否已经有 handler（判断是否为共享中断）
    old = desc->action;
    if (old) {
        // 共享中断检查：新老 handler 都必须标记 IRQF_SHARED
        if (!((old->flags & new->flags) & IRQF_SHARED)) {
            raw_spin_unlock_irqrestore(&desc->lock, flags);
            return -EBUSY;
        }
        shared = 1;
    }
    
    // ==========  threaded irq: 创建内核线程 ==========
    if (new->thread_fn && !new->thread) {
        struct task_struct *t;
        
        // 创建 irq/irq-N 内核线程
        t = kthread_create(irq_thread, new, "irq/%d-%s", irq, new->name);
        if (IS_ERR(t)) {
            ret = PTR_ERR(t);
            goto out_unlock;
        }
        
        new->thread = t;
        // 线程先不运行，等中断触发后唤醒
        set_bit(IRQTF_DIED, &new->thread_flags);
    }
    
    // ========== 插入 irqaction 链表 ==========
    // desc->action 是链表头，共享中断时多个 action 串成链表
    if (!old) {
        // 第一个 handler
        desc->action = new;
    } else {
        // 共享中断：插入链表末尾
        do {
            old_ptr = &old->next;
            old = *old_ptr;
        } while (old);
        *old_ptr = new;
    }
    
    // ========== 配置中断硬件 ==========
    if (!shared) {
        // 独占中断：初始化 irq_chip 硬件
        irq_chip_set_defaults(desc->irq_data.chip);
        
        // 设置触发类型（上升沿/下降沿/电平）
        irq_setup_alt_chip(irq, desc);
        
        // 启动中断（unmask）
        if (new->flags & IRQF_TRIGGER_MASK)
            irq_set_trigger_type(irq, new->flags & IRQF_TRIGGER_MASK);
    }
    
    // 标记中断已安装
    irq_settings_set_can_autoenable(desc);
    
out_unlock:
    raw_spin_unlock_irqrestore(&desc->lock, flags);
    return ret;
}
```

**调用链**：
```
driver_probe()
  → request_irq(irq, xxx_handler, IRQF_SHARED, "xxx", dev)
    → request_threaded_irq(irq, handler, NULL, flags, name, dev_id)
      → irq_to_desc(irq)              // 获取 irq_desc
      → kzalloc(irqaction)           // 分配 action
      → __setup_irq()
        → raw_spin_lock(&desc->lock)
        → 检查共享中断标志
        → 如果 thread_fn 非空：kthread_create(irq_thread)
        → 插入 desc->action 链表
        → irq_set_trigger_type()      // 配置触发类型
        → raw_spin_unlock(&desc->lock)

中断发生
  → 硬件中断向量入口
    → handle_arch_irq()               // arch-specific
      → generic_handle_irq()
        → irq_desc[irq].handle_irq()  // 如 handle_level_irq()
          → irqflow_handler()
            → handle_irq_event()
              → 遍历 desc->action 链表
                → action->handler()    // 硬中断 handler（top half）
                  → 如果返回 IRQ_WAKE_THREAD
                    → wake_up_process(action->thread)
                      → irq_thread()  // 线程化 handler（bottom half）
                        → action->thread_fn()
```

**关键结构体**：
```c
// include/linux/interrupt.h
struct irqaction {
    irq_handler_t handler;          // 主 handler（硬中断上下文）
    void *dev_id;                    // 设备标识（共享中断时区分设备）
    void __percpu *percpu_dev_id;
    struct irqaction *next;         // 共享中断链表指针
    irq_handler_t thread_fn;        // 线程化 handler
    struct task_struct *thread;     // 内核线程结构
    struct irqaction *secondary;
    unsigned int irq;               // IRQ 号
    unsigned int flags;             // IRQF_* 标志
    unsigned long thread_flags;     // 线程标志
    unsigned long thread_mask;      // 线程掩码
    const char *name;               // 中断名（/proc/interrupts 显示）
    struct proc_dir_entry *dir;
} __randomize_layout;

// include/linux/irqdesc.h
struct irq_desc {
    struct irq_common_data irq_common_data;
    struct irq_data irq_data;       // chip/state 指针
    unsigned int __percpu *kstat_irqs;
    irq_flow_handler_t handle_irq;  // 中断流处理函数（如 handle_level_irq）
    struct irqaction *action;       // irqaction 链表头
    unsigned int status_use_accessors;
    unsigned int core_internal_state__do_not_mess_with_it;
    unsigned int depth;             // disable 嵌套深度
    unsigned int wake_depth;       // wake 嵌套深度
    unsigned int tot_count;
    unsigned int irq_count;         // 统计
    unsigned long last_unhandled;
    raw_spinlock_t lock;
    struct cpumask *percpu_enabled;
    const struct cpumask *percpu_affinity;
} __randomize_layout;
```

**面试常问点**：

- **Q1: request_irq 和 request_threaded_irq 的区别？**
  - `request_irq`: 传统中断，handler 在硬中断上下文运行，不可睡眠
  - `request_threaded_irq`: 支持线程化中断，handler 在硬中断中快速响应，thread_fn 在进程上下文执行，可以睡眠（如访问 I2C/SPI）
  - 面试要点：实时性要求高的用 `request_irq`，需要睡眠或耗时操作的用 `request_threaded_irq`

- **Q2: 共享中断（IRQF_SHARED）的实现原理？**
  - 多个设备共享同一物理中断线，每个设备注册一个 `irqaction`，通过 `next` 指针连成链表
  - 中断发生时，内核遍历链表，逐个调用 `handler`，设备通过 `dev_id` 判断是否是自己产生的中断
  - 面试要点：共享中断的每个 handler 必须返回 `IRQ_NONE` 或 `IRQ_HANDLED`。如果返回 `IRQ_HANDLED`，后续 handler 仍会被调用（遍历完整链表）

- **Q3: 为什么 threaded irq 要创建内核线程，而不是直接用 workqueue？**
  - 内核线程比 workqueue 更轻量，且绑定到特定 CPU，调度更可控
  - `irq_thread` 是专门设计的调度类，比普通进程有更高的响应优先级
  - 面试要点：threaded irq 是 "forced irq threading" 机制的一部分，可以通过 `irqflags` 或内核参数强制所有中断线程化

---

### 5.2 irq_domain 映射

**入口函数**：`irq_domain_add_tree()` / `irq_create_mapping()`

**源码文件**: `kernel/irq/irqdomain.c:290-620`

```c
// kernel/irq/irqdomain.c:290-340 (irq_domain_add_tree 核心)
/**
 * irq_domain_add_tree() - Allocate and register a revmap irq_domain.
 * @of_node: device tree node for this domain (NULL for legacy)
 * @ops: domain callbacks
 * @host_data: Controller private data pointer
 *
 * Allocates an irq_domain and registers it with the core.
 * For tree-based revmap (suitable for complex controllers like GIC).
 */
struct irq_domain *irq_domain_add_tree(struct device_node *of_node,
                                        const struct irq_domain_ops *ops,
                                        void *host_data)
{
    struct irq_domain *domain;
    
    // 分配 irq_domain
    domain = kzalloc(sizeof(*domain), GFP_KERNEL);
    if (!domain)
        return NULL;
    
    // 初始化树形 revmap（radix tree）
    INIT_RADIX_TREE(&domain->revmap_tree, GFP_ATOMIC);
    mutex_init(&domain->revmap_tree_mutex);
    
    // 设置参数
    domain->ops = ops;
    domain->host_data = host_data;
    domain->of_node = of_node_get(of_node);
    
    // 注册到全局 irq_domain_list
    irq_domain_register(domain);
    
    return domain;
}
```

```c
// kernel/irq/irqdomain.c:540-620 (irq_create_mapping 核心)
unsigned int irq_create_mapping(struct irq_domain *domain,
                                 irq_hw_number_t hwirq)
{
    struct device_node *of_node;
    int virq;
    
    // 检查是否已有映射
    // 先查 reverse map（hwirq → virq）
    virq = irq_find_mapping(domain, hwirq);
    if (virq)
        return virq;  // 已存在，直接返回
    
    // 分配新的 Linux IRQ 号（virq）
    // 从 irq_desc 数组中找一个空闲项
    virq = irq_domain_alloc_descs(-1, 1, hwirq, of_node_to_nid(of_node));
    if (virq <= 0)
        return 0;
    
    // 初始化 irq_desc
    // 设置 irq_chip、handler、domain 关联
    if (irq_domain_associate(domain, virq, hwirq)) {
        irq_free_desc(virq);
        return 0;
    }
    
    return virq;
}

static int irq_domain_associate(struct irq_domain *domain,
                                 unsigned int virq,
                                 irq_hw_number_t hwirq)
{
    struct irq_data *irq_data = irq_get_irq_data(virq);
    
    // 设置 irq_data 的 domain 和 hwirq
    irq_data->domain = domain;
    irq_data->hwirq = hwirq;
    
    // 插入 reverse map
    if (domain->ops->map)
        domain->ops->map(domain, virq, hwirq);
    
    // 将 virq → irq_data 映射加入 radix tree
    radix_tree_insert(&domain->revmap_tree, hwirq, irq_data);
    
    return 0;
}
```

**调用链**：
```
中断控制器初始化（如 GIC driver）
  → irq_domain_add_tree(of_node, &gic_irq_domain_ops, gic_data)
    → kzalloc(irq_domain)
    → INIT_RADIX_TREE(&domain->revmap_tree)
    → irq_domain_register()
      → list_add(&domain->link, &irq_domain_list)

设备驱动 probe（使用中断）
  → platform_get_irq(pdev, 0)
    → of_irq_get(pdev->dev.of_node, index)
      → of_irq_parse_one()           // 解析 interrupts 属性
      → irq_find_host()              // 找到对应 irq_domain
      → irq_create_mapping(domain, hwirq)
        → irq_find_mapping()         // 查 radix tree
        → irq_domain_alloc_descs()   // 分配 virq
        → irq_domain_associate()
          → domain->ops->map()       // 控制器特定的映射配置
          → radix_tree_insert()      // 建立 hwirq→virq 映射
        → return virq                // 返回 Linux IRQ 号

中断发生
  → 硬件发出 hwirq（如 GIC SPI 123）
    → GIC 驱动读取 IAR 寄存器，得到 hwirq
    → irq_find_mapping(domain, hwirq)
      → radix_tree_lookup(&domain->revmap_tree, hwirq)
      → 返回 virq
    → generic_handle_irq(virq)
```

**关键结构体**：
```c
// include/linux/irqdomain.h
struct irq_domain {
    struct list_head link;          // irq_domain_list 链表
    const char *name;               // domain 名（如 "GICv3"）
    const struct irq_domain_ops *ops;  // domain 操作
    void *host_data;                // 控制器私有数据
    struct device_node *of_node;    // 设备树节点
    
    unsigned int flags;
    
    // Reverse map（hwirq → virq）
    struct radix_tree_root revmap_tree;  // 树形映射（适合大量 IRQ）
    struct mutex revmap_tree_mutex;
    unsigned int revmap_size;        // 线性映射数组大小
    struct irq_data **revmap;        // 线性映射数组（适合少量连续 IRQ）
    unsigned int hwirq_max;         // 最大 hwirq
};

struct irq_domain_ops {
    int (*match)(struct irq_domain *d, struct device_node *node,
                 enum irq_domain_bus_token bus_token);
    int (*select)(struct irq_domain *d, struct irq_fwspec *fwspec,
                  enum irq_domain_bus_token bus_token);
    int (*map)(struct irq_domain *d, unsigned int virq,
               irq_hw_number_t hw);
    void (*unmap)(struct irq_domain *d, unsigned int virq);
    int (*xlate)(struct irq_domain *d, struct device_node *node,
                 const u32 *intspec, unsigned int intsize,
                 unsigned long *out_hwirq, unsigned int *out_type);
};
```

**面试常问点**：

- **Q1: 为什么需要 irq_domain？hwirq 和 virq 的区别？**
  - hwirq (hardware irq): 中断控制器看到的物理中断号（如 GIC 的 SPI 0~1019）
  - virq (virtual irq): Linux 内核统一管理的软件中断号（如 16~N），每个 `irq_desc` 的索引
  - irq_domain: 实现 hwirq → virq 的映射，因为不同中断控制器的 hwirq 空间可能重叠（如两个 GIC，各有一个 hwirq=10）
  - 面试要点：没有 irq_domain 的时代，hwirq 直接等于 virq，导致多中断控制器时冲突

- **Q2: irq_domain_add_tree 和 irq_domain_add_linear 的区别？**
  - `irq_domain_add_tree`: 使用 radix tree 管理映射，适合 hwirq 稀疏或范围大的场景（如 GIC，hwirq 可以到 1019）
  - `irq_domain_add_linear`: 使用数组管理映射，适合 hwirq 连续且数量少的场景（如 GPIO 中断，hwirq 0~31）
  - 面试要点：tree 查找 O(logN)，linear 查找 O(1)，根据场景选择

- **Q3: 设备树中的 interrupts = <GIC_SPI 333 IRQ_TYPE_LEVEL_HIGH> 如何映射到 virq？**
  - `of_irq_parse_one()` 解析 interrupts 属性，提取 `{type, hwirq, flags}`
  - `irq_find_host()` 根据节点找到对应的 `irq_domain`（通过父节点的 `interrupt-parent` 或 `interrupts-extended`）
  - `irq_create_mapping(domain, hwirq)` 建立映射，返回 virq
  - 面试要点：333 是 hwirq，最终驱动拿到的是 virq（如 56），调用 `request_irq(56, ...)`

---

### 5.3 irq_chip 操作集

**入口函数**：`irq_set_chip_and_handler_name()`

**源码文件**: `kernel/irq/chip.c:350-390`, `include/linux/irq.h`

```c
// kernel/irq/chip.c:350-390 (irq_set_chip_and_handler_name 核心)
void irq_set_chip_and_handler_name(unsigned int irq,
                                    struct irq_chip *chip,
                                    irq_flow_handler_t handle,
                                    const char *name)
{
    struct irq_desc *desc = irq_to_desc(irq);
    
    // 设置中断处理函数（如 handle_level_irq）
    irq_set_handler(irq, handle);
    
    // 设置 irq_chip（底层硬件操作）
    irq_set_chip(irq, chip);
    
    // 设置 chip 名（用于调试）
    if (name)
        desc->irq_data.chip->name = name;
}

void irq_set_chip(unsigned int irq, struct irq_chip *chip)
{
    struct irq_desc *desc = irq_to_desc(irq);
    unsigned long flags;
    
    raw_spin_lock_irqsave(&desc->lock, flags);
    
    // 设置 irq_data.chip 指针
    desc->irq_data.chip = chip;
    
    // 设置默认的 irq_chip 操作（如果 chip 未提供）
    irq_chip_set_defaults(chip);
    
    raw_spin_unlock_irqrestore(&desc->lock, flags);
}

void irq_set_handler(unsigned int irq, irq_flow_handler_t handle)
{
    struct irq_desc *desc = irq_to_desc(irq);
    unsigned long flags;
    
    raw_spin_lock_irqsave(&desc->lock, flags);
    
    // 设置 handle_irq 函数
    desc->handle_irq = handle;
    
    raw_spin_unlock_irqrestore(&desc->lock, flags);
}
```

```c
// include/linux/irq.h (irq_chip 核心结构)
struct irq_chip {
    const char *name;                           // chip 名
    unsigned int (*irq_startup)(struct irq_data *data);      // 启动
    void (*irq_shutdown)(struct irq_data *data);               // 关闭
    void (*irq_enable)(struct irq_data *data);               // 使能
    void (*irq_disable)(struct irq_data *data);              // 禁用
    void (*irq_ack)(struct irq_data *data);                   // 应答（edge）
    void (*irq_mask)(struct irq_data *data);                   // 屏蔽
    void (*irq_mask_ack)(struct irq_data *data);              // 屏蔽+应答
    void (*irq_unmask)(struct irq_data *data);                 // 解除屏蔽
    void (*irq_eoi)(struct irq_data *data);                   // 结束（level）
    int (*irq_set_affinity)(struct irq_data *data, 
                            const struct cpumask *dest, bool force);
    int (*irq_retrigger)(struct irq_data *data);              // 重新触发
    int (*irq_set_type)(struct irq_data *data, unsigned int flow_type);
    int (*irq_set_wake)(struct irq_data *data, unsigned int on);
    // ... 更多回调
};
```

**调用链**：
```
中断控制器初始化
  → irq_set_chip_and_handler_name(virq, &gic_chip, handle_fasteoi_irq, "GIC")
    → irq_set_handler(virq, handle_fasteoi_irq)
      → desc->handle_irq = handle_fasteoi_irq
    → irq_set_chip(virq, &gic_chip)
      → desc->irq_data.chip = &gic_chip
      → irq_chip_set_defaults()

enable_irq(virq)
  → irq_enable()
    → desc->irq_data.chip->irq_unmask(&desc->irq_data)
      → gic_unmask_irq()          // GIC 特定：写 GICD_ISENABLER

中断发生
  → handle_fasteoi_irq()
    → handle_irq_event()
      → 调用各驱动的 handler
    → desc->irq_data.chip->irq_eoi()  // EOI（End Of Interrupt）
      → gic_eoi_irq()             // 写 GICC_EOIR
```

**面试常问点**：

- **Q1: irq_chip 中的 irq_ack、irq_eoi、irq_mask 有什么区别？**
  - `irq_ack`: 应答中断（常用于 edge 触发），告诉控制器"我收到中断了"，通常清除 pending 状态
  - `irq_eoi`: 结束中断（常用于 level 触发），在处理完成后通知控制器可以发送下一个中断
  - `irq_mask`: 屏蔽中断，禁止该中断线再触发（通常在中断处理开始时调用，防止嵌套）
  - 面试要点：GICv2 用 `irq_mask_ack`（一步完成），GICv3 用 `irq_eoi`（分开处理）

- **Q2: 为什么 irq_set_chip_and_handler_name 要同时设置 chip 和 handler？**
  - `chip`: 控制硬件层面的中断使能/屏蔽/应答，是"中断控制器驱动"
  - `handler`: 控制中断流处理逻辑（如 level/edge 的处理差异），是"中断框架层"
  - 面试要点：chip 和 handler 是配合关系，同一 chip 可以搭配不同 handler（如 legacy 模式 vs 现代模式）

- **Q3: irq_chip 的 irq_set_affinity 是做什么的？**
  - 设置中断的 CPU 亲和性，将中断绑定到指定 CPU 或 CPU 集合
  - SMP 系统中重要：如网卡中断绑定到特定 CPU，避免缓存抖动；或分散到多个 CPU 实现负载均衡
  - 面试要点：`echo 02 > /proc/irq/123/smp_affinity` 就是调用这个回调

---

### 5.4 handle_level_irq / handle_edge_irq 处理差异

**入口函数**：`handle_level_irq()` / `handle_edge_irq()`

**源码文件**: `kernel/irq/chip.c:415-710`

```c
// kernel/irq/chip.c:533-590 (handle_level_irq 核心)
void handle_level_irq(struct irq_desc *desc)
{
    raw_spin_lock(&desc->lock);
    
    // 屏蔽当前中断（防止重入，直到 EOI）
    mask_irq(desc);
    
    // 标记正在处理
    desc->istate &= ~IRQS_REPLAY;
    
    // 如果中断已禁用或正在处理，返回
    if (unlikely(!desc->action || irqd_irq_disabled(&desc->irq_data))) {
        desc->istate |= IRQS_PENDING;
        goto out_unlock;
    }
    
    // 遍历 irqaction 链表，调用各 handler
    handle_irq_event(desc);
    
    // 解除屏蔽（unmask），允许下一个 level 中断
    unmask_irq(desc);
    
out_unlock:
    raw_spin_unlock(&desc->lock);
}
```

```c
// kernel/irq/chip.c:650-710 (handle_edge_irq 核心)
void handle_edge_irq(struct irq_desc *desc)
{
    raw_spin_lock(&desc->lock);
    
    // 检查是否已经有中断在处理（edge 可能嵌套）
    if (unlikely(irqd_irq_inprogress(&desc->irq_data))) {
        // 如果正在处理，设置 pending，等当前处理完再处理
        if (!irqd_irq_disabled(&desc->irq_data) &&
            desc->istate & IRQS_PENDING)
            mask_ack_irq(desc);
        goto out_unlock;
    }
    
    // 应答中断（清除 pending）
    desc->istate &= ~(IRQS_REPLAY | IRQS_WAITING);
    
    // 标记正在处理
    irqd_set(&desc->irq_data, IRQD_IRQ_INPROGRESS);
    raw_spin_unlock(&desc->lock);
    
    // 调用 handler（不解屏蔽，因为 edge 不会重入）
    handle_irq_event(desc);
    
    raw_spin_lock(&desc->lock);
    irqd_clear(&desc->irq_data, IRQD_IRQ_INPROGRESS);
    
    // 检查是否有 pending 的中断（处理期间新到的 edge）
    while (desc->istate & IRQS_PENDING) {
        desc->istate &= ~IRQS_PENDING;
        raw_spin_unlock(&desc->lock);
        
        // 再次调用 handler 处理 pending
        handle_irq_event(desc);
        
        raw_spin_lock(&desc->lock);
    }
    
out_unlock:
    raw_spin_unlock(&desc->lock);
}
```

```c
// kernel/irq/chip.c:415-470 (handle_fasteoi_irq - GIC 常用)
void handle_fasteoi_irq(struct irq_desc *desc)
{
    raw_spin_lock(&desc->lock);
    
    if (unlikely(irqd_irq_inprogress(&desc->irq_data))) {
        // 如果已经在处理，mask 并返回
        if (!irqd_irq_disabled(&desc->irq_data))
            mask_irq(desc);
        goto out;
    }
    
    desc->istate &= ~(IRQS_REPLAY | IRQS_WAITING);
    
    // 不 mask，直接处理
    if (unlikely(!desc->action || irqd_irq_disabled(&desc->irq_data))) {
        desc->istate |= IRQS_PENDING;
        goto out;
    }
    
    handle_irq_event(desc);
    
out:
    // 发送 EOI（End Of Interrupt）给中断控制器
    // 这会触发 priority drop 和 deactivation（GICv2）
    // 或只是 priority drop（GICv3，deactivation 由 CPU 接口自动处理）
    desc->irq_data.chip->irq_eoi(&desc->irq_data);
    raw_spin_unlock(&desc->lock);
}
```

**调用链**：
```
// Level 触发流程
硬件中断线保持高电平
  → CPU 进入异常向量
    → handle_arch_irq()
      → generic_handle_irq(virq)
        → desc->handle_irq()  // handle_level_irq
          → mask_irq()        // 屏蔽，防止重复触发
          → handle_irq_event()
            → 调用驱动 handler（读取设备，确认中断源）
          → unmask_irq()      // 解除屏蔽
            → 如果设备中断未清除，再次触发

// Edge 触发流程
硬件中断线产生上升沿
  → CPU 进入异常向量
    → generic_handle_irq(virq)
      → desc->handle_irq()  // handle_edge_irq
        → irq
_ack()         // 应答，清除 pending
        → irqd_set(INPROGRESS)
        → handle_irq_event()
          → 调用驱动 handler
        → 检查 IRQS_PENDING（处理期间是否新来 edge）
          → 如果有，再次 handle_irq_event()
        → irqd_clear(INPROGRESS)

// GIC FastEOI 流程（常用）
  → handle_fasteoi_irq()
    → 不自动 mask
    → handle_irq_event()
    → irq_eoi()              // 写 EOI 寄存器
      → GIC: priority drop + deactivation
    → 如果中断线仍 asserted（level），CPU 会立即再次进入中断
```

**面试常问点**：

- **Q1: handle_level_irq 和 handle_edge_irq 的核心区别？**
  - `handle_level_irq`: 先 mask（屏蔽），处理完再 unmask。如果设备中断未清除，unmask 后会立即再次触发。适合电平触发中断
  - `handle_edge_irq`: 先 ack（应答清除 pending），处理期间不解屏蔽。如果处理期间新来 edge，设置 IRQS_PENDING，处理完后再处理一次。适合边沿触发中断
  - `handle_fasteoi_irq`: 不自动 mask，处理完发送 EOI。适合 GIC 等现代中断控制器，依赖硬件的优先级管理

- **Q2: 为什么 level 触发要先 mask 再处理？**
  - 如果不 mask，中断线一直保持高电平，CPU 会在处理完第一次后立即再次进入中断，形成无限循环
  - mask 后，即使中断线仍 asserted，CPU 也不会响应，直到驱动清除中断源后 unmask
  - 面试要点：这是 level 触发的基本安全要求，驱动必须在 handler 中清除中断源

- **Q3: edge 触发是否也有 irq loss 风险？**
  - 有。如果两个 edge 到来时间间隔非常短，第一次 edge 正在处理时第二次 edge 到达，pending 位会被设置
  - `handle_edge_irq` 通过 `IRQS_PENDING` 标记检测这种情况，处理完第一次后会再次处理第二次
  - 但如果第三个 edge 在第二次处理期间到来，可能会丢失。面试要点：高速设备不适合用 edge 触发，应考虑电平触发或 MSI

---

## 附录：源码文件索引

| 主题 | 源码文件 | 行号范围 |
|------|---------|---------|
| alloc_chrdev_region | fs/char_dev.c | 246-275 |
| __register_chrdev_region | fs/char_dev.c | 121-245 |
| cdev_init / cdev_add | fs/char_dev.c | 396-454 |
| do_dentry_open | fs/open.c | 819-882 |
| vfs_read / vfs_write | fs/read_write.c | 562-614 |
| vfs_ioctl | fs/ioctl.c | 842-874 |
| do_mmap | fs/mmap.c | 157-231 |
| filp_close | fs/open.c | 882-908 |
| misc_register | drivers/char/misc.c | 255-291 |
| kobject_init_and_add | lib/kobject.c | 400-432 |
| kobject_add_internal | lib/kobject.c | 134-194 |
| kobject_create_and_add | lib/kobject.c | 591-619 |
| sysfs_create_group | fs/sysfs/group.c | 79-123 |
| sysfs_create_file | fs/sysfs/file.c | 566-594 |
| kobj_sysfs_ops | lib/kobject.c | 742-777 |
| dev_attr_show/store | drivers/base/core.c | 1960-1995 |
| platform_driver_register | drivers/base/platform.c | 598-622 |
| platform_drv_probe/remove | drivers/base/platform.c | 552-596 |
| platform_driver_probe | drivers/base/platform.c | 624-664 |
| platform_match | drivers/base/platform.c | 141-246 |
| platform_match_id | drivers/base/platform.c | 116-139 |
| of_match_device | drivers/of/device.c | 52-79 |
| of_match_node | drivers/of/base.c | 901-921 |
| of_device_is_compatible | drivers/of/base.c | 223-271 |
| platform_device_register | drivers/base/platform.c | 387-416 |
| platform_device_add | drivers/base/platform.c | 330-385 |
| platform_device_alloc | drivers/base/platform.c | 488-525 |
| unflatten_device_tree | drivers/of/fdt.c | 232-280 |
| unflatten_dt_node | drivers/of/fdt.c | 150-230 |
| of_platform_populate | drivers/of/platform.c | 653-712 |
| of_platform_bus_create | drivers/of/platform.c | 548-651 |
| of_platform_device_create | drivers/of/platform.c | 178-245 |
| of_platform_default_populate_init | drivers/of/platform.c | 714-740 |
| of_parse_phandle | drivers/of/base.c | 470-520 |
| of_find_property | drivers/of/base.c | 293-343 |
| request_irq | kernel/irq/manage.c | 530-570 |
| request_threaded_irq | kernel/irq/manage.c | 572-680 |
| __setup_irq | kernel/irq/manage.c | 200-528 |
| irq_domain_add_tree | kernel/irq/irqdomain.c | 290-340 |
| irq_create_mapping | kernel/irq/irqdomain.c | 540-620 |
| irq_domain_associate | kernel/irq/irqdomain.c | 540-620 |
| irq_set_chip_and_handler_name | kernel/irq/chip.c | 350-390 |
| handle_level_irq | kernel/irq/chip.c | 533-590 |
| handle_edge_irq | kernel/irq/chip.c | 650-710 |
| handle_fasteoi_irq | kernel/irq/chip.c | 415-470 |

---

> **文档结束** — Part 2a 核心源码走读（约 1500 行 Markdown）

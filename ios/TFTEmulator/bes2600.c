/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * BES2600 —— BESTECHNIC BES2600 最小机模（九号 d2x 彩屏仪表 A7 核）
 *
 * 参考 E80MK2 调试台的 BES2600 机模，在 iOS 进程内模拟双核及 AP 服务。
 *
 * 已核实的装载地图（两个镜像都有 4 字节大端长度头，需去掉）：
 *   nuttx_a7_psram_xip.bin[4:] → 0x34100000（XIP，4.46 MB - 4）
 *   nuttx_a7.bin[4:]          → 0x38000000（PSRAM 常驻 ramfunc + .data；由 veneer 目标反推）
 *   复位入口                  → 0x341145E0（arm_head.S：读 MPIDR，主核继续、副核 wfe 等待）
 *   VBAR                      → 0x34100000（向量表在 0x34100000，第 0 项字面量 = 复位入口）
 *   0x20000000                SRAM（64 MB）
 *   0x38000000..0x38C00000    数据/堆/栈/页表（页表 0x387bc000、主栈 0x38500120 都在这）
 *
 * 镜像和共享内存仅由宿主进程提供，固件启动时自行清零 .bss 并建立页表。
 */

#include "qemu/osdep.h"
#include "qemu/units.h"
#include "qemu/log.h"
#include "qapi/error.h"
#include "hw/core/boards.h"
#include "hw/arm/machines-qom.h"
#include "hw/core/sysbus.h"
#include "hw/core/qdev-properties.h"
#include "hw/core/cpu.h"
#include "system/system.h"
#include "system/address-spaces.h"
#include "system/reset.h"
#include "target/arm/cpu.h"
#include "target/arm/arm-powerctl.h"
#include "hw/cpu/a15mpcore.h"
#include "exec/memop.h"
#include "hw/core/irq.h"
#include "qemu/timer.h"
#include "tft_ap.h"
#include "tft_board.h"
#include "tft_qemu.h"


/*
 * 兜底外设：覆盖整个 4GB、最低优先级。任何没被真模型/RAM 覆盖的地址都落到这里，
 * 不再产生外部中止（否则固件早期 VBAR=0，异常一触发就在 0x0c/0x10 无限 Prefetch Abort）。
 */
typedef struct BesCatchAll {
    GHashTable *regs;        /* addr -> val */
} BesCatchAll;

static uint64_t bes_ca_read(void *opaque, hwaddr addr, unsigned size)
{
    BesCatchAll *c = opaque;
    uint64_t v = (uintptr_t)g_hash_table_lookup(c->regs, (gpointer)(uintptr_t)(addr & ~3ULL));
    v >>= (addr & 3) * 8;
    if (size < 8) {
        v &= (1ULL << (size * 8)) - 1;
    }
    return v;
}

static void bes_ca_write(void *opaque, hwaddr addr, uint64_t val, unsigned size)
{
    BesCatchAll *c = opaque;
    gpointer key = (gpointer)(uintptr_t)(addr & ~3ULL);
    uint32_t old = (uintptr_t)g_hash_table_lookup(c->regs, key);
    unsigned sh = (addr & 3) * 8;
    uint32_t mask = (size >= 4) ? 0xFFFFFFFFu : (((1u << (size * 8)) - 1) << sh);
    uint32_t nv = (old & ~mask) | (((uint32_t)val << sh) & mask);
    if (g_hash_table_size(c->regs) < 65536 || g_hash_table_contains(c->regs, key)) {
        g_hash_table_insert(c->regs, key, (gpointer)(uintptr_t)nv);
    }
}

static const MemoryRegionOps bes_ca_ops = {
    .read = bes_ca_read,
    .write = bes_ca_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 1, .max_access_size = 4 },
    .impl  = { .min_access_size = 1, .max_access_size = 4 },
};

#define BES_XIP_BASE    0x34100000ULL
#define BES_XIP_SIZE    (8 * MiB)
#define BES_DATA_BASE   0x38000000ULL
#define BES_DATA_SIZE   (16 * MiB)       /* 覆盖 0x387bc000 页表 / 0x38500120 栈 */
#define BES_SRAM_BASE   0x20000000ULL
#define BES_SRAM_SIZE   (64 * MiB)
#define BES_FB_BASE     0x50000000ULL
#define BES_FB_SIZE     (2 * MiB)

#define BES_RESET_PC    0x341145E0ULL
#define BES_STACK_TOP   0x20F00000ULL

#define BES_GIC_BASE    0x58300000ULL
#define BES_GIC_NUM_IRQ 256
#define BES_MAX_CPUS    2
/* transq id1 中断：0x53(83) = 对端块(0x40012000) 的 remote_irq（收消息 + 发送完成）；
   0x52(82) = 本端块的 local_irq（目前未见用到，不接）。 */
#define BES_TRANSQ_RX_IRQ 83

typedef struct Bes2600State {
    MachineState parent;
    ARMCPU *cpu;            /* CPU0 */
    DeviceState *gic;
    DeviceState *timer[2];
    MemoryRegion sgir;
    bool cpu_started[BES_MAX_CPUS];
    MemoryRegion xip;
    MemoryRegion data;
    MemoryRegion sram;
    MemoryRegion framebuffer;
    BesCatchAll *peripherals;
    struct BesLcdc *lcd;
    struct BesTransq *mailbox;
    TFTAP *ap;
    QEMUTimer *poll;
} Bes2600State;


/*
 * transq 邮箱（BES hal_transq，A7 用 id=1）。由固件反汇编得到，分两个寄存器块：
 *
 * 本端块 0x58004000（A7 发送）：
 *   +0x000 控制（open 写 5/7）     +0x008 发送置位（写 1<<slot）
 *   +0x030+slot*8 / +0x034+slot*8   发送 (addr,len)（rptun 只当"踢一下"，内容为 0）
 * 对端块 0x40012000（A7 接收，hal_transq_remote_irq_handler / rx_first / rx_next）：
 *   +0x004 中断使能   +0x200 原始状态（写 1 清）   +0x204 = 原始 & 使能
 *   bit0..15  = AP 发来的消息槽；bit16..31 = A7 发送槽 0..15 的"发送完成"
 *   +0x230+slot*8 / +0x234+slot*8   AP 发来的 (addr,len)
 *   掩码依据：运行时表 0x380fe458 = {txdone 0xffff0000, 0, rx 0x0000ffff, 0}
 */
#define BES_TRANSQ_LOCAL  0x58004000ULL
#define BES_TRANSQ_REMOTE 0x40012000ULL

typedef struct BesTransq {
    uint32_t local[0x400];
    uint32_t remote[0x400];
    unsigned next_rx;
    qemu_irq rx_irq;
} BesTransq;

#define TQ_EN   (0x004 / 4)
#define TQ_RAW  (0x200 / 4)
#define TQ_MIS  (0x204 / 4)

static void bes_transq_update(BesTransq *t)
{
    t->remote[TQ_MIS] = t->remote[TQ_RAW] & t->remote[TQ_EN];
    qemu_set_irq(t->rx_irq, t->remote[TQ_MIS] != 0);
}

static uint64_t bes_tq_local_read(void *opaque, hwaddr addr, unsigned size)
{
    BesTransq *t = opaque;
    uint32_t v = t->local[(addr & 0xfff) / 4];
    qemu_log_mask(LOG_UNIMP, "bes.transq: L R [%#05" HWADDR_PRIx "] -> %#x\n", addr, v);
    return v;
}

static void bes_tq_local_write(void *opaque, hwaddr addr, uint64_t val, unsigned size)
{
    BesTransq *t = opaque;
    qemu_log_mask(LOG_UNIMP, "bes.transq: L W [%#05" HWADDR_PRIx "] <- %#" PRIx64 "\n",
                  addr, val);
    if (addr == 0x008) {
        bes_transq_update(t);
        return;
    }
    t->local[(addr & 0xfff) / 4] = val;
}

static uint64_t bes_tq_remote_read(void *opaque, hwaddr addr, unsigned size)
{
    BesTransq *t = opaque;
    uint32_t v = t->remote[(addr & 0xfff) / 4];
    qemu_log_mask(LOG_UNIMP, "bes.transq: R R [%#05" HWADDR_PRIx "] -> %#x\n", addr, v);
    return v;
}

static void bes_tq_remote_write(void *opaque, hwaddr addr, uint64_t val, unsigned size)
{
    BesTransq *t = opaque;
    qemu_log_mask(LOG_UNIMP, "bes.transq: R W [%#05" HWADDR_PRIx "] <- %#" PRIx64 "\n",
                  addr, val);
    switch (addr) {
    case 0x200:                                 /* 写 1 清 */
        t->remote[TQ_RAW] &= ~(uint32_t)val;
        break;
    case 0x204:
        break;                                  /* 只读 */
    default:
        t->remote[(addr & 0xfff) / 4] = val;
        break;
    }
    bes_transq_update(t);
}

static const MemoryRegionOps bes_tq_local_ops = {
    .read = bes_tq_local_read,
    .write = bes_tq_local_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
};

static const MemoryRegionOps bes_tq_remote_ops = {
    .read = bes_tq_remote_read,
    .write = bes_tq_remote_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
};

/*
 * LCDC 显示控制器 @ 0x58100000，IRQ 95（hal_lcdc_irqn）。由 hal_lcdc_* 反汇编：
 *   +0x1c0 中断使能（帧完成 bit21，或 bit22——取决于固件内一个模式字节）
 *   +0x1c4 中断状态（读）；hal_lcdc_*_irqstat_clr 写 0 清除
 *   bit23 = vsync；bit27 = framedone_irq0；0x44000000 = irq1
 *   +0x0f4 图层 0 扫描起址，+0x0f0 尺寸 0x035601e0 = 480x854，+0x0fc 跨度 1440
 * 其余寄存器按寄存器文件处理。用 60Hz 虚拟时钟定时器模拟扫描：每帧置 bit21|22|23|27，
 * 按使能拉中断——boot_animation 的 FBIO_WAITFORVSYNC 靠它唤醒。
 */
#define BES_LCDC_BASE   0x58100000ULL
#define BES_LCDC_IRQ    95
#define LCDC_SIZE       (0xf0 / 4)
#define LCDC_ADDRESS    (0xf4 / 4)
#define LCDC_STRIDE     (0xfc / 4)
#define LCDC_IRQ_EN     (0x1c0 / 4)
#define LCDC_IRQ_ST     (0x1c4 / 4)
#define LCDC_FRAME_BITS ((1u << 21) | (1u << 22) | (1u << 23) | (1u << 27))  /* bit27=framedone_irq0：lcd_irq 才会走 fb_notify_vsync */

typedef struct BesLcdc {
    uint32_t regs[0x400];
    qemu_irq irq;
    QEMUTimer *timer;
    const uint8_t *psram;
} BesLcdc;

static void bes_lcdc_update(BesLcdc *l)
{
    qemu_set_irq(l->irq, (l->regs[LCDC_IRQ_ST] & l->regs[LCDC_IRQ_EN]) != 0);
}

static void bes_lcdc_tick(void *opaque)
{
    BesLcdc *l = opaque;
    l->regs[LCDC_IRQ_ST] |= LCDC_FRAME_BITS;
    bes_lcdc_update(l);
    timer_mod(l->timer, qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + NANOSECONDS_PER_SECOND / 60);
}

static uint64_t bes_lcdc_read(void *opaque, hwaddr addr, unsigned size)
{
    BesLcdc *l = opaque;
    return l->regs[(addr & 0xfff) / 4];
}

static void bes_lcdc_write(void *opaque, hwaddr addr, uint64_t val, unsigned size)
{
    BesLcdc *l = opaque;
    unsigned r = (addr & 0xfff) / 4;
    if (r == LCDC_IRQ_ST) {
        l->regs[r] &= val;          /* 固件写 0 清除 */
    } else {
        l->regs[r] = val;
        /* The A7 rotates its drawing surface into a pair of portrait scanout
         * buffers. A page flip is the only point at which all rows are ready. */
        if (r == LCDC_ADDRESS && l->regs[LCDC_SIZE] == (TFT_LCD_WIDTH << 16 | TFT_LCD_HEIGHT) &&
            l->regs[LCDC_STRIDE] == TFT_LCD_HEIGHT * 3 && val >= BES_DATA_BASE &&
            val - BES_DATA_BASE <= BES_DATA_SIZE - TFT_LCD_WIDTH * TFT_LCD_HEIGHT * 3) {
            tft_display_update(l->psram + (val - BES_DATA_BASE));
        }
    }
    bes_lcdc_update(l);
}

static const MemoryRegionOps bes_lcdc_ops = {
    .read = bes_lcdc_read,
    .write = bes_lcdc_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
};

#define TYPE_BES2600_MACHINE MACHINE_TYPE_NAME("bes2600")
OBJECT_DECLARE_SIMPLE_TYPE(Bes2600State, BES2600_MACHINE)

static void bes_ring(void *opaque)
{
    BesTransq *t = opaque;
    unsigned slot = t->next_rx;
    if (t->remote[TQ_RAW] & (1u << slot)) return;
    t->next_rx = (slot + 1) % 16;
    t->remote[TQ_RAW] |= 1u << slot;
    bes_transq_update(t);
}

/* Both virtual CPUs run on one TCG worker. Service RPMsg between instructions. */
static void bes_poll_cpu(CPUState *cpu, run_on_cpu_data data)
{
    Bes2600State *s = data.host_ptr;
    if (!s->ap) return;
    tft_ap_poll(s->ap);
    timer_mod(s->poll, qemu_clock_get_ms(QEMU_CLOCK_VIRTUAL) + 3);
}

static void bes_poll(void *opaque)
{
    Bes2600State *s = opaque;
    async_run_on_cpu(CPU(s->cpu), bes_poll_cpu, RUN_ON_CPU_HOST_PTR(s));
}

void tft_board_clear(void)
{
    Bes2600State *s = BES2600_MACHINE(current_machine);
    timer_del(s->poll);
    tft_ap_free(s->ap);
    s->ap = NULL;
    memset(s->mailbox->local, 0, sizeof(s->mailbox->local));
    memset(s->mailbox->remote, 0, sizeof(s->mailbox->remote));
    s->mailbox->remote[TQ_EN] = UINT32_MAX;
    s->mailbox->next_rx = 0;
    bes_transq_update(s->mailbox);
    memset(s->lcd->regs, 0, sizeof(s->lcd->regs));
    bes_lcdc_update(s->lcd);
    g_hash_table_remove_all(s->peripherals->regs);
    /* DARWIN's MADV_DONTNEED alone need not clear the previous guest. */
    MemoryRegion *regions[] = {&s->xip, &s->data, &s->sram, &s->framebuffer};
    for (unsigned i = 0; i < ARRAY_SIZE(regions); ++i) {
        void *ram = memory_region_get_ram_ptr(regions[i]);
        size_t size = memory_region_size(regions[i]);
        memset(ram, 0, size);
        madvise(ram, size, MADV_DONTNEED);
    }
}

bool tft_board_boot(const uint8_t *xip, size_t xip_size, const uint8_t *data, size_t data_size, bool play_intro)
{
    Bes2600State *s = BES2600_MACHINE(current_machine);
    if (xip_size > BES_XIP_SIZE || data_size > BES_DATA_SIZE) return false;
    uint8_t *psram = memory_region_get_ram_ptr(&s->data);
    memcpy(memory_region_get_ram_ptr(&s->xip), xip, xip_size);
    memcpy(psram, data, data_size);
    s->ap = tft_ap_new(psram, BES_DATA_SIZE, bes_ring, s->mailbox, play_intro);
    if (!s->ap) return false;
    timer_mod(s->poll, qemu_clock_get_ms(QEMU_CLOCK_VIRTUAL) + 3);
    return true;
}

static uint64_t bes_sgir_read(void *opaque, hwaddr addr, unsigned size)
{
    return 0;   /* GICD_SGIR 只写 */
}

static void bes_sgir_write(void *opaque, hwaddr addr, uint64_t val, unsigned size)
{
    Bes2600State *s = opaque;
    /* a15mpcore 的 mmio 0 是容器，dispatch 不会下发到子区域；直接拿内部 GIC 的 GICD 区 */
    Object *gic = object_resolve_path_component(OBJECT(s->gic), "gic");
    MemoryRegion *dist = sysbus_mmio_get_region(SYS_BUS_DEVICE(gic), 0);
    unsigned filter = (val >> 24) & 3, targets = (val >> 16) & 0xff;
    int self = current_cpu ? current_cpu->cpu_index : 0;

    if (filter == 1) {
        targets = 0xff & ~(1u << self);
    } else if (filter == 2) {
        targets = 0;
    }
    for (int n = 1; n < s->parent.smp.cpus; n++) {
        if ((targets & (1u << n)) && !s->cpu_started[n]) {
            s->cpu_started[n] = true;
            qemu_log_mask(LOG_UNIMP, "bes2600: CPU%d 收到 SGI%u，上电 @ %#llx\n",
                          n, (unsigned)(val & 0xf), BES_RESET_PC);
            arm_set_cpu_on(n, BES_RESET_PC, 0, 3, false);
        }
    }
    /* 转发给真正的 GIC 分发器 */
    memory_region_dispatch_write(dist, 0xf00, val, MO_32,
                                 MEMTXATTRS_UNSPECIFIED);
}

static const MemoryRegionOps bes_sgir_ops = {
    .read = bes_sgir_read,
    .write = bes_sgir_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
};

static void bes2600_reset(void *opaque)
{
    Bes2600State *s = opaque;
    for (int i = 0; i < s->parent.smp.cpus; ++i) cpu_reset(qemu_get_cpu(i));
    memset(s->cpu_started, 0, sizeof(s->cpu_started));
    s->cpu->env.cp15.cpacr_el1 = 0x00F00000;  /* CP10/CP11，复位早期就有 vpush */
    s->cpu->env.regs[15] = BES_RESET_PC;   /* r15 = PC */
    s->cpu->env.regs[13] = BES_STACK_TOP;  /* r13 = SP */
}

static void bes2600_init(MachineState *machine)
{
    Bes2600State *s = BES2600_MACHINE(machine);
    MemoryRegion *sysmem = get_system_memory();

    int ncpu = machine->smp.cpus;

    for (int n = 0; n < ncpu; n++) {
        Object *o = object_new(machine->cpu_type);
        object_property_set_int(o, "reset-cbar", BES_GIC_BASE, &error_abort);
        if (n > 0) {
            /* 副核等 SGI 再上电，见 bes_sgir_write() */
            object_property_set_bool(o, "start-powered-off", true, &error_abort);
        }
        qdev_realize(DEVICE(o), NULL, &error_fatal);
        object_unref(o);
    }
    s->cpu = ARM_CPU(qemu_get_cpu(0));

    memory_region_init_ram(&s->xip, NULL, "bes2600.xip", BES_XIP_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, BES_XIP_BASE, &s->xip);

    memory_region_init_ram(&s->data, NULL, "bes2600.data", BES_DATA_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, BES_DATA_BASE, &s->data);

    memory_region_init_ram(&s->sram, NULL, "bes2600.sram", BES_SRAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, BES_SRAM_BASE, &s->sram);

    memory_region_init_ram(&s->framebuffer, NULL, "bes2600.fb", BES_FB_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, BES_FB_BASE, &s->framebuffer);

    /* 兜底：全 4GB、优先级最低 */
    {
        BesCatchAll *c = g_new0(BesCatchAll, 1);
        s->peripherals = c;
        MemoryRegion *mr = g_new0(MemoryRegion, 1);
        c->regs = g_hash_table_new(g_direct_hash, g_direct_equal);
        memory_region_init_io(mr, NULL, &bes_ca_ops, c, "bes2600.periph", 1ULL << 32);
        memory_region_add_subregion_overlap(sysmem, 0, mr, -1000);
    }

    /* 0x58000000：异常向量重映射（+0x80 写 0xcafe0001/0 解锁/上锁，+0x20..+0x3c 向量地址），
       由兜底寄存器文件承接即可。
       0x58002000 / 0x58003000：SP804 兼容定时器（+4 Value 倒计数，+8 Control=0x82）。
       timer0 = 慢定时器（32 kHz，BES SDK 惯例，未精确确认），只做自由计数/延时；
       timer1 = 快定时器 = 系统时钟/4：0x38030058 处全局变量 = 24 MHz → 6 MHz，
                其通道 2（+0x20）是 NuttX tickless 单次定时器，装载值≈59651≈10ms 节拍。
                中断 = GIC IRQ 88（配好 timer1 后立刻使能的 SPI）。
       IRQ 61 是 0x58001000 SP805 看门狗的中断（优先级 0），不接、不模拟复位。 */
    {
        static const struct { hwaddr base; uint32_t freq; } tmr[] = {
            { 0x58002000, 32000 }, { 0x58003000, 6000000 },
        };
        for (int i = 0; i < ARRAY_SIZE(tmr); i++) {
            DeviceState *d = qdev_new("sp804");
            qdev_prop_set_uint32(d, "freq0", tmr[i].freq);
            qdev_prop_set_uint32(d, "freq1", tmr[i].freq);
            sysbus_realize_and_unref(SYS_BUS_DEVICE(d), &error_fatal);
            sysbus_mmio_map(SYS_BUS_DEVICE(d), 0, tmr[i].base);
            s->timer[i] = d;
        }
    }

    /* 0x4000a000：SPI（hal_spi / hal_spiphy，BES 用来写模拟/PHY 寄存器），PL022 兼容：
       CR0/CR1(+4, bit1=SSE, bit7..10=片选)/DR(+8)/SR(+0xc, bit1=TNF)/CPSR/…/ICR(+0x20)/DMACR(+0x24)。
       +0x88 等 BES 扩展寄存器 PL022 模型会忽略。 */
    sysbus_create_simple("pl022", 0x4000a000, NULL);

    /* GIC-400（a15mpcore_priv 封装）@ 0x58300000：GICD=+0x1000，GICC=+0x2000。
       证据：up_cpu_pause() 往 0x58301000+0xf00（GICD_SGIR）写 SGI。
       a15mpcore_priv 会自动把各核 generic timer 接到 PPI。 */
    {
        DeviceState *d = qdev_new(TYPE_A15MPCORE_PRIV);
        SysBusDevice *b = SYS_BUS_DEVICE(d);
        qdev_prop_set_uint32(d, "num-cpu", ncpu);
        qdev_prop_set_uint32(d, "num-irq", BES_GIC_NUM_IRQ);
        sysbus_realize_and_unref(b, &error_fatal);
        sysbus_mmio_map(b, 0, BES_GIC_BASE);
        for (int n = 0; n < ncpu; n++) {
            DeviceState *cd = DEVICE(qemu_get_cpu(n));
            sysbus_connect_irq(b, n, qdev_get_gpio_in(cd, ARM_CPU_IRQ));
            sysbus_connect_irq(b, n + ncpu, qdev_get_gpio_in(cd, ARM_CPU_FIQ));
            sysbus_connect_irq(b, n + 2 * ncpu, qdev_get_gpio_in(cd, ARM_CPU_VIRQ));
            sysbus_connect_irq(b, n + 3 * ncpu, qdev_get_gpio_in(cd, ARM_CPU_VFIQ));
        }
        s->gic = d;

        /* LCDC */
        {
            BesLcdc *l = g_new0(BesLcdc, 1);
            s->lcd = l;
            l->psram = memory_region_get_ram_ptr(&s->data);
            MemoryRegion *mr = g_new0(MemoryRegion, 1);
            l->irq = qdev_get_gpio_in(d, BES_LCDC_IRQ - 32);
            memory_region_init_io(mr, NULL, &bes_lcdc_ops, l, "bes2600.lcdc", 0x1000);
            memory_region_add_subregion(sysmem, BES_LCDC_BASE, mr);
            l->timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, bes_lcdc_tick, l);
            timer_mod(l->timer, qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + NANOSECONDS_PER_SECOND / 60);
        }

        /* transq 邮箱 */
        {
            BesTransq *t = g_new0(BesTransq, 1);
            s->mailbox = t;
            MemoryRegion *mr = g_new0(MemoryRegion, 1);
            t->remote[TQ_EN] = 0xffffffff;   /* 复位值：全部使能（固件只 bic/orr，从不初始化） */
            t->rx_irq = qdev_get_gpio_in(d, BES_TRANSQ_RX_IRQ - 32);
            MemoryRegion *mr2 = g_new0(MemoryRegion, 1);
            memory_region_init_io(mr, NULL, &bes_tq_local_ops, t, "bes2600.transq-local", 0x1000);
            memory_region_add_subregion(sysmem, BES_TRANSQ_LOCAL, mr);
            memory_region_init_io(mr2, NULL, &bes_tq_remote_ops, t, "bes2600.transq-remote",
                                  0x1000);
            memory_region_add_subregion(sysmem, BES_TRANSQ_REMOTE, mr2);
        }
        /* a15mpcore 的 gpio_in[n] = GIC 中断号 n+32 */
        sysbus_connect_irq(SYS_BUS_DEVICE(s->timer[1]), 0, qdev_get_gpio_in(d, 88 - 32));

        /* 叠在 GICD_SGIR 上的转发寄存器：真机副核停在 arm_head 的 wfe，等 up_cpu_start()
           发 SGI 唤醒；QEMU 的 wfe 不真等，所以副核上电即关，在这里收到发给它的 SGI 时
           才从复位入口拉起，然后照常把 SGI 转给 GIC。 */
        memory_region_init_io(&s->sgir, OBJECT(machine), &bes_sgir_ops, s,
                              "bes2600.gicd-sgir", 4);
        memory_region_add_subregion_overlap(sysmem, BES_GIC_BASE + 0x1000 + 0xf00,
                                            &s->sgir, 10);
    }

    s->poll = timer_new_ms(QEMU_CLOCK_VIRTUAL, bes_poll, s);

    qemu_register_reset(bes2600_reset, s);
    bes2600_reset(s);
}

static void bes2600_machine_init(MachineClass *mc)
{
    mc->desc = "BESTECHNIC BES2600 (Ninebot d2x TFT dashboard)";
    mc->init = bes2600_init;
    mc->default_cpu_type = ARM_CPU_TYPE_NAME("cortex-a7");
    mc->default_ram_size = 0;
    mc->max_cpus = BES_MAX_CPUS;
    mc->default_cpus = BES_MAX_CPUS;   /* 固件是 NuttX SMP（up_cpu_pause 等 CPU1 应答） */
    mc->no_parallel = 1;
    mc->no_floppy = 1;
}

DEFINE_MACHINE_EXTENDED("bes2600", MACHINE, Bes2600State,
                       bes2600_machine_init, false, arm_machine_interfaces)

#include <config.h>
#include <stdint.h>
#include <util.h>
#include <machine/io.h>
#include <plat/machine/devices_gen.h>

#define PSTORE_SIG 0x43474244u
#include <fogona_reset_trace.h>
#define PSTORE_LIMIT (FG_HISTORY_OFFSET - 16u)

#ifdef CONFIG_PRINTING
static void pstore_raw_putc(unsigned char c)
{
    volatile uint32_t *hdr = (volatile uint32_t *)UART_PPTR;
    volatile uint8_t *data = (volatile uint8_t *)(UART_PPTR + 12);
    uint32_t n = hdr[2];
    if (hdr[0] != PSTORE_SIG || n >= PSTORE_LIMIT) {
        n = 0;
    }
    data[n] = c;
    __asm__ volatile("dmb ishst" ::: "memory");
    hdr[1] = n + 1;
    hdr[2] = n + 1;
    hdr[0] = PSTORE_SIG;
}

static void pstore_raw_puts(const char *s)
{
    while (*s) pstore_raw_putc((unsigned char)*s++);
}

static void pstore_raw_hex(const char *label, uint64_t v)
{
    static const char d[] = "0123456789abcdef";
    pstore_raw_puts(label);
    pstore_raw_puts("0x");
    int st = 0;
    for (int sh = 60; sh >= 0; sh -= 4) {
        unsigned x = (unsigned)((v >> sh) & 15u);
        if (x || st || sh == 0) { pstore_raw_putc((unsigned char)d[x]); st = 1; }
    }
    pstore_raw_putc('\n');
}

static void dump_gic_timer_state(void)
{
    uint64_t mpidr = 0, daif = 0, cntv_ctl = 0, cntv_tval = 0, cntp_ctl = 0, cntp_tval = 0;
    uint64_t cntkctl = 0, sre = 0, pmr = 0, igrpen1 = 0, hppir1 = 0, rpr = 0, icc_ctlr = 0;
    __asm__ volatile("mrs %0, mpidr_el1" : "=r"(mpidr));
    __asm__ volatile("mrs %0, daif" : "=r"(daif));
    __asm__ volatile("mrs %0, cntv_ctl_el0" : "=r"(cntv_ctl));
    __asm__ volatile("mrs %0, cntv_tval_el0" : "=r"(cntv_tval));
    __asm__ volatile("mrs %0, cntp_ctl_el0" : "=r"(cntp_ctl));
    __asm__ volatile("mrs %0, cntp_tval_el0" : "=r"(cntp_tval));
    __asm__ volatile("mrs %0, cntkctl_el1" : "=r"(cntkctl));
    __asm__ volatile("mrs %0, S3_0_C12_C12_5" : "=r"(sre));
    __asm__ volatile("mrs %0, S3_0_C4_C6_0" : "=r"(pmr));
    __asm__ volatile("mrs %0, S3_0_C12_C12_7" : "=r"(igrpen1));
    __asm__ volatile("mrs %0, S3_0_C12_C12_2" : "=r"(hppir1));
    __asm__ volatile("mrs %0, S3_0_C12_C11_3" : "=r"(rpr));
    __asm__ volatile("mrs %0, S3_0_C12_C12_4" : "=r"(icc_ctlr));

    pstore_raw_puts("--- EL1 GICv3 / Timer Dump ---\n");
    pstore_raw_hex("  MPIDR_EL1      ", mpidr);
    pstore_raw_hex("  DAIF           ", daif);
    pstore_raw_hex("  CNTKCTL_EL1    ", cntkctl);
    pstore_raw_hex("  CNTV_CTL_EL0   ", cntv_ctl);
    pstore_raw_hex("  CNTV_TVAL_EL0  ", cntv_tval);
    pstore_raw_hex("  CNTP_CTL_EL0   ", cntp_ctl);
    pstore_raw_hex("  CNTP_TVAL_EL0  ", cntp_tval);
    pstore_raw_hex("  ICC_SRE_EL1    ", sre);
    pstore_raw_hex("  ICC_PMR_EL1    ", pmr);
    pstore_raw_hex("  ICC_IGRPEN1    ", igrpen1);
    pstore_raw_hex("  ICC_HPPIR1     ", hppir1);
    pstore_raw_hex("  ICC_RPR_EL1    ", rpr);
    pstore_raw_hex("  ICC_CTLR_EL1   ", icc_ctlr);
    pstore_raw_hex("  GICD_CTLR      ", *(volatile uint32_t *)(GICD_PPTR + 0x0));

    /* Scan redistributors to find our core's SGI/PPI bank and dump its PPI status. */
    uint64_t aff = ((mpidr >> 8) & 0xff000000ul) | (mpidr & 0xfffffful);
    for (uint64_t off = 0; off < 0x100000ul; off += 0x20000ul) {
        uint64_t typer = *(volatile uint64_t *)(GICR_PPTR + off + 0x8);
        if ((typer >> 32) == aff) {
            uint64_t sgi = GICR_PPTR + off + 0x10000ul;
            pstore_raw_hex("  GICR_OFF       ", off);
            pstore_raw_hex("  GICR_TYPER     ", typer);
            pstore_raw_hex("  GICR_IGROUPR0  ", *(volatile uint32_t *)(sgi + 0x80));
            pstore_raw_hex("  GICR_ISENABLER ", *(volatile uint32_t *)(sgi + 0x100));
            pstore_raw_hex("  GICR_ISPENDR0  ", *(volatile uint32_t *)(sgi + 0x200));
            pstore_raw_hex("  GICR_ISACTIVER ", *(volatile uint32_t *)(sgi + 0x300));
            pstore_raw_hex("  GICR_ICFGR1    ", *(volatile uint32_t *)(sgi + 0xc04));
            /* Trigger a 10us physical timer pulse to observe WHICH PPI bit asserts in ISPENDR0! */
            __asm__ volatile("msr cntp_tval_el0, %0; msr cntp_ctl_el0, %1; isb" :: "r"(192ul), "r"(1ul));
            for (volatile int d = 0; d < 20000; d++) {}
            uint64_t pctl2 = 0, hppir2 = 0;
            __asm__ volatile("mrs %0, cntp_ctl_el0" : "=r"(pctl2));
            __asm__ volatile("mrs %0, S3_0_C12_C12_2" : "=r"(hppir2));
            pstore_raw_hex("  AFTER_CNTP_CTL ", pctl2);
            pstore_raw_hex("  AFTER_ISPENDR0 ", *(volatile uint32_t *)(sgi + 0x200));
            pstore_raw_hex("  AFTER_HPPIR1   ", hppir2);
            __asm__ volatile("msr cntp_ctl_el0, %0; isb" :: "r"(0ul));
            break;
        }
    }
    __asm__ volatile("dsb sy" ::: "memory");
}

void uart_drv_putchar(unsigned char c)
{
    if (c == 0x04) {
        /* EOT: clean PSCI SYSTEM_RESET from EL1 */
        register uint64_t x0 __asm__("x0") = 0x84000009ul;
        __asm__ volatile("dsb sy; smc #0" :: "r"(x0) : "memory");
        for (;;) __asm__ volatile("wfe");
    }
    if (c == 0x06) {
        dump_gic_timer_state();
        return;
    }
    pstore_raw_putc(c);
    __asm__ volatile("dsb sy" ::: "memory");
}
#endif

#ifdef CONFIG_DEBUG_BUILD
unsigned char uart_drv_getchar(void)
{
    return 0;
}
#endif

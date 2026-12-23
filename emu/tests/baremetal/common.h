// SPDX-License-Identifier: GPL-3.0-or-later
// What the bare-metal tests share: the windows, the UART, checks.
#include <stdint.h>

#define UART0 0xE0000000u
#define CFG   0x40000000u
#define STS   0x41000000u
#define PPSF  0x42000000u

#define R32(a) (*(volatile uint32_t *)(a))
#define R16(a) (*(volatile uint16_t *)(a))
#define R8(a)  (*(volatile uint8_t *)(a))

static void putc_(char c)
{
    while (R32(UART0 + 0x2C) & (1 << 4))
        ;
    R32(UART0 + 0x30) = c;
}

static void puts_(const char *s)
{
    while (*s) {
        if (*s == '\n')
            putc_('\r');
        putc_(*s++);
    }
}

static void hex(uint32_t v)
{
    puts_("0x");
    for (int i = 28; i >= 0; i -= 4)
        putc_("0123456789abcdef"[(v >> i) & 15]);
}

static void dec(int64_t v)
{
    char b[24];
    int n = 0;
    uint64_t u;
    if (v < 0) {
        putc_('-');
        u = -v;
    } else {
        u = v;
    }
    do {
        b[n++] = '0' + u % 10;
        u /= 10;
    } while (u);
    while (n)
        putc_(b[--n]);
}

static int fails;

static void check(const char *what, int ok)
{
    puts_(ok ? "PASS " : "FAIL ");
    puts_(what);
    puts_("\n");
    if (!ok)
        fails++;
}

static uint64_t adc_clocks(void)
{
    uint32_t hi, lo;
    do {
        hi = R32(STS + 0x2C);
        lo = R32(STS + 0x28);
    } while (hi != R32(STS + 0x2C));
    return ((uint64_t)hi << 32) | lo;
}

static void wait_ms(uint32_t ms)
{
    uint64_t end = adc_clocks() + (uint64_t)ms * 122880;
    while (adc_clocks() < end)
        ;
}

static uint64_t nco(uint64_t f_hz)
{
    /* f / 122.88 MHz * 2^48, integer: f * 2^48 / 122880000 */
    return (uint64_t)((double)f_hz * 281474976710656.0 / 122880000.0 + 0.5);
}

static inline void cfg_u64(uint32_t off, uint64_t v)
{
    R32(CFG + off) = (uint32_t)v;
    R32(CFG + off + 4) = (uint32_t)(v >> 32);
}

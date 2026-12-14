/*
 * badapple_ascii.c -- Bad Apple!! as ASCII inside mini-rv32ima Linux.
 *
 * Freestanding RV32IMA program: no libc, no dynamic loader. It reads a
 * precompressed 1-bit frame stream directly from guest RAM at 0x81000000
 * (loaded there by the host/Lua side before boot) and writes frames to the
 * UART console via the Linux `write` syscall.
 *
 * Only syscall used: write(64) and exit(93). Frame pacing uses the CLINT
 * mtime MMIO register, so it does not depend on guest libc timer syscalls.
 *
 * Build:
 *   riscv-none-embed-gcc -march=rv32ima -mabi=ilp32 -O2 -fPIC \
 *     -fno-stack-protector -ffreestanding -nostdlib -static \
 *     -Wl,-e,_start -Wl,--no-relax -Wl,-Ttext=0 \
 *     badapple_ascii.c -lgcc -o badapple_ascii.elf
 */
#define W 80
#define H 28
#define ROW_BYTES ((W + 7) / 8)
#define PLANE (ROW_BYTES * H)          /* 280 bytes */

#define SYS_write 64
#define SYS_exit  93

typedef unsigned int u32;

#ifndef DPRINT
#define DPRINT(...) ((void)0)
#endif

/* ---- raw Linux syscalls (RV32: number in a7, args a0..a2) ---- */
#ifndef SYS_IMPL
static inline long sys3(long n, long a, long b, long c)
{
	register long a7 asm("a7") = n;
	register long a0 asm("a0") = a;
	register long a1 asm("a1") = b;
	register long a2 asm("a2") = c;
	asm volatile("ecall" : "+r"(a0) : "r"(a7), "r"(a1), "r"(a2) : "memory");
	return a0;
}
#endif
static inline long sys1(long n, long a) { return sys3(n, a, 0, 0); }

#ifndef OUT_IMPL
static void out(const char *s, int n) { sys3(SYS_write, 1, (long)s, n); }
#endif
static int slen(const char *s) { int n = 0; while (s[n]) n++; return n; }

/* ---- where the host dropped the compressed stream ---- */
#ifndef BA_BASE
#define BA_BASE ((volatile unsigned char *)0x81000000u)
#endif
static inline u32 rd32(unsigned int off)
{
	const volatile unsigned char *p = BA_BASE + off;
	return (u32)p[0] | ((u32)p[1] << 8) | ((u32)p[2] << 16) | ((u32)p[3] << 24);
}
static inline u32 rd16(unsigned int off)
{
	const volatile unsigned char *p = BA_BASE + off;
	return (u32)p[0] | ((u32)p[1] << 8);
}

/* CLINT mtime low word: mini-rv32ima advances it by elapsed host us. */
#ifndef MTIME_LOW
#define MTIME_LOW (*(volatile u32 *)0x1100bff8u)
#endif
static inline u32 now_us(void) { return MTIME_LOW; }

static unsigned char prev[PLANE];
static unsigned char xorbuf[PLANE];
static unsigned char cur[PLANE];
/* ESC[H (3) + H rows of (W chars + '\n') + slack */
static char fb[8 + (W + 1) * H + 32];

void _start(void)
{
	u32 w, h, frames, delay, p;
	int i;

	/* Header: "BAASCII1" + w,h,frames,delay,payload_bytes,flags. */
	if (rd32(0) != 0x53414142u || rd32(4) != 0x31494943u) {
		out("BADAPPLE: no frame data at 0x81000000\r\n",
		    slen("BADAPPLE: no frame data at 0x81000000\r\n"));
		sys1(SYS_exit, 1);
		for (;;) {}
	}
	w = rd32(8);
	h = rd32(12);
	frames = rd32(16);
	delay = rd32(20);
	if (w == 0 || w > W || h == 0 || h > H || frames == 0 || delay == 0) {
		out("BADAPPLE: bad frame header\r\n", slen("BADAPPLE: bad frame header\r\n"));
		sys1(SYS_exit, 1);
		for (;;) {}
	}
	DPRINT("badapple: w=%u h=%u frames=%u delay=%u\n", w, h, frames, delay);

	out("\033[?25l", 6);                 /* hide cursor (ignored if unsupported) */
	for (i = 0; i < PLANE; i++) prev[i] = 0;

	p = 32;
	u32 t0 = now_us();

	for (u32 f = 0; f < frames; f++) {
		u32 len = rd16(p);
		p += 2;

		/* Decode the XOR delta plane into xorbuf (RLE tokens). */
		for (i = 0; i < PLANE; i++) xorbuf[i] = 0;
		u32 q = 0, di = 0;
		while (q < len) {
			u32 t = BA_BASE[p + q++];
			if (t & 0x80u) {
				u32 n = (t & 0x7fu) + 1u;
				while (n--) {
					if (di < PLANE) xorbuf[di++] = BA_BASE[p + q++];
					else q++;
				}
			} else {
				di += t + 1u;         /* zeros already in xorbuf */
			}
		}
		p += len;

		/* current = previous XOR delta; update prev ONCE per byte. */
		for (i = 0; i < PLANE; i++) cur[i] = (unsigned char)(xorbuf[i] ^ prev[i]);
		for (i = 0; i < PLANE; i++) prev[i] = cur[i];

		/* ASCII-render the current bitmap. */
		int o = 0;
		fb[o++] = 27; fb[o++] = '['; fb[o++] = 'H';
		for (u32 y = 0; y < h; y++) {
			for (u32 x = 0; x < w; x++) {
				u32 idx = y * ROW_BYTES + (x >> 3);
				fb[o++] = (cur[idx] & (0x80u >> (x & 7u))) ? '#' : ' ';
			}
			fb[o++] = '\n';
		}
		out(fb, o);

		/* Hold this frame until its wall-clock slot expires. */
		u32 target = t0 + (f + 1u) * delay;
		while ((int)(now_us() - target) < 0) {
			asm volatile("" ::: "memory");
		}
	}

	out("\033[0m\033[2J-- bad apple -- end.\r\n",
	    slen("\033[0m\033[2J-- bad apple -- end.\r\n"));
	sys1(SYS_exit, 0);
	for (;;) {}
}

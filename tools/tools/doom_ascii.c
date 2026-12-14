/*
 * doom_ascii.c -- tiny ASCII raycaster for mini-rv32ima Linux.
 *
 * Freestanding RV32IMA ELF: no libc, no dynamic loader, only Linux syscalls
 * via `ecall`. Build with a riscv32 cross gcc:
 *   riscv-none-embed-gcc -march=rv32ima -mabi=ilp32 -O2 -fno-stack-protector \
 *     -nostdlib -static -Wl,-e,_start doom_ascii.c -lgcc -o doom_ascii
 */
#define W 80
#define H 24

#define SYS_read      63
#define SYS_write     64
#define SYS_ioctl     54
#define SYS_nanosleep 67
#define SYS_exit      93

#define FIONREAD 0x541B

typedef unsigned int u32;

static inline long sys4(long n, long a, long b, long c, long d) {
	register long a7 asm("a7") = n;
	register long a0 asm("a0") = a;
	register long a1 asm("a1") = b;
	register long a2 asm("a2") = c;
	register long a3 asm("a3") = d;
	asm volatile("ecall" : "+r"(a0) : "r"(a7), "r"(a1), "r"(a2), "r"(a3) : "memory");
	return a0;
}

#define syscall1(n,a)        sys4(n,(long)(a),0,0,0)
#define syscall2(n,a,b)      sys4(n,(long)(a),(long)(b),0,0)
#define syscall3(n,a,b,c)    sys4(n,(long)(a),(long)(b),(long)(c),0)

static void out(const char *s, int len) {
	syscall3(SYS_write, 1, (long)s, len);
}

static int slen(const char *s) {
	int n = 0;
	while (s[n]) n++;
	return n;
}

static void fill(char *p, char c, int n) {
	while (n--) *p++ = c;
}

static float fabs_(float x) { return x < 0.0f ? -x : x; }
static float cos_(float x);
static float sin_(float x);

/* 16x16 map: '#' = wall */
static const char map[16][17] = {
	"################",
	"#..............#",
	"#..###.........#",
	"#..#.....##....#",
	"#..#.....#.....#",
	"#........#..#..#",
	"#...........#..#",
	"#...##......#..#",
	"#...#..........#",
	"#...#...####...#",
	"#.......#......#",
	"#..##...#..##..#",
	"#.......#......#",
	"#..............#",
	"#..............#",
	"################",
};

/* 8-byte escape prefix + full grid + slack (we write one extra row's worth) */
static char fb[8 + W * H + 128];

static void render(float px, float py, float ang) {
	float dirx = cos_(ang), diry = sin_(ang);
	float planex = -diry * 0.66f, planey = dirx * 0.66f;

	fill(fb, ' ', sizeof(fb));
	/* header */
	const char *hdr = "mini-rv32ima DOOM (RV32IMA) - w/s move, a/d turn, q quit";
	int hl = slen(hdr);
	for (int i = 0; i < hl && i < W; i++) fb[8 + i] = hdr[i];
	/* cursor hide + home prefix */
	fb[0] = 27; fb[1] = '['; fb[2] = 'H'; fb[3] = 0;

	for (int x = 0; x < W; x++) {
		float cam = 2.0f * (float)x / (float)W - 1.0f;
		float rdx = dirx + planex * cam;
		float rdy = diry + planey * cam;
		int mx = (int)px, my = (int)py;
		float ddx = fabs_(1.0f / (rdx == 0.0f ? 0.00001f : rdx));
		float ddy = fabs_(1.0f / (rdy == 0.0f ? 0.00001f : rdy));
		int sx, sy;
		float sdx, sdy;
		if (rdx < 0.0f) { sx = -1; sdx = (px - (float)mx) * ddx; }
		else { sx = 1; sdx = ((float)mx + 1.0f - px) * ddx; }
		if (rdy < 0.0f) { sy = -1; sdy = (py - (float)my) * ddy; }
		else { sy = 1; sdy = ((float)my + 1.0f - py) * ddy; }

		int side = 0, hit = 0;
		for (int step = 0; step < 32; step++) {
			if (sdx < sdy) { sdx += ddx; mx += sx; side = 0; }
			else { sdy += ddy; my += sy; side = 1; }
			if (mx < 0 || my < 0 || mx >= 16 || my >= 16) { hit = 1; break; }
			if (map[my][mx] == '#') { hit = 1; break; }
		}
		if (!hit) continue;

		float dist = side == 0 ? (sdx - ddx) : (sdy - ddy);
		if (dist < 0.05f) dist = 0.05f;
		int lh = (int)(16.0f / dist * 2.0f);
		if (lh > H - 1) lh = H - 1;
		int mid = (H + lh) / 2;
		int y0 = mid - lh / 2;
		if (y0 < 1) y0 = 1;
		int y1 = mid + lh / 2;
		if (y1 > H - 1) y1 = H - 1;

		char ch = dist < 2.5f ? '#' : (dist < 5.0f ? '@' : (dist < 9.0f ? '+' : '.'));
		if (side) ch = dist < 2.5f ? '%' : (dist < 5.0f ? '=' : '-');
		for (int y = y0; y <= y1; y++) {
			int idx = 8 + y * W + x;
			if (idx >= 0 && idx < (int)sizeof(fb)) fb[idx] = ch;
		}
	}
	out(fb, sizeof(fb));
}

/* cheap sin/cos without libm: Taylor-ish approximations on [-pi,pi] */
static float cos_(float x) {
	while (x > 3.14159f) x -= 6.28318f;
	while (x < -3.14159f) x += 6.28318f;
	float x2 = x * x;
	return 1.0f - x2 / 2.0f + x2 * x2 / 24.0f - x2 * x2 * x2 / 720.0f;
}
static float sin_(float x) {
	while (x > 3.14159f) x -= 6.28318f;
	while (x < -3.14159f) x += 6.28318f;
	return x - x * x * x / 6.0f + x * x * x * x * x / 120.0f;
}

void main(void) {
	float px = 7.5f, py = 7.5f, ang = 0.0f;
	int frames = 0;

	while (frames++ < 600) {
		/* Pure demo: no input, no ioctl/nanosleep -- only write + exit. */
		float fwd = 0.006f;
		px += cos_(ang) * fwd;
		py += sin_(ang) * fwd;
		if (px < 1.5f || px > 14.5f) fwd = -fwd;
		if (py < 1.5f || py > 14.5f) fwd = -fwd;
		px += cos_(ang) * fwd;
		py += sin_(ang) * fwd;
		ang += 0.010f;
		render(px, py, ang);
		volatile unsigned long d = 200000UL;
		while (d--) { asm volatile("" ::: "memory"); }
	}
done:
	out("\033[0m\033[2Jbye.\r\n", slen("\033[0m\033[2Jbye.\r\n"));
	syscall1(SYS_exit, 0);
	for (;;) {}
}

__attribute__((noreturn)) void _start(void) {
	main();
	syscall1(SYS_exit, 0);
	for (;;) {}
}

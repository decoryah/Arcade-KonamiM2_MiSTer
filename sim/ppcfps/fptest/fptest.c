/* fptest: what the real 602's float unit takes on an M2 (the FZ-35S), in CPU clocks an instruction.
 *
 * The 602's manual (PowerPC 602 RISC Microprocessor User's Manual, Table 6-5) gives fadds, fmuls and fmadds as 1-1-1 (three
 * clocks, one issued a clock) and fdivs 18. This measures the chip; the core's float unit (rtl/ppc_fps.sv) takes its clocks
 * from the result (README.md). Each test is a block of 64 of one instruction (16 for fdivs), unrolled, run in a loop and timed
 * by the time base; the smallest of 16 runs is kept.
 *   dep    each instruction uses the one before's result: the latency
 *   x3/x8  three or eight chains taken in turn: the issue rate (if x3 is 1.0, the latency is 3 or less)
 *   iadd   a chain of integer adds: should be 1.0, a check on the clock ratio and the loop's cost
 * Clocks: time-base ticks x 8 (the CPU at 66.67 MHz, the time base at 8.33 MHz). The screen shows clocks an instruction and
 * the ticks; the log (printf) every 10 rounds.
 * Needs nothing of the FZ-35S's but its OS, so it runs wherever M2 OS programs run (MAME has no float timings). */
#include <kernel/types.h>
#include <kernel/debug.h>
#include <kernel/mem.h>
#include <graphics/font.h>
#include <graphics/graphics.h>
#include <graphics/view.h>
#include <graphics/frame2d/frame2d.h>
#include <string.h>
#include <stdio.h>

#define DISPLAY_TYPE   VIEWTYPE_16
#define DISPLAY_WIDTH  320
#define DISPLAY_HEIGHT 240
#define DEFAULT_FONT   "default_14"
#define LOOPS          256
#define RUNS           16
#define CLOCKS_TICK    8.0f

/* Each function: r3 = loops, r4 = a float[4] {x, a, b, 0}: loads its registers from it, runs loops x the block, stores the
 * first chain's value back (so nothing is optimized away; the asm isn't anyway). Floats: f1 the chain (f4-f11 the chains of
 * x3 / x8), f2 = a, f3 = b. Values chosen to stay normal: fmadds x*0.5+1 -> 2, fmuls x*1, fadds x+0.5, fdivs x/1, frsqrte
 * stays between 1/sqrt and sqrt of the start. */
#define PRO "	mtctr 3\n	lfs 1,0(4)\n	lfs 2,4(4)\n	lfs 3,8(4)\n" \
            "	fmr 4,1\n	fmr 5,1\n	fmr 6,1\n	fmr 7,1\n	fmr 8,1\n	fmr 9,1\n	fmr 10,1\n	fmr 11,1\n"
#define EPI "	bdnz 1b\n	stfs 1,0(4)\n	stfs 4,12(4)\n	blr\n"
#define X8(op) op " 4,4,2,3\n" op " 5,5,2,3\n" op " 6,6,2,3\n" op " 7,7,2,3\n" op " 8,8,2,3\n" op " 9,9,2,3\n" op " 10,10,2,3\n" op " 11,11,2,3\n"
#define X8B(op) op " 4,4,2\n" op " 5,5,2\n" op " 6,6,2\n" op " 7,7,2\n" op " 8,8,2\n" op " 9,9,2\n" op " 10,10,2\n" op " 11,11,2\n"
#define X3(op) op " 4,4,2,3\n" op " 5,5,2,3\n" op " 6,6,2,3\n"
__asm__(
	"	.text\n"
	"	.balign 32\n	.globl T_IAdd\nT_IAdd:\n	mtctr 3\n	li 5,1\n	lwz 6,0(4)\n"
	"1:\n	.rept 64\n	add 6,6,5\n	.endr\n	bdnz 1b\n	stw 6,0(4)\n	blr\n"
	"	.balign 32\n	.globl T_MaddDep\nT_MaddDep:\n" PRO "1:\n	.rept 64\n	fmadds 1,1,2,3\n	.endr\n" EPI
	"	.balign 32\n	.globl T_MaddX3\nT_MaddX3:\n" PRO "1:\n	.rept 21\n" X3("	fmadds") "	.endr\n	fmadds 4,4,2,3\n" EPI
	"	.balign 32\n	.globl T_MaddX8\nT_MaddX8:\n" PRO "1:\n	.rept 8\n" X8("	fmadds") "	.endr\n" EPI
	"	.balign 32\n	.globl T_MulDep\nT_MulDep:\n" PRO "1:\n	.rept 64\n	fmuls 1,1,2\n	.endr\n" EPI
	"	.balign 32\n	.globl T_MulX8\nT_MulX8:\n" PRO "1:\n	.rept 8\n" X8B("	fmuls") "	.endr\n" EPI
	"	.balign 32\n	.globl T_AddDep\nT_AddDep:\n" PRO "1:\n	.rept 64\n	fadds 1,1,2\n	.endr\n" EPI
	"	.balign 32\n	.globl T_AddX8\nT_AddX8:\n" PRO "1:\n	.rept 8\n" X8B("	fadds") "	.endr\n" EPI
	"	.balign 32\n	.globl T_DivDep\nT_DivDep:\n" PRO "1:\n	.rept 16\n	fdivs 1,1,2\n	.endr\n" EPI
	"	.balign 32\n	.globl T_RsqDep\nT_RsqDep:\n" PRO "1:\n	.rept 64\n	frsqrte 1,1\n	.endr\n" EPI
	"	.balign 32\n	.globl T_MulAdd\nT_MulAdd:\n" PRO "1:\n	.rept 32\n	fmuls 1,1,2\n	fadds 1,1,3\n	.endr\n" EPI);
extern void T_IAdd(uint32 n, float *k);
extern void T_MaddDep(uint32 n, float *k);
extern void T_MaddX3(uint32 n, float *k);
extern void T_MaddX8(uint32 n, float *k);
extern void T_MulDep(uint32 n, float *k);
extern void T_MulX8(uint32 n, float *k);
extern void T_AddDep(uint32 n, float *k);
extern void T_AddX8(uint32 n, float *k);
extern void T_DivDep(uint32 n, float *k);
extern void T_RsqDep(uint32 n, float *k);
extern void T_MulAdd(uint32 n, float *k);

typedef struct { const char *name; void (*fn)(uint32, float *); uint32 per; float a, b; const char *want; } Test;
/* per: instructions a loop; a, b: f2, f3; want: the manual's (Table 6-5; iadd Table 6-1) */
static const Test tests[] = {
	{ "iadd   dep", (void (*)(uint32, float *))T_IAdd, 64, 0.0f, 0.0f, "1" },
	{ "fmadds dep", T_MaddDep, 64, 0.5f, 1.0f, "3" },
	{ "fmadds x3 ", T_MaddX3, 64, 0.5f, 1.0f, "1" },
	{ "fmadds x8 ", T_MaddX8, 64, 0.5f, 1.0f, "1" },
	{ "fmuls  dep", T_MulDep, 64, 1.0f, 0.0f, "3" },
	{ "fmuls  x8 ", T_MulX8, 64, 1.0f, 0.0f, "1" },
	{ "fadds  dep", T_AddDep, 64, 0.5f, 0.0f, "3" },
	{ "fadds  x8 ", T_AddX8, 64, 0.5f, 0.0f, "1" },
	{ "fdivs  dep", T_DivDep, 16, 1.0f, 0.0f, "18" },
	{ "frsqrte dp", T_RsqDep, 64, 0.0f, 0.0f, "3" },
	{ "fmuls+fadds", T_MulAdd, 64, 1.0f, 0.5f, "3" },
};
#define NT (sizeof(tests) / sizeof(tests[0]))

volatile float gSink;

static uint32 TBL(void)
{
	uint32 l;

	__asm__ volatile ("mftb %0" : "=r" (l));
	return l;
}

static uint32 Run(const Test *t)
{
	float k[4];
	uint32 t0, t1;

	k[0] = 1.5f; k[1] = t->a; k[2] = t->b; k[3] = 0.0f;
	if (t->fn == (void (*)(uint32, float *))T_IAdd) *(uint32 *)&k[0] = 0;
	t->fn(1, k);                        /* (the block's lines into the cache) */
	k[0] = 1.5f;
	if (t->fn == (void (*)(uint32, float *))T_IAdd) *(uint32 *)&k[0] = 0;
	t0 = TBL();
	t->fn(LOOPS, k);
	t1 = TBL();
	gSink = k[0];
	return t1 - t0;
}

static void Line(GState *gs, Item font, int y, uint32 color, const char *str)
{
	PenInfo pen;

	memset(&pen, 0, sizeof(pen));
	pen.pen_XScale = pen.pen_YScale = 1.0;
	pen.pen_X = 24;                     /* (TVs cut the edge) */
	pen.pen_Y = y;
	pen.pen_FgColor = color;
	DrawString(gs, font, &pen, (char *)str, strlen(str));
}

static int Fail(const char *what, Err err)
{
	printf("fptest: %s failed: ", what);
	PrintfSysErr(err);
	return 1;
}

/* clocks an instruction, in hundredths */
static uint32 Clk100(uint32 ticks, uint32 per)
{
	return (uint32)((float)ticks * CLOCKS_TICK * 100.0f / (float)(LOOPS * per) + 0.5f);
}

int main(int argc, char **argv)
{
	Item font, view;
	Item bitmaps[2];
	GState *gs;
	Err err;
	uint32 best[NT], frame, t, r, y, c;
	char str[96];

	(void)argc; (void)argv;
	if ((err = OpenGraphicsFolio()) < 0) return Fail("OpenGraphicsFolio", err);
	if ((err = OpenFontFolio()) < 0) return Fail("OpenFontFolio", err);
	if ((font = OpenFont(DEFAULT_FONT)) < 0) return Fail("OpenFont", font);
	if ((gs = GS_Create()) == NULL) return Fail("GS_Create", 0);
	if ((err = GS_AllocLists(gs, 2, 4096)) < 0) return Fail("GS_AllocLists", err);
	if ((err = GS_AllocBitmaps(bitmaps, DISPLAY_WIDTH, DISPLAY_HEIGHT, DISPLAY_TYPE, 2, FALSE)) < 0)
		return Fail("GS_AllocBitmaps", err);
	GS_SetDestBuffer(gs, bitmaps[0]);
	view = CreateItemVA(MKNODEID(NST_GRAPHICS, GFX_VIEW_NODE),
			    VIEWTAG_VIEWTYPE, DISPLAY_TYPE,
			    VIEWTAG_BITMAP, GS_GetDestBuffer(gs),
			    TAG_END);
	if (view < 0) return Fail("CreateItem(view)", view);
	if ((err = AddViewToViewList(view, 0)) < 0) return Fail("AddViewToViewList", err);

	for (t = 0; t < NT; t++)
		best[t] = 0xffffffff;
	printf("fptest: %u loops a run, %u runs a round, the smallest kept\n", LOOPS, RUNS);

	for (frame = 0; ; frame++)
	{
		for (t = 0; t < NT; t++)
			for (r = 0; r < RUNS; r++)
			{
				uint32 v = Run(&tests[t]);
				if (v < best[t]) best[t] = v;
			}

		if (frame % 10 == 9)
		{
			printf("fptest round %u:", frame + 1);
			for (t = 0; t < NT; t++)
			{
				c = Clk100(best[t], tests[t].per);
				printf(" %s %u.%02u (%u ticks)", tests[t].name, c / 100, c % 100, best[t]);
			}
			printf("\n");
		}

		CLT_ClearFrameBuffer(gs, .0, .0, .3, 0., TRUE, FALSE);
		Line(gs, font, 14, 0x00FFFF00, "602 float timing (clocks/instr)");
		sprintf(str, "round %u    manual  ticks", frame + 1);
		Line(gs, font, 32, 0x00C0C0C0, str);
		y = 50;
		for (t = 0; t < NT; t++, y += 15)
		{
			c = Clk100(best[t], tests[t].per);
			sprintf(str, "%-11s %2u.%02u  %-3s %u", tests[t].name, c / 100, c % 100, tests[t].want, best[t]);
			Line(gs, font, y, 0x00FFFFFF, str);
		}
		Line(gs, font, 50 + 15 * NT + 2, 0x00909090, "dep: latency; x3, x8: issue rate");

		GS_SendList(gs);
		GS_WaitIO(gs);
		ModifyGraphicsItemVA(view, VIEWTAG_BITMAP, bitmaps[frame & 1], TAG_END);
		GS_SetDestBuffer(gs, bitmaps[1 - (frame & 1)]);
	}
	return 0;
}

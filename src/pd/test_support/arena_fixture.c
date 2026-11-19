/* Test-image-only probe: does calloc hand a warm incarnation dirty
 * memory? Off unless modules/images.nix patches the magic into
 * .arena_fixture_config, so the shared ERTS test ELF behaves as before in
 * every other image.
 *
 * It runs from runtime_lifecycle_start after libc, cothreads and the
 * filesystem, just before ERTS, so calloc works and the console is quiet.
 * Every incarnation it callocs a block above oldmalloc's MMAP_THRESHOLD
 * (224 KiB), so the chunk is mmapped and calloc skips its memset, then counts
 * the nonzero bytes, reports them with the block's address, fills the block
 * with 0xA5 and frees it.
 *
 * A cold boot must report nonzero=0, the probe's own control: seL4 hands out
 * zeroed frames. On a warm boot, nonzero>0 confirms the dirty reuse. Zero at
 * the cold boot's address refutes it, and zero elsewhere is inconclusive, which
 * is why the address is printed rather than assumed.
 *
 * Then, in the same incarnation, it callocs the same size again and reports
 * ARENA_FIXTURE|reuse|same=<0|1>|nonzero=<n>. The arena reuses the freed
 * pages (same=1) and zeroes them (nonzero=0), which shows both without
 * depending on where a warm boot places the first block. The bump control
 * build reports same=0.
 *
 * A second magic selects dump mode instead, for the out-of-memory negative
 * control: it sets ERL_CRASH_DUMP_SECONDS=-1 before runtime_payload.c fills
 * the environment (which never overwrites a value already there), so ERTS
 * writes a crash dump with no limit, the behaviour every other image avoids.
 * Dump mode runs no zero probe. */
#include <microkit.h>

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

/* "ARENAFX1" little-endian; the image build writes it to enable the fixture. */
static constexpr uint64_t arena_fixture_magic = UINT64_C(0x315846414e455241);
/* "ARENADMP" little-endian: dump mode. */
static constexpr uint64_t arena_dump_magic = UINT64_C(0x504d44414e455241);

static volatile uint64_t arena_fixture_config
    __attribute__((__section__(".arena_fixture_config"), used)) = 0;

/* 1 MiB: well above oldmalloc's MMAP_THRESHOLD of 0x1c00 * SIZE_ALIGN. */
static constexpr size_t block_size = 1u << 20;

/* beam_server's snapshot generation (restart.c): 1 cold, then one per
 * restart. */
[[__nodiscard__]] extern uint64_t beam_restart_generation(void);

void arena_fixture_run(void);

static void put_dec(uint64_t v) {
  char buf[21];
  size_t i = sizeof(buf);
  buf[--i] = '\0';
  do {
    buf[--i] = (char)('0' + v % 10);
    v /= 10;
  } while (v != 0);
  microkit_dbg_puts(&buf[i]);
}

static void put_hex(uint64_t v) {
  static const char digits[] = "0123456789abcdef";
  char buf[19];
  size_t i = sizeof(buf);
  buf[--i] = '\0';
  do {
    buf[--i] = digits[v & 0xf];
    v >>= 4;
  } while (v != 0);
  buf[--i] = 'x';
  buf[--i] = '0';
  microkit_dbg_puts(&buf[i]);
}

/* Volatile, so no compiler that treats calloc as returning zeroes can fold
 * the scan to zero: the probe must read the bytes the arena handed out. */
static size_t count_nonzero(const unsigned char *block) {
  const volatile unsigned char *scan = block;
  size_t nonzero = 0;
  for (size_t i = 0; i < block_size; i++) {
    nonzero += scan[i] != 0;
  }
  return nonzero;
}

/* Volatile stores, so the fill right before free is never elided. */
static void fill(unsigned char *block) {
  volatile unsigned char *bytes = block;
  for (size_t i = 0; i < block_size; i++) {
    bytes[i] = 0xA5;
  }
}

void arena_fixture_run(void) {
  const uint64_t config = arena_fixture_config;
  if (config == arena_dump_magic) {
    const int set = setenv("ERL_CRASH_DUMP_SECONDS", "-1", 1);
    microkit_dbg_puts(set == 0 ? "ARENA_FIXTURE|dump|seconds=-1\n"
                               : "ARENA_FIXTURE|dump|setenv=failed\n");
    return;
  }
  if (config != arena_fixture_magic) {
    return;
  }
  const uint64_t generation = beam_restart_generation();
  unsigned char *block = calloc(1, block_size);
  microkit_dbg_puts("ARENA_FIXTURE|zero|incarnation=");
  put_dec(generation);
  if (block == nullptr) {
    microkit_dbg_puts("|calloc=failed\n");
    return;
  }
  microkit_dbg_puts("|nonzero=");
  put_dec(count_nonzero(block));
  microkit_dbg_puts("|addr=");
  put_hex((uint64_t)(uintptr_t)block);
  microkit_dbg_puts("\n");
  fill(block);
  const uintptr_t first = (uintptr_t)block;
  free(block);
  /* The address is compared, never dereferenced, after the free. */
  unsigned char *again = calloc(1, block_size);
  if (again == nullptr) {
    microkit_dbg_puts("ARENA_FIXTURE|reuse|calloc=failed\n");
    return;
  }
  microkit_dbg_puts("ARENA_FIXTURE|reuse|same=");
  put_dec((uintptr_t)again == first ? 1 : 0);
  microkit_dbg_puts("|nonzero=");
  put_dec(count_nonzero(again));
  microkit_dbg_puts("\n");
  fill(again);
  free(again);
}

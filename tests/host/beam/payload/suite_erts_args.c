/* runtime_erts_args.h: the ErtsArgs record as a canonical finite map.
 *
 * The suite encodes maps itself, from the literal layout (magic at 0, version
 * at 8, entries at 16 + 16 i: flag u32, reserved u32, value u64), never through
 * the unit or the generated offsets.
 *
 * Laws:
 * 1. identity: bytes without the magic add nothing, and the argv equals the
 *    stock argv;
 * 2. totality: every 128-byte input reaches an outcome (UBSan traps in Debug);
 * 3. agreement: ok only when the generated checker says ok;
 * 4. all-or-nothing: a valid record with one entry corrupted adds nothing;
 * 5. shape: extras sit before "--", and removing them gives the stock argv;
 * 6. canonical map: decode(encode(m)) == m for random maps, and an accepted
 *    byte string re-encodes to itself;
 * 7. homomorphism: argv of the empty map is the stock argv, and argv of a
 *    singleton map adds exactly that flag and its value.
 *
 * Planted defects (each run on a copy of the tree):
 * | Defect | Caught by |
 * |---|---|
 * | the value range not checked | corrupt_one, rows |
 * | the valid prefix kept on a later bad entry | corrupt_one |
 * | extras placed after "--" | shape |
 * | a checker verdict ignored | agreement |
 * | a none entry with a value accepted | corrupt_one, rows |
 * | duplicate flags accepted | rows (canonical maps never repeat a key) |
 * | order not checked | rows |
 */
#include "check.h"
#include "prop.h"

#include "runtime_erts_args.h"

#include <stdint.h>
#include <string.h>

static constexpr size_t rounds = 20000;
static constexpr size_t flag_count = 6; /* none plus five flags */
static constexpr size_t cap = 32;

static const char *const boot[] = {"-root", "/",         "-bindir",
                                   "/bin",  "-mode",     "embedded",
                                   "-boot", "/rel/start"};
static constexpr size_t boot_count = sizeof boot / sizeof boot[0];

static void put_le(uint8_t *p, uint64_t v, size_t width) {
  for (size_t i = 0; i < width; i++) {
    p[i] = (uint8_t)(v >> (8 * i));
  }
}

/* A map: present[f] with value[f], for f in 1..5. */
typedef struct {
  bool present[flag_count];
  uint64_t value[flag_count];
} map;

static void encode(const map *m, uint8_t out[static erts_args_size]) {
  memset(out, 0, erts_args_size);
  put_le(out, 0x3147524153545245u, 8); /* "ERTSARG1" */
  put_le(out + 8, 1, 2);
  size_t slot = 0;
  for (uint32_t f = 1; f < flag_count; f++) {
    if (m->present[f]) {
      put_le(out + 16 + 16 * slot, f, 4);
      put_le(out + 24 + 16 * slot, m->value[f], 8);
      slot++;
    }
  }
}

static uint64_t max_of(uint32_t f) { return f == 4 || f == 5 ? 1 : UINT32_MAX; }

static map draw_map(prop_rng *rng) {
  map m = {};
  size_t used = 0;
  for (uint32_t f = 1; f < flag_count; f++) {
    if (used < erts_args_capacity && prop_chance(rng, 40)) {
      m.present[f] = true;
      m.value[f] = prop_chance(rng, 50) ? prop_below(rng, 2) : max_of(f);
      used++;
    }
  }
  return m;
}

static char pool_a[1024];
static char pool_b[1024];
static char pool_c[1024];

static size_t build(const erts_args_decoded *d, char pool[], char *out[]) {
  return erts_argv_build(d, boot, boot_count, pool, 1024, out, cap);
}

static size_t stock(char *out[]) {
  const erts_args_decoded none = {.outcome = erts_args_unpatched};
  return build(&none, pool_a, out);
}

static bool same_argv(char *const a[], size_t na, char *const b[], size_t nb) {
  if (na != nb) {
    return false;
  }
  for (size_t i = 0; i <= na; i++) {
    if ((a[i] == nullptr) != (b[i] == nullptr) ||
        (a[i] != nullptr && strcmp(a[i], b[i]) != 0)) {
      return false;
    }
  }
  return true;
}

static void test_identity_and_totality(void) {
  prop_rng rng = prop_seed(0xe4751);
  char *want[cap];
  const size_t nwant = stock(want);
  CHECK(nwant == 4 + 1 + boot_count);
  uint8_t zero[erts_args_size] = {};
  CHECK(erts_args_decode(zero).outcome == erts_args_unpatched);
  for (size_t r = 0; r < rounds; r++) {
    uint8_t bytes[erts_args_size];
    for (size_t i = 0; i < erts_args_size; i++) {
      bytes[i] = (uint8_t)prop_next(&rng);
    }
    if (prop_chance(&rng, 50)) {
      put_le(bytes, 0x3147524153545245u, 8);
    }
    const erts_args_decoded d = erts_args_decode(bytes);
    /* Law 3: ok implies the checker accepted the bytes. */
    if (d.outcome == erts_args_ok) {
      CHECK(chryso_check_erts_args(bytes, erts_args_size) ==
            chryso_abi_reject_ok);
    }
    if (d.outcome != erts_args_ok) {
      CHECK_EQ_U64(d.count, 0);
      char *got[cap];
      const size_t n = build(&d, pool_b, got);
      CHECK(same_argv(got, n, want, nwant));
    }
  }
}

static void test_canonical(void) {
  prop_rng rng = prop_seed(0xca70);
  for (size_t r = 0; r < rounds; r++) {
    const map m = draw_map(&rng);
    uint8_t bytes[erts_args_size];
    encode(&m, bytes);
    const erts_args_decoded d = erts_args_decode(bytes);
    CHECK(d.outcome == erts_args_ok);
    /* decode(encode(m)) == m */
    map back = {};
    for (size_t i = 0; i < d.count; i++) {
      back.present[d.flags[i]] = true;
      back.value[d.flags[i]] = d.values[i];
    }
    CHECK(memcmp(&back, &m, sizeof m) == 0);
    /* An accepted byte string re-encodes to itself. */
    uint8_t again[erts_args_size];
    encode(&back, again);
    CHECK(memcmp(again, bytes, erts_args_size) == 0);
  }
}

static void test_corrupt_one(void) {
  prop_rng rng = prop_seed(0xc022);
  for (size_t r = 0; r < rounds; r++) {
    map m = draw_map(&rng);
    m.present[1] = true; /* at least one present entry */
    uint8_t bytes[erts_args_size];
    encode(&m, bytes);
    const size_t slot = prop_below(&rng, erts_args_capacity);
    switch (prop_below(&rng, 4)) {
    case 0: /* unknown flag */
      put_le(bytes + 16 + 16 * slot, 6 + prop_below(&rng, 100), 4);
      break;
    case 1: /* value out of range: 2 is never valid for a boolean, and 2^32
               never for the rest */
      put_le(bytes + 16 + 16 * slot, 4, 4);
      put_le(bytes + 24 + 16 * slot, 2, 8);
      break;
    case 2: /* reserved word */
      put_le(bytes + 20 + 16 * slot, 1 + prop_below(&rng, 255), 4);
      break;
    default: /* a value on an entry, then force that entry to none */
      put_le(bytes + 16 + 16 * slot, 0, 4);
      put_le(bytes + 24 + 16 * slot, 1 + prop_below(&rng, 255), 8);
      break;
    }
    const erts_args_decoded d = erts_args_decode(bytes);
    /* Corruption may only produce a different canonical map when it turned a
     * present entry into another valid present entry, which these four edits
     * never do. */
    CHECK(d.outcome != erts_args_ok);
    CHECK_EQ_U64(d.count, 0);
  }
}

static void test_shape_and_homomorphism(void) {
  char *want[cap];
  const size_t nwant = stock(want);
  for (uint32_t f = 1; f < flag_count; f++) {
    map m = {};
    m.present[f] = true;
    m.value[f] = max_of(f);
    uint8_t bytes[erts_args_size];
    encode(&m, bytes);
    const erts_args_decoded d = erts_args_decode(bytes);
    char *got[cap];
    const size_t n = build(&d, pool_b, got);
    CHECK_EQ_U64(n, nwant + 2);
    CHECK(strcmp(got[4], erts_flag_arg((chryso_erts_flag)f)) == 0);
    CHECK(strcmp(got[5], f == 4 || f == 5 ? "1" : "4294967295") == 0);
    CHECK(strcmp(got[6], "--") == 0);
    /* Removing the pair gives the stock argv. */
    char *without[cap];
    size_t k = 0;
    for (size_t i = 0; i <= n; i++) {
      if (i != 4 && i != 5) {
        without[k++] = got[i];
      }
    }
    CHECK(same_argv(without, k - 1, want, nwant));
  }
  /* A full map keeps key order before "--". */
  map all = {};
  for (uint32_t f = 1; f <= erts_args_capacity; f++) {
    all.present[f] = true;
  }
  uint8_t bytes[erts_args_size];
  encode(&all, bytes);
  const erts_args_decoded d = erts_args_decode(bytes);
  char *got[cap];
  const size_t n = build(&d, pool_b, got);
  CHECK_EQ_U64(n, nwant + 2 * erts_args_capacity);
  CHECK(strcmp(got[4], "-MMmcs") == 0 && strcmp(got[6], "-MBmmsbc") == 0);
  CHECK(strcmp(got[4 + 2 * erts_args_capacity], "--") == 0);
  /* Too few pointers or too small a pool is refused, not overrun. */
  CHECK_EQ_U64(erts_argv_build(&d, boot, boot_count, pool_c, 1024, got, n), 0);
  CHECK_EQ_U64(erts_argv_build(&d, boot, boot_count, pool_c, 16, got, cap), 0);
  /* A hand-built value claiming more entries than fit, or an unknown flag,
   * is refused rather than read past its arrays or left as a null argv. */
  erts_args_decoded wide = d;
  wide.count = erts_args_capacity + 1;
  CHECK_EQ_U64(build(&wide, pool_c, got), 0);
  erts_args_decoded unknown = d;
  unknown.flags[0] = (chryso_erts_flag)99;
  CHECK_EQ_U64(build(&unknown, pool_c, got), 0);
  /* The widest value prints in full. */
  erts_args_decoded max = {.outcome = erts_args_ok, .count = 1};
  max.flags[0] = chryso_erts_flag_mm_mcs;
  max.values[0] = UINT64_MAX;
  const size_t nmax = build(&max, pool_c, got);
  CHECK_EQ_U64(nmax, nwant + 2);
  CHECK(strcmp(got[5], "18446744073709551615") == 0);
  /* The strings are copies in the pool, so ERTS may rewrite them. */
  CHECK(got[0] >= pool_c && got[0] < pool_c + sizeof pool_c);
}

static void test_rows(void) {
  map m = {};
  m.present[1] = true;
  m.present[4] = true;
  m.value[4] = 1;
  uint8_t bytes[erts_args_size];
  encode(&m, bytes);
  CHECK(erts_args_decode(bytes).outcome == erts_args_ok);
  uint8_t dup[erts_args_size];
  memcpy(dup, bytes, sizeof dup);
  put_le(dup + 32, 1, 4); /* second entry repeats mm_mcs */
  put_le(dup + 40, 0, 8);
  CHECK(erts_args_decode(dup).outcome == erts_args_non_canonical);
  uint8_t swapped[erts_args_size];
  memcpy(swapped, bytes, sizeof swapped);
  put_le(swapped + 16, 4, 4);
  put_le(swapped + 24, 1, 8);
  put_le(swapped + 32, 1, 4);
  put_le(swapped + 40, 0, 8);
  CHECK(erts_args_decode(swapped).outcome == erts_args_non_canonical);
  uint8_t gap[erts_args_size];
  memcpy(gap, bytes, sizeof gap);
  put_le(gap + 32, 0, 4); /* none */
  put_le(gap + 40, 0, 8);
  put_le(gap + 48, 4, 4); /* a flag after none */
  put_le(gap + 56, 1, 8);
  CHECK(erts_args_decode(gap).outcome == erts_args_non_canonical);
  uint8_t big[erts_args_size];
  memcpy(big, bytes, sizeof big);
  put_le(big + 24, (uint64_t)UINT32_MAX + 1, 8);
  CHECK(erts_args_decode(big).outcome == erts_args_bad_value);
  uint8_t version[erts_args_size];
  memcpy(version, bytes, sizeof version);
  put_le(version + 8, 2, 2);
  CHECK(erts_args_decode(version).outcome == erts_args_rejected);
  CHECK(strcmp(erts_args_outcome_name(erts_args_non_canonical),
               "non-canonical") == 0);
}

int main(void) {
  test_identity_and_totality();
  test_canonical();
  test_corrupt_one();
  test_shape_and_homomorphism();
  test_rows();
  return check_finish("erts_args");
}

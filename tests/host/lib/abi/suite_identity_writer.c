/* Laws of the identity writer (identity_writer.h lists them with their
 * planted defects). argv[1] is the golden vector directory, so the
 * golden-vector law holds the writer to bytes tools/abi built from its own
 * model, not to this suite. */
#include "check.h"
#include "identity_gate.h"
#include "identity_writer.h"
#include "prop.h"

#include <stdio.h>
#include <string.h>

static constexpr unsigned int runs = 2000;
static constexpr size_t page_size = sizeof(chryso_worker_identity);
static constexpr size_t body_size =
    offsetof(chryso_worker_identity_header, desired);

static chryso_worker_identity page;
static chryso_worker_identity before;

/* The standard check value of CRC-32 (IEEE). */
static void test_crc_check_value(void) {
  const uint8_t text[] = "123456789";
  CHECK_EQ_U64(chryso_abi_crc32(text, 9), UINT32_C(0xCBF43926));
}

/* Pool shapes from a menu: one slot, the shipped split, and the edges of the
 * split (no small slots, all small). */
typedef struct {
  unsigned int slots;
  unsigned int small;
} pool_shape;

static const pool_shape shapes[] = {
    {1, 1}, {1, 0}, {2, 1}, {16, 12}, {16, 0}, {16, 16}, {65535, 300},
};
static constexpr size_t shape_count = sizeof shapes / sizeof shapes[0];

static uint64_t draw_generation(prop_rng *rng) {
  const uint64_t menu[] = {1, 2, 7, UINT64_MAX - 1, UINT64_MAX};
  return prop_chance(rng, 50) ? menu[prop_below(rng, 5)] : prop_next(rng) | 1u;
}

/* Every write is a page the checker accepts, with the class the
 * worker derives for that slot. */
static void test_written_pages_check(void) {
  prop_rng rng = prop_seed(1);
  for (unsigned int i = 0; i < runs; i++) {
    const pool_shape s = shapes[prop_below(&rng, shape_count)];
    const identity_assignment a = {
        .slot = (uint16_t)prop_below(&rng, s.slots),
        .generation = draw_generation(&rng),
        .workload_ref = prop_next(&rng),
    };
    /* Over junk, so nothing the writer leaves alone can pass for written. */
    for (size_t b = 0; b < page_size; b++) {
      ((uint8_t *)&page)[b] = (uint8_t)prop_next(&rng);
    }
    CHECK(identity_write(&page, a, s.slots, s.small) == identity_write_ok);
    CHECK(chryso_check_worker_identity((const uint8_t *)&page, page_size) ==
          chryso_abi_reject_ok);
    CHECK_EQ_U64(page.header.class, worker_class_of(a.slot, s.small));
    CHECK_EQ_U64(page.header.slot, a.slot);
    CHECK_EQ_U64(page.header.generation, a.generation);
    CHECK_EQ_U64(page.header.desired, chryso_slot_desired_run);
  }
}

/* The golden vector's fields give its sealed body, byte for byte. The
 * live fields after the body (completion_ack, round) differ by design: the
 * vector carries nonzero ones, and the writer starts an incarnation. */
static void test_golden_vector(const char *dir) {
  char path[512];
  CHECK(snprintf(path, sizeof path, "%s/identity_ok.bin", dir) <
        (int)sizeof path);
  FILE *f = fopen(path, "rb");
  CHECK(f != nullptr);
  if (f == nullptr) {
    return;
  }
  static uint8_t golden[sizeof(chryso_worker_identity)];
  CHECK_EQ_U64(fread(golden, 1, sizeof golden, f), sizeof golden);
  (void)fclose(f);

  chryso_worker_identity_header g;
  memcpy(&g, golden, sizeof g);
  const identity_assignment a = {.slot = g.slot,
                                 .generation = g.generation,
                                 .workload_ref = g.workload_ref};
  /* The vector's slot 3 is small in the shipped split. */
  CHECK(identity_write(&page, a, 16, 12) == identity_write_ok);
  CHECK(memcmp(&page, golden, body_size) == 0);
  CHECK_EQ_U64(page.header.desired, g.desired);
}

/* A refused write changes nothing, and the refusals are the stated
 * ones: generation 0, and a slot at or past the pool's size. */
static void test_refusals(void) {
  prop_rng rng = prop_seed(2);
  for (unsigned int i = 0; i < runs; i++) {
    const pool_shape s = shapes[prop_below(&rng, shape_count)];
    for (size_t b = 0; b < page_size; b++) {
      ((uint8_t *)&page)[b] = (uint8_t)prop_next(&rng);
    }
    memcpy(&before, &page, page_size);
    const bool zero = prop_chance(&rng, 50);
    const uint32_t past = s.slots + (uint32_t)prop_below(&rng, 3);
    const identity_assignment a = {
        .slot = zero ? (uint16_t)prop_below(&rng, s.slots)
                     : (uint16_t)(past > UINT16_MAX ? UINT16_MAX : past),
        .generation = zero ? 0 : draw_generation(&rng),
        .workload_ref = prop_next(&rng),
    };
    if (!zero && a.slot < s.slots) {
      continue; /* 65535 slots: no u16 slot lies past the pool */
    }
    CHECK(identity_write(&page, a, s.slots, s.small) ==
          (zero ? identity_write_zero_generation : identity_write_bad_slot));
    CHECK(memcmp(&page, &before, page_size) == 0);
  }
}

int main(int argc, char **argv) {
  CHECK(argc == 2);
  test_crc_check_value();
  test_written_pages_check();
  if (argc == 2) {
    test_golden_vector(argv[1]);
  }
  test_refusals();
  return check_finish("identity_writer");
}

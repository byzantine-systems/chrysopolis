/* exit_cause.h: the BEAM's exit cause as a sum type over fault offsets.
 *
 * Laws:
 * - identity: every exit code keeps its old offset, code & 0xff, the one
 *   beam_exit_fault_addr computes;
 * - round trip: decode(encode(c)) == c for every cause and code;
 * - disjoint: no offset decodes as two causes, and every offset fits the
 *   reserved range (4096 bytes in system_abi.zig);
 * - classification: oom exactly when an ENOMEM refusal was recorded;
 * - totality: every offset decodes, unknown beyond the encoded ranges.
 *
 * Planted defects (each run on a copy of the tree):
 * | Defect | Caught by |
 * |---|---|
 * | oom placed at 0xff, overlapping exit(255) | disjoint, round_trip |
 * | classify ignores enomem | classification |
 * | exit codes shifted by one | identity |
 */
#include "check.h"

#include "exit_cause.h"

#include <stdint.h>

static constexpr uint64_t exit_fault_size = 4096;

static void test_identity(void) {
  for (int status = -300; status <= 300; status++) {
    const exit_cause c = exit_cause_classify(status, false);
    CHECK(c.kind == exit_cause_exit);
    CHECK_EQ_U64(exit_cause_offset(c), (unsigned int)status & 0xffu);
  }
}

static void test_round_trip(void) {
  const exit_cause_kind kinds[] = {exit_cause_exit, exit_cause_oom};
  for (size_t k = 0; k < 2; k++) {
    for (unsigned int code = 0; code < 256; code++) {
      const exit_cause c = {.kind = kinds[k], .code = (uint8_t)code};
      const exit_cause d = exit_cause_decode(exit_cause_offset(c));
      CHECK(d.kind == c.kind);
      CHECK_EQ_U64(d.code, c.code);
    }
  }
}

static void test_disjoint_and_total(void) {
  CHECK(exit_cause_max_offset < exit_fault_size);
  size_t exits = 0;
  size_t ooms = 0;
  for (uint64_t offset = 0; offset < exit_fault_size; offset++) {
    const exit_cause d = exit_cause_decode(offset);
    switch (d.kind) {
    case exit_cause_exit:
      exits++;
      CHECK(offset < 0x100);
      break;
    case exit_cause_oom:
      ooms++;
      CHECK(offset >= 0x100 && offset < 0x200);
      break;
    case exit_cause_unknown:
      CHECK(offset >= 0x200);
      break;
    }
  }
  CHECK_EQ_U64(exits, 256);
  CHECK_EQ_U64(ooms, 256);
  CHECK(exit_cause_decode(UINT64_MAX).kind == exit_cause_unknown);
}

static void test_classification(void) {
  CHECK(exit_cause_classify(1, true).kind == exit_cause_oom);
  CHECK_EQ_U64(exit_cause_offset(exit_cause_classify(1, true)), 0x101);
  CHECK(exit_cause_classify(1, false).kind == exit_cause_exit);
  CHECK(exit_cause_classify(0, true).kind == exit_cause_oom);
  /* An unknown kind never encodes outside the exit range. */
  const exit_cause bogus = {.kind = exit_cause_unknown, .code = 7};
  CHECK_EQ_U64(exit_cause_offset(bogus), 7);
}

int main(void) {
  test_identity();
  test_round_trip();
  test_disjoint_and_total();
  test_classification();
  return check_finish("exit_cause");
}

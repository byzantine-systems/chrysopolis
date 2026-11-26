#include "fixture_ppc.h"
#include "root_status_reader.h"

#include <chrysopolis/system_abi.h>

#include <microkit.h>

extern uintptr_t root_status_view;

/* Copy attempts before a status read is given up as torn. */
static constexpr unsigned int status_attempts = 3;

static chryso_root_status_page status_scratch;

void fixture_put_dec(uint64_t v) {
  /* 20 digits for UINT64_MAX, and the terminator. */
  char buf[21];
  size_t i = sizeof(buf);
  buf[--i] = '\0';
  do {
    buf[--i] = (char)('0' + v % 10);
    v /= 10;
  } while (v != 0);
  microkit_dbg_puts(&buf[i]);
}

fixture_reply fixture_call(uint16_t opcode, uint16_t count,
                           const uint64_t args[static fixture_ppc_words]) {
  for (size_t i = 0; i < fixture_ppc_words; i++) {
    microkit_mr_set((uint8_t)i, args[i]);
  }
  const microkit_msginfo info = microkit_ppcall(
      chryso_control_pp_channel_beam, microkit_msginfo_new(opcode, count));
  fixture_reply r = {.label = microkit_msginfo_get_label(info)};
  if (microkit_msginfo_get_count(info) == fixture_ppc_words) {
    for (size_t i = 0; i < fixture_ppc_words; i++) {
      r.values[i] = microkit_mr_get((uint8_t)i);
    }
  }
  return r;
}

fixture_status_read fixture_read_status(chryso_root_status_page *out) {
  if (root_status_view != chryso_control_status_beam_vaddr) {
    return fixture_status_unmapped;
  }
  const root_status_read_result got =
      root_status_read((const chryso_root_status_page *)root_status_view,
                       &status_scratch, out, sizeof(*out), status_attempts);
  return got == root_status_read_ok ? fixture_status_ok
                                    : fixture_status_unreadable;
}

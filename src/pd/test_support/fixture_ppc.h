#ifndef CHRYSOPOLIS_FIXTURE_PPC_H
#define CHRYSOPOLIS_FIXTURE_PPC_H 1

/* What the beam_test.elf fixtures share: console numbers, one PPC to Root
 * with its reply, and one validated read of Root's status page. Test images
 * only. Every call blocks the whole beam_server TCB, so the fixtures run
 * before ERTS from runtime_lifecycle_start, never from a running VM. Not
 * reentrant: the status read keeps its scratch copy in .bss.
 *
 * Root must sit above beam_server in priority, which Microkit requires of
 * every PPC callee and restart-topology checks. A channel the SDF does not
 * declare makes libmicrokit print and return an empty message, label 0,
 * which is chryso_ctl_result_unset and matches no step, so it surfaces as
 * an unexpected result rather than a pass. Output goes through
 * microkit_dbg_puts, which a release kernel drops: the fixtures need the
 * debug board configuration every image uses. Nothing here touches libc,
 * so the fixtures may run before libc_init. */
#include <chrysopolis/root_control.h>

#include <stddef.h>
#include <stdint.h>

/* Message words in a command and its reply. */
static constexpr size_t fixture_ppc_words = 4;

typedef struct {
  /* Root's reply label as sent, a machine word. Compared with an expected
   * chryso_ctl_result widened to it, never narrowed into the enum, so a
   * label past the enum's 16 bits cannot alias a known result. */
  uint64_t label;
  /* Zero unless Root answered with all four words. */
  uint64_t values[fixture_ppc_words];
} fixture_reply;

typedef enum : uint8_t {
  fixture_status_ok,
  /* root_status_view is not the ABI's address: this image has no page. */
  fixture_status_unmapped,
  /* No valid copy within the bounded attempts. */
  fixture_status_unreadable,
} fixture_status_read;

/* v in decimal on the debug console, no newline. */
void fixture_put_dec(uint64_t v);

/* One command over the PPC channel: count of the args words go out, and the
 * reply's label carries Root's result. */
[[__nodiscard__]] fixture_reply
fixture_call(uint16_t opcode, uint16_t count,
             const uint64_t args[static fixture_ppc_words]);

/* True when r carries exactly the result expect. */
[[__nodiscard__]] static inline bool
fixture_result_is(const fixture_reply *r, chryso_ctl_result expect) {
  return r->label == (uint64_t)expect;
}

/* One copy of Root's status page into out, through the shared reader. */
[[__nodiscard__]] fixture_status_read
fixture_read_status(chryso_root_status_page *out);

#endif

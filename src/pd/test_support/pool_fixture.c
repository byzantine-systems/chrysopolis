/* Test-image-only readiness fixture for the worker pool. Off unless
 * modules/images.nix patches the magic into .pool_fixture_config, so the
 * shared ERTS test ELF behaves as before in every other image.
 *
 * It runs from runtime_lifecycle_start, before ERTS, on the BEAM's first
 * incarnation only, and only on an image whose every slot Root holds
 * stopped at generation 0. It then:
 *   - writes and seals slot 0's (small) and slot 12's (large) identity at
 *     generation 1, and starts each through Root,
 *   - writes slot 1's identity claiming slot 2 (also small, so only the slot
 *     field differs from a good page) and starts it, so its worker must
 *     refuse it with identity_slot,
 *   - replays that last start, which Root must answer already_done with the
 *     stored reply,
 *   - asks to start live slot 0 again with a fresh fence, which Root must
 *     refuse, and slot 12 with the fence from before any start, which Root
 *     must call stale.
 * Each step prints POOL_FIXTURE|<step>|result=<label>|ok or |unexpected and
 * stops the script on the first unexpected one. Each identity written prints
 * POOL_FIXTURE|identity|slot=K|gen=G|crc=C, the want the testbed judges
 * against. It never waits for a worker: whether a slot became ready is the
 * probe's to judge, after the shell is up.
 *
 * An identity is written only while Root holds its slot stopped, and
 * the start that follows is a PPC, so the worker never reads a page mid-write
 * (identity_writer.h). */
#include "fixture_ppc.h"
#include "identity_writer.h"
#include "journal.h"

#include <chrysopolis/system_abi.h>

#include <microkit.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* "POOLFIX1" little-endian. The image build writes it to enable the fixture. */
static constexpr uint64_t pool_fixture_magic = UINT64_C(0x315849464c4f4f50);

__attribute__((__section__(".pool_fixture_config"),
               used)) volatile uint64_t pool_fixture_config = 0;

extern uintptr_t pool_status_view;

void pool_fixture_run(void);

static chryso_root_status_page fixture_status;

static constexpr uint64_t generation = 1;

/* Window k's identity page, from the one symbol the Microkit tool patches
 * (slot 0's status page) and the ABI's per-slot stride, as
 * runtime_pool_dev.c finds the status pages. */
static chryso_worker_identity *identity_page(unsigned int window) {
  const uintptr_t first =
      pool_status_view - (uintptr_t)(chryso_pool_status_beam_base_vaddr -
                                     chryso_pool_identity_beam_base_vaddr);
  return (chryso_worker_identity *)(first + (uintptr_t)window *
                                                chryso_pool_beam_window_stride);
}

/* Window k's request journal, found the same way. */
static chryso_journal_page *request_page(unsigned int window) {
  const uintptr_t first =
      pool_status_view -
      (uintptr_t)(chryso_pool_status_beam_base_vaddr -
                  chryso_pool_transport_request_beam_base_vaddr);
  return (chryso_journal_page *)(first + (uintptr_t)window *
                                             chryso_pool_beam_window_stride);
}

static unsigned int child_of(unsigned int window) {
  return chryso_pool_child_base + window;
}

static void report(const char *name, uint64_t label, bool ok) {
  microkit_dbg_puts("POOL_FIXTURE|");
  microkit_dbg_puts(name);
  microkit_dbg_puts("|result=");
  fixture_put_dec(label);
  microkit_dbg_puts(ok ? "|ok\n" : "|unexpected\n");
}

static void stop_with(const char *why) {
  microkit_dbg_puts("POOL_FIXTURE|");
  microkit_dbg_puts(why);
  microkit_dbg_puts("\n");
}

/* Every slot stopped at generation 0: nothing has been assigned yet. */
static bool pool_untouched(void) {
  for (unsigned int k = 0; k < chryso_pool_slots; k++) {
    const chryso_root_child_status *row = &fixture_status.children[child_of(k)];
    if (row->state != chryso_root_child_wire_state_stopped ||
        row->slot_generation != 0) {
      microkit_dbg_puts("POOL_FIXTURE|not-stopped|slot=");
      fixture_put_dec(k);
      microkit_dbg_puts("\n");
      return false;
    }
  }
  return true;
}

/* Writes window's identity claiming slot claimed, and prints the want. */
static bool assign(unsigned int window, uint16_t claimed) {
  chryso_worker_identity *page = identity_page(window);
  const identity_assignment a = {
      .slot = claimed, .generation = generation, .workload_ref = window};
  const identity_write_result got = identity_write(
      page, a, chryso_pool_slots, (unsigned int)chryso_pool_classes[0].count);
  if (got != identity_write_ok) {
    report("identity-write", got, false);
    return false;
  }
  /* The worker serves only a request journal of its own generation, and
   * checks it before it reports ready, so the journal starts before the
   * slot does. */
  journal_reset(request_page(window), journal_requests, (uint16_t)window,
                generation);
  microkit_dbg_puts("POOL_FIXTURE|identity|slot=");
  fixture_put_dec(window);
  microkit_dbg_puts("|gen=");
  fixture_put_dec(generation);
  microkit_dbg_puts("|crc=");
  fixture_put_dec(page->header.crc32);
  microkit_dbg_puts("\n");
  return true;
}

/* START_SLOT for window with the fence from the page last read. */
static void start_args(unsigned int window, uint64_t gen,
                       uint64_t args[static fixture_ppc_words]) {
  args[0] = child_of(window);
  args[1] = fixture_status.header.root_generation;
  args[2] = fixture_status.header.seq;
  args[3] = gen;
}

/* A start Root must accept: ok, carrying the generation, and published at a
 * seq past the fence. args gets the words sent. */
static bool start(const char *name, unsigned int window,
                  uint64_t args[static fixture_ppc_words],
                  fixture_reply *reply) {
  if (fixture_read_status(&fixture_status) != fixture_status_ok) {
    report(name, chryso_ctl_result_unset, false);
    return false;
  }
  start_args(window, generation, args);
  *reply = fixture_call(chryso_pp_opcode_start_slot, fixture_ppc_words, args);
  const bool ok = fixture_result_is(reply, chryso_ctl_result_ok) &&
                  reply->values[0] == generation && reply->values[1] > args[2];
  report(name, reply->label, ok);
  return ok;
}

static bool run_script(void) {
  /* The fence from before any start, for the stale step. */
  const uint64_t first_generation = fixture_status.header.root_generation;
  const uint64_t first_seq = fixture_status.header.seq;
  uint64_t args[fixture_ppc_words] = {};
  fixture_reply last = {};

  if (!assign(0, 0) || !start("start-small", 0, args, &last) ||
      !assign(12, 12) || !start("start-large", 12, args, &last) ||
      !assign(1, 2) || !start("start-wrong", 1, args, &last)) {
    return false;
  }

  /* The last completed command again, word for word. */
  const fixture_reply retry =
      fixture_call(chryso_pp_opcode_start_slot, fixture_ppc_words, args);
  bool same = true;
  for (size_t i = 0; i < fixture_ppc_words; i++) {
    same = same && retry.values[i] == last.values[i];
  }
  const bool retry_ok =
      fixture_result_is(&retry, chryso_ctl_result_already_done) && same;
  report("retry", retry.label, retry_ok);
  if (!retry_ok) {
    return false;
  }

  /* A live slot cannot be started, whatever the generation. */
  if (fixture_read_status(&fixture_status) != fixture_status_ok) {
    report("live", chryso_ctl_result_unset, false);
    return false;
  }
  start_args(0, generation + 1, args);
  const fixture_reply live =
      fixture_call(chryso_pp_opcode_start_slot, fixture_ppc_words, args);
  const bool live_ok = fixture_result_is(&live, chryso_ctl_result_refused);
  report("live", live.label, live_ok);
  if (!live_ok) {
    return false;
  }

  /* A fence from before the starts: stale, with Root's current words. */
  const uint64_t old[fixture_ppc_words] = {child_of(12), first_generation,
                                           first_seq, generation + 1};
  const fixture_reply stale =
      fixture_call(chryso_pp_opcode_start_slot, fixture_ppc_words, old);
  const bool stale_ok = fixture_result_is(&stale, chryso_ctl_result_stale) &&
                        stale.values[1] > first_seq &&
                        stale.values[2] == generation;
  report("stale", stale.label, stale_ok);
  return stale_ok;
}

void pool_fixture_run(void) {
  if (pool_fixture_config != pool_fixture_magic) {
    return;
  }
  if (pool_status_view != chryso_pool_status_beam_base_vaddr) {
    stop_with("no-pool");
    return;
  }
  switch (fixture_read_status(&fixture_status)) {
  case fixture_status_ok:
    break;
  case fixture_status_unmapped:
    stop_with("invalid-map");
    return;
  case fixture_status_unreadable:
    stop_with("status-unreadable");
    return;
  }
  if (fixture_status.header.beam_incarnation != 1) {
    stop_with("later");
    return;
  }
  if (!pool_untouched() || !run_script()) {
    return;
  }
  microkit_dbg_puts("POOL_FIXTURE|done\n");
}

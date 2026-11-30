/*
 * worker.c - one native worker slot, the adapter around the pure identity
 * gate and boot machine (identity_gate.c, boot_machine.c).
 *
 * One worker.elf runs as all 16 slots. The Microkit tool patches each PD's
 * own name ("worker<k>") into microkit_name and the addresses of its five
 * regions into the setvar symbols below, so the slot, its class and its pages
 * come from the image, never from a per-slot build.
 *
 * Root stops every slot at its init and runs one only by START_SLOT, after
 * the BEAM has written the identity page. A worker that runs anyway (before
 * Root's stop, or with no identity yet) finds an all-zero identity body and
 * returns dormant: it writes nothing and touches no queue or heap. An
 * assigned worker checks a private copy of its identity, then writes its
 * status header first (phase booting, its generation), zeroes its heap in
 * bounded chunks with progress published after each, and only then publishes
 * ready. An identity that fails the gate publishes failed with the reason.
 *
 * Restart state. microkit_pd_restart rewrites only the PC, and
 * libmicrokit's _start is a single branch to main, so nothing resets the
 * stack pointer, .data or .bss. Hence:
 *   - _start below replaces libmicrokit's crt0.o (the linker extracts it from
 *     libmicrokit.a only for an undefined _start) and reinstalls the stack
 *     pointer the loader gave the first boot, saved in worker_boot_sp, so a
 *     slot stopped or faulted deep in a call never restarts on a short stack;
 *   - every value this file relies on lives in one record that init()
 *     zeroes first;
 *   - the worker never uses microkit_deferred_notify, so libmicrokit's
 *     microkit_have_signal is never left set across a restart;
 *   - the setvar words and microkit_name are patched once by the tool and
 *     only read here, so they survive a restart unchanged.
 * A notification left over from the previous incarnation is only a hint:
 * the handler acts on the identity page, never on the signal itself.
 */
#include "boot_machine.h"
#include "exec.h"
#include "identity_gate.h"
#include "journal.h"
#include "liveness.h"

#include <chrysopolis/system_abi.h>
#include <microkit.h>

#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>

/* Patched by the Microkit tool through setvar_vaddr (tools/sdf/topology/
 * pool.zig). Zero means the region is not mapped, and the worker then stays
 * dormant. */
uintptr_t worker_identity;
uintptr_t worker_status;
uintptr_t worker_heap_start;
/* The request and completion journals. Every pool SDF maps them, and the tool
 * refuses an image whose ELF lacks a mapped setvar, so they exist before the
 * code that reads them. */
uintptr_t worker_request_view;
uintptr_t worker_completion_start;

/* The first boot's stack pointer, saved by _start and reinstalled on every
 * later entry. Outside the state record, which init() zeroes. */
uintptr_t worker_boot_sp;

/* Heap words zeroed per step: 32 KiB, so progress moves many times per
 * scheduling period even at the small class's budget. */
static constexpr size_t scrub_chunk_words = 4096;

/* Work chunks run per pump, between two looks at the round and two status
 * publications. A chunk is chunk_spins turns of a counting loop. Both are
 * small so a CANCEL or a round is seen within a fraction of a period. */
static constexpr uint32_t chunks_per_batch = 16;
/* Batches one wake runs before it returns, so notified() never runs
 * unbounded. Work left over waits for the next wake: the BEAM's scan tick
 * hints a slot whose status page shows queued jobs (runtime_pool_device.c,
 * HINT), since Microkit gives a PD no way to wake itself. */
static constexpr unsigned int batches_per_wake = 8;
static constexpr uint32_t chunk_spins = 2048;

static_assert(sizeof(chryso_worker_identity) == 4096);
static_assert(sizeof(chryso_worker_status) == 4096);
static_assert(chryso_journal_capacity <= UINT32_MAX);

/* The data cache line of the Arm cores the image targets. */
static constexpr size_t cache_line = 64;

typedef struct {
  worker_boot boot;
  worker_status_fields fields;
  exec_state machine;
  exec_io io;
  /* The last round answered and when (liveness.c). */
  worker_live live;
  /* The identity page as read once at boot, so the gate judges one copy.
   * Both page copies start on a cache line, as the shared pages they copy
   * do, so each 256-byte journal entry lands on four lines, not five. The
   * alignment may pad before this member. */
  alignas(cache_line) uint8_t identity[sizeof(chryso_worker_identity)];
  /* Private page the request journal's header and entries are copied into
   * before they are judged. */
  alignas(cache_line) chryso_journal_page scratch;
} worker_state;
static_assert(offsetof(worker_state, scratch) % cache_line == 0);

static worker_state state;

static void put_dec(uint64_t v) {
  char buf[21];
  size_t i = sizeof(buf);
  buf[--i] = '\0';
  do {
    buf[--i] = (char)('0' + (v % 10));
    v /= 10;
  } while (v != 0);
  microkit_dbg_puts(&buf[i]);
}

static void log_slot(const char *what) {
  microkit_dbg_puts("WORKER|");
  microkit_dbg_puts(what);
  microkit_dbg_puts("|slot=");
  put_dec(state.fields.slot);
  microkit_dbg_puts("|generation=");
  put_dec(state.fields.generation);
}

static chryso_worker_status *status_page(void) {
  return (chryso_worker_status *)worker_status;
}

static const chryso_worker_identity_header *identity_page(void) {
  return (const chryso_worker_identity_header *)worker_identity;
}

static void publish(void) {
  if (!worker_status_publish(status_page(), &state.boot, &state.fields)) {
    microkit_dbg_puts("WORKER|status|exhausted\n");
  }
}

/* The generic counter, which runs at a fixed frequency on every core. */
static uint64_t ticks(void) {
  uint64_t v = 0;
  __asm__ volatile("mrs %0, cntpct_el0" : "=r"(v));
  return v;
}

/* Burns the CPU time chunks of spin or stall stand for. The volatile sink
 * keeps the loop from being folded away. */
static void burn(uint32_t chunks) {
  volatile uint32_t sink = 0;
  for (uint32_t c = 0; c < chunks; c++) {
    for (uint32_t i = 0; i < chunk_spins; i++) {
      sink = sink + i;
    }
  }
}

/* One look at the identity page's round (liveness.c decides). An answer
 * goes out with the next publication. */
static void answer_round(void) {
  const uint64_t round =
      atomic_load_explicit(&identity_page()->round, memory_order_acquire);
  const worker_live_activity activity =
      worker_live_activity_of(exec_head_workload(&state.machine));
  if (worker_live_on_wake(&state.live, state.boot.phase, activity, round,
                          ticks()) == worker_live_answer) {
    state.fields.round_echo = state.live.echo;
    state.fields.heartbeat_ticks = state.live.ticks;
  }
}

/* Copies the machine's position and counts into the next publication. */
static void sync_fields(void) {
  state.fields.request_ack = state.io.request_ack;
  state.fields.accepted_count = state.machine.accepted;
  state.fields.completed_count = state.machine.completed;
  state.fields.failed_count = state.machine.failed;
  /* At most chryso_journal_capacity (exec.h), so it fits the page's u32. */
  state.fields.queue_depth = (uint32_t)exec_queue_depth(&state.machine);
  state.fields.work_progress = state.machine.progress;
}

static void fail_journal(void) {
  if (worker_boot_apply(&state.boot, worker_boot_journal_bad,
                        chryso_worker_fail_reason_journal)) {
    publish();
  }
  log_slot("failed");
  microkit_dbg_puts("|reason=journal\n");
}

/* The drain's phases follow the machine: draining once a DRAIN was taken,
 * drained once its completion is out. */
static void follow_drain(void) {
  if (state.boot.phase == chryso_worker_phase_ready && state.machine.draining) {
    (void)worker_boot_apply(&state.boot, worker_boot_drain_started,
                            chryso_worker_fail_reason_none);
  }
  if (state.boot.phase == chryso_worker_phase_draining &&
      !state.machine.drain_owed) {
    (void)worker_boot_apply(&state.boot, worker_boot_drain_done,
                            chryso_worker_fail_reason_none);
  }
}

/* exec_pump's announcement: the position goes out on the status page
 * before any effect of the entries it covers (exec_io.announce). */
static void announce_ack(void *ctx, uint64_t request_ack) {
  (void)ctx;
  (void)request_ack;
  sync_fields();
  publish();
}

/* Serves the request journal for at most batches_per_wake batches, or until
 * there is nothing to run and nothing the credit lets the worker take. Each
 * batch: answer the round (liveness.c keeps a stalled worker silent), pump,
 * burn the chunks run, follow the drain, publish, and notify the BEAM when
 * completions were published. The status page's queue_depth tells the BEAM
 * whether work was left for the next wake. */
static void serve(void) {
  for (unsigned int batch = 0; batch < batches_per_wake; batch++) {
    answer_round();
    state.io.completion_ack = atomic_load_explicit(
        &identity_page()->completion_ack, memory_order_acquire);
    exec_pump_report report = {};
    const exec_pump_result r = exec_pump(&state.machine, &state.io, ticks(),
                                         chunks_per_batch, &report);
    burn(report.ran);
    if (r == exec_pump_failed) {
      sync_fields();
      fail_journal();
      return;
    }
    sync_fields();
    follow_drain();
    publish();
    if (report.published > 0) {
      microkit_notify(chryso_pool_transport_worker_channel);
    }
    if (r != exec_pump_busy) {
      return;
    }
  }
}

void init(void) {
  /* .bss is not zeroed again on a restart, so every incarnation clears the
   * record here. The compiler lowers this to one memset of state (Zig's
   * compiler_rt supplies it), with no copy of the record on the stack. */
  state = (worker_state){};
  uint16_t slot = 0;
  const bool named = worker_slot_of_name(microkit_name, MICROKIT_PD_NAME_LENGTH,
                                         chryso_pool_slots, &slot);
  if (!named || worker_identity == 0 || worker_status == 0 ||
      worker_heap_start == 0 || worker_request_view == 0 ||
      worker_completion_start == 0) {
    microkit_dbg_puts("WORKER|unwired\n");
    return;
  }
  const uint16_t klass = worker_class_of(slot, chryso_pool_classes[0].count);
  state.fields.slot = slot;
  state.fields.klass = klass;

  /* One copy, so the gate and everything after it judge the same bytes. */
  const volatile uint8_t *src = (const volatile uint8_t *)worker_identity;
  for (size_t i = 0; i < sizeof(state.identity); i++) {
    state.identity[i] = src[i];
  }
  const worker_identity_verdict verdict =
      worker_identity_check(state.identity, slot, klass);
  if (verdict.kind == worker_identity_dormant) {
    microkit_dbg_puts("WORKER|dormant|slot=");
    put_dec(slot);
    microkit_dbg_puts("\n");
    return;
  }
  state.fields.generation = chryso_abi_load_u64le(
      state.identity + offsetof(chryso_worker_identity_header, generation));
  state.fields.identity_crc32 = chryso_abi_load_u32le(
      state.identity + offsetof(chryso_worker_identity_header, crc32));
  state.boot =
      worker_boot_new(chryso_pool_classes[klass].heap_size / sizeof(uint64_t));

  const worker_boot_event event = verdict.kind == worker_identity_valid
                                      ? worker_boot_identity_valid
                                      : worker_boot_identity_bad;
  if (!worker_boot_apply(&state.boot, event, verdict.reason) ||
      !worker_status_begin(status_page(), &state.boot, &state.fields)) {
    microkit_dbg_puts("WORKER|boot|refused\n");
    return;
  }
  if (verdict.kind != worker_identity_valid) {
    log_slot("failed");
    microkit_dbg_puts("|reason=");
    put_dec(verdict.reason);
    microkit_dbg_puts("\n");
    return;
  }

  volatile uint64_t *heap = (volatile uint64_t *)worker_heap_start;
  while (worker_boot_scrub(&state.boot, heap, scrub_chunk_words) != 0) {
    publish();
  }
  if (!worker_boot_apply(&state.boot, worker_boot_scrubbed,
                         chryso_worker_fail_reason_none)) {
    microkit_dbg_puts("WORKER|boot|refused\n");
    return;
  }

  /* The BEAM starts the request journal for this generation before it
   * starts the slot. The completion journal is this worker's own. */
  state.io = (exec_io){
      .requests = (const chryso_journal_page *)worker_request_view,
      .scratch = &state.scratch,
      .completions = (chryso_journal_page *)worker_completion_start,
      .generation = state.fields.generation,
      .announce = announce_ack,
  };
  exec_reset(&state.machine);
  if (exec_reconcile(state.io.requests, &state.scratch, state.io.completions,
                     slot, state.fields.generation) != exec_reconcile_ok) {
    fail_journal();
    return;
  }
  if (!worker_boot_apply(&state.boot, worker_boot_reconciled,
                         chryso_worker_fail_reason_none)) {
    microkit_dbg_puts("WORKER|boot|refused\n");
    return;
  }
  publish();
  log_slot("ready");
  microkit_dbg_puts("\n");
}

/* The BEAM's notifications are hints, and they coalesce. A ready worker
 * serves whatever its journal and identity page hold now, whatever the
 * signal. Anything else ignores it. */
void notified(microkit_channel ch) {
  (void)ch;
  if (state.boot.phase != chryso_worker_phase_ready &&
      state.boot.phase != chryso_worker_phase_draining &&
      state.boot.phase != chryso_worker_phase_drained) {
    return;
  }
  serve();
}

/*
 * The entry point, in assembly because it runs before any stack is known to
 * be usable. It stays in .text.start so microkit.ld places it first and
 * e_entry is the address every child of Root shares (modules/images.nix
 * asserts it). The first boot saves the loader's SP; every later entry
 * reinstalls it. worker_boot_sp is addressed with adrp/add, so the entry
 * depends on no literal pool.
 */
__asm__(".section .text.start,\"ax\",%progbits\n"
        ".global _start\n"
        ".type _start, %function\n"
        "_start:\n"
        "    adrp x9, worker_boot_sp\n"
        "    add  x9, x9, :lo12:worker_boot_sp\n"
        "    ldr  x10, [x9]\n"
        "    cbnz x10, 1f\n"
        "    mov  x10, sp\n"
        "    str  x10, [x9]\n"
        "1:\n"
        "    mov  sp, x10\n"
        "    b    main\n"
        ".size _start, . - _start\n");

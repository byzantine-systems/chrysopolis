/*
 * Ordered lifecycle coordinator for beam_server.
 * Subsystems own their state; this file records only startup dependencies and
 * Microkit event ordering.
 */
#include "runtime_lifecycle.h"
#include "rng.h"
#include "runtime_boot.h"
#include "runtime_config.h"
#include "runtime_cothread.h"
#include "runtime_fs.h"
#include "runtime_network.h"
#include "runtime_restart.h"
#include "runtime_syscalls.h"
#include "runtime_timer.h"
#include "runtime_trace.h"
#include "runtime_wait.h"

#include <lions/posix/posix.h>

#include <libmicrokitco.h>
#include <microkit.h>
#include <sddf/timer/client.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <time.h>

static libc_socket_config_t beam_socket_config;

/* Linked only into the ERTS test image; production has no status polling path
 * until the dedicated BEAM adapter is introduced. */
extern void root_status_probe(void) __attribute__((weak));
/* Also test-image only: drives Root's spec consumer across a BEAM restart. */
extern void spec_fixture_run(void) __attribute__((weak));
/* Also test-image only: drives Root's PPC commands before ERTS starts. */
extern void command_fixture_run(void) __attribute__((weak));
/* Also test-image only: assigns and starts pool slots before ERTS starts. */
extern void pool_fixture_run(void) __attribute__((weak));
/* Also test-image only: probes calloc's zero-fill after libc, before ERTS. */
extern void arena_fixture_run(void) __attribute__((weak));
/* Also test-image only: times the timer PPC against the counter, before
 * ERTS (B6.11). */
extern void clock_fixture_run(void) __attribute__((weak));

/* Leftover ready cothreads resume on the next timer tick. */
static void drain_cothreads(void) {
  if (thread_drain()) {
    runtime_trace(runtime_trace_drain_rearm, 0, 0);
    beam_timer_arm(sddf_timer_time_now(timer_config.driver_id));
  }
}

static void runtime_libc_init(bool network_enabled) {
  libc_socket_config_t *config = NULL;
  if (network_enabled) {
    beam_socket_config = socket_config;
    beam_socket_config.tcp_socket_readable = NULL;
    beam_socket_config.tcp_socket_writable = NULL;
    beam_socket_config.tcp_socket_hup = NULL;
    config = &beam_socket_config;
  }
  /* No heap: runtime_syscalls_register_memory already gave the arena brk,
   * mmap, munmap and mprotect, and a heap here would install LionsOS mem.c
   * over beam_heap instead. */
  libc_init(config, NULL, 0);
}

runtime_status_t runtime_lifecycle_start(void) {
  /* Configuration is the only pre-libc stage. No address from a patched blob
   * may be followed before this whole validation pass succeeds. */
  bool network_enabled = false;
  runtime_status_t status = runtime_config_validate(&network_enabled);
  if (status != RUNTIME_STATUS_OK) {
    return status;
  }

  runtime_serial_init();
  beam_boot_banner();
  if (root_status_probe != NULL) {
    root_status_probe();
  }
  if (spec_fixture_run != NULL) {
    spec_fixture_run();
  }
  if (command_fixture_run != NULL) {
    command_fixture_run();
  }
  if (pool_fixture_run != NULL) {
    pool_fixture_run();
  }
  if (clock_fixture_run != NULL) {
    clock_fixture_run();
  }

  /* Binding the filesystem precedes libc because libc_init_file installs its
   * syscall path from these globals. Active filesystem work needs cothreads
   * and therefore happens only after thread_init below. */
  runtime_fs_bind();
  if (!runtime_syscalls_register_memory()) {
    return RUNTIME_STATUS_CONFIG_HEAP;
  }
  runtime_libc_init(network_enabled);
  runtime_syscalls_register();
  rng_init();

  status = thread_init();
  if (status != RUNTIME_STATUS_OK) {
    return status;
  }

  status = runtime_fs_start(beam_warm_start());
  if (status != RUNTIME_STATUS_OK) {
    return status;
  }

  printf("Chrysopolis: beam_server up on the LionsOS reference stack.\n");
  struct timespec now = {};
  if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
    return RUNTIME_STATUS_CLOCK;
  }
  printf("monotonic clock via sDDF timer: %lld.%09lld s\n",
         (long long)now.tv_sec, (long long)now.tv_nsec);

  /* lwIP comes last among services. Its callbacks need libc and its periodic
   * work needs both the timer and the Microkit event lifecycle. */
  runtime_network_init(network_enabled);
  /* After libc, cothreads and the filesystem, so calloc works. */
  if (arena_fixture_run != NULL) {
    arena_fixture_run();
  }
  status = runtime_payload_start(network_enabled);
  if (status != RUNTIME_STATUS_OK) {
    return status;
  }
  drain_cothreads();

  printf("Chrysopolis: init() returned; Microkit event loop live.\n");
  return RUNTIME_STATUS_OK;
}

void runtime_lifecycle_notified(microkit_channel ch) {
  runtime_trace(runtime_trace_notified, (int64_t)ch, 0);
  runtime_timer_notified(ch);
  runtime_network_notified(ch);
  thread_notified(ch);
  thread_io_wake();
  runtime_network_flush();
  runtime_payload_external_event(ch);
  drain_cothreads();
}

void runtime_lifecycle_fail(runtime_status_t status) {
  microkit_dbg_puts("BEAM|lifecycle|FATAL|stage=");
  microkit_dbg_puts(runtime_status_stage(status));
  microkit_dbg_puts("|status=");
  microkit_dbg_puts(runtime_status_name(status));
  microkit_dbg_puts("|code=");
  char code[runtime_status_code_text_size] = {};
  (void)runtime_status_format_code(status, code);
  microkit_dbg_puts(code);
  microkit_dbg_puts("\n");

  if (!runtime_status_is_config_failure(status)) {
    beam_request_restart((int)status);
  }

  for (;;) {
    seL4_Yield();
  }
}

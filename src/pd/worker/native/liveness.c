/* The header's rule table, top to bottom. */
#include "liveness.h"

#include <chrysopolis/orchestrator_abi.h>

/* The liveness smoke's negative controls, each a worker.elf flavour: one
 * answers through a stall, the other never answers while idle. The markers
 * let pool-nc-absent prove no shipped worker.elf was built this way. retain
 * keeps them through the linker's section GC. */
#ifdef WORKER_DEFECT_STALL_ECHO
[[__gnu__::__used__,
  __gnu__::__retain__]] const char chryso_worker_defect_stall_echo[] =
    "worker-defect-stall-echo";
#endif
#ifdef WORKER_DEFECT_IDLE_SILENT
[[__gnu__::__used__,
  __gnu__::__retain__]] const char chryso_worker_defect_idle_silent[] =
    "worker-defect-idle-silent";
#endif

worker_live_activity worker_live_activity_of(uint32_t head_workload) {
  switch (head_workload) {
  case 0:
    return worker_live_idle;
  case chryso_native_workload_spin:
    return worker_live_spin;
  case chryso_native_workload_stall:
    return worker_live_stall;
  default:
    return worker_live_other;
  }
}

worker_live_action worker_live_on_wake(worker_live live[static 1],
                                       uint32_t phase,
                                       worker_live_activity activity,
                                       uint64_t round, uint64_t now) {
  /* A draining or drained worker still serves, so it still answers: a
   * drain must not read as a hang. */
  if (phase != chryso_worker_phase_ready &&
      phase != chryso_worker_phase_draining &&
      phase != chryso_worker_phase_drained) {
    return worker_live_quiet;
  }
#ifndef WORKER_DEFECT_STALL_ECHO
  if (activity == worker_live_stall) {
    return worker_live_quiet;
  }
#endif
#ifdef WORKER_DEFECT_IDLE_SILENT
  if (activity == worker_live_idle) {
    return worker_live_quiet;
  }
#endif
#if defined(WORKER_DEFECT_STALL_ECHO) && !defined(WORKER_DEFECT_IDLE_SILENT)
  (void)activity;
#endif
  if (round <= live->echo) {
    return worker_live_quiet;
  }
  live->echo = round;
  if (now > live->ticks) {
    live->ticks = now;
  }
  return worker_live_answer;
}

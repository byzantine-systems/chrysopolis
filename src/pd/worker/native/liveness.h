#ifndef CHRYSOPOLIS_WORKER_LIVENESS_H
#define CHRYSOPOLIS_WORKER_LIVENESS_H 1

/*
 * The worker's half of a liveness round, pure. The BEAM raises the identity
 * page's round word and notifies the worker. On each wake, and between two
 * batches of work, the worker looks at the word and either answers it,
 * setting its echo to the round and stamping the counter, or stays quiet.
 * The status page then carries the echo and the stamp to the BEAM.
 *
 * The rules, in order:
 *   not serving              quiet (serving: ready, draining or drained)
 *   the head job stalls      quiet (a stalled worker shows no answer)
 *   round <= echo            quiet (nothing new, or a word lowered)
 *   otherwise                answer: echo = round, ticks = max(ticks, now)
 *
 * Only a buggy or hostile writer lowers the word: a new generation restarts
 * the worker, which clears its echo. So the echo and the stamp never go
 * back, whatever the page or the counter say.
 */
#include <stdint.h>

typedef enum : uint8_t {
  worker_live_idle,
  worker_live_spin,
  worker_live_stall,
  worker_live_other,
} worker_live_activity;

/* Zero for a fresh incarnation. */
typedef struct {
  uint64_t echo;
  uint64_t ticks;
} worker_live;

typedef enum : uint8_t {
  worker_live_quiet,
  worker_live_answer,
} worker_live_action;

/* What the job at the head of the queue does, from its NativeWorkload, or 0
 * when nothing is queued (exec_head_workload). */
[[__nodiscard__]] worker_live_activity
worker_live_activity_of(uint32_t head_workload);

/* One look at the round word. phase is the worker's WorkerPhase. On answer,
 * live holds the new echo and stamp; on quiet it is unchanged. */
[[__nodiscard__]] worker_live_action
worker_live_on_wake(worker_live live[static 1], uint32_t phase,
                    worker_live_activity activity, uint64_t round,
                    uint64_t now);

#endif

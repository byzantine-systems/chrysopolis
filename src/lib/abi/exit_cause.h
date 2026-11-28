#ifndef CHRYSOPOLIS_EXIT_CAUSE_H
#define CHRYSOPOLIS_EXIT_CAUSE_H 1

#include <stdbool.h>
#include <stdint.h>

/*
 * Why the BEAM asked to be restarted, carried as an offset into its reserved
 * exit fault range (restart.c beam_request_restart), and read back by Root.
 * Pure and header-only, so beam_server encodes and Root decodes with the same
 * code.
 *
 * Causes are a sum type, injected into disjoint offset ranges:
 *
 *   cause      offsets          meaning
 *   exit       0x000 .. 0x0ff   an exit with this code, as before this unit
 *   oom        0x100 .. 0x1ff   an exit with this code after the arena refused
 *                               an allocation with ENOMEM (ERTS exits 1 when it
 *                               cannot allocate)
 *   unknown    anything else    never encoded, so a decode reports it
 *
 * Laws: decode(encode(c)) == c, every exit code keeps the offset it had before
 * (code & 0xff), and the ranges never overlap. Non-law: an exit after an ENOMEM
 * refusal is classified oom even when ERTS recovered from that refusal and
 * exited for another reason, which only happens near exhaustion.
 *
 * Restart decisions do not branch on the cause. It is recorded and logged, as
 * an OTP supervisor logs an exit reason without restarting on it differently.
 */

typedef enum : uint8_t {
  exit_cause_exit,
  exit_cause_oom,
  exit_cause_unknown,
} exit_cause_kind;

typedef struct {
  exit_cause_kind kind;
  uint8_t code;
} exit_cause;

static constexpr uint32_t exit_cause_span = 0x100;
/* The highest offset any cause uses, for checking against the range size. */
static constexpr uint32_t exit_cause_max_offset = 2 * exit_cause_span - 1;

[[__nodiscard__]] static inline exit_cause exit_cause_classify(int status,
                                                               bool enomem) {
  return (exit_cause){
      .kind = enomem ? exit_cause_oom : exit_cause_exit,
      .code = (uint8_t)((unsigned int)status & 0xffu),
  };
}

[[__nodiscard__]] static inline uint32_t exit_cause_offset(exit_cause c) {
  switch (c.kind) {
  case exit_cause_exit:
    return c.code;
  case exit_cause_oom:
    return exit_cause_span + c.code;
  case exit_cause_unknown:
    break;
  }
  /* Never encoded: report a plain exit with the same code. */
  return c.code;
}

[[__nodiscard__]] static inline exit_cause exit_cause_decode(uint64_t offset) {
  if (offset < exit_cause_span) {
    return (exit_cause){.kind = exit_cause_exit, .code = (uint8_t)offset};
  }
  if (offset < 2 * exit_cause_span) {
    return (exit_cause){.kind = exit_cause_oom,
                        .code = (uint8_t)(offset - exit_cause_span)};
  }
  return (exit_cause){.kind = exit_cause_unknown, .code = 0};
}

[[__nodiscard__]] static inline const char *
exit_cause_name(exit_cause_kind kind) {
  switch (kind) {
  case exit_cause_exit:
    return "exit";
  case exit_cause_oom:
    return "oom";
  case exit_cause_unknown:
    return "unknown";
  }
  return "unknown";
}

#endif

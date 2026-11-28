#ifndef CHRYSOPOLIS_RUNTIME_ERTS_ARGS_H
#define CHRYSOPOLIS_RUNTIME_ERTS_ARGS_H 1

#include <chrysopolis/beam_memory.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/*
 * Extra ERTS emulator flags for a test image, from the generated ErtsArgs
 * record the image build patches into `.erts_args_config`. Pure: no globals,
 * no stdio, decoded field by field from bytes.
 *
 * The record denotes a finite map from flag to value. Decoding accepts it only
 * when the generated checker passes, the present flags strictly increase with
 * every none entry after them (the canonical encoding, so one map has one byte
 * string), and every value fits its flag (0 or 1 for the booleans, 32 bits for
 * the rest, as interfaces/orchestrator_abi.zig ertsValueOk states).
 *
 * Anything else adds no flags at all: a record is applied whole or not at
 * all, so an image boots as built or as shipped, never half configured. Bytes
 * without the magic are unpatched, which is every image built without the
 * patch.
 *
 *   outcome        flags added
 *   unpatched      none
 *   ok             every present entry, in key order
 *   rejected       none (a checker verdict other than ok)
 *   non_canonical  none (out of order, a duplicate, or a flag after none)
 *   bad_value      none
 *
 * When several entries are invalid, the first in position order decides
 * between bad_value and non_canonical. Bytes the generated checker refuses on
 * their magic are unpatched, so a corrupted magic boots as an unpatched image.
 */

static constexpr size_t erts_args_size = sizeof(chryso_erts_args);
static constexpr size_t erts_args_capacity =
    sizeof((chryso_erts_args){}.entries) / sizeof(chryso_erts_arg);

typedef enum : uint8_t {
  erts_args_unpatched,
  erts_args_ok,
  erts_args_rejected,
  erts_args_non_canonical,
  erts_args_bad_value,
} erts_args_outcome;

typedef struct {
  erts_args_outcome outcome;
  /* Present entries, in key order; zero unless outcome is ok. */
  size_t count;
  chryso_erts_flag flags[erts_args_capacity];
  uint64_t values[erts_args_capacity];
} erts_args_decoded;

[[__nodiscard__]] erts_args_decoded
erts_args_decode(const uint8_t bytes[static erts_args_size]);

/* The value rule ertsValueOk states. */
[[__nodiscard__]] bool erts_value_ok(chryso_erts_flag flag, uint64_t value);

/* The emulator flag for a present entry, nullptr for none or an unknown
 * value. */
[[__nodiscard__]] const char *erts_flag_arg(chryso_erts_flag flag);

[[__nodiscard__]] const char *erts_args_outcome_name(erts_args_outcome outcome);

/*
 * Assemble argv: the fixed prefix (beam -MIscs 256 -Bd), every decoded flag
 * and its decimal value, "--", then boot[0..boot_count), then a terminating
 * null. Every string is copied into pool, so out holds mutable strings ERTS
 * may rewrite. Returns argc, or 0 (out and pool unspecified) when out cannot
 * hold argc + 1 pointers, pool cannot hold the strings, or args claims more
 * entries than erts_args_capacity or an entry with no emulator flag. Only an
 * ok outcome adds flags.
 *
 * Unchecked errors: a null args, boot (with boot_count > 0), pool or out, and
 * a null element of boot.
 */
[[__nodiscard__]] size_t erts_argv_build(const erts_args_decoded *args,
                                         const char *const boot[],
                                         size_t boot_count, char pool[],
                                         size_t pool_size, char *out[],
                                         size_t cap);

#endif

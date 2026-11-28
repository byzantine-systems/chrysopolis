#include "runtime_erts_args.h"

#include <stdckdint.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

static constexpr size_t entry_flag =
    offsetof(chryso_erts_args, entries) + offsetof(chryso_erts_arg, flag);
static constexpr size_t entry_value =
    offsetof(chryso_erts_args, entries) + offsetof(chryso_erts_arg, value);
/* Decimal digits of UINT64_MAX plus the terminator. */
static constexpr size_t value_text = 21;

bool erts_value_ok(chryso_erts_flag flag, uint64_t value) {
  switch (flag) {
  case chryso_erts_flag_none:
    return value == 0;
  case chryso_erts_flag_mm_sco:
  case chryso_erts_flag_mm_scrpm:
    return value <= 1;
  case chryso_erts_flag_mm_mcs:
  case chryso_erts_flag_mb_mmsbc:
  case chryso_erts_flag_mm_scs:
    return value <= UINT32_MAX;
  }
  /* Reachable for a value outside the enumeration, which is never valid. */
  return false;
}

const char *erts_flag_arg(chryso_erts_flag flag) {
  switch (flag) {
  case chryso_erts_flag_none:
    return nullptr;
  case chryso_erts_flag_mm_mcs:
    return "-MMmcs";
  case chryso_erts_flag_mb_mmsbc:
    return "-MBmmsbc";
  case chryso_erts_flag_mm_scs:
    return "-MMscs";
  case chryso_erts_flag_mm_sco:
    return "-MMsco";
  case chryso_erts_flag_mm_scrpm:
    return "-MMscrpm";
  }
  return nullptr;
}

const char *erts_args_outcome_name(erts_args_outcome outcome) {
  switch (outcome) {
  case erts_args_unpatched:
    return "unpatched";
  case erts_args_ok:
    return "ok";
  case erts_args_rejected:
    return "rejected";
  case erts_args_non_canonical:
    return "non-canonical";
  case erts_args_bad_value:
    return "bad-value";
  }
  return "unknown";
}

static erts_args_decoded refuse(erts_args_outcome outcome) {
  return (erts_args_decoded){.outcome = outcome};
}

erts_args_decoded erts_args_decode(const uint8_t bytes[static erts_args_size]) {
  const uint8_t verdict = chryso_check_erts_args(bytes, erts_args_size);
  if (verdict == chryso_abi_reject_magic) {
    return refuse(erts_args_unpatched);
  }
  if (verdict != chryso_abi_reject_ok) {
    return refuse(erts_args_rejected);
  }
  erts_args_decoded out = {.outcome = erts_args_ok};
  bool seen_none = false;
  uint32_t last = 0;
  for (size_t i = 0; i < erts_args_capacity; i++) {
    const size_t at = i * sizeof(chryso_erts_arg);
    /* The checker has already confirmed membership, so the flag fits. */
    const chryso_erts_flag flag =
        (chryso_erts_flag)chryso_abi_load_u32le(bytes + entry_flag + at);
    const uint64_t value = chryso_abi_load_u64le(bytes + entry_value + at);
    if (!erts_value_ok(flag, value)) {
      return refuse(erts_args_bad_value);
    }
    if (flag == chryso_erts_flag_none) {
      seen_none = true;
      continue;
    }
    if (seen_none || (uint32_t)flag <= last) {
      return refuse(erts_args_non_canonical);
    }
    last = (uint32_t)flag;
    out.flags[out.count] = flag;
    out.values[out.count] = value;
    out.count++;
  }
  return out;
}

/* Writes v in decimal into out, which holds value_text bytes. */
static void decimal(uint64_t v, char out[static value_text]) {
  char reversed[value_text];
  size_t n = 0;
  do {
    reversed[n++] = (char)('0' + (v % 10));
    v /= 10;
  } while (v != 0);
  for (size_t i = 0; i < n; i++) {
    out[i] = reversed[n - 1 - i];
  }
  out[n] = '\0';
}

typedef struct {
  char *pool;
  size_t size;
  size_t used;
  char **out;
  size_t cap;
  size_t n;
  bool ok;
} argv_writer;

/* Copy s into the pool and append it to out, or mark the writer failed. */
static void put(argv_writer *w, const char *s) {
  if (!w->ok) {
    return;
  }
  const size_t len = strlen(s);
  size_t end = 0;
  if (w->n + 1 >= w->cap || ckd_add(&end, w->used, len + 1) || end > w->size) {
    w->ok = false;
    return;
  }
  char *dst = w->pool + w->used;
  memcpy(dst, s, len + 1);
  w->out[w->n++] = dst;
  w->used = end;
}

size_t erts_argv_build(const erts_args_decoded *args, const char *const boot[],
                       size_t boot_count, char pool[], size_t pool_size,
                       char *out[], size_t cap) {
  static const char *const prefix[] = {"beam", "-MIscs", "256", "-Bd"};
  const size_t extra = args->outcome == erts_args_ok ? args->count : 0;
  if (extra > erts_args_capacity) {
    return 0;
  }
  argv_writer w = {
      .pool = pool, .size = pool_size, .out = out, .cap = cap, .ok = true};
  for (size_t i = 0; i < sizeof prefix / sizeof prefix[0]; i++) {
    put(&w, prefix[i]);
  }
  for (size_t i = 0; i < extra; i++) {
    const char *flag = erts_flag_arg(args->flags[i]);
    if (flag == nullptr) {
      return 0;
    }
    char text[value_text];
    decimal(args->values[i], text);
    put(&w, flag);
    put(&w, text);
  }
  put(&w, "--");
  for (size_t i = 0; i < boot_count; i++) {
    put(&w, boot[i]);
  }
  if (!w.ok) {
    return 0;
  }
  out[w.n] = nullptr;
  return w.n;
}

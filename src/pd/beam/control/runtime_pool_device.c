/* The owner reuses runtime_owner.c's gate. Records are copied with memcpy
 * and identity fields read with the generated little-endian loads, because
 * neither buffer has an alignment guarantee. */
#include "runtime_pool_device.h"

#include <string.h>

static_assert(chryso_abi_version <= UINT16_MAX);
static_assert(chryso_pool_result_exhausted <= UINT16_MAX);

static runtime_pool_status admit(const runtime_pool_owner *owner, int fd,
                                 runtime_owner_event ev) {
  switch (runtime_owner_admit(owner->phase, owner->fd, fd, ev)) {
  case runtime_owner_admitted:
    return runtime_pool_ok;
  case runtime_owner_busy:
    return runtime_pool_busy;
  case runtime_owner_no_reply:
    return runtime_pool_no_reply;
  case runtime_owner_not_owner:
    return runtime_pool_not_owner;
  case runtime_owner_out_of_order:
    return runtime_pool_out_of_order;
  }
  return runtime_pool_out_of_order;
}

runtime_pool_status runtime_pool_open(runtime_pool_owner *owner, int fd) {
  const runtime_pool_status admitted = admit(owner, fd, runtime_owner_ev_open);
  if (admitted != runtime_pool_ok) {
    return admitted;
  }
  *owner = (runtime_pool_owner){.phase = runtime_owner_idle, .fd = fd};
  return runtime_pool_ok;
}

runtime_pool_status runtime_pool_write(runtime_pool_owner *owner, int fd,
                                       const void *buf, size_t count,
                                       runtime_pool_call *call) {
  const runtime_pool_status admitted = admit(owner, fd, runtime_owner_ev_write);
  if (admitted != runtime_pool_ok) {
    return admitted;
  }
  if (buf == nullptr || count != sizeof(chryso_pool_command)) {
    return runtime_pool_size;
  }
  if (chryso_check_pool_command(buf, count) != chryso_abi_reject_ok) {
    return runtime_pool_malformed;
  }
  chryso_pool_command command = {};
  memcpy(&command, buf, sizeof(command));
  *call = (runtime_pool_call){
      .op = command.op,
      .slot = command.slot,
      .generation = command.generation,
  };
  owner->phase = runtime_owner_calling;
  return runtime_pool_ok;
}

static constexpr size_t identity_body =
    offsetof(chryso_worker_identity_header, desired);

static runtime_pool_decision refuse(chryso_pool_result result, uint64_t round) {
  return (runtime_pool_decision){.result = result, .round = round};
}

runtime_pool_decision
runtime_pool_round_decide(uint16_t slot, uint64_t generation, size_t slots,
                          uint16_t channel_base, const uint8_t *identity) {
  if ((size_t)slot >= slots || identity == nullptr) {
    return refuse(chryso_pool_result_bad_slot, 0);
  }
  const uint64_t round = chryso_abi_load_u64le(
      identity + offsetof(chryso_worker_identity_header, round));
  bool written = false;
  for (size_t i = 0; i < identity_body; i++) {
    written |= identity[i] != 0;
  }
  if (!written) {
    return refuse(chryso_pool_result_dormant, round);
  }
  if (chryso_check_worker_identity(identity, sizeof(chryso_worker_identity)) !=
          chryso_abi_reject_ok ||
      chryso_abi_load_u16le(
          identity + offsetof(chryso_worker_identity_header, slot)) != slot) {
    return refuse(chryso_pool_result_invalid_identity, round);
  }
  if (chryso_abi_load_u64le(identity + offsetof(chryso_worker_identity_header,
                                                generation)) != generation) {
    return refuse(chryso_pool_result_stale, round);
  }
  if (round == UINT64_MAX) {
    return refuse(chryso_pool_result_exhausted, round);
  }
  /* slot < slots, and the adapter asserts base + slots fits a channel. */
  return (runtime_pool_decision){
      .result = chryso_pool_result_ok,
      .notify = true,
      .channel = (uint16_t)(channel_base + slot),
      .round = round + 1,
  };
}

runtime_pool_status runtime_pool_answer(runtime_pool_owner *owner, int fd,
                                        const runtime_pool_call *call,
                                        const runtime_pool_decision *decision,
                                        uint64_t ticks) {
  const runtime_pool_status admitted = admit(owner, fd, runtime_owner_ev_reply);
  if (admitted != runtime_pool_ok) {
    return admitted;
  }
  owner->reply = (chryso_pool_reply){
      .magic = chryso_magic_pool_reply,
      .version = (uint16_t)chryso_abi_version,
      .result = (uint16_t)decision->result,
      .slot = call->slot,
      .generation = call->generation,
      .round = decision->round,
      .ticks = decision->notify ? ticks : 0,
  };
  owner->phase = runtime_owner_reply_ready;
  return runtime_pool_ok;
}

runtime_pool_status runtime_pool_read(runtime_pool_owner *owner, int fd,
                                      void *buf, size_t count) {
  const runtime_pool_status admitted = admit(owner, fd, runtime_owner_ev_read);
  if (admitted != runtime_pool_ok) {
    return admitted;
  }
  if (buf == nullptr || count != sizeof(chryso_pool_reply)) {
    return runtime_pool_size;
  }
  memcpy(buf, &owner->reply, sizeof(owner->reply));
  owner->reply = (chryso_pool_reply){};
  owner->phase = runtime_owner_idle;
  return runtime_pool_ok;
}

runtime_pool_status runtime_pool_close(runtime_pool_owner *owner, int fd) {
  const runtime_pool_status admitted = admit(owner, fd, runtime_owner_ev_close);
  if (admitted != runtime_pool_ok) {
    return admitted;
  }
  *owner = (runtime_pool_owner){};
  return runtime_pool_ok;
}

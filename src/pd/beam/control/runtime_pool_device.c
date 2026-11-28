/* The owner reuses runtime_owner.c's gate. Records are copied with memcpy
 * and identity fields read with the generated little-endian loads, because
 * neither buffer has an alignment guarantee. */
#include "runtime_pool_device.h"

#include <limits.h>
#include <string.h>

static_assert(chryso_abi_version <= UINT16_MAX);
static_assert(chryso_pool_result_idle <= UINT16_MAX);
static_assert(sizeof(chryso_pool_empty_body) ==
              sizeof(((chryso_pool_command *)nullptr)->body));
static_assert(sizeof(chryso_pool_commit_body) ==
              sizeof(((chryso_pool_command *)nullptr)->body));
static_assert(sizeof(chryso_pool_ack_body) ==
              sizeof(((chryso_pool_command *)nullptr)->body));
static_assert(sizeof(chryso_journal_entry) ==
              sizeof(((chryso_pool_command *)nullptr)->body));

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

/* The op's own body checker. The command checker already held op to the
 * declared PoolOp tags, so the default arm is never taken. */
static chryso_abi_reject body_check(uint16_t op, const uint8_t *body) {
  constexpr size_t len = sizeof(((chryso_pool_command *)nullptr)->body);
  switch ((chryso_pool_op)op) {
  case chryso_pool_op_bump_round:
  case chryso_pool_op_hint:
    return chryso_check_pool_empty_body(body, len);
  case chryso_pool_op_commit_identity:
    return chryso_check_pool_commit_body(body, len);
  case chryso_pool_op_publish_request:
    return chryso_check_pool_publish_body(body, len);
  case chryso_pool_op_ack_completion:
    return chryso_check_pool_ack_body(body, len);
  case chryso_pool_op_unset:
    break;
  }
  return chryso_abi_reject_unknown_kind;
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
  if (body_check(command.op, command.body) != chryso_abi_reject_ok) {
    return runtime_pool_malformed;
  }
  *call = (runtime_pool_call){
      .op = command.op,
      .slot = command.slot,
      .generation = command.generation,
  };
  memcpy(call->body, command.body, sizeof(call->body));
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

/* The first four rows every op on a live slot shares with BUMP_ROUND:
 * ok, or the refusal. */
static chryso_pool_result live(const uint8_t *identity, uint16_t slot,
                               uint64_t generation) {
  bool written = false;
  for (size_t i = 0; i < identity_body; i++) {
    written |= identity[i] != 0;
  }
  if (!written) {
    return chryso_pool_result_dormant;
  }
  if (chryso_check_worker_identity(identity, sizeof(chryso_worker_identity)) !=
          chryso_abi_reject_ok ||
      chryso_abi_load_u16le(
          identity + offsetof(chryso_worker_identity_header, slot)) != slot) {
    return chryso_pool_result_invalid_identity;
  }
  if (chryso_abi_load_u64le(identity + offsetof(chryso_worker_identity_header,
                                                generation)) != generation) {
    return chryso_pool_result_stale;
  }
  return chryso_pool_result_ok;
}

static runtime_pool_decision notify(uint16_t channel_base, uint16_t slot,
                                    uint64_t value) {
  return (runtime_pool_decision){
      .result = chryso_pool_result_ok,
      .notify = true,
      .channel = (uint16_t)(channel_base + slot),
      .value = value,
  };
}

runtime_pool_decision runtime_pool_commit(const runtime_pool_call *call,
                                          size_t slots, size_t small_count,
                                          const runtime_pool_root_row *root,
                                          const uint8_t *identity,
                                          chryso_worker_identity *identity_page,
                                          chryso_journal_page *request_page) {
  if ((size_t)call->slot >= slots || identity == nullptr ||
      identity_page == nullptr || request_page == nullptr || slots > UINT_MAX ||
      small_count > slots) {
    return refuse(chryso_pool_result_bad_slot, 0);
  }
  if (!root->readable ||
      root->state != (uint8_t)chryso_root_child_wire_state_stopped) {
    return refuse(chryso_pool_result_not_stopped, 0);
  }
  /* A generation only grows: past both the page's and Root's. */
  const uint64_t page_generation = chryso_abi_load_u64le(
      identity + offsetof(chryso_worker_identity_header, generation));
  if (call->generation <= page_generation ||
      call->generation <= root->slot_generation) {
    return refuse(chryso_pool_result_stale, 0);
  }
  chryso_pool_commit_body body = {};
  memcpy(&body, call->body, sizeof(body));
  const identity_assignment assignment = {
      .slot = call->slot,
      .generation = call->generation,
      .workload_ref = body.workload_ref,
  };
  /* Both fit: slots <= UINT_MAX and small_count <= slots, checked above. */
  if (identity_write(identity_page, assignment, (unsigned int)slots,
                     (unsigned int)small_count) != identity_write_ok) {
    /* Unreachable: the slot and a nonzero generation were checked above. */
    return refuse(chryso_pool_result_bad_slot, 0);
  }
  journal_reset(request_page, journal_requests, call->slot, call->generation);
  return (runtime_pool_decision){.result = chryso_pool_result_ok};
}

static chryso_pool_result from_journal(journal_result r) {
  switch (r) {
  case journal_ok:
    return chryso_pool_result_ok;
  case journal_full:
  case journal_empty:
    return chryso_pool_result_full;
  case journal_corrupt:
  case journal_stale:
    return chryso_pool_result_corrupt;
  case journal_exhausted:
    return chryso_pool_result_exhausted;
  case journal_invalid:
    return chryso_pool_result_invalid_entry;
  }
  return chryso_pool_result_corrupt;
}

/* The request smoke's negative control (pool-request-image-nc) publishes
 * to a slot whatever generation the command names. The marker lets
 * pool-request-nc-absent prove no shipped beam_server was built this way. */
#ifdef CHRYSO_POOL_SKIP_GENERATION
[[__gnu__::__used__,
  __gnu__::__retain__]] const char chryso_pool_skip_generation_check[] =
    "pool-skip-generation-check";
#endif

runtime_pool_decision runtime_pool_publish(const runtime_pool_call *call,
                                           size_t slots, uint16_t channel_base,
                                           const uint8_t *identity,
                                           uint64_t request_ack,
                                           chryso_journal_page *request_page) {
  if ((size_t)call->slot >= slots || identity == nullptr ||
      request_page == nullptr) {
    return refuse(chryso_pool_result_bad_slot, 0);
  }
#ifdef CHRYSO_POOL_SKIP_GENERATION
  const uint64_t generation = chryso_abi_load_u64le(
      identity + offsetof(chryso_worker_identity_header, generation));
#else
  const uint64_t generation = call->generation;
#endif
  const chryso_pool_result alive = live(identity, call->slot, generation);
  if (alive != chryso_pool_result_ok) {
    return refuse(alive, 0);
  }
  /* The request page must be this generation's: commit reset it. */
  if (request_page->header.generation != generation) {
    return refuse(chryso_pool_result_corrupt, 0);
  }
  chryso_journal_entry entry = {};
  memcpy(&entry, call->body, sizeof(entry));
  const journal_item item = {
      .kind = entry.kind,
      .status = 0,
      .request_id = entry.request_id,
      .workload_id = entry.workload_id,
      .deadline_ticks = entry.deadline_ticks,
      .payload_length = entry.payload_length,
      .payload = entry.payload,
  };
  const unsigned int reserve = entry.kind == (uint32_t)chryso_request_kind_work
                                   ? journal_work_reserve
                                   : 0;
  const journal_result r =
      journal_publish(request_page, request_ack, &item, reserve);
  if (r != journal_ok) {
    /* The ack the refusal was judged against: the worker may move it right
     * after, so only the reply can say which one the credit used. */
    runtime_pool_decision d = refuse(from_journal(r), 0);
    d.value = request_ack;
    return d;
  }
#ifdef CHRYSO_POOL_QUIET_PUBLISH
  return (runtime_pool_decision){.result = chryso_pool_result_ok,
                                 .value = journal_head(request_page)};
#else
  return notify(channel_base, call->slot, journal_head(request_page));
#endif
}

/* The notification smoke's fault injector (pool-quiet-image): a publish
 * that succeeds skips its notification, so the worker learns of the request
 * only from a later wake, the port's scan tick. Every other op still
 * notifies. The marker lets pool-quiet-absent prove no shipped beam_server
 * was built this way. */
#ifdef CHRYSO_POOL_QUIET_PUBLISH
[[__gnu__::__used__,
  __gnu__::__retain__]] const char chryso_pool_quiet_publish[] =
    "pool-quiet-publish";
#endif

runtime_pool_decision runtime_pool_ack(const runtime_pool_call *call,
                                       size_t slots, uint16_t channel_base,
                                       const uint8_t *identity,
                                       uint64_t stored_ack, uint64_t head) {
  if ((size_t)call->slot >= slots || identity == nullptr) {
    return refuse(chryso_pool_result_bad_slot, 0);
  }
  const chryso_pool_result alive = live(identity, call->slot, call->generation);
  if (alive != chryso_pool_result_ok) {
    return refuse(alive, 0);
  }
  chryso_pool_ack_body body = {};
  memcpy(&body, call->body, sizeof(body));
  if (body.ack <= stored_ack || body.ack > head) {
    return refuse(chryso_pool_result_corrupt, 0);
  }
  return notify(channel_base, call->slot, body.ack);
}

runtime_pool_decision runtime_pool_hint(const runtime_pool_call *call,
                                        size_t slots, uint16_t channel_base,
                                        const uint8_t *identity, uint64_t head,
                                        uint64_t request_ack,
                                        uint32_t queue_depth) {
  if ((size_t)call->slot >= slots || identity == nullptr) {
    return refuse(chryso_pool_result_bad_slot, 0);
  }
  const chryso_pool_result alive = live(identity, call->slot, call->generation);
  if (alive != chryso_pool_result_ok) {
    return refuse(alive, 0);
  }
  if (head <= request_ack && queue_depth == 0) {
    return (runtime_pool_decision){.result = chryso_pool_result_idle,
                                   .value = head};
  }
  return notify(channel_base, call->slot, head);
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
      .value = decision->value,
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

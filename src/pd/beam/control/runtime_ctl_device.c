/* Table-driven: runtime_owner.c holds the gate. An admitted event runs its
 * action, which applies the record guards and sets the next phase. Records are
 * copied with memcpy because the caller's buffer has no alignment guarantee. */
#include "runtime_ctl_device.h"

#include <string.h>

static_assert(sizeof(chryso_ctl_command) == sizeof(chryso_ctl_reply));
static_assert(sizeof((chryso_ctl_command){}.args) ==
              runtime_ctl_words * sizeof(uint64_t));
static_assert(chryso_abi_version <= UINT16_MAX);

/* The shared table's verdict as this device's status. */
static runtime_ctl_status admit(const runtime_ctl_owner *owner, int fd,
                                runtime_owner_event ev) {
  switch (runtime_owner_admit(owner->phase, owner->fd, fd, ev)) {
  case runtime_owner_admitted:
    return runtime_ctl_ok;
  case runtime_owner_busy:
    return runtime_ctl_busy;
  case runtime_owner_no_reply:
    return runtime_ctl_no_reply;
  case runtime_owner_not_owner:
    return runtime_ctl_not_owner;
  case runtime_owner_out_of_order:
    return runtime_ctl_out_of_order;
  }
  return runtime_ctl_out_of_order;
}

runtime_ctl_status runtime_ctl_open(runtime_ctl_owner *owner, int fd) {
  const runtime_ctl_status admitted = admit(owner, fd, runtime_owner_ev_open);
  if (admitted != runtime_ctl_ok) {
    return admitted;
  }
  *owner = (runtime_ctl_owner){.phase = runtime_ctl_idle, .fd = fd};
  return runtime_ctl_ok;
}

runtime_ctl_status runtime_ctl_write(runtime_ctl_owner *owner, int fd,
                                     const void *buf, size_t count,
                                     runtime_ctl_call *call) {
  const runtime_ctl_status admitted = admit(owner, fd, runtime_owner_ev_write);
  if (admitted != runtime_ctl_ok) {
    return admitted;
  }
  if (buf == nullptr || count != sizeof(chryso_ctl_command)) {
    return runtime_ctl_size;
  }
  if (chryso_check_ctl_command(buf, count) != chryso_abi_reject_ok) {
    return runtime_ctl_malformed;
  }
  chryso_ctl_command command = {};
  memcpy(&command, buf, sizeof(command));
  *call = (runtime_ctl_call){.opcode = command.opcode};
  memcpy(call->args, command.args, sizeof(call->args));
  owner->phase = runtime_ctl_calling;
  return runtime_ctl_ok;
}

/* Root answers with a declared nonzero CtlResult in four words. Label 0 is
 * also what Microkit returns for an undeclared PPC id. */
static bool reply_frame_valid(uint64_t label, uint64_t count) {
  return count == runtime_ctl_words && label != 0 && label <= UINT16_MAX &&
         chryso_ctl_result_is_member((uint16_t)label);
}

runtime_ctl_status
runtime_ctl_reply(runtime_ctl_owner *owner, int fd, uint64_t label,
                  uint64_t count,
                  const uint64_t values[static runtime_ctl_words]) {
  const runtime_ctl_status admitted = admit(owner, fd, runtime_owner_ev_reply);
  if (admitted != runtime_ctl_ok) {
    return admitted;
  }
  if (!reply_frame_valid(label, count)) {
    owner->phase = runtime_ctl_idle;
    return runtime_ctl_unavailable;
  }
  /* reply_frame_valid bounded label to 16 bits. */
  owner->reply = (chryso_ctl_reply){
      .magic = chryso_magic_reply,
      .version = (uint16_t)chryso_abi_version,
      .result = (uint16_t)label,
  };
  memcpy(owner->reply.values, values, sizeof(owner->reply.values));
  owner->phase = runtime_ctl_reply_ready;
  return runtime_ctl_ok;
}

runtime_ctl_status runtime_ctl_read(runtime_ctl_owner *owner, int fd, void *buf,
                                    size_t count) {
  const runtime_ctl_status admitted = admit(owner, fd, runtime_owner_ev_read);
  if (admitted != runtime_ctl_ok) {
    return admitted;
  }
  if (buf == nullptr || count != sizeof(chryso_ctl_reply)) {
    return runtime_ctl_size;
  }
  memcpy(buf, &owner->reply, sizeof(owner->reply));
  owner->reply = (chryso_ctl_reply){};
  owner->phase = runtime_ctl_idle;
  return runtime_ctl_ok;
}

runtime_ctl_status runtime_ctl_close(runtime_ctl_owner *owner, int fd) {
  const runtime_ctl_status admitted = admit(owner, fd, runtime_owner_ev_close);
  if (admitted != runtime_ctl_ok) {
    return admitted;
  }
  *owner = (runtime_ctl_owner){};
  return runtime_ctl_ok;
}

runtime_stat_step runtime_stat_read_decide(size_t count, uint64_t position,
                                           size_t page_size) {
  if (position != 0) {
    return runtime_stat_eof;
  }
  return count < page_size ? runtime_stat_short : runtime_stat_copy;
}

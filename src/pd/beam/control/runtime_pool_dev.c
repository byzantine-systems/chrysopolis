/*
 * /dev/chrysopool, the worker pool's status pages for the BEAM, in the shape
 * of /dev/chrysostat (runtime_control_dev.c).
 *
 * O_RDONLY: each open reads one snapshot: every slot's WorkerStatus page,
 * slot 0 first, then every slot's completion window, chryso_pool_slots
 * pages of 4096 bytes each, then every slot's WorkerIdentityHeader, then
 * EOF. The identity headers are this PD's own writes (COMMIT_IDENTITY,
 * BUMP_ROUND and ACK_COMPLETION, all served by this file one at a time), so
 * a plain copy is whole; they outlive a BEAM restart, which is how a new
 * incarnation learns what each slot was running before it fences it. Reopen to
 * read again. A completion window is the slot's completion journal page as the
 * BEAM may read it: the header with the head acquire-loaded once, and only the
 * entries past the BEAM's own completion_ack up to that head; every other entry
 * is zero. Credit keeps exactly those entries whole (the worker never rewrites
 * an entry the BEAM has not acked), so the copy never races a write; the header
 * is copied around published_seq, as journal_take does. Each status page is
 * copied under its own seqlock with bounded attempts (worker_status_reader.c):
 *   - a page a worker published, or a never-written one, is handed out as
 *     read (a dormant page is all zero),
 *   - a stable page the checker rejects is handed out as read, so the
 *     decoder reports it invalid,
 *   - a page still torn after the attempts goes out in the in-band torn form
 *     (valid magic, odd sequence), so no decoder mistakes it for dormant.
 * short buffer -EMSGSIZE, no pool in this image -ENODEV. No PPC, no
 * notification wait.
 *
 * O_RDWR, one opener: write one PoolCommand, then read one PoolReply.
 * COMMIT_IDENTITY reads Root's row for the slot (root_status_reader.c)
 * and, only while it shows the slot stopped, writes the identity and
 * restarts the request journal. PUBLISH_REQUEST publishes into the request
 * journal against the worker's request_ack, acquire-loaded from its status
 * page, and notifies. ACK_COMPLETION release-stores the BEAM's
 * completion_ack, bounded by the completion head, and notifies. HINT
 * notifies only when a request waits. runtime_pool_device.c decides each
 * from copies; this file only locates pages, loads the peer's words and
 * performs what the decision says.
 * BUMP_ROUND is decided by runtime_pool_device.c from a copy of the slot's
 * identity page before anything is written. Only on ok does this file
 * write: it reads the counter, release-stores the new round into the
 * identity page, and notifies the slot's worker at once. The counter is read
 * before the store, so any answer a worker stamps after seeing the new round
 * carries ticks at or above the reply's. The notification is never deferred:
 * a deferred one can be overwritten by another cothread's before this PD
 * next waits. Local errnos: wrong size -EMSGSIZE, checker reject -EBADMSG,
 * already open or reply pending -EBUSY, read with nothing pending -ENODATA,
 * not the owner's fd -EBADF, slot channels undeclared -ENODEV. A refusal
 * (bad_slot, dormant, invalid_identity, stale, exhausted) arrives in the
 * reply, never as an errno. close drops a pending reply, and dup3 is refused
 * so one command never has two owners.
 *
 * Any other access mode is -EACCES.
 *
 * The pages are found through pool_status_view, which the Microkit tool
 * patches to slot 0's status window. The other slots sit at the ABI stride
 * from it, so a value other than the ABI's address means no pool.
 *
 * Torn is an ordinary result here, not a rare one. Workers run above
 * beam_server, so beam_server never interrupts a publication, but an MCS
 * budget can run out between a worker's odd and even stores and leave the
 * page odd until its next period. Back-to-back attempts cannot outlast that,
 * so the page goes out torn and the next open reads it again.
 *
 * Each slot is copied straight into the caller's buffer at its offset. Once
 * runtime_stat_read_decide answers copy, the buffer holds the whole snapshot
 * and nothing after the first byte can fail, so no snapshot buffer is kept.
 */
#include "runtime_pool_dev.h"
#include "journal.h"
#include "root_status_reader.h"
#include "runtime_config.h"
#include "runtime_ctl_device.h"
#include "runtime_fd.h"
#include "runtime_pool_device.h"
#include "worker_status_reader.h"

#include <chrysopolis/system_abi.h>
#include <chrysopolis/worker_identity.h>

#include <microkit.h>

#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>

/* Copy attempts per page before it is reported torn. */
static constexpr unsigned int pool_attempts = 3;

static constexpr size_t pool_snapshot_size =
    (size_t)chryso_pool_slots *
    (sizeof(chryso_worker_status) + sizeof(chryso_journal_page) +
     sizeof(chryso_worker_identity_header));

/* Copy attempts for Root's page before COMMIT_IDENTITY is refused. */
static constexpr unsigned int root_attempts = 3;

static_assert(chryso_pool_status_beam_base_vaddr %
                  alignof(chryso_worker_status) ==
              0);
static_assert(chryso_pool_beam_window_stride % alignof(chryso_worker_status) ==
              0);

/* No callback here yields, so cothreads never interleave on these. Both
 * are static rather than locals: read runs on any cothread, an ERTS
 * scheduler's small stack included. */
static chryso_worker_status pool_scratch;
static chryso_worker_status pool_page;
static runtime_pool_owner cmd_owner;
static chryso_worker_identity identity_copy;
static chryso_journal_page window;
static chryso_root_status_page root_scratch;
static chryso_root_status_page root_copy;

/* Every slot's channel is a Microkit channel id. */
static_assert(chryso_pool_transport_beam_channel_base + chryso_pool_slots - 1 <=
              MICROKIT_MAX_CHANNEL_ID);
static_assert(chryso_pool_identity_beam_base_vaddr <
              chryso_pool_status_beam_base_vaddr);
static_assert(chryso_pool_identity_beam_base_vaddr %
                  alignof(chryso_worker_identity) ==
              0);

static bool pool_mapped(void) {
  return pool_status_view == chryso_pool_status_beam_base_vaddr;
}

static const chryso_worker_status *slot_page(unsigned int slot) {
  return (const chryso_worker_status *)(pool_status_view +
                                        (uintptr_t)slot *
                                            chryso_pool_beam_window_stride);
}

/* One page into its place in the caller's snapshot. Only torn pages are
 * rewritten, into the in-band torn form. An invalid stable copy goes out as
 * read. */
static void snapshot_slot(unsigned int slot, chryso_worker_status *out) {
  const chryso_worker_status *shared = slot_page(slot);
  switch (worker_status_read(shared, &pool_scratch, out, sizeof(*out),
                             pool_attempts)) {
  case worker_status_read_ok:
  case worker_status_read_dormant:
    return;
  case worker_status_read_invalid:
    memcpy(out, &pool_scratch, sizeof(*out));
    return;
  case worker_status_read_torn:
  case worker_status_read_size:
    break;
  }
  worker_status_mark_torn(out);
}

static uintptr_t window_base(uint64_t page_base) {
  return pool_status_view -
         (uintptr_t)(chryso_pool_status_beam_base_vaddr - page_base);
}

static chryso_journal_page *request_page(unsigned int slot) {
  return (chryso_journal_page
              *)(window_base(chryso_pool_transport_request_beam_base_vaddr) +
                 (uintptr_t)slot * chryso_pool_beam_window_stride);
}

static const chryso_journal_page *completion_page(unsigned int slot) {
  return (const chryso_journal_page
              *)(window_base(chryso_pool_transport_completion_beam_base_vaddr) +
                 (uintptr_t)slot * chryso_pool_beam_window_stride);
}

static chryso_worker_identity *identity_page(unsigned int slot);

/* Slot's completion window into out (see the header comment). The entries
 * copied are those the worker may not rewrite: past the BEAM's ack, up to
 * the head loaded once. A head the ack contradicts copies no entry, and the
 * BEAM's checker then reads the window as it is. */
static void snapshot_window(unsigned int slot, chryso_journal_page *out) {
  const chryso_journal_page *shared = completion_page(slot);
  const uint64_t head = journal_head(shared);
  const uint64_t ack = atomic_load_explicit(
      &identity_page(slot)->header.completion_ack, memory_order_relaxed);
  memset(out, 0, sizeof(*out));
  memcpy(&out->header, &shared->header,
         offsetof(chryso_journal_header, published_seq));
  memcpy((unsigned char *)&out->header +
             offsetof(chryso_journal_header, capacity),
         (const unsigned char *)&shared->header +
             offsetof(chryso_journal_header, capacity),
         sizeof(chryso_journal_header) -
             offsetof(chryso_journal_header, capacity));
  atomic_store_explicit(&out->header.published_seq, head, memory_order_relaxed);
  if (ack > head || head - ack > chryso_journal_capacity) {
    return;
  }
  for (uint64_t seq = ack + 1; seq <= head && seq != 0; seq++) {
    const size_t at = (size_t)((seq - 1u) % chryso_journal_capacity);
    memcpy(&out->entries[at], &shared->entries[at], sizeof(out->entries[at]));
  }
}

static ssize_t pool_read(void *data, size_t count, int fd) {
  fd_entry_t *e = posix_fd_entry(fd);
  if (e == nullptr || e->file_ptr < 0) {
    return -EBADF;
  }
  switch (runtime_stat_read_decide(count, (uint64_t)e->file_ptr,
                                   pool_snapshot_size)) {
  case runtime_stat_eof:
    return 0;
  case runtime_stat_short:
    return -EMSGSIZE;
  case runtime_stat_copy:
    break;
  }
  if (!pool_mapped()) {
    return -ENODEV;
  }
  /* The caller's buffer need not be aligned for the record, so each page
   * passes through pool_page. */
  unsigned char *dst = data;
  for (unsigned int slot = 0; slot < chryso_pool_slots; slot++) {
    snapshot_slot(slot, &pool_page);
    memcpy(dst + (size_t)slot * sizeof(pool_page), &pool_page,
           sizeof(pool_page));
  }
  unsigned char *windows = dst + (size_t)chryso_pool_slots * sizeof(pool_page);
  for (unsigned int slot = 0; slot < chryso_pool_slots; slot++) {
    snapshot_window(slot, &window);
    memcpy(windows + (size_t)slot * sizeof(window), &window, sizeof(window));
  }
  unsigned char *identities =
      windows + (size_t)chryso_pool_slots * sizeof(window);
  for (unsigned int slot = 0; slot < chryso_pool_slots; slot++) {
    memcpy(identities + (size_t)slot * sizeof(chryso_worker_identity_header),
           (const unsigned char *)&identity_page(slot)->header,
           sizeof(chryso_worker_identity_header));
  }
  e->file_ptr = (off_t)pool_snapshot_size;
  return (ssize_t)pool_snapshot_size;
}

/* Slot k's identity page, from slot 0's status window and the stride. Only
 * called for k below chryso_pool_slots on an image with the pool mapped. */
static chryso_worker_identity *identity_page(unsigned int slot) {
  const uintptr_t first =
      pool_status_view - (uintptr_t)(chryso_pool_status_beam_base_vaddr -
                                     chryso_pool_identity_beam_base_vaddr);
  return (chryso_worker_identity *)(first + (uintptr_t)slot *
                                                chryso_pool_beam_window_stride);
}

static inline uint64_t read_cntpct(void) {
  uint64_t v = 0;
  __asm__ volatile("mrs %0, cntpct_el0" : "=r"(v));
  return v;
}

static int cmd_errno(runtime_pool_status status) {
  switch (status) {
  case runtime_pool_ok:
    return 0;
  case runtime_pool_busy:
    return -EBUSY;
  case runtime_pool_size:
    return -EMSGSIZE;
  case runtime_pool_malformed:
    return -EBADMSG;
  case runtime_pool_no_reply:
    return -ENODATA;
  case runtime_pool_not_owner:
    return -EBADF;
  case runtime_pool_out_of_order:
    return -EIO;
  }
  return -EIO;
}

/* Root's row for slot's child, read whole or not at all. */
static runtime_pool_root_row root_row(unsigned int slot) {
  if (root_status_view != chryso_control_status_beam_vaddr ||
      root_status_read((const chryso_root_status_page *)root_status_view,
                       &root_scratch, &root_copy, sizeof(root_copy),
                       root_attempts) != root_status_read_ok) {
    return (runtime_pool_root_row){.readable = false};
  }
  const chryso_root_child_status *row =
      &root_copy.children[chryso_pool_child_base + slot];
  return (runtime_pool_root_row){
      .readable = true,
      .state = row->state,
      .slot_generation = row->slot_generation,
  };
}

/* The worker's request_ack, from its status page. A word the worker alone
 * writes, so the decision treats it as a position to check, never as
 * trusted. */
static uint64_t request_ack_of(unsigned int slot) {
  return atomic_load_explicit(&slot_page(slot)->header.request_ack,
                              memory_order_acquire);
}

/* The jobs the worker left queued, as its last publication shows them. One
 * aligned 32-bit word read once; a value from either side of a publication
 * only decides whether one hint is sent. */
static uint32_t queue_depth_of(unsigned int slot) {
  return *(const volatile uint32_t *)&slot_page(slot)->header.queue_depth;
}

/* Decides call and performs only what the decision says: the round store,
 * the completion_ack store, the notification. COMMIT_IDENTITY and
 * PUBLISH_REQUEST write through the pure writers inside the decision.
 * *ticks is the counter read before any store, when one notifies. */
static runtime_pool_decision perform(const runtime_pool_call *call,
                                     const uint8_t *identity, uint64_t *ticks) {
  const unsigned int slot = call->slot;
  const bool in_pool = slot < chryso_pool_slots;
  runtime_pool_decision d = {};
  switch ((chryso_pool_op)call->op) {
  case chryso_pool_op_bump_round:
    d = runtime_pool_round_decide(
        call->slot, call->generation, chryso_pool_slots,
        chryso_pool_transport_beam_channel_base, identity);
    break;
  case chryso_pool_op_commit_identity: {
    const runtime_pool_root_row root =
        in_pool ? root_row(slot) : (runtime_pool_root_row){};
    d = runtime_pool_commit(call, chryso_pool_slots,
                            chryso_pool_classes[0].count, &root, identity,
                            in_pool ? identity_page(slot) : nullptr,
                            in_pool ? request_page(slot) : nullptr);
    break;
  }
  case chryso_pool_op_publish_request:
    d = runtime_pool_publish(call, chryso_pool_slots,
                             chryso_pool_transport_beam_channel_base, identity,
                             in_pool ? request_ack_of(slot) : 0,
                             in_pool ? request_page(slot) : nullptr);
    break;
  case chryso_pool_op_ack_completion: {
    const uint64_t stored =
        in_pool
            ? atomic_load_explicit(&identity_page(slot)->header.completion_ack,
                                   memory_order_relaxed)
            : 0;
    const uint64_t head = in_pool ? journal_head(completion_page(slot)) : 0;
    d = runtime_pool_ack(call, chryso_pool_slots,
                         chryso_pool_transport_beam_channel_base, identity,
                         stored, head);
    break;
  }
  case chryso_pool_op_hint: {
    const uint64_t head = in_pool ? journal_head(request_page(slot)) : 0;
    d = runtime_pool_hint(call, chryso_pool_slots,
                          chryso_pool_transport_beam_channel_base, identity,
                          head, in_pool ? request_ack_of(slot) : 0,
                          in_pool ? queue_depth_of(slot) : 0);
    break;
  }
  case chryso_pool_op_unset:
    /* The command checker refuses an undeclared op at write. */
    d = (runtime_pool_decision){.result = chryso_pool_result_bad_slot};
    break;
  }
  if (!d.notify) {
    return d;
  }
  *ticks = read_cntpct();
  if (call->op == chryso_pool_op_bump_round) {
    atomic_store_explicit(&identity_page(slot)->header.round, d.round,
                          memory_order_release);
  } else if (call->op == chryso_pool_op_ack_completion) {
    atomic_store_explicit(&identity_page(slot)->header.completion_ack, d.value,
                          memory_order_release);
  }
  microkit_notify((microkit_channel)d.channel);
  return d;
}

static ssize_t cmd_write(const void *data, size_t count, int fd) {
  runtime_pool_call call = {};
  const runtime_pool_status admitted =
      runtime_pool_write(&cmd_owner, fd, data, count, &call);
  if (admitted != runtime_pool_ok) {
    return cmd_errno(admitted);
  }
  /* beam_server is the identity page's only writer and nothing here yields,
   * so a plain copy is a consistent one. No page is located past the pool. */
  const uint8_t *identity = nullptr;
  if (call.slot < chryso_pool_slots) {
    memcpy(&identity_copy, identity_page(call.slot), sizeof(identity_copy));
    identity = (const uint8_t *)&identity_copy;
  }
  uint64_t ticks = 0;
  const runtime_pool_decision decision = perform(&call, identity, &ticks);
  const runtime_pool_status answered =
      runtime_pool_answer(&cmd_owner, fd, &call, &decision, ticks);
  return answered == runtime_pool_ok ? (ssize_t)count : cmd_errno(answered);
}

static ssize_t cmd_read(void *data, size_t count, int fd) {
  const runtime_pool_status status =
      runtime_pool_read(&cmd_owner, fd, data, count);
  return status == runtime_pool_ok ? (ssize_t)count : cmd_errno(status);
}

static int cmd_fstat(int fd, struct stat *st) {
  (void)fd;
  *st = (struct stat){.st_mode = S_IFCHR | 0600, .st_nlink = 1};
  return 0;
}

/* The descriptor is released even when the owner check fails, so a stale
 * entry can never leak a slot. */
static int cmd_close(int fd) {
  (void)runtime_pool_close(&cmd_owner, fd);
  return runtime_fd_close(fd);
}

static int cmd_dup3(int oldfd, int newfd) {
  (void)oldfd;
  (void)runtime_fd_close(newfd);
  return -EBUSY;
}

/* microkit_notify on an undeclared channel only prints in a debug build, so
 * every slot's channel must be declared before a command is taken. */
static bool slot_channels_declared(void) {
  for (unsigned int k = 0; k < chryso_pool_slots; k++) {
    const unsigned int ch = chryso_pool_transport_beam_channel_base + k;
    if ((microkit_notifications & (UINT64_C(1) << ch)) == 0) {
      return false;
    }
  }
  return true;
}

static int cmd_open(void) {
  if (!slot_channels_declared()) {
    return -ENODEV;
  }
  const int fd = runtime_fd_alloc_ops(
      &(const runtime_fd_ops){
          .read = cmd_read,
          .write = cmd_write,
          .fstat = cmd_fstat,
          .close = cmd_close,
          .dup3 = cmd_dup3,
      },
      O_RDWR);
  if (fd < 0) {
    return fd;
  }
  const runtime_pool_status opened = runtime_pool_open(&cmd_owner, fd);
  if (opened != runtime_pool_ok) {
    (void)runtime_fd_close(fd);
    return cmd_errno(opened);
  }
  return fd;
}

/* Not a socket, so the poll handlers treat it as an ordinary descriptor. */
static int pool_fstat(int fd, struct stat *st) {
  (void)fd;
  *st = (struct stat){.st_mode = S_IFCHR | 0444, .st_nlink = 1};
  return 0;
}

bool runtime_pool_dev_handles_path(const char *path) {
  return strcmp(path, "/dev/chrysopool") == 0 ||
         strcmp(path, "dev/chrysopool") == 0;
}

int runtime_pool_dev_open(int flags) {
  const int mode = flags & O_ACCMODE;
  if (mode != O_RDONLY && mode != O_RDWR) {
    return -EACCES;
  }
  if (!pool_mapped()) {
    return -ENODEV;
  }
  if (mode == O_RDWR) {
    return cmd_open();
  }
  return runtime_fd_alloc(pool_read, nullptr, pool_fstat, O_RDONLY);
}

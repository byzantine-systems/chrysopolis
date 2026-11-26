/* gate[] is the header's table. Ownership is checked first, since open is
 * the one event that names a new fd. */
#include "runtime_owner.h"

#include <stddef.h>

static constexpr size_t phase_count = runtime_owner_reply_ready + 1;
static constexpr size_t event_count = runtime_owner_ev_close + 1;

static const runtime_owner_verdict gate[phase_count][event_count] = {
    [runtime_owner_closed] =
        {
            [runtime_owner_ev_open] = runtime_owner_admitted,
            [runtime_owner_ev_write] = runtime_owner_not_owner,
            [runtime_owner_ev_reply] = runtime_owner_not_owner,
            [runtime_owner_ev_read] = runtime_owner_not_owner,
            [runtime_owner_ev_close] = runtime_owner_not_owner,
        },
    [runtime_owner_idle] =
        {
            [runtime_owner_ev_open] = runtime_owner_busy,
            [runtime_owner_ev_write] = runtime_owner_admitted,
            [runtime_owner_ev_reply] = runtime_owner_out_of_order,
            [runtime_owner_ev_read] = runtime_owner_no_reply,
            [runtime_owner_ev_close] = runtime_owner_admitted,
        },
    [runtime_owner_calling] =
        {
            [runtime_owner_ev_open] = runtime_owner_busy,
            [runtime_owner_ev_write] = runtime_owner_busy,
            [runtime_owner_ev_reply] = runtime_owner_admitted,
            [runtime_owner_ev_read] = runtime_owner_busy,
            [runtime_owner_ev_close] = runtime_owner_admitted,
        },
    [runtime_owner_reply_ready] =
        {
            [runtime_owner_ev_open] = runtime_owner_busy,
            [runtime_owner_ev_write] = runtime_owner_busy,
            [runtime_owner_ev_reply] = runtime_owner_out_of_order,
            [runtime_owner_ev_read] = runtime_owner_admitted,
            [runtime_owner_ev_close] = runtime_owner_admitted,
        },
};

runtime_owner_verdict runtime_owner_admit(runtime_owner_phase phase,
                                          int owner_fd, int fd,
                                          runtime_owner_event event) {
  if ((size_t)phase >= phase_count || (size_t)event >= event_count) {
    return runtime_owner_out_of_order;
  }
  if (phase != runtime_owner_closed && event != runtime_owner_ev_open &&
      owner_fd != fd) {
    return runtime_owner_not_owner;
  }
  return gate[phase][event];
}

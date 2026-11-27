#ifndef CHRYSOPOLIS_JOURNAL_H
#define CHRYSOPOLIS_JOURNAL_H 1

/* One-writer journals between beam_server and a worker slot: requests one
 * way, completions the other, each a 4 KiB JournalPage written by its
 * producer alone. The consumer's position is its ack word, which lives in
 * the consumer's own page (request_ack in the worker's status page,
 * completion_ack in the BEAM's identity page), so neither side can move the
 * other's index. Pure: no globals, allocation, logging or Microkit calls.
 *
 * The producer publishes only with credit: never more than the journal's
 * capacity in flight past the consumer's ack, so it never overwrites an
 * entry the consumer has not taken. Work keeps a reserve of two entries free
 * (journal_work_reserve), so a DRAIN or CANCEL always fits behind it.
 *
 * The consumer copies the header and the one entry it takes into a private
 * page, then checks them with the generated header and entry checkers.
 * The whole-page checker would also judge older live slots, which the
 * producer may legally be rewriting once they are acknowledged.
 *
 * Laws (suite_journal.c), each killed by the planted defect beside it on a
 * copy (Algebra-Driven Design, "Reference Material", "Common Algebraic
 * Components" > "Monoids", and "Designing Algebras" > "Homomorphisms"):
 * - the entries taken are the entries published, in order, none lost,
 *   repeated or reordered (take of a slot one ahead)
 * - taking after a then b equals taking after a ++ b (ack moved before
 *   the copy)
 * - an ack ahead of the head, or more than capacity behind it, is
 *   reported corrupt and changes nothing (the producer's capacity bound
 *   dropped: it would read as full). The same bound in take is kept for
 *   its clearer error, though dropping it there is an equivalent mutant:
 *   the entry check then finds a newer sequence in the slot and reports
 *   corrupt anyway
 * - a head at UINT64_MAX is exhausted for good (the head allowed to wrap)
 * - work leaves journal_work_reserve entries free, control entries may
 *   use them (the reserve dropped)
 * - a page of another generation is stale and changes nothing (the
 *   generation check skipped)
 * - across restarts, published = taken + in_flight + dropped, where a
 *   restart drops what the consumer had not taken; after journal_reset to
 *   g', a consumer still on g != g' with its old ack never takes an entry
 *   (corrupt past the new head, else empty or stale), a producer with an
 *   ack past the new head reads corrupt, and the page is unchanged (the
 *   reset leaving the head, or leaving the old generation). A reset that
 *   leaves the old entries is an equivalent mutant: take never reads past
 *   the head, and every entry up to it is written after the reset
 * - the page checker holds exactly when the header checker and every
 *   window entry's checker hold, and otherwise names the first failure of
 *   the two by precedence (an entry rule missing from the split) */
#include <chrysopolis/worker_protocol.h>

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Entries work leaves free, so control entries always fit. */
static constexpr unsigned int journal_work_reserve = 2;

typedef enum : uint8_t {
  journal_ok,
  /* Nothing past the ack. */
  journal_empty,
  /* No credit: publishing would overwrite an entry not yet taken. */
  journal_full,
  /* The two positions contradict each other, or an entry the head covers
   * is not the one its sequence names. Nothing was changed. */
  journal_corrupt,
  /* The page belongs to another generation. Nothing was changed. */
  journal_stale,
  /* The head reached UINT64_MAX: this generation can publish no more. */
  journal_exhausted,
  /* The header or the entry breaks a byte-level rule (reject set). */
  journal_invalid,
} journal_result;

/* An entry as its producer asks to publish it. The journal fills its
 * generation and sequence. payload must hold payload_length bytes. */
typedef struct {
  uint32_t kind;
  uint32_t status;
  uint64_t request_id;
  uint64_t workload_id;
  uint64_t deadline_ticks;
  uint16_t payload_length;
  const uint8_t *payload;
} journal_item;

/* Which journal a page is: the magic and the checkers it is held to. */
typedef enum : uint8_t {
  journal_requests,
  journal_completions,
} journal_kind;

/* Starts a generation's journal: header written, head 0, every entry zero.
 * Only while the consumer cannot read it (its slot stopped, or the page
 * not yet published to it). generation must be nonzero. */
void journal_reset(chryso_journal_page *page, journal_kind kind, uint16_t slot,
                   uint64_t generation);

/* Publishes one item past the head, if the consumer's ack (acked, as loaded
 * by the caller from the consumer's page) leaves credit for it with reserve
 * entries still free. The entry is written before a release store of the
 * head. */
[[__nodiscard__]] journal_result journal_publish(chryso_journal_page *page,
                                                 uint64_t acked,
                                                 const journal_item *item,
                                                 unsigned int reserve);

/* Takes the entry after acked into out, if there is one, checked against
 * generation. scratch is the consumer's private page: only its header and
 * that entry's slot are written. The head is acquire-loaded once. On any
 * result but journal_ok, out is untouched. The caller acks with
 * acked + 1 once it is done with out. */
[[__nodiscard__]] journal_result
journal_take(const chryso_journal_page *shared, journal_kind kind,
             uint64_t generation, uint64_t acked, chryso_journal_page *scratch,
             chryso_journal_entry *out);

/* The head as the producer last released it. */
[[__nodiscard__]] uint64_t journal_head(const chryso_journal_page *page);

#endif

#ifndef CHRYSOPOLIS_IDENTITY_WRITER_H
#define CHRYSOPOLIS_IDENTITY_WRITER_H 1

/* Writer side of a worker slot's identity page: the BEAM's assignment, sealed
 * with the CRC the worker's gate checks (identity_gate.h). Pure: no globals,
 * allocation or logging, so beam_test.elf links it and tests/host runs it.
 *
 * The page is written whole, body then seal. No store order is needed beyond
 * that: the body may change only while Root holds the slot stopped
 * (WorkerIdentity in interfaces/orchestrator_abi.zig), so the worker never
 * reads a page mid-write, and the PPC that starts the slot orders these
 * stores before the worker's first read. A torn page would fail the CRC in
 * any case, since the seal covers every body byte, generation included.
 *
 * Both PDs must map the page with the same cache attribute (cached, per the
 * ABI), or the worker could read stale lines. C cannot see the attribute, so
 * the image build gates it: restart-topology refuses a cache attribute on a
 * pool map, and check-image's P-2 checks every capDL frame cap. The writer
 * uses only memcpy and memset, which need no libc state, so it may run
 * before libc_init, as the pool fixture does.
 *
 * Laws (suite_identity_writer.c), each killed by the planted defect beside
 * it on a copy:
 * - the CRC is the standard one: "123456789" gives 0xCBF43926 (an
 *   unrelated polynomial would still agree with itself)
 * - every page written passes the generated checker (the seal over one
 *   byte too few)
 * - the golden vector's fields give the golden vector's body and seal,
 *   byte for byte (the seal over one byte too few)
 * - the class is the worker's: worker_class_of for the same slot and
 *   small count (the class taken from the wrong side of the split)
 * - a refused write leaves the page untouched, and generation 0 and a
 *   slot past the pool are refused (generation 0 accepted) */
#include <chrysopolis/worker_identity.h>

#include <stdint.h>

typedef enum : uint8_t {
  identity_write_ok,
  /* The slot is not below the pool's slot count. */
  identity_write_bad_slot,
  /* Generation 0 means never assigned, so no page may carry it. */
  identity_write_zero_generation,
} identity_write_result;

/* What the BEAM assigns. slot is the value written into the page, normally
 * the window's own slot. A test fixture may write another slot's number to
 * exercise the worker's cross-check, and the class then follows that slot. */
typedef struct {
  uint16_t slot;
  uint64_t generation;
  uint64_t workload_ref;
} identity_assignment;

/* Seals the identity body in place: the CRC over magic through crc32, with
 * crc32 read as zero, stored little-endian. The fields are taken as they
 * are, so a test can seal a page it broke on purpose and reach the rule it
 * aims at. page must point at a whole identity header. */
void identity_seal(uint8_t page[static sizeof(chryso_worker_identity_header)]);

/* Writes and seals one identity page for a pool of slots slots whose first
 * small_count slots are small, with desired run and the live fields
 * (completion_ack, round) zeroed for a fresh incarnation. On refusal the
 * page is untouched. page must be non-null. */
[[__nodiscard__]] identity_write_result
identity_write(chryso_worker_identity *page, identity_assignment assignment,
               unsigned int slots, unsigned int small_count);

#endif

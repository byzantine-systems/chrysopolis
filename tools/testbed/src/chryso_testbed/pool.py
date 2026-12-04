"""The worker pool's readiness, judged from the fixture's console and the
`chryso_pool` probe's records. Pure: no machine, no clock.

`fixture_wants` reads the wants the pool fixture wrote (one
`POOL_FIXTURE|identity|slot=K|gen=G|crc=C` line each). `expected` states
every slot's record after the fixture: the wanted slots initialized, the
wrong-identity slot failed with `identity_slot`, every other slot dormant
under a stopped row. `judge` compares the probe's records with that, and
also re-derives each slot's conditions from the record's own raw fields
(`derive`, the clauses of `chryso_slot_observe` restated), so a boot is a
differential test of the BEAM's model as well as of the pool.

Laws (tests/test_pool.py), each killed by the planted defect beside it on a
copy:

- the expected records are judged clean (a condition compared against
  the wrong slot's want)
- any one field changed, in any slot, is reported naming that slot and
  field (only the first slot compared)
- a slot missing, repeated or extra is reported (records zipped with the
  slots, so an extra one is dropped)
- `derive` restates `chryso_slot_observe`: a page failed at a generation
  Root never launched is not failed (failed taken from the page alone)
- `fixture_wants` reads back what the fixture prints, and refuses a slot
  wanted twice (the last line for a slot kept)

The request script (`chryso_pool:requests/4`, pool-request-smoke) has its
own model: `request_steps` states every step's record for a correct device
and worker, given only how far the worker's `request_ack` had moved when the
request journal filled, and `judge_requests` compares the probe's records
with it. Laws (tests/test_pool_requests.py), each killed by the planted
defect beside it on a copy:

- every correct run is judged clean (the fill's head checked against the
  wrong reserve)
- any one field of any step changed is reported naming that step and field
  (the stale step left out of the table)
- a step missing or repeated is reported (records kept in a dict, so a
  repeat overwrites)
- `full` holds the credit law exactly against the ack the refusal was
  judged against (the reply carries it): head - ack + reserve == capacity,
  so every publish before it was admitted and the refused one was not (only
  head - ack + reserve >= capacity checked)

The fault matrix (`chryso_pool:fault_matrix/4`, pool-fault-matrix-smoke)
and the BEAM reset (`chryso_pool:before_reset/4` and `after_reset/4`,
pool-reset-smoke) have fixed tables, `MATRIX_TABLE` and `RESET_TABLE`, and
generation rules: after each of the matrix's first two faults the slot is
back at a strictly newer generation, and after a reset the adopted slot runs
above the generation before it. Laws (tests/test_pool_faults.py), each
killed by the planted defect beside it on a copy:

- every correct run is judged clean, whatever its generations (the
  generation rule reversed)
- any one fixed field changed is reported naming that step and field (the
  before-acceptance echo left out of the table)
- a step missing or repeated is reported (records kept in a dict, so a
  repeat overwrites)
- a generation that did not rise is reported (the reset's generation
  compared with `>=`)

The notification script (`chryso_pool:notified/6`, pool-notification-smoke)
has its own model: `notified_steps` states every step's record when every
one of `n` publishes lost its notification and the port's scan tick woke
the worker, and `judge_notified` compares the probe's records with it. Laws
(tests/test_pool_notify.py), each killed by the planted defect beside it on
a copy:

- every correct run is judged clean, whatever the timing fields (the hint
  count required to equal one tick exactly)
- any one field of any step changed is reported naming that step and field
  (the arrived step's `in_order` left out of the table)
- a step missing or repeated is reported (records kept in a dict, so a
  repeat overwrites)
- a run where no hint was answered is reported, even if every completion
  arrived (the hinted bound dropped): completions without a hint would mean
  the publish was not quiet, and the smoke would prove nothing about the tick

`live_reports` restates `chryso_heartbeat`, the slot liveness window, as a
fold: the report after every input. `packages.live-vectors` holds it to the
Erlang window on seeded traces, and `packages.slot-vectors` holds `derive`
to `chryso_slot_observe` on every small view (tests/test_pool_vectors.py).
"""

from __future__ import annotations

import re
from collections.abc import Iterable, Mapping, Sequence
from dataclasses import dataclass, replace
from typing import Any

from chryso_testbed import frames

IDENTITY = re.compile(r"^POOL_FIXTURE\|identity\|slot=(\d+)\|gen=(\d+)\|crc=(\d+)\r?$", re.M)
STEP = re.compile(r"^POOL_FIXTURE\|([a-z-]+)\|result=(\d+)\|(ok|unexpected)\r?$", re.M)
CONDITIONS = ("launched", "registered", "initialized", "failed", "superseded")


@dataclass(frozen=True, slots=True)
class Want:
    slot: int
    generation: int
    crc: int


@dataclass(frozen=True, slots=True)
class Shape:
    """The pool's slot count and class split, and Root's child for slot 0."""

    slots: int
    child_base: int


def fixture_wants(console: str) -> tuple[Want, ...]:
    """The wants the fixture printed, by slot. A slot wanted twice is an
    error: the fixture writes each window once."""
    wants = [Want(int(s), int(g), int(c)) for s, g, c in IDENTITY.findall(console)]
    slots = [w.slot for w in wants]
    if len(set(slots)) != len(slots):
        raise ValueError(f"the fixture wanted a slot twice: {sorted(slots)}")
    return tuple(sorted(wants, key=lambda w: w.slot))


def fixture_steps(console: str) -> dict[str, bool]:
    """Each fixture step and whether it got its expected result."""
    return {name: verdict == "ok" for name, _, verdict in STEP.findall(console)}


def render_want(want: Want) -> str:
    """The fixture's line for a want, as fixture_wants reads it."""
    return f"POOL_FIXTURE|identity|slot={want.slot}|gen={want.generation}|crc={want.crc}"


def number(text: str | None) -> int | None:
    """A decimal field, or None for anything else, so a record the guest
    printed wrong is reported field by field rather than crashing the judge."""
    return int(text) if text is not None and text.isdigit() else None


def derive(fields: Mapping[str, str], want: Want | None) -> dict[str, str]:
    """A slot's conditions from its raw fields, clause for clause as
    chryso_slot_observe derives them. Total over any fields: a missing or
    malformed one matches nothing."""
    g = want.generation if want is not None else 0
    root = fields.get("root", "")
    root_gen = number(fields.get("root_gen", "0"))
    gen = number(fields.get("gen"))
    worker = fields.get("worker", "")
    page = worker == "page"
    if root == "unknown":
        launched = "unknown"
    elif g == 0:
        launched = "false"
    else:
        launched = "true" if root_gen is not None and root_gen == g else "false"
    registered = ("true" if root == "live" else "false") if launched == "true" else launched
    if registered != "true":
        initialized = registered
    elif worker == "torn":
        initialized = "unknown"
    elif (
        page
        and want is not None
        and gen == g
        and fields.get("phase") == "ready"
        and number(fields.get("icrc")) == want.crc
    ):
        initialized = "true"
    else:
        initialized = "false"
    if launched == "false" or g == 0:
        failed, why = "false", "none"
    elif worker == "torn":
        failed, why = "unknown", "none"
    elif page and gen == g and fields.get("phase") == "failed":
        failed, why = "true", fields.get("reason", "")
    else:
        failed, why = "false", "none"
    if root == "unknown":
        superseded = "unknown"
    else:
        superseded = "true" if root_gen is not None and root_gen > g else "false"
    return {
        "launched": launched,
        "registered": registered,
        "initialized": initialized,
        "failed": failed,
        "superseded": superseded,
        "why": why,
        "wanted": str(g),
    }


def expected(
    shape: Shape, wants: Iterable[Want], wrong: Mapping[int, str]
) -> dict[int, dict[str, str]]:
    """Every slot's record after the fixture. `wrong` maps the slot given a
    bad identity to the reason its worker must name."""
    by_slot = {w.slot: w for w in wants}
    table: dict[int, dict[str, str]] = {}
    for k in range(shape.slots):
        want = by_slot.get(k)
        if want is None:
            table[k] = {
                "root": "stopped",
                "root_gen": "0",
                "worker": "dormant",
                "reject": "none",
                **{c: "false" for c in CONDITIONS},
                "why": "none",
                "wanted": "0",
            }
        elif k in wrong:
            table[k] = {
                "root": "live",
                "root_gen": str(want.generation),
                "worker": "page",
                "gen": str(want.generation),
                "phase": "failed",
                "reason": wrong[k],
                "reject": "none",
                "launched": "true",
                "registered": "true",
                "initialized": "false",
                "failed": "true",
                "superseded": "false",
                "why": wrong[k],
                "wanted": str(want.generation),
            }
        else:
            table[k] = {
                "root": "live",
                "root_gen": str(want.generation),
                "worker": "page",
                "gen": str(want.generation),
                "phase": "ready",
                "reason": "none",
                "icrc": str(want.crc),
                "reject": "none",
                "launched": "true",
                "registered": "true",
                "initialized": "true",
                "failed": "false",
                "superseded": "false",
                "why": "none",
                "wanted": str(want.generation),
            }
    return table


def judge(
    records: Sequence[frames.Frame], table: Mapping[int, Mapping[str, str]], wants: Iterable[Want]
) -> list[str]:
    """What separates the probe's records from the table, slot by slot. Empty
    when every slot appears exactly once, every stated field holds, and the
    guest's conditions are the ones its own fields imply."""
    by_slot = {w.slot: w for w in wants}
    problems: list[str] = []
    seen: dict[int, dict[str, str]] = {}
    for record in records:
        fields = dict(record.fields)
        if record.kind != "slot":
            problems.append(f"{record.kind} record: {fields}")
            continue
        k = number(fields.get("slot"))
        if k is None:
            problems.append(f"slot record without a slot number: {fields}")
            continue
        if k in seen:
            problems.append(f"slot {k}: reported twice")
        elif k not in table:
            problems.append(f"slot {k}: no such slot")
        seen[k] = fields
    for k in sorted(table):
        reported = seen.get(k)
        if reported is None:
            problems.append(f"slot {k}: missing")
            continue
        for key, value in table[k].items():
            got = reported.get(key)
            if got != value:
                problems.append(f"slot {k}: {key} is {got}, expected {value}")
        derived = derive(reported, by_slot.get(k))
        for key, value in derived.items():
            if reported.get(key) != value:
                said = reported.get(key)
                problems.append(
                    f"slot {k}: the guest says {key} is {said}, its fields imply {value}"
                )
    return problems


# --- the slot liveness window, restated ---------------------------------------

HEARD_RANK = {"nothing": 0, "silent": 1, "moved": 2, "answered": 3}


@dataclass(frozen=True, slots=True)
class Round:
    """An open round: how it was opened, the progress known before it, and
    the best it has heard."""

    issue: tuple[Any, ...]
    baseline: int | None
    heard: str = "nothing"


@dataclass(frozen=True, slots=True)
class LiveWindow:
    """One slot's liveness window, clause for clause as `chryso_heartbeat`."""

    hang_rounds: int
    grace_rounds: int
    generation: int = 0
    round: int = 0
    progress: int | None = None
    open: Round | None = None
    grace: int = 0
    missed: int = 0
    unknown_run: int = 0
    verdict: str = "unknown"
    reason: str = "none"
    issued: int = 0
    lost: int = 0
    refused: int = 0

    def report(self) -> dict[str, Any]:
        return {
            "verdict": self.verdict,
            "reason": self.reason,
            "generation": self.generation,
            "round": self.round,
            "missed": self.missed,
            "issued": self.issued,
            "lost": self.lost,
            "refused": self.refused,
        }

    def phase(self) -> str:
        if self.generation == 0:
            return "unstarted"
        return "between_rounds" if self.open is None else "in_round"

    def fresh(self, generation: int) -> LiveWindow:
        return LiveWindow(
            self.hang_rounds, self.grace_rounds, generation=generation, grace=self.grace_rounds
        )

    def step(self, item: Mapping[str, Any]) -> LiveWindow:
        kind = item["kind"]
        phase = self.phase()
        if kind == "start":
            g = item["generation"]
            return self if g == self.generation else self.fresh(g)
        if kind == "issued" and not (phase == "between_rounds" and item["round"] > self.round):
            return self
        if kind == "answer" and item["facts"] is None:
            return self
        if phase == "unstarted":
            return self
        if kind == "answer":
            return self.answer(item["facts"])
        if phase == "between_rounds":
            if kind == "issued":
                issue = ("issued", item["round"], item["ticks"])
                opened = Round(issue, self.progress)
                return replace(self, open=opened, round=item["round"], issued=self.issued + 1)
            if kind == "lost":
                return replace(self, open=Round(("lost",), self.progress), lost=self.lost + 1)
            if kind == "refused":
                opened = Round(("refused", item["why"]), self.progress)
                return replace(self, open=opened, refused=self.refused + 1)
            return self
        # in_round: a second bump outcome is ignored, and close judges.
        if kind == "close" and self.open is not None:
            return replace(self, open=None).judge(self.open)
        return self

    def answer(self, facts: Mapping[str, int]) -> LiveWindow:
        if facts["generation"] != self.generation:
            return self
        echo, p, ticks = facts["round_echo"], facts["progress"], facts["heartbeat_ticks"]
        progress = p if self.progress is None else max(p, self.progress)
        if self.open is None:
            return replace(self, progress=progress)
        heard = self.heard(echo, p, ticks, self.open)
        best = heard if HEARD_RANK[heard] > HEARD_RANK[self.open.heard] else self.open.heard
        return replace(self, progress=progress, open=replace(self.open, heard=best))

    @staticmethod
    def heard(echo: int, p: int, ticks: int, open_: Round) -> str:
        if open_.issue[0] == "issued" and echo >= open_.issue[1] and ticks >= open_.issue[2]:
            return "answered"
        if open_.baseline is not None and p > open_.baseline:
            return "moved"
        return "silent"

    def judge(self, open_: Round) -> LiveWindow:
        if open_.issue[0] == "lost":
            return self.unknown("lost")
        if open_.issue[0] == "refused":
            return self.unknown(str(open_.issue[1]))
        if open_.heard == "answered":
            return self.settle("healthy", "answered")
        if open_.heard == "moved":
            return self.settle("busy", "moved")
        if open_.heard == "nothing":
            return self.unknown("no_answer")
        spent = replace(self, grace=max(0, self.grace - 1))
        if self.grace > 0:
            return replace(spent, verdict="unknown", reason="grace", unknown_run=0)
        missed = min(self.missed + 1, self.hang_rounds)
        after = replace(spent, missed=missed, unknown_run=0)
        if self.missed + 1 >= self.hang_rounds:
            return replace(after, verdict="hung", reason="missed")
        return after

    def settle(self, verdict: str, reason: str) -> LiveWindow:
        return replace(
            self,
            grace=max(0, self.grace - 1),
            verdict=verdict,
            reason=reason,
            missed=0,
            unknown_run=0,
        )

    def unknown(self, reason: str) -> LiveWindow:
        run = min(self.unknown_run + 1, self.hang_rounds)
        why = "unreadable" if run >= self.hang_rounds else reason
        return replace(self, verdict="unknown", reason=why, unknown_run=run)


def live_reports(
    config: Mapping[str, int], inputs: Sequence[Mapping[str, Any]]
) -> list[dict[str, Any]]:
    """The window's report after every input, from a window that has seen no
    generation yet."""
    w = LiveWindow(config["hang_rounds"], config["grace_rounds"], grace=config["grace_rounds"])
    reports = []
    for item in inputs:
        w = w.step(item)
        reports.append(w.report())
    return reports


# --- the request script, restated ----------------------------------------------

#: The steps of `chryso_pool:requests/4`, in the order the probe prints them.
REQUEST_STEPS = (
    "commit",
    "start",
    "ready",
    "hint",
    "publish",
    "completion",
    "ack",
    "stale",
    "fill",
)
#: Fields a step reports that depend on timing, never on correctness. The
#: fill's request_ack is read after the refusal, by which time the worker may
#: have moved it; the refusal's own `refused_ack` is the one judged.
TIMING = frozenset({"tries", "waited", "request_ack"})


@dataclass(frozen=True, slots=True)
class Credit:
    """A request journal's credit: work keeps `reserve` of `capacity` free."""

    capacity: int = 15
    reserve: int = 2

    def full_head(self, request_ack: int) -> int:
        """The head at which the next work entry is refused."""
        return request_ack + self.capacity - self.reserve


def request_steps(credit: Credit, request_ack: int) -> dict[str, dict[str, str]]:
    """Every step's record for a correct device and worker, when the
    worker's request_ack the refusal was judged against was `request_ack`
    (any value from 0: beam_server outranks the workers, so the worker may
    not have run at all by then). The echo is sequence 1, so the fill
    publishes sequences 2 to the full head."""
    head = credit.full_head(request_ack)
    return {
        "commit": {"result": "ok", "value": "0"},
        "start": {"result": "ok"},
        "ready": {"ok": "true"},
        "hint": {"result": "idle", "value": "0"},
        "publish": {"result": "ok", "value": "1"},
        "completion": {"found": "true", "request_id": "1", "status": "ok", "echo": "match"},
        "ack": {"result": "ok", "value": "1"},
        "stale": {"result": "stale", "value": "0"},
        "fill": {
            "ok_count": str(head - 1),
            "refused_ack": str(request_ack),
            "last": "full",
            "head": str(head),
        },
    }


def judge_requests(records: Sequence[frames.Frame], credit: Credit) -> list[str]:
    """What separates the probe's records from a correct run. The ack the
    refusal was judged against is the worker's to choose, so the table is
    built from the reported one; the credit law then pins the head to it
    exactly."""
    problems: list[str] = []
    seen: dict[str, dict[str, str]] = {}
    for record in records:
        fields = dict(record.fields)
        if record.kind not in REQUEST_STEPS:
            problems.append(f"{record.kind} record: {fields}")
            continue
        if record.kind in seen:
            problems.append(f"{record.kind}: reported twice")
        seen[record.kind] = fields
    fill = seen.get("fill", {})
    ack = number(fill.get("refused_ack"))
    table = request_steps(credit, ack if ack is not None else 0)
    if ack is None:
        problems.append(f"fill: refused_ack is {fill.get('refused_ack')}, expected a number")
    for step in REQUEST_STEPS:
        got = seen.get(step)
        if got is None:
            problems.append(f"{step}: missing")
            continue
        for key, value in table[step].items():
            if got.get(key) != value:
                problems.append(f"{step}: {key} is {got.get(key)}, expected {value}")
    head, count = number(fill.get("head")), number(fill.get("ok_count"))
    if head is not None and ack is not None:
        if head - ack + credit.reserve != credit.capacity:
            problems.append(
                f"credit: full at head {head} judged against request_ack {ack}, "
                f"expected head - request_ack + {credit.reserve} == {credit.capacity}"
            )
        if count is not None and head != count + 1:
            problems.append(f"fill: {count} publishes accepted but the head is {head}")
    return problems


# --- the notification script, restated ------------------------------------------

#: The steps of `chryso_pool:notified/6`, in the order the probe prints them.
NOTIFY_STEPS = ("commit", "start", "ready", "publish", "arrived", "hints")
#: Fields that depend on timing or on how many ticks ran, never on correctness.
NOTIFY_TIMING = frozenset({"tries", "waited", "hints", "idle"})


def notified_steps(n: int) -> dict[str, dict[str, str]]:
    """Every step's fixed fields for a run in which all `n` publishes lost
    their notification and the scan tick's hints woke the worker."""
    return {
        "commit": {"result": "ok"},
        "start": {"result": "ok"},
        "ready": {"ok": "true"},
        "publish": {"accepted": str(n), "total": str(n)},
        "arrived": {"count": str(n), "total": str(n), "in_order": "true", "answer": "match"},
        "hints": {},
    }


def judge_notified(records: Sequence[frames.Frame], n: int) -> list[str]:
    """What separates the probe's records from a run the tick rescued: every
    completion arrived, in order, each an echo, and at least one hint was
    answered by a waking worker."""
    problems: list[str] = []
    seen: dict[str, dict[str, str]] = {}
    for record in records:
        fields = dict(record.fields)
        if record.kind not in NOTIFY_STEPS:
            problems.append(f"{record.kind} record: {fields}")
            continue
        if record.kind in seen:
            problems.append(f"{record.kind}: reported twice")
        seen[record.kind] = fields
    table = notified_steps(n)
    for step in NOTIFY_STEPS:
        got = seen.get(step)
        if got is None:
            problems.append(f"{step}: missing")
            continue
        for key, value in table[step].items():
            if got.get(key) != value:
                problems.append(f"{step}: {key} is {got.get(key)}, expected {value}")
    hinted = number(seen.get("hints", {}).get("hinted"))
    if hinted is None or hinted < 1:
        problems.append(
            f"hints: hinted is {seen.get('hints', {}).get('hinted')}, expected at least 1"
        )
    return problems


#: The lifecycle script's steps (`chryso_pool:lifecycle/4`), in order.
LIFECYCLE_STEPS = ("assign", "ready", "echo", "release", "replay")


def lifecycle_steps() -> dict[str, dict[str, str]]:
    """Every step's fixed fields for a run in which the slot lifecycle
    committed and started the slot itself, judged it ready only once the
    worker's own page was ready, served an echo through the dispatcher, and
    drained on release. `slot`, `phases`, `waited` and the generations are
    the run's own: the generation is checked against the worker's page."""
    return {
        "assign": {"result": "assigned"},
        "ready": {"phase": "ready", "worker_phase": "ready"},
        "echo": {"answer": "ok", "payload": "match"},
        "release": {"result": "released", "phase": "draining"},
        "replay": {"result": "match"},
    }


def judge_lifecycle(records: Sequence[frames.Frame]) -> list[str]:
    """What separates the probe's records from a lifecycle that only calls a
    slot ready on the join: every step once with its fixed fields, and the
    worker's page at the slot's own generation when `ready` was first seen."""
    problems: list[str] = []
    seen: dict[str, dict[str, str]] = {}
    for record in records:
        fields = dict(record.fields)
        if record.kind not in LIFECYCLE_STEPS:
            problems.append(f"{record.kind} record: {fields}")
            continue
        if record.kind in seen:
            problems.append(f"{record.kind}: reported twice")
        seen[record.kind] = fields
    table = lifecycle_steps()
    for step in LIFECYCLE_STEPS:
        got = seen.get(step)
        if got is None:
            problems.append(f"{step}: missing")
            continue
        for key, value in table[step].items():
            if got.get(key) != value:
                problems.append(f"{step}: {key} is {got.get(key)}, expected {value}")
    ready = seen.get("ready", {})
    generation = number(ready.get("generation"))
    if generation is None or generation < 1:
        problems.append(f"ready: generation is {ready.get('generation')}, expected at least 1")
    elif number(ready.get("worker_generation")) != generation:
        problems.append(
            f"ready: worker_generation is {ready.get('worker_generation')}, expected {generation}"
        )
    return problems


#: The drain script's steps (`chryso_pool:drain/4`), in order.
DRAIN_STEPS = ("assign", "ready", "release", "drain", "work", "replay")


def drain_steps(mode: str) -> dict[str, dict[str, str]]:
    """Every step's fixed fields for a drain run in `mode`: `normal` (the spin
    in flight answers ok before the slot stops) or `timeout` (the slot is
    fenced, so the spin answers unknown). Either way the slot ends unassigned
    with no owner. `slot` and `phases` are the run's own."""
    return {
        "assign": {"result": "assigned"},
        "ready": {"phase": "ready"},
        "release": {"result": "released", "in_flight": "true"},
        "drain": {"final": "unassigned", "owner": "none"},
        "work": {"answer": "ok" if mode == "normal" else "unknown"},
        "replay": {"result": "match"},
    }


def judge_drain(records: Sequence[frames.Frame], mode: str) -> list[str]:
    """What separates the probe's records from a drain that waited for its
    work (`normal`) or fenced the slot past its deadline (`timeout`): every
    step once with its fixed fields, and the slot seen draining."""
    problems: list[str] = []
    seen: dict[str, dict[str, str]] = {}
    for record in records:
        fields = dict(record.fields)
        if record.kind not in DRAIN_STEPS:
            problems.append(f"{record.kind} record: {fields}")
            continue
        if record.kind in seen:
            problems.append(f"{record.kind}: reported twice")
        seen[record.kind] = fields
    table = drain_steps(mode)
    for step in DRAIN_STEPS:
        got = seen.get(step)
        if got is None:
            problems.append(f"{step}: missing")
            continue
        for key, value in table[step].items():
            if got.get(key) != value:
                problems.append(f"{step}: {key} is {got.get(key)}, expected {value}")
    phases = seen.get("drain", {}).get("phases", "")
    if "draining" not in phases.split(">"):
        problems.append(f"drain: phases is {phases}, expected draining among them")
    return problems


#: The fault matrix's steps, in the order `chryso_pool:fault_matrix/4`
#: prints them (pool-fault-matrix-smoke).
MATRIX_STEPS = (
    "assign",
    "published",
    "after_completion",
    "before_acceptance",
    "quarantine",
    "start",
    "reclaim",
    "poison",
    "replay",
)

#: Every step's fixed fields for a correct fault matrix (law F2, Q1 to Q3,
#: P1): a completion published before the crash answers its result and the
#: crashed request `unknown`; a crash at offer and the echo behind it, never
#: taken, both `retry`; the third fault quarantines, Root refuses a START,
#: the reclaim returns the slot to unassigned, the workload is refused as
#: poisoned until pardoned, then comes back ready.
MATRIX_TABLE: dict[str, dict[str, str]] = {
    "assign": {"result": "assigned"},
    "published": {"seen": "true"},
    "after_completion": {"echo": "ok", "crash": "unknown"},
    "before_acceptance": {"crash": "retry", "echo": "retry"},
    "quarantine": {"crash": "unknown", "final": "quarantined", "row": "quarantined"},
    "start": {"result": "refused"},
    "reclaim": {"result": "reclaimed", "final": "unassigned"},
    "poison": {"assign": "poisoned", "pardon": "pardoned", "again": "assigned", "ready": "ready"},
    "replay": {"result": "match"},
}


def _by_step(
    records: Sequence[frames.Frame], steps: Sequence[str], problems: list[str]
) -> dict[str, dict[str, str]]:
    """Each record's fields by step: an unknown step, or one seen twice, is
    a problem."""
    seen: dict[str, dict[str, str]] = {}
    for record in records:
        fields = dict(record.fields)
        if record.kind not in steps:
            problems.append(f"{record.kind} record: {fields}")
            continue
        if record.kind in seen:
            problems.append(f"{record.kind}: reported twice")
        seen[record.kind] = fields
    return seen


def _held_to(
    seen: Mapping[str, Mapping[str, str]],
    steps: Sequence[str],
    table: Mapping[str, Mapping[str, str]],
    problems: list[str],
) -> None:
    """Every step present with its fixed fields."""
    for step in steps:
        got = seen.get(step)
        if got is None:
            problems.append(f"{step}: missing")
            continue
        for key, value in table[step].items():
            if got.get(key) != value:
                problems.append(f"{step}: {key} is {got.get(key)}, expected {value}")


def _generation(fields: Mapping[str, str] | None) -> int | None:
    try:
        return int((fields or {})["generation"])
    except KeyError, ValueError:
        return None


def judge_fault_matrix(records: Sequence[frames.Frame]) -> list[str]:
    """What separates the probe's records from a correct fault matrix: every
    step once with its fixed fields, and the slot back at a strictly newer
    generation after each of the first two faults (generations only grow,
    law L6)."""
    problems: list[str] = []
    seen = _by_step(records, MATRIX_STEPS, problems)
    _held_to(seen, MATRIX_STEPS, MATRIX_TABLE, problems)
    for earlier, later in (
        ("assign", "after_completion"),
        ("after_completion", "before_acceptance"),
    ):
        before, after = _generation(seen.get(earlier)), _generation(seen.get(later))
        if before is None or after is None or after <= before:
            problems.append(f"{later}: generation is {after}, expected above {earlier}'s {before}")
    return problems


#: The steps of `chryso_pool:hang/4`, in order (pool-hang-smoke).
HANG_STEPS = ("assign", "stalled", "replaced", "answers", "echo", "replay")

#: Every step's fixed fields for a hung worker that was stopped and replaced:
#: the stall answers `unknown`, since the worker took it and never finished.
HANG_TABLE: dict[str, dict[str, str]] = {
    "assign": {"result": "assigned"},
    "stalled": {"in_flight": "true"},
    "replaced": {},
    "answers": {"stall": "unknown"},
    "echo": {"answer": "ok", "payload": "match"},
    "replay": {"result": "match"},
}
#: What the echo behind the stall may answer: `unknown` if the worker took it
#: before it was stopped, `retry` if not. It ran in neither case.
BEHIND = ("unknown", "retry")


def judge_hang(records: Sequence[frames.Frame]) -> list[str]:
    """What separates the probe's records from a hang that was recovered (law
    H1): every step once with its fixed fields, the echo behind the stall never
    answered as done, and the slot back at a newer generation."""
    problems: list[str] = []
    seen = _by_step(records, HANG_STEPS, problems)
    _held_to(seen, HANG_STEPS, HANG_TABLE, problems)
    before, after = _generation(seen.get("assign")), _generation(seen.get("replaced"))
    if before is None or after is None or after <= before:
        problems.append(f"replaced: generation is {after}, expected above {before}")
    behind = seen.get("answers", {}).get("behind")
    if behind not in BEHIND:
        problems.append(f"answers: behind is {behind}, expected one of {', '.join(BEHIND)}")
    return problems


#: The steps of each boot of the reset smoke.
RESET_BEFORE_STEPS = ("assign", "pending")
RESET_AFTER_STEPS = ("adopt", "echo", "replay")

RESET_TABLE: dict[str, dict[str, str]] = {
    "assign": {"result": "assigned"},
    "pending": {"published": "true", "running": "true"},
    "adopt": {"owner": "match"},
    "echo": {"answer": "ok", "payload": "match"},
    "replay": {"result": "match"},
}


def judge_reset(before: Sequence[frames.Frame], after: Sequence[frames.Frame]) -> list[str]:
    """What separates the two boots' records from a correct BEAM reset (law
    R1): before it, the workload ready with an echo completed and unread and
    a spin running; after it, the slot adopted for the same workload and
    ready at a generation above the one before, where a fresh echo answers
    its own payload, never the old incarnation's."""
    problems: list[str] = []
    first = _by_step(before, RESET_BEFORE_STEPS, problems)
    second = _by_step(after, RESET_AFTER_STEPS, problems)
    _held_to(first, RESET_BEFORE_STEPS, RESET_TABLE, problems)
    _held_to(second, RESET_AFTER_STEPS, RESET_TABLE, problems)
    old = _generation(first.get("assign"))
    adopt = second.get("adopt", {})
    new = _generation(adopt)
    if old is None or new is None or new <= old:
        problems.append(f"adopt: generation is {new}, expected above the old {old}")
    if adopt.get("old_generation") not in (None, str(old)):
        problems.append(f"adopt: old_generation is {adopt.get('old_generation')}, expected {old}")
    return problems

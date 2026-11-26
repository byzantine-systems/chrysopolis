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

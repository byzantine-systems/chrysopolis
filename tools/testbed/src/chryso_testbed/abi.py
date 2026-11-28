"""Child ids and restart limits from interfaces/generated/system-abi.json."""

from __future__ import annotations

import json
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True, slots=True)
class PoolClass:
    count: int
    heap_size: int
    budget_us: int
    period_us: int


@dataclass(frozen=True, slots=True)
class Pool:
    child_base: int
    slots: int
    classes: tuple[PoolClass, ...]
    #: Entries in each request and completion journal.
    journal_entries: int = 15

    def children(self) -> range:
        return range(self.child_base, self.child_base + self.slots)


@dataclass(frozen=True, slots=True)
class Abi:
    drivers: dict[str, int]
    beam: int
    crasher: int
    driver_budget: int
    exit_fault_base: int
    #: The worker pool, from the ABI's pool section. None only for an Abi a
    #: test builds by hand.
    pool: Pool | None = None

    def child(self, driver: str) -> int:
        return self.drivers[driver]

    @classmethod
    def load(cls, path: Path) -> Abi:
        raw = json.loads(path.read_text())
        return cls(
            drivers={d["name"]: int(d["child"]) for d in raw["drivers"]},
            beam=int(raw["children"]["beam"]),
            crasher=int(raw["children"]["crasher"]),
            driver_budget=int(raw["restart"]["driver_budget"]),
            exit_fault_base=int(raw["restart"]["exit_fault_base"]),
            pool=Pool(
                child_base=int(raw["pool"]["child_base"]),
                slots=int(raw["pool"]["slots"]),
                classes=tuple(
                    PoolClass(
                        int(c["count"]), int(c["heap_size"]), int(c["budget"]), int(c["period"])
                    )
                    for c in raw["pool"]["classes"]
                ),
                journal_entries=int(raw["pool"]["transport"]["journal_entries"]),
            ),
        )

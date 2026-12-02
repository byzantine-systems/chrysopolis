"""Reach per boot: how many distinct (state, step) pairs and fault-reaction
rows each fuzz has met after its first k boots, the measure the nightly job's
split between the steered fuzz and the state machine is set from.

The input is what `FUZZ_REACH_OUT` collects, one JSON line per boot,
`{"fuzz": name, "pairs": [...], "rows": [...]}`, from the steered fuzz
(`fuzz/test_system.py`) and the state machine (`fuzz/test_system_stateful.py`)
in any interleaving. `curves` folds it into, per fuzz, the cumulative count of
distinct pairs and distinct rows after each of that fuzz's boots, so two fuzzes
run over the same number of boots compare point by point.

Laws (`tests/test_reach.py`), each killed by the planted defect beside it:

- a curve is nondecreasing and ends at the size of the union of its fuzz's
  boots (pairs counted with multiplicity, a sum for a union);
- the point after k boots is the size of the union of the first k, restated
  over the boots directly (the last boot left out);
- one fuzz's curve does not depend on the other fuzz's boots or on how the
  two interleave (every boot folded into every fuzz).

`python -m chryso_testbed.reach FILE` prints each fuzz's final reach and its
curve.
"""

from __future__ import annotations

import json
import sys
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Boot:
    """One boot's reach, as one line of the file."""

    fuzz: str
    pairs: frozenset[str]
    rows: frozenset[str]

    @classmethod
    def parse(cls, line: str) -> Boot:
        raw = json.loads(line)
        return cls(
            str(raw["fuzz"]), frozenset(map(str, raw["pairs"])), frozenset(map(str, raw["rows"]))
        )


@dataclass(frozen=True)
class Curve:
    """A fuzz's cumulative distinct pairs and rows after each of its boots."""

    pairs: tuple[int, ...]
    rows: tuple[int, ...]


def curves(boots: Iterable[Boot]) -> dict[str, Curve]:
    """Each fuzz's curve, its boots taken in the order given."""
    seen: dict[str, tuple[set[str], set[str], list[int], list[int]]] = {}
    for boot in boots:
        pairs, rows, pair_curve, row_curve = seen.setdefault(boot.fuzz, (set(), set(), [], []))
        pairs |= boot.pairs
        rows |= boot.rows
        pair_curve.append(len(pairs))
        row_curve.append(len(rows))
    return {fuzz: Curve(tuple(pc), tuple(rc)) for fuzz, (_, _, pc, rc) in seen.items()}


def load(path: Path) -> list[Boot]:
    return [Boot.parse(line) for line in path.read_text().splitlines() if line.strip()]


def main(argv: list[str]) -> int:
    (path,) = argv
    for fuzz, curve in sorted(curves(load(Path(path))).items()):
        print(f"{fuzz}: boots={len(curve.pairs)} pairs={curve.pairs[-1]} rows={curve.rows[-1]}")
        print(f"  pairs per boot {list(curve.pairs)}")
        print(f"  rows per boot  {list(curve.rows)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

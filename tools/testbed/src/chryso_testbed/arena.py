"""The BEAM arena measurement: samples from `chryso_arena`'s framed runs and
the laws they obey.

A sample is one chunk of a churn workload: the arena record from
`/dev/chrysomem` plus the VM's own memory figures. The laws are stated over
samples, so the scenario and the unit tests share them:

- A1', conservation: the span above the arena's lowest mapping is exactly its
  live pages plus its holes, `base + size - map_top == (live + holes) * PAGE`.
  live_pages is the arena's counter and hole_pages comes from its bitmap, so
  the law holds only while the two agree. It holds with or without reuse.
- A1, the bump law: with no reuse the top consumed by mappings is exactly the
  pages mapped, `map_start - map_low == mapped_pages * PAGE`. Only the
  CHRYSO_ARENA_BUMP control keeps it. The recycler breaks it on purpose.
- M1, monotone footprint: the lowest address ever mapped and the highest break
  never move back within one incarnation, so `consumption` never falls. With
  reuse, `live_consumption` (the pages mapped now) does fall.
- M2, slope: the arena bytes consumed per cycle, fitted over the second half
  of a run so warm-up is excluded, minus the `null` control's slope, so the
  probe's own footprint is not charged to the workload.
"""

from __future__ import annotations

import json
from collections.abc import Iterable, Mapping, Sequence
from dataclasses import asdict, dataclass
from itertools import pairwise
from pathlib import Path
from typing import Final

from pydantic import TypeAdapter

PAGE: Final = 4096


@dataclass(frozen=True, slots=True)
class Sample:
    arm: str
    workload: str
    chunk: int
    cycles: int
    exit: str
    incarnation: int
    seq: int
    refused: int
    fixed: int
    fixed_reloc: int
    reloc_pages: int
    mapped_pages: int
    map_start: int
    map_low: int
    brk_high: int
    base: int
    size: int
    mem_total: int
    carriers: int
    map_top: int
    live_pages: int
    hole_pages: int
    none_pages: int
    zeroed_pages: int

    @property
    def consumption(self) -> int:
        """Arena bytes the bump allocator has handed out since the observer
        started: mappings below map_start, plus the break above base."""
        mapped = self.map_start - self.map_low if self.map_low else 0
        broken = self.brk_high - self.base if self.brk_high > self.base else 0
        return mapped + broken

    @property
    def live_consumption(self) -> int:
        """Arena bytes in use now: the pages mapped, plus the break above base."""
        broken = self.brk_high - self.base if self.brk_high > self.base else 0
        return self.live_pages * PAGE + broken

    @property
    def conserved(self) -> bool:
        """A1' for this sample."""
        return self.base + self.size - self.map_top == (self.live_pages + self.hole_pages) * PAGE

    @property
    def bump_conserved(self) -> bool:
        """A1, the law only a bump allocator keeps."""
        if self.map_low == 0:
            return self.mapped_pages == 0
        return self.map_start - self.map_low == self.mapped_pages * PAGE


# One schema: pydantic validates the dataclass itself, so the frame fields and
# the JSONL lines are checked against the same type. Extra frame fields (the
# allocator name, mseg and sys sizes) are ignored.
_SAMPLE: Final = TypeAdapter(Sample)


def sample(arm: str, fields: Mapping[str, str]) -> Sample:
    """A sample from one `sample` record. Frame values are strings, so they
    are validated with JSON-mode string semantics."""
    return _SAMPLE.validate_strings({**fields, "arm": arm})


def monotone(samples: Sequence[Sample]) -> bool:
    """M1: the footprint never falls within one incarnation."""
    return all(
        b.consumption >= a.consumption
        for a, b in pairwise(samples)
        if a.incarnation == b.incarnation
    )


def slope(points: Sequence[tuple[int, int]]) -> float:
    """Least-squares gradient of (cycles, bytes) over the second half of the
    points, so warm-up is excluded. Fewer than two points in that half give 0.
    """
    half = list(points[len(points) // 2 :])
    if len(half) < 2:
        return 0.0
    n = len(half)
    mx = sum(x for x, _ in half) / n
    my = sum(y for _, y in half) / n
    sxx = sum((x - mx) ** 2 for x, _ in half)
    if sxx == 0:
        return 0.0
    return sum((x - mx) * (y - my) for x, y in half) / sxx


def net_slope(samples: Sequence[Sample], control: Sequence[Sample]) -> float:
    """M2: the workload's bytes per cycle with the null control's subtracted."""

    def points(ss: Sequence[Sample]) -> list[tuple[int, int]]:
        return [(s.cycles, s.consumption) for s in ss]

    return slope(points(samples)) - slope(points(control))


def cycles_to_exhaust(samples: Sequence[Sample], net: float) -> float | None:
    """Cycles until the arena's free span is consumed at `net` bytes per cycle,
    None when the slope does not consume (zero or negative)."""
    if net <= 0 or not samples:
        return None
    last = samples[-1]
    top = last.map_low if last.map_low else last.base + last.size
    floor = last.brk_high if last.brk_high > last.base else last.base
    return max(top - floor, 0) / net


def append_jsonl(path: Path, samples: Iterable[Sample], **context: object) -> None:
    """Append one JSON object per sample, each carrying `context` (seed, image
    store path, iteration)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as out:
        for s in samples:
            out.write(json.dumps({**context, **asdict(s)}, sort_keys=True) + "\n")


def read_jsonl(path: Path) -> list[Sample]:
    """Samples back from `append_jsonl`'s lines; the context keys are ignored."""
    return [_SAMPLE.validate_json(line) for line in path.read_text().splitlines() if line]

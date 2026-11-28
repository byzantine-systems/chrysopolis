"""The arena measurement's laws (chryso_testbed.arena).

| Planted defect | Caught by |
|---|---|
| slope fitted over every point, warm-up included | test_slope_ignores_warm_up |
| slope sign flipped | test_slope_recovers_a_linear_gradient |
| control not subtracted | test_net_slope_subtracts_the_control |
| the bump law compares bytes with pages | test_bump_law_holds_on_a_bump_trace |
| conservation ignores the holes | test_conservation_holds_under_reuse |
| conservation accepts a sample the bump law accepts | test_bump_law_holds_on_a_bump_trace |
| conservation replaced by the bump law | test_bump_law_holds_on_a_bump_trace |
| live consumption ignores the break | test_live_consumption_counts_both_ends |
| consumption ignores the break | test_consumption_counts_both_ends |
| monotone compares across incarnations | test_monotone_restarts_at_a_new_incarnation |
| jsonl drops a field | test_jsonl_round_trips |
"""

from __future__ import annotations

from dataclasses import asdict, replace
from pathlib import Path

import pytest
from hypothesis import given
from hypothesis import strategies as st

from chryso_testbed.arena import (
    PAGE,
    Sample,
    append_jsonl,
    cycles_to_exhaust,
    monotone,
    net_slope,
    read_jsonl,
    sample,
    slope,
)

BASE = 0x4000_0000
SIZE = 0x2000_0000
TOP = BASE + SIZE


def make(chunk: int, pages: int, *, incarnation: int = 1, brk: int = 0) -> Sample:
    return Sample(
        arm="default",
        workload="carrier",
        chunk=chunk,
        cycles=chunk * 10,
        exit="normal",
        incarnation=incarnation,
        seq=chunk,
        refused=0,
        fixed=0,
        fixed_reloc=0,
        reloc_pages=0,
        mapped_pages=pages,
        map_start=TOP,
        map_low=TOP - pages * PAGE if pages else 0,
        brk_high=brk,
        base=BASE,
        size=SIZE,
        mem_total=0,
        carriers=0,
        map_top=TOP - pages * PAGE,
        live_pages=pages,
        hole_pages=0,
        none_pages=0,
        zeroed_pages=pages,
    )


@given(st.integers(-10_000, 10_000), st.integers(0, 10**9), st.integers(4, 40))
def test_slope_recovers_a_linear_gradient(m: int, c: int, n: int) -> None:
    points = [(x * 10, m * x * 10 + c) for x in range(n)]
    assert slope(points) == pytest.approx(m, abs=1e-6)


def test_slope_ignores_warm_up() -> None:
    # A steep warm-up, then flat: the second half sees only the flat part.
    points = [(0, 0), (1, 1000), (2, 1000), (3, 1000)]
    assert slope(points) == 0.0


@given(st.integers(1, 50), st.integers(1, 50), st.integers(6, 30))
def test_net_slope_subtracts_the_control(work: int, floor: int, n: int) -> None:
    samples = [make(i, (work + floor) * i) for i in range(1, n)]
    control = [make(i, floor * i) for i in range(1, n)]
    net = net_slope(samples, control)
    assert net == pytest.approx(work * PAGE / 10, abs=1e-6)


@given(st.lists(st.integers(1, 256), min_size=1, max_size=40))
def test_bump_law_holds_on_a_bump_trace(lengths: list[int]) -> None:
    pages = 0
    for i, p in enumerate(lengths, start=1):
        pages += p
        assert make(i, pages).bump_conserved
        assert make(i, pages).conserved
        # The bump law holding never excuses a live counter that drifted.
        assert not replace(make(i, pages), live_pages=pages + 1).conserved
    # A reused range breaks it: pages counted, top not lowered.
    reused = replace(make(1, pages), mapped_pages=pages + 1)
    assert not reused.bump_conserved


@given(st.integers(1, 512), st.data())
def test_conservation_holds_under_reuse(span: int, data: st.DataObject) -> None:
    # Any live set whose lowest page is map_top: the rest of the span is holes.
    live = data.draw(st.integers(1, span))
    s = replace(
        make(1, 0),
        map_top=TOP - span * PAGE,
        live_pages=live,
        hole_pages=span - live,
        map_low=TOP - span * PAGE,
    )
    assert s.conserved
    # A live counter that drifted from the bitmap breaks it.
    assert not replace(s, live_pages=live + 1).conserved
    assert not replace(s, hole_pages=span - live + 1).conserved


def test_bump_law_breaks_under_reuse() -> None:
    # Four pages mapped, freed and mapped again at the same place: eight pages
    # were mapped, but the top moved by four.
    s = replace(make(1, 4), mapped_pages=8)
    assert s.conserved
    assert not s.bump_conserved


def test_live_consumption_counts_both_ends() -> None:
    s = replace(make(1, 2, brk=BASE + 3 * PAGE), live_pages=1, hole_pages=1)
    assert s.live_consumption == 4 * PAGE
    assert s.consumption == 5 * PAGE


def test_consumption_counts_both_ends() -> None:
    s = make(1, 2, brk=BASE + 3 * PAGE)
    assert s.consumption == 5 * PAGE


def test_monotone_restarts_at_a_new_incarnation() -> None:
    a = make(1, 100, incarnation=1)
    b = make(2, 10, incarnation=2)
    assert monotone([a, b])
    assert not monotone([a, make(2, 10, incarnation=1)])


def test_cycles_to_exhaust() -> None:
    s = make(1, 0)
    assert cycles_to_exhaust([s], 0.0) is None
    assert cycles_to_exhaust([s], float(SIZE)) == 1.0


def test_sample_parses_frame_fields() -> None:
    fields = {k: str(v) for k, v in asdict(make(3, 7)).items() if k != "arm"}
    assert sample("default", fields) == make(3, 7)


def test_sample_ignores_extra_frame_fields() -> None:
    fields = {k: str(v) for k, v in asdict(make(3, 7)).items() if k != "arm"}
    fields |= {"alloc": "binary_alloc", "mseg": "absent", "sys": "0"}
    assert sample("default", fields) == make(3, 7)


def test_jsonl_round_trips(tmp_path: Path) -> None:
    samples = [make(i, i * 3) for i in range(1, 5)]
    path = tmp_path / "arena.jsonl"
    append_jsonl(path, samples, seed=7, image="/nix/store/x")
    assert read_jsonl(path) == samples

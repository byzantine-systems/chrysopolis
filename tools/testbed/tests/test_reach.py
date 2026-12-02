"""Laws of `chryso_testbed.reach`, the fold behind the nightly split between
the steered fuzz and the state machine. Boots are drawn from a small alphabet
of pairs and rows so they overlap, which is where union and sum differ; the
oracle is set arithmetic over the boots themselves, never the fold.

| Planted defect | Killed by |
|---|---|
| pairs counted with multiplicity (`+= len(boot.pairs)`) | test_a_curve_ends_at_its_union |
| the last boot left out of the union | test_each_point_is_the_union_so_far |
| every boot folded into every fuzz | test_a_fuzz_ignores_the_other |
"""

from __future__ import annotations

import json

from hypothesis import example, given
from hypothesis import strategies as st

from chryso_testbed.reach import Boot, curves

ITEMS = st.frozensets(st.sampled_from([f"p{i}" for i in range(6)]))
ROWS = st.frozensets(st.sampled_from([f"r{i}" for i in range(4)]))


def boots_of(fuzz: str) -> st.SearchStrategy[list[Boot]]:
    return st.lists(st.builds(Boot, st.just(fuzz), ITEMS, ROWS), min_size=1, max_size=8)


@given(boots_of("machine"))
@example(
    [
        Boot("machine", frozenset({"p0"}), frozenset()),
        Boot("machine", frozenset({"p0"}), frozenset()),
    ]
).via("the same pair twice is reach of one")
def test_a_curve_ends_at_its_union(boots: list[Boot]) -> None:
    curve = curves(boots)["machine"]
    assert list(curve.pairs) == sorted(curve.pairs)
    assert list(curve.rows) == sorted(curve.rows)
    assert curve.pairs[-1] == len(frozenset().union(*(b.pairs for b in boots)))
    assert curve.rows[-1] == len(frozenset().union(*(b.rows for b in boots)))


@given(boots_of("steer"))
def test_each_point_is_the_union_so_far(boots: list[Boot]) -> None:
    curve = curves(boots)["steer"]
    assert len(curve.pairs) == len(boots)
    for k in range(1, len(boots) + 1):
        assert curve.pairs[k - 1] == len(frozenset().union(*(b.pairs for b in boots[:k])))
        assert curve.rows[k - 1] == len(frozenset().union(*(b.rows for b in boots[:k])))


@st.composite
def interleaved(draw: st.DrawFn) -> tuple[list[Boot], list[Boot], list[Boot]]:
    """Each fuzz's boots, and the two merged in any order keeping each's own."""
    machine, steer = draw(boots_of("machine")), draw(boots_of("steer"))
    labels = draw(st.permutations(["m"] * len(machine) + ["s"] * len(steer)))
    own = {"m": iter(machine), "s": iter(steer)}
    return machine, steer, [next(own[label]) for label in labels]


@given(interleaved())
def test_a_fuzz_ignores_the_other(case: tuple[list[Boot], list[Boot], list[Boot]]) -> None:
    machine, steer, mixed = case
    assert curves(mixed)["machine"] == curves(machine)["machine"]
    assert curves(mixed)["steer"] == curves(steer)["steer"]


def test_a_line_parses_to_its_boot() -> None:
    line = json.dumps({"fuzz": "steer", "pairs": ["a", "b"], "rows": ["x"]})
    assert Boot.parse(line) == Boot("steer", frozenset({"a", "b"}), frozenset({"x"}))

"""Laws of the pool readiness judge (chryso_testbed.pool lists them with
their planted defects, each killed on a copy).

Records are built as the probe prints them, from the expected table itself
(the guest's view of a pool that is exactly as wanted), then broken one
field, one slot or one record at a time."""

from __future__ import annotations

from collections.abc import Mapping

import pytest
from hypothesis import event, given
from hypothesis import strategies as st

from chryso_testbed import frames
from chryso_testbed.pool import (
    Shape,
    Want,
    derive,
    expected,
    fixture_steps,
    fixture_wants,
    judge,
    render_want,
)

U64 = 2**64 - 1


def records_of(table: Mapping[int, Mapping[str, str]]) -> list[frames.Frame]:
    return [
        frames.Frame("POOL.LAW", n, "slot", (("slot", str(k)), *sorted(fields.items())))
        for n, (k, fields) in enumerate(sorted(table.items()))
    ]


@st.composite
def pools(draw: st.DrawFn) -> tuple[Shape, tuple[Want, ...], dict[int, str]]:
    """A pool shape from a menu, some slots wanted, one maybe wrong."""
    slots = draw(st.sampled_from([1, 2, 3, 16]))
    wanted = draw(st.sets(st.integers(0, slots - 1)))
    wants = tuple(
        Want(k, draw(st.sampled_from([1, 2, U64 - 1, U64])), draw(st.integers(0, 2**32 - 1)))
        for k in sorted(wanted)
    )
    wrong: dict[int, str] = {}
    pick_wrong: bool = draw(st.booleans())
    if wants and pick_wrong:
        k = draw(st.sampled_from(sorted(wanted)))
        wrong[k] = draw(st.sampled_from(["identity_slot", "identity_class", "identity_checksum"]))
    return Shape(slots=slots, child_base=6), wants, wrong


@given(pools())
def test_j1_the_expected_pool_is_clean(
    pool: tuple[Shape, tuple[Want, ...], dict[int, str]],
) -> None:
    shape, wants, wrong = pool
    table = expected(shape, wants, wrong)
    event(f"slots={shape.slots} wanted={len(wants)} wrong={len(wrong)}")
    assert judge(records_of(table), table, wants) == []


@given(pools(), st.data())
def test_j2_any_changed_field_is_named(
    pool: tuple[Shape, tuple[Want, ...], dict[int, str]], data: st.DataObject
) -> None:
    shape, wants, wrong = pool
    table = expected(shape, wants, wrong)
    k = data.draw(st.sampled_from(sorted(table)))
    key = data.draw(st.sampled_from(sorted(table[k])))
    value = data.draw(
        st.text(alphabet="abcxyz0123456789_", min_size=1).filter(lambda v: v != table[k][key])
    )
    broken = {s: dict(f) for s, f in table.items()}
    broken[k][key] = value
    event(f"field={key}")
    problems = judge(records_of(broken), table, wants)
    assert any(p.startswith(f"slot {k}: ") and key in p for p in problems), problems


@given(pools(), st.data())
def test_j3_a_missing_repeated_or_extra_slot_is_named(
    pool: tuple[Shape, tuple[Want, ...], dict[int, str]], data: st.DataObject
) -> None:
    shape, wants, wrong = pool
    table = expected(shape, wants, wrong)
    records = records_of(table)
    how = data.draw(st.sampled_from(["missing", "repeated", "extra"]))
    k = data.draw(st.sampled_from(sorted(table)))
    if how == "missing":
        records = [r for r in records if r.get("slot") != str(k)]
        want = f"slot {k}: missing"
    elif how == "repeated":
        records = [*records, *[r for r in records if r.get("slot") == str(k)]]
        want = f"slot {k}: reported twice"
    else:
        k = shape.slots + data.draw(st.integers(0, 3))
        records = [*records, frames.Frame("POOL.LAW", 99, "slot", (("slot", str(k)),))]
        want = f"slot {k}: no such slot"
    event(how)
    assert want in judge(records, table, wants)


@given(st.sampled_from([1, 2, U64]), st.integers(0, 4))
def test_j4_a_failure_at_an_unlaunched_generation_is_not_believed(g: int, below: int) -> None:
    root_gen = max(0, g - 1 - below)
    fields = {
        "root": "live",
        "root_gen": str(root_gen),
        "worker": "page",
        "gen": str(g),
        "phase": "failed",
        "reason": "identity_slot",
    }
    got = derive(fields, Want(0, g, 0))
    assert got["launched"] == "false"
    assert got["failed"] == "false"
    assert got["why"] == "none"


@given(
    st.lists(
        st.tuples(st.integers(0, 15), st.integers(1, U64), st.integers(0, 2**32 - 1)),
        unique_by=lambda t: t[0],
    )
)
def test_j5_fixture_wants_read_back_what_the_fixture_prints(
    rows: list[tuple[int, int, int]],
) -> None:
    wants = [Want(*r) for r in rows]
    console = "\r\n".join(
        ["POOL_FIXTURE|start-small|result=1|ok", *map(render_want, wants), "POOL_FIXTURE|done"]
    )
    assert fixture_wants(console) == tuple(sorted(wants, key=lambda w: w.slot))


def test_j5_a_slot_wanted_twice_is_refused() -> None:
    console = "\n".join([render_want(Want(0, 1, 5)), render_want(Want(0, 2, 6))])
    with pytest.raises(ValueError, match="twice"):
        fixture_wants(console)


def test_fixture_steps_name_their_verdicts() -> None:
    console = "POOL_FIXTURE|retry|result=9|ok\r\nPOOL_FIXTURE|stale|result=10|unexpected\r\n"
    assert fixture_steps(console) == {"retry": True, "stale": False}

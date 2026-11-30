"""Laws of the fault-recovery judges (`chryso_testbed.pool.judge_fault_matrix`
and `judge_reset`), each killed by the planted defect beside it on a copy.

| Law | Planted defect |
|---|---|
| f1 a correct run is clean, whatever its generations | the generation rule reversed |
| f2 a changed fixed field is reported by step and field | the second echo not in the table |
| f3 a missing or repeated step is reported | records kept in a dict, so a repeat overwrites |
| f4 a generation that did not rise is reported | the reset's generation compared with `>=` |

Records are built as `chryso_pool:fault_matrix/4`, `before_reset/4` and
`after_reset/4` print them. The fields to change are drawn from independent
lists written from the probes, not from the judges' tables. Generations are
drawn over their range, rising in a correct run."""

from __future__ import annotations

from collections.abc import Mapping, Sequence

from hypothesis import event, given
from hypothesis import strategies as st

from chryso_testbed import frames
from chryso_testbed.pool import (
    MATRIX_STEPS,
    MATRIX_TABLE,
    RESET_AFTER_STEPS,
    RESET_BEFORE_STEPS,
    RESET_TABLE,
    judge_fault_matrix,
    judge_reset,
)

#: The fields `chryso_pool:fault_matrix/4` prints whose value a correct run
#: fixes, read from the probe.
MATRIX_PRINTED: dict[str, tuple[str, ...]] = {
    "assign": ("result",),
    "published": ("seen",),
    "after_completion": ("echo", "crash"),
    "before_acceptance": ("crash", "echo"),
    "quarantine": ("crash", "final", "row"),
    "start": ("result",),
    "reclaim": ("result", "final"),
    "poison": ("assign", "pardon", "again", "ready"),
    "replay": ("result",),
}

#: The same for `before_reset/4` and `after_reset/4`.
RESET_PRINTED: dict[str, tuple[str, ...]] = {
    "assign": ("result",),
    "pending": ("published", "running"),
    "adopt": ("owner",),
    "echo": ("answer", "payload"),
    "replay": ("result",),
}

#: Values a probe prints, for changing one field to another.
VALUES = (
    "ok",
    "unknown",
    "retry",
    "no_answer",
    "refused",
    "assigned",
    "poisoned",
    "quarantined",
    "unassigned",
    "backoff",
    "differ",
    "none",
    "false",
)

#: Three strictly rising generations and a slot.
rising = st.tuples(
    st.integers(1, 50), st.integers(1, 20), st.integers(1, 20), st.integers(0, 15)
).map(lambda t: (t[0], t[0] + t[1], t[0] + t[1] + t[2], t[3]))


def matrix_records(
    table: Mapping[str, Mapping[str, str]],
    gens: tuple[int, int, int, int],
    order: Sequence[str] = MATRIX_STEPS,
) -> list[frames.Frame]:
    g1, g2, g3, slot = gens
    own = {
        "assign": {"slot": str(slot), "generation": str(g1)},
        "after_completion": {"generation": str(g2)},
        "before_acceptance": {"generation": str(g3)},
    }
    out = []
    for n, step in enumerate(order):
        fields = {**table[step], **own.get(step, {})}
        out.append(frames.Frame("POOL.MATRIX", n, step, tuple(sorted(fields.items()))))
    return out


def reset_records(
    table: Mapping[str, Mapping[str, str]],
    old: int,
    new: int,
    before_order: Sequence[str] = RESET_BEFORE_STEPS,
    after_order: Sequence[str] = RESET_AFTER_STEPS,
) -> tuple[list[frames.Frame], list[frames.Frame]]:
    own = {
        "assign": {"slot": "1", "generation": str(old)},
        "adopt": {"old_generation": str(old), "generation": str(new), "phases": "starting>ready"},
    }

    def frame(tag: str, n: int, step: str) -> frames.Frame:
        fields = {**table[step], **own.get(step, {})}
        return frames.Frame(tag, n, step, tuple(sorted(fields.items())))

    return (
        [frame("POOL.BEFORE", n, s) for n, s in enumerate(before_order)],
        [frame("POOL.AFTER", n, s) for n, s in enumerate(after_order)],
    )


@given(rising)
def test_f1_a_correct_matrix_is_clean(gens: tuple[int, int, int, int]) -> None:
    assert judge_fault_matrix(matrix_records(MATRIX_TABLE, gens)) == []


@given(st.integers(1, 50), st.integers(1, 50))
def test_f1_a_correct_reset_is_clean(old: int, rise: int) -> None:
    before, after = reset_records(RESET_TABLE, old, old + rise)
    assert judge_reset(before, after) == []


@st.composite
def changed(
    draw: st.DrawFn, printed: Mapping[str, tuple[str, ...]], table: Mapping[str, Mapping[str, str]]
) -> tuple[str, str, str]:
    step = draw(st.sampled_from(sorted(printed)))
    key = draw(st.sampled_from(printed[step]))
    old = table[step].get(key, "")
    new = draw(st.sampled_from(VALUES).filter(lambda v: v != old))
    return step, key, new


@given(changed(MATRIX_PRINTED, MATRIX_TABLE), rising)
def test_f2_a_changed_matrix_field_is_reported(
    case: tuple[str, str, str], gens: tuple[int, int, int, int]
) -> None:
    step, key, new = case
    table = {s: dict(f) for s, f in MATRIX_TABLE.items()}
    table[step][key] = new
    event(f"{step}.{key}")
    problems = judge_fault_matrix(matrix_records(table, gens))
    assert any(p.startswith(f"{step}: {key} is {new}") for p in problems), problems


@given(changed(RESET_PRINTED, RESET_TABLE), st.integers(1, 50))
def test_f2_a_changed_reset_field_is_reported(case: tuple[str, str, str], old: int) -> None:
    step, key, new = case
    table = {s: dict(f) for s, f in RESET_TABLE.items()}
    table[step][key] = new
    event(f"{step}.{key}")
    before, after = reset_records(table, old, old + 1)
    problems = judge_reset(before, after)
    assert any(p.startswith(f"{step}: {key} is {new}") for p in problems), problems


@given(rising, st.sampled_from(MATRIX_STEPS), st.booleans())
def test_f3_a_missing_or_repeated_matrix_step_is_reported(
    gens: tuple[int, int, int, int], step: str, repeat: bool
) -> None:
    order = list(MATRIX_STEPS)
    if repeat:
        order.insert(order.index(step), step)
    else:
        order.remove(step)
    problems = judge_fault_matrix(matrix_records(MATRIX_TABLE, gens, order))
    assert (f"{step}: reported twice" if repeat else f"{step}: missing") in problems, problems


@given(st.integers(1, 50), st.sampled_from(RESET_BEFORE_STEPS + RESET_AFTER_STEPS), st.booleans())
def test_f3_a_missing_or_repeated_reset_step_is_reported(old: int, step: str, repeat: bool) -> None:
    before_order = list(RESET_BEFORE_STEPS)
    after_order = list(RESET_AFTER_STEPS)
    order = before_order if step in before_order else after_order
    if repeat:
        order.insert(order.index(step), step)
    else:
        order.remove(step)
    before, after = reset_records(RESET_TABLE, old, old + 1, before_order, after_order)
    problems = judge_reset(before, after)
    assert (f"{step}: reported twice" if repeat else f"{step}: missing") in problems, problems


@given(
    st.integers(1, 50),
    st.integers(0, 20),
    st.sampled_from(["after_completion", "before_acceptance"]),
)
def test_f4_a_matrix_generation_that_did_not_rise_is_reported(g: int, drop: int, step: str) -> None:
    # The step's generation at or below the one before it; the other rises.
    if step == "after_completion":
        gens = (g + 20, g + 20 - drop, g + 40, 3)
    else:
        gens = (g, g + 20, g + 20 - drop, 3)
    problems = judge_fault_matrix(matrix_records(MATRIX_TABLE, gens))
    assert any(p.startswith(f"{step}: generation is") for p in problems), problems


@given(st.integers(1, 50), st.integers(0, 20))
def test_f4_a_reset_generation_that_did_not_rise_is_reported(old: int, drop: int) -> None:
    before, after = reset_records(RESET_TABLE, old + 20, old + 20 - drop)
    problems = judge_reset(before, after)
    assert any(p.startswith("adopt: generation is") for p in problems), problems

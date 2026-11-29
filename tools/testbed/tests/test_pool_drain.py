"""Laws of the pool drain judge (`chryso_testbed.pool.judge_drain`), each
killed by the planted defect beside it on a copy.

| Law | Planted defect |
|---|---|
| d1 a correct run is clean, in either mode | the work answer fixed to ok whatever the mode |
| d2 any changed fixed field is reported by step and field | `owner` left out of the table |
| d3 a missing or repeated step is reported | records kept in a dict, so a repeat overwrites |
| d4 a slot never seen draining is reported | the draining check dropped |

Records are built as `chryso_pool:drain/4` prints them. The fields to change
are drawn from an independent list written from the probe. The run's own
fields (slot, phases) are drawn over their range, phases always passing
draining in a correct run."""

from __future__ import annotations

from collections.abc import Mapping

from hypothesis import event, given
from hypothesis import strategies as st

from chryso_testbed import frames
from chryso_testbed.pool import DRAIN_STEPS, drain_steps, judge_drain

#: The fields `chryso_pool:drain/4` prints whose value a correct run fixes.
PRINTED = {
    "assign": ("result",),
    "ready": ("phase",),
    "release": ("result", "in_flight"),
    "drain": ("final", "owner"),
    "work": ("answer",),
    "replay": ("result",),
}

modes = st.sampled_from(["normal", "timeout"])
runs = st.tuples(
    st.integers(0, 15),
    st.sampled_from(
        [
            "ready>draining>stopping>unassigned",
            "ready>draining>unassigned",
            "draining>stopping>unassigned",
        ]
    ),
)


def records_of(
    table: Mapping[str, Mapping[str, str]],
    run: tuple[int, str],
    order: tuple[str, ...] = DRAIN_STEPS,
) -> list[frames.Frame]:
    """The probe's records for a table, the run's own fields included."""
    slot, phases = run
    out = []
    for n, step in enumerate(order):
        fields = dict(table[step])
        if step == "assign":
            fields["slot"] = str(slot)
        if step == "drain":
            fields["phases"] = phases
        out.append(frames.Frame("POOL.DRAIN", n, step, tuple(sorted(fields.items()))))
    return out


@given(modes, runs)
def test_d1_a_correct_run_is_clean(mode: str, run: tuple[int, str]) -> None:
    assert judge_drain(records_of(drain_steps(mode), run), mode) == []


@st.composite
def one_field_changed(draw: st.DrawFn) -> tuple[str, str, str, str]:
    mode = draw(modes)
    step = draw(st.sampled_from(sorted(PRINTED)))
    key = draw(st.sampled_from(PRINTED[step]))
    old = drain_steps(mode)[step].get(key, "")
    new = draw(
        st.sampled_from(
            ["ok", "unknown", "timeout", "draining", "stopping", "false", "error", "7171"]
        ).filter(lambda v: v != old)
    )
    return mode, step, key, new


@given(one_field_changed(), runs)
def test_d2_a_changed_field_is_reported(
    case: tuple[str, str, str, str], run: tuple[int, str]
) -> None:
    mode, step, key, new = case
    table = {s: dict(f) for s, f in drain_steps(mode).items()}
    table[step][key] = new
    event(f"{mode}:{step}.{key}")
    problems = judge_drain(records_of(table, run), mode)
    assert any(p.startswith(f"{step}: {key} is {new}") for p in problems), problems


@given(modes, runs, st.sampled_from(DRAIN_STEPS), st.booleans())
def test_d3_a_missing_or_repeated_step_is_reported(
    mode: str, run: tuple[int, str], step: str, repeat: bool
) -> None:
    order = list(DRAIN_STEPS)
    if repeat:
        order.insert(order.index(step), step)
    else:
        order.remove(step)
    problems = judge_drain(records_of(drain_steps(mode), run, tuple(order)), mode)
    assert (f"{step}: reported twice" if repeat else f"{step}: missing") in problems, problems


@given(modes, st.integers(0, 15), st.sampled_from(["ready>stopping>unassigned", "unassigned", ""]))
def test_d4_a_slot_never_draining_is_reported(mode: str, slot: int, phases: str) -> None:
    problems = judge_drain(records_of(drain_steps(mode), (slot, phases)), mode)
    assert any(p.startswith("drain: phases is") for p in problems), problems

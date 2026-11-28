"""Laws of the pool lifecycle judge (`chryso_testbed.pool.judge_lifecycle`),
each killed by the planted defect beside it on a copy.

| Law | Planted defect |
|---|---|
| l1 a correct run is clean | the worker's generation compared with the slot id |
| l2 any changed fixed field is reported by step and field | `worker_phase` left out of the table |
| l3 a missing or repeated step is reported | records kept in a dict, so a repeat overwrites |
| l4 a worker page at another generation is reported | the generation check dropped |

Records are built as `chryso_pool:lifecycle/4` prints them. The fields to
change are drawn from an independent list written from the probe, not from
the judge's table, so a field the table loses is still drawn. The run's own
fields (slot, phases, waits, the generation) are drawn over their range."""

from __future__ import annotations

from collections.abc import Mapping

from hypothesis import event, given
from hypothesis import strategies as st

from chryso_testbed import frames
from chryso_testbed.pool import LIFECYCLE_STEPS, judge_lifecycle, lifecycle_steps

#: The fields `chryso_pool:lifecycle/4` prints whose value a correct run
#: fixes, written from the probe.
PRINTED = {
    "assign": ("result",),
    "ready": ("phase", "worker_phase"),
    "echo": ("answer", "payload"),
    "release": ("result", "phase"),
    "replay": ("result",),
}

#: The run's own fields: slot, phases, polls, generation.
runs = st.tuples(
    st.integers(0, 15),
    st.sampled_from(["unassigned>starting>ready", "starting>ready", "ready"]),
    st.integers(0, 600),
    st.integers(1, 2**40),
)


def records_of(
    table: Mapping[str, Mapping[str, str]],
    run: tuple[int, str, int, int],
    order: tuple[str, ...] = LIFECYCLE_STEPS,
    worker_generation: int | None = None,
) -> list[frames.Frame]:
    """The probe's records for a table, the run's own fields included."""
    slot, phases, waited, generation = run
    out = []
    for n, step in enumerate(order):
        fields = dict(table[step])
        if step == "assign":
            fields["slot"] = str(slot)
        if step == "ready":
            fields["phases"] = phases
            fields["waited"] = str(waited)
            fields["generation"] = str(generation)
            fields["worker_generation"] = str(
                generation if worker_generation is None else worker_generation
            )
        out.append(frames.Frame("POOL.LIFE", n, step, tuple(sorted(fields.items()))))
    return out


@given(runs)
def test_l1_a_correct_run_is_clean(run: tuple[int, str, int, int]) -> None:
    assert judge_lifecycle(records_of(lifecycle_steps(), run)) == []


@st.composite
def one_field_changed(draw: st.DrawFn) -> tuple[str, str, str]:
    step = draw(st.sampled_from(sorted(PRINTED)))
    key = draw(st.sampled_from(PRINTED[step]))
    old = lifecycle_steps()[step].get(key, "")
    new = draw(
        st.sampled_from(
            ["booting", "scrubbing", "starting", "error", "differ", "busy", "none", "0"]
        ).filter(lambda v: v != old)
    )
    return step, key, new


@given(one_field_changed(), runs)
def test_l2_a_changed_field_is_reported(
    case: tuple[str, str, str], run: tuple[int, str, int, int]
) -> None:
    step, key, new = case
    table = {s: dict(f) for s, f in lifecycle_steps().items()}
    table[step][key] = new
    event(f"{step}.{key}")
    problems = judge_lifecycle(records_of(table, run))
    assert any(p.startswith(f"{step}: {key} is {new}") for p in problems), problems


@given(runs, st.sampled_from(LIFECYCLE_STEPS), st.booleans())
def test_l3_a_missing_or_repeated_step_is_reported(
    run: tuple[int, str, int, int], step: str, repeat: bool
) -> None:
    order = list(LIFECYCLE_STEPS)
    if repeat:
        order.insert(order.index(step), step)
    else:
        order.remove(step)
    problems = judge_lifecycle(records_of(lifecycle_steps(), run, tuple(order)))
    assert (f"{step}: reported twice" if repeat else f"{step}: missing") in problems, problems


@given(runs, st.integers(0, 2**40))
def test_l4_a_page_at_another_generation_is_reported(
    run: tuple[int, str, int, int], other: int
) -> None:
    if other == run[3]:
        other += 1
    problems = judge_lifecycle(records_of(lifecycle_steps(), run, worker_generation=other))
    assert any(p.startswith("ready: worker_generation is") for p in problems), problems

"""Laws of the pool notification judge (chryso_testbed.pool lists them with
their planted defects, each killed on a copy).

Records are built as `chryso_pool:notified/6` prints them, from the model's
own table for a run the scan tick rescued, then broken one field, one step or
one bound at a time. The publish count is drawn over its whole range (1 to
13, the most that never fills the journal), and the timing fields (polls,
hints sent, idle hints, a hinted count of at least one) are drawn too, since
the judge must ignore all but the hinted bound."""

from __future__ import annotations

from collections.abc import Mapping

from hypothesis import event, given
from hypothesis import strategies as st

from chryso_testbed import frames
from chryso_testbed.pool import NOTIFY_STEPS, judge_notified, notified_steps

counts = st.integers(1, 13)

#: The fields `chryso_pool:notified/6` prints whose value a rescued run fixes,
#: written from the probe, not from the judge's table, so a field the table
#: loses is still drawn.
PRINTED = {
    "commit": ("result",),
    "start": ("result",),
    "ready": ("ok",),
    "publish": ("accepted", "total"),
    "arrived": ("count", "total", "in_order", "answer"),
}


def records_of(
    table: Mapping[str, Mapping[str, str]],
    timing: tuple[int, int, int, int],
    order: tuple[str, ...] = NOTIFY_STEPS,
) -> list[frames.Frame]:
    """The probe's records for a table, timing fields included."""
    tries, hints, hinted, idle = timing
    out = []
    for n, step in enumerate(order):
        fields = dict(table[step])
        if step == "ready":
            fields["tries"] = str(tries)
        if step == "arrived":
            fields["waited"] = str(tries)
        if step == "hints":
            fields.setdefault("hints", str(hints))
            fields.setdefault("hinted", str(hinted))
            fields.setdefault("idle", str(idle))
        out.append(frames.Frame("POOL.NOTIFY", n, step, tuple(sorted(fields.items()))))
    return out


#: Polls, hints sent, hints that woke a worker (at least one), idle hints.
timings = st.tuples(
    st.integers(0, 200), st.integers(1, 10_000), st.integers(1, 100), st.integers(0, 10_000)
)


@given(counts, timings)
def test_n1_a_rescued_run_is_clean(n: int, timing: tuple[int, int, int, int]) -> None:
    event(f"hinted={'one' if timing[2] == 1 else 'more'}")
    assert judge_notified(records_of(notified_steps(n), timing), n) == []


@st.composite
def one_field_changed(draw: st.DrawFn) -> tuple[int, str, str, str]:
    """A run, a step with fixed fields, one of them and a different value."""
    n = draw(counts)
    table = notified_steps(n)
    step = draw(st.sampled_from(sorted(PRINTED)))
    key = draw(st.sampled_from(PRINTED[step]))
    old = table[step].get(key, "")
    new = draw(
        st.one_of(
            st.sampled_from(["ok", "error", "true", "false", "match", "differ", "0", "1"]),
            st.integers(0, 2**32).map(str),
        ).filter(lambda v: v != old)
    )
    return n, step, key, new


@given(one_field_changed(), timings)
def test_n2_any_changed_field_is_reported_by_step_and_field(
    case: tuple[int, str, str, str], timing: tuple[int, int, int, int]
) -> None:
    n, step, key, new = case
    table = {s: dict(f) for s, f in notified_steps(n).items()}
    table[step][key] = new
    event(f"{step}.{key}")
    problems = judge_notified(records_of(table, timing), n)
    assert any(p.startswith(f"{step}: {key} is") for p in problems), problems


@given(counts, timings, st.sampled_from(NOTIFY_STEPS), st.booleans())
def test_n3_a_missing_or_repeated_step_is_reported(
    n: int, timing: tuple[int, int, int, int], step: str, repeat: bool
) -> None:
    order = list(NOTIFY_STEPS)
    if repeat:
        order.insert(order.index(step), step)
    else:
        order.remove(step)
    problems = judge_notified(records_of(notified_steps(n), timing, tuple(order)), n)
    want = f"{step}: reported twice" if repeat else f"{step}: missing"
    assert want in problems, problems


@given(counts, timings)
def test_n4_no_answered_hint_is_reported_even_when_all_arrived(
    n: int, timing: tuple[int, int, int, int]
) -> None:
    """Completions with no hint answered mean the publish was not quiet, so
    the run proves nothing about the tick."""
    table = {s: dict(f) for s, f in notified_steps(n).items()}
    table["hints"]["hinted"] = "0"
    problems = judge_notified(records_of(table, timing), n)
    assert any(p.startswith("hints: hinted is 0") for p in problems), problems

"""Laws of the pool request judge (chryso_testbed.pool lists them with their
planted defects, each killed on a copy).

Records are built as `chryso_pool:requests/4` prints them, from the model's
own table for a correct run, then broken one field, one step or one bound at
a time. The worker's request_ack the refusal was judged against is drawn
over its whole range (0, the worker not yet run, to past any capacity), the
ack read after it drifts ahead by the drawn timing, the journal's capacity and work
reserve are drawn rather than pinned to the shipped 15 and 2, and timing
fields are drawn too, since the judge must ignore them."""

from __future__ import annotations

from collections.abc import Mapping

from hypothesis import assume, event, given
from hypothesis import strategies as st

from chryso_testbed import frames
from chryso_testbed.pool import REQUEST_STEPS, Credit, judge_requests, request_steps

#: The shipped journal first, then any capacity with any reserve below it.
credits = st.one_of(
    st.just(Credit()),
    st.integers(1, 64).flatmap(
        lambda cap: st.integers(0, cap - 1).map(lambda r: Credit(capacity=cap, reserve=r))
    ),
)


def records_of(
    table: Mapping[str, Mapping[str, str]], tries: int = 0, order: tuple[str, ...] = REQUEST_STEPS
) -> list[frames.Frame]:
    """The probe's records for a table, timing fields included."""
    out = []
    for n, step in enumerate(order):
        fields = dict(table[step])
        if step == "ready":
            fields["tries"] = str(tries)
        if step == "completion":
            fields["waited"] = str(tries)
        if step == "fill":
            # Read after the refusal: the worker may have moved past it. A
            # broken refused_ack (r2) is carried as it is.
            refused = fields["refused_ack"]
            fields["request_ack"] = str(int(refused) + tries) if refused.isdigit() else refused
        out.append(frames.Frame("POOL.REQUESTS", n, step, tuple(sorted(fields.items()))))
    return out


#: The fields `chryso_pool:requests/4` prints whose value a correct run
#: fixes, written from the probe, not from the judge's table, so a field the
#: table loses is still drawn.
PRINTED = {
    "commit": ("result", "value"),
    "start": ("result",),
    "ready": ("ok",),
    "hint": ("result", "value"),
    "publish": ("result", "value"),
    "completion": ("found", "request_id", "status", "echo"),
    "ack": ("result", "value"),
    "stale": ("result", "value"),
    "fill": ("ok_count", "refused_ack", "last", "head"),
}

acks = st.one_of(st.sampled_from([0, 1, 2, 13, 14, 15, 16]), st.integers(0, 2**32))


@given(credits, acks, st.integers(0, 200))
def test_r1_a_correct_run_is_clean(credit: Credit, ack: int, tries: int) -> None:
    event(f"ack={'small' if ack <= 16 else 'large'}")
    assert judge_requests(records_of(request_steps(credit, ack), tries), credit) == []


@st.composite
def one_field_changed(draw: st.DrawFn) -> tuple[Credit, int, str, str, str]:
    """A run, a step, a field of it and a different value."""
    credit = draw(credits)
    ack = draw(acks)
    table = request_steps(credit, ack)
    step = draw(st.sampled_from(sorted(PRINTED)))
    key = draw(st.sampled_from(PRINTED[step]))
    old = table[step].get(key, "")
    new = draw(
        st.one_of(
            st.sampled_from(["ok", "full", "stale", "idle", "false", "differ", "0", "1"]),
            st.integers(0, 2**64 - 1).map(str),
        ).filter(lambda v: v != old)
    )
    return credit, ack, step, key, new


@given(one_field_changed())
def test_r2_any_changed_field_is_reported_by_step_and_field(
    case: tuple[Credit, int, str, str, str],
) -> None:
    credit, ack, step, key, new = case
    table = {s: dict(f) for s, f in request_steps(credit, ack).items()}
    table[step][key] = new
    event(step)
    problems = judge_requests(records_of(table), credit)
    assert problems, (step, key, new)
    # The fill's numbers are tied together, so a change there may surface as
    # the credit law or the count instead of the field itself.
    named = [p for p in problems if p.startswith(f"{step}: {key}")]
    tied = step == "fill" and any(p.startswith(("credit:", "fill:")) for p in problems)
    assert named or tied, problems


@given(credits, acks, st.sampled_from(REQUEST_STEPS), st.booleans())
def test_r3_a_missing_or_repeated_step_is_reported(
    credit: Credit, ack: int, step: str, repeat: bool
) -> None:
    order = list(REQUEST_STEPS)
    if repeat:
        order.insert(order.index(step), step)
    else:
        order.remove(step)
    problems = judge_requests(records_of(request_steps(credit, ack), order=tuple(order)), credit)
    want = f"{step}: reported twice" if repeat else f"{step}: missing"
    assert want in problems, problems


@given(credits, acks, st.sampled_from([-2, -1, 1, 2]))
def test_r4_full_holds_the_credit_law_exactly(credit: Credit, ack: int, shift: int) -> None:
    """A head off the boundary, kept consistent with its count, is reported
    by the credit law alone: a refusal past the boundary means publishes the
    credit admitted were refused too late, one before it means a publish the
    credit admitted was refused."""
    table = {s: dict(f) for s, f in request_steps(credit, ack).items()}
    head = int(table["fill"]["head"]) + shift
    # The echo is sequence 1, so no run's head is below it; a record that
    # says otherwise is malformed, which r2 covers, not a credit question.
    assume(head >= 1)
    table["fill"]["head"] = str(head)
    table["fill"]["ok_count"] = str(head - 1)
    event(f"shift={shift}")
    problems = judge_requests(records_of(table), credit)
    assert any(p.startswith("credit:") for p in problems), problems

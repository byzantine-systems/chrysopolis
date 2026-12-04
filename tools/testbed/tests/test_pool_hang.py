"""Laws of the hang judge (`chryso_testbed.pool.judge_hang`), each killed by the
planted defect beside it on a copy.

| Law | Planted defect |
|---|---|
| h1 a correct run is clean, whatever its slot and generations | the generation rule reversed |
| h2 a changed fixed field is reported by step and field | the stall's answer not in the table |
| h3 a missing or repeated step is reported | records kept in a dict, so a repeat overwrites |
| h4 a generation that did not rise is reported | the generations compared with `<` |
| h5 an echo behind the stall answered as done is reported | `ok` among the allowed answers |

Records are built as `chryso_pool:hang/4` prints them, and the fields to change
are listed from the probe, not from the judge's table."""

from __future__ import annotations

from collections.abc import Sequence

from hypothesis import event, given
from hypothesis import strategies as st

from chryso_testbed import frames
from chryso_testbed.pool import HANG_STEPS, judge_hang

#: The fields a correct run fixes, read from the probe, with their values.
PRINTED = {
    ("assign", "result"): "assigned",
    ("stalled", "in_flight"): "true",
    ("answers", "stall"): "unknown",
    ("echo", "answer"): "ok",
    ("echo", "payload"): "match",
    ("replay", "result"): "match",
}
VALUES = ("ok", "unknown", "retry", "no_answer", "false", "differ", "error")

behinds = st.sampled_from(["unknown", "retry"])
generations = st.tuples(st.integers(1, 2**63), st.integers(1, 100)).map(
    lambda g: (g[0], g[0] + g[1])
)


def records(
    old: int,
    new: int,
    behind: str,
    changed: dict[tuple[str, str], str] | None = None,
    steps: Sequence[str] = HANG_STEPS,
) -> list[frames.Frame]:
    fields = {step: {"generation": str(g)} for step, g in (("assign", old), ("replaced", new))}
    fields["answers"] = {"behind": behind}
    for (step, key), value in (PRINTED | (changed or {})).items():
        fields.setdefault(step, {})[key] = value
    return [
        frames.Frame("POOL.HANG", n, step, tuple(sorted(fields[step].items())))
        for n, step in enumerate(steps)
    ]


@given(generations, behinds)
def test_h1_a_correct_run_is_clean(gens: tuple[int, int], behind: str) -> None:
    assert judge_hang(records(*gens, behind)) == []


@given(generations, behinds, st.sampled_from(sorted(PRINTED)), st.sampled_from(VALUES))
def test_h2_a_changed_field_is_reported(
    gens: tuple[int, int], behind: str, field: tuple[str, str], value: str
) -> None:
    changed = value != PRINTED[field]
    event(f"{field} changed={changed}")
    problems = judge_hang(records(*gens, behind, {field: value}))
    step, key = field
    assert any(p.startswith(f"{step}: {key} is {value}") for p in problems) == changed, problems


@given(generations, behinds, st.sampled_from(HANG_STEPS), st.booleans())
def test_h3_a_missing_or_repeated_step_is_reported(
    gens: tuple[int, int], behind: str, step: str, repeat: bool
) -> None:
    steps = [s for s in HANG_STEPS for _ in range(1 if s != step else 2 if repeat else 0)]
    problems = judge_hang(records(*gens, behind, steps=steps))
    assert (f"{step}: reported twice" if repeat else f"{step}: missing") in problems, problems


@given(st.integers(1, 2**63), st.integers(0, 100), behinds)
def test_h4_a_generation_that_did_not_rise_is_reported(old: int, back: int, behind: str) -> None:
    problems = judge_hang(records(old, max(0, old - back), behind))
    assert any(p.startswith("replaced: generation is") for p in problems), problems


@given(generations, st.sampled_from(["ok", "no_answer", "timeout", "failed"]))
def test_h5_an_echo_behind_the_stall_never_ran(gens: tuple[int, int], behind: str) -> None:
    problems = judge_hang(records(*gens, behind))
    assert any(p.startswith(f"answers: behind is {behind}") for p in problems), problems

"""Laws of chryso_testbed.stateful on a simulated system, which answers each
step with any outcome the model allows (the nominal one half the time), so
histories leave the path steering simulates. fuzz/test_system_stateful.py
runs the same machine on QEMU.
https://hypothesis.readthedocs.io/en/latest/stateful.html

Planted defects (each on a copy of the tree, each killing its law):

| Defect | Law |
|---|---|
| a remove that reports ok and removes nothing (`Forgetful`, here) | judged |
| `take` judges nothing (the outcome check dropped) | judged, by its control |
| `steer.nominal` answers OK for a rename, whatever is allowed | nominal |
| `RootModel.expect` also allows a give-up while budget remains, which the chart refuses | closed |
| `_Chart.evolved` sends its event to the chart it was called on | kept (see below) |
| `requestable` offers serial and timer past their budget | kept |
| the `disarm` rule left out of `FaultMachine` | test_the_rules_are_the_offers |
| `offers` keeps `disarm` with nothing armed | test_offers_name_only_what_can_matter |
| the `aimed` precondition dropped | test_every_family_is_reached |

The judged law is killed in test_a_remove_that_removes_nothing_is_caught,
the nominal, closed and kept laws in TestSimulated. The persistent
invariant has no defect of its own yet: the one planted for it changes the
shared fresh driver chart, so every later model changes and the kept
invariant fires first (FINDINGS W18). A ping cannot show the closed law:
`NetModel.after` accepts any outcome, so there is nothing for it to refuse.
"""

from __future__ import annotations

from collections import Counter
from typing import Final

import pytest
from hypothesis import Phase, event, given, settings
from hypothesis import strategies as st
from hypothesis.stateful import initialize, run_state_machine_as_test
from test_faults import disks, states

from chryso_testbed.blkdebug import Expected
from chryso_testbed.faults import (
    CLEAN_DISK,
    Arm,
    Get,
    Model,
    Put,
    Remove,
    Step,
)
from chryso_testbed.outcomes import Outcome, Seed, Status, render
from chryso_testbed.stateful import FaultMachine
from chryso_testbed.steer import MAX_STEPS, OFFERS, nominal, offers, requestable


class Answering(FaultMachine):
    """The model as its own system: any outcome it allows, drawn."""

    def perform(self, step: Step, pick: int) -> Outcome:
        allowed = self.model.expect(step)
        assumed = nominal(self.model, step)
        if allowed.anything or pick == 0:
            return assumed
        # The nominal outcome half the time (pick 0, where shrinking ends), so
        # a history gets deep (a fault that finds its target, a write that
        # lands), and any allowed one the rest, so it also leaves the path
        # steering would simulate.
        others = sorted(allowed.values, key=render)
        return others[(pick - 1) % len(others)]

    def seen(self, step: Step, outcome: Outcome, before: Model) -> None:
        event(f"step {step.kind}")
        if outcome != nominal(before, step):
            event(f"off the nominal path at {step.kind}")
        if len(self.history) == MAX_STEPS:
            event("a history as long as a steered program")


class Simulated(Answering):
    """From any budget, on a clean disk or under any disk plan."""

    @initialize(budget=st.integers(1, 3), disk=st.just(CLEAN_DISK) | disks)
    def start(self, budget: int, disk: Expected) -> None:
        self.begin(Model.start(budget, disk))


Simulated.TestCase.settings = settings(max_examples=150, stateful_step_count=24, deadline=None)
TestSimulated = Simulated.TestCase


class Forgetful(Answering):
    """A system whose remove reports ok and removes nothing: a read of that
    file gives back what was last put there. Honest otherwise."""

    def __init__(self) -> None:
        super().__init__()
        self.content: dict[int, int] = {}
        self.removed: dict[int, int] = {}

    @initialize()
    def clean(self) -> None:
        self.begin(Model.start(3, CLEAN_DISK))

    def begin(self, model: Model) -> None:
        """Only the three families the defect needs, so a run reaches it."""
        super().begin(model)
        self.offers = {name: self.offers[name] for name in ("put", "remove", "get")}

    def perform(self, step: Step, pick: int) -> Outcome:
        honest = super().perform(step, pick)
        match step:
            case Get(file=f) if f in self.removed:
                return Seed(self.removed[f])
            case Put(file=f, seed=s):
                self.removed.pop(f, None)
                self.content.pop(f, None)
                if honest is Status.OK:
                    self.content[f] = s
            case Remove(file=f) if honest is Status.OK and f in self.content:
                self.removed[f] = self.content.pop(f)  # the defect: still readable
            case _:
                pass
        return honest


def test_a_remove_that_removes_nothing_is_caught() -> None:
    """The judged law can fail: the read after the remove is reported, as a
    content the model does not allow."""
    # No shrinking: only the defect can fail this machine, so the first
    # failure is already the predicted one.
    run = settings(
        max_examples=100,
        deadline=None,
        derandomize=True,
        database=None,
        phases=[Phase.generate],
    )
    with pytest.raises(AssertionError, match=r"Get\(.*got seed:\d+, allowed \["):
        run_state_machine_as_test(Forgetful, settings=run)  # type: ignore[no-untyped-call]


KINDS: Final = frozenset(OFFERS) - {"request"} | {"fault", "restart"}


def test_every_family_is_reached() -> None:
    """Coverage: one derandomized run takes a step of every kind, and its
    aimed faults mostly find their target. A rule whose precondition never
    holds would otherwise pass unnoticed.

    1000 examples, not fewer: Hypothesis enables a random subset of rules in
    each test case (swarm testing), and `disarm` needs `put`, `arm` and
    itself enabled together. At 300 examples two seeds of ten never reached
    it; at 1000 each of six seeds reached it 20 to 63 times (W22)."""
    reached: Counter[str] = Counter()

    class Counting(Simulated):
        def seen(self, step: Step, outcome: Outcome, before: Model) -> None:
            reached[step.kind] += 1
            if isinstance(step, Arm):
                reached[f"arm {render(outcome)}"] += 1

    run = settings(
        max_examples=1000,
        stateful_step_count=24,
        deadline=None,
        derandomize=True,
        database=None,
        phases=[Phase.generate],
    )
    run_state_machine_as_test(Counting, settings=run)  # type: ignore[no-untyped-call]
    assert reached.keys() >= KINDS, sorted(reached.items())
    assert reached["arm present"] > reached["arm absent"], sorted(reached.items())


def test_the_rules_are_the_offers() -> None:
    """One rule per family steering can offer, and no other: a family added
    to `steer.offers` without a rule would never run here."""
    rules = {r.function.__name__ for r in Simulated().rules}
    assert rules == {name.replace("-", "_") for name in OFFERS}


@given(model=states())
def test_offers_name_only_what_can_matter(model: Model) -> None:
    """Every offered family is a known one, the workload is always offered,
    and the conditional families appear exactly when their condition holds
    (the preconditions of the machine's rules)."""
    found = set(offers(model))
    assert found <= set(OFFERS)
    assert {"put", "get", "overwrite", "remove", "rename", "arm", "corrupt", "look"} <= found
    assert ("disarm" in found) == (model.storage.armed is not None)
    assert ("request" in found) == bool(requestable(model))
    assert ("reset" in found) == ("crash-put" in found) == (not model.storage.damaged)
    assert ("rewant" in found) == bool(model.orch.wanted)
    event(f"offered {len(found)} of {len(OFFERS)}")

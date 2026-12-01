"""The fault model as a Hypothesis `RuleBasedStateMachine`
(https://hypothesis.readthedocs.io/en/latest/stateful.html).

`steer` draws a whole program up front, assuming each step's nominal
outcome. Here each next step is drawn from the model as it stands after the
last outcome actually seen, so a failed write or an early give-up changes
what is offered next.

One rule per family of `steer.offers`, enabled while the model offers it.
The two aimed faults also need a file on disk, since without one they can
only miss. The step is a rule argument drawn through `st.runner()`, and a
system that chooses among allowed outcomes (the simulated one) chooses by
`pick`, a plain integer argument, never a `st.data()` draw: so a falsifying
example prints a program that is valid Python and reproduces when pasted,
as the stateful guide asks of it. `pick` 0 is the nominal outcome, so
shrinking moves toward the nominal path. A subclass brings its system up in
one `@initialize` rule that calls `begin`, and answers `perform`.

Laws (tests/test_stateful.py has each one's planted defect). Per step:
the outcome is one the model allows (judged), steering's assumed outcome
is allowed (nominal), and `after` accepts every allowed outcome (closed).
As invariants: no earlier model of the run has changed (persistent),
serial and timer are never given up on (kept), no driver is past its
budget (bounded), and every offer is in `steer.OFFERS` (known).

On QEMU the same steps can give another outcome on a rerun, and Hypothesis
then reports the failing example as flaky, with the first failure attached.
"""

from __future__ import annotations

from collections.abc import Callable

from hypothesis import strategies as st
from hypothesis.stateful import RuleBasedStateMachine, invariant, precondition, rule

from chryso_testbed.faults import DRIVERS, KEPT, Model, Step
from chryso_testbed.outcomes import Outcome, render
from chryso_testbed.steer import OFFERS, held, nominal, offers

#: A system's choice among the outcomes the model allows: 0 for the nominal
#: one (half the draws, and where shrinking ends), else an index into the
#: others. A plain integer, so the printed program carries it.
PICK: st.SearchStrategy[int] = st.one_of(st.just(0), st.integers(1, 2**16))


def offered(name: str, *, aimed: bool = False) -> Callable[[FaultMachine, Step, int], None]:
    """The rule for one family of `steer.offers`: enabled while the model
    offers the family (and, if `aimed`, holds a file to aim at), its step
    drawn from the family's strategy for the machine's model at that moment."""

    def run(self: FaultMachine, step: Step, pick: int) -> None:
        self.take(step, pick)

    def enabled(self: FaultMachine) -> bool:
        return name in self.offers and (not aimed or bool(held(self.model)))

    def steps(machine: FaultMachine) -> st.SearchStrategy[Step]:
        return machine.offers[name]

    run.__name__ = run.__qualname__ = name.replace("-", "_")
    return precondition(enabled)(rule(step=st.runner().flatmap(steps), pick=PICK)(run))


class FaultMachine(RuleBasedStateMachine):
    """Steps drawn from the model after every real outcome, each judged."""

    def __init__(self) -> None:
        super().__init__()
        self.offers: dict[str, st.SearchStrategy[Step]] = {}
        #: Every model of the run with the key it had when it was current.
        self.trail: list[tuple[Model, tuple[object, ...]]] = []
        #: The steps executed so far with their outcomes, for the report.
        self.history: list[tuple[Step, Outcome]] = []
        #: A step failed, so the system's state is not the model's.
        self.broken = False

    @property
    def model(self) -> Model:
        if not self.trail:
            raise RuntimeError("no model yet: the @initialize rule must call begin()")
        return self.trail[-1][0]

    def begin(self, model: Model) -> None:
        """Take `model` as the system's state; its offers become the rules."""
        self.trail.append((model, model.key()))
        self.offers = offers(model)

    def perform(self, step: Step, pick: int) -> Outcome:
        """The outcome of `step` on the system under test."""
        raise NotImplementedError

    def seen(self, step: Step, outcome: Outcome, before: Model) -> None:
        """A hook for coverage: each judged step, with the model before it."""

    def take(self, step: Step, pick: int) -> None:
        before = self.model
        allowed = before.expect(step)
        try:
            assumed = nominal(before, step)
            if assumed not in allowed:
                raise AssertionError(f"{step!r}: steering assumes {render(assumed)}, not allowed")
            outcome = self.perform(step, pick)
            if outcome not in allowed:
                wanted = "anything" if allowed.anything else sorted(map(render, allowed.values))
                n = len(self.history)
                raise AssertionError(f"step {n} {step!r}: got {render(outcome)}, allowed {wanted}")
            after = before.after(step, outcome)
        except BaseException:
            self.broken = True
            raise
        self.history.append((step, outcome))
        self.seen(step, outcome, before)
        self.begin(after)

    put = offered("put")
    get = offered("get")
    overwrite = offered("overwrite")
    remove = offered("remove")
    rename = offered("rename")
    arm = offered("arm", aimed=True)
    corrupt = offered("corrupt", aimed=True)
    disarm = offered("disarm")
    request = offered("request")
    look = offered("look")
    want = offered("want")
    absorb = offered("absorb")
    rewant = offered("rewant")
    ping = offered("ping")
    unplug = offered("unplug")
    pause = offered("pause")
    reset = offered("reset")
    crash_put = offered("crash-put")

    @invariant()
    def earlier_models_are_unchanged(self) -> None:
        for n, (model, key) in enumerate(self.trail):
            if model.key() != key:
                raise AssertionError(f"the model before step {n} changed after it was replaced")

    @invariant()
    def the_console_and_the_clock_are_kept(self) -> None:
        if lost := [d for d in sorted(KEPT) if not self.model.root.up(d)]:
            raise AssertionError(f"Root gave up on {lost}, which no offered step may spend")

    @invariant()
    def no_driver_is_past_its_budget(self) -> None:
        for d in DRIVERS:
            record = self.model.root.chart(d).model
            if record.spent > record.budget:
                raise AssertionError(f"{d} spent {record.spent} of a budget of {record.budget}")

    @invariant()
    def offers_are_known_families(self) -> None:
        if not set(self.offers) <= set(OFFERS):
            raise AssertionError(f"offers outside steer.OFFERS: {sorted(self.offers)}")

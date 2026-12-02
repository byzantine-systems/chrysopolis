"""The fault model's state machine (chryso_testbed.stateful) on QEMU: one
boot of `restart-image` per example, each next step drawn from the model as
the guest's real outcomes have left it.
https://hypothesis.readthedocs.io/en/latest/stateful.html

`nix run .#testbed-fuzz -- -k stateful`. Knobs: STATEFUL_FUZZ_EXAMPLES
(default 3), STATEFUL_FUZZ_STEPS (default steer.MAX_STEPS) and
STATEFUL_FUZZ_SHRINK (default 0: a failure is reported as found, since
every shrink attempt is a boot and a rerun may meet another outcome), plus
SYSTEM_FUZZ_DISK and FUZZ_REACH_OUT as in test_system.py. A run ends with the same checks as a
steered example: the orchestrator's audits, a live shell and the crash
states of its write log.
"""

from __future__ import annotations

import asyncio
import itertools
import os
from contextlib import AsyncExitStack
from typing import ClassVar

from hypothesis import HealthCheck, Phase, event, note, settings
from hypothesis import strategies as st
from hypothesis.stateful import initialize, invariant, run_state_machine_as_test
from pydantic import BaseModel, ConfigDict, Field
from test_system import (
    IMAGE,
    KNOBS,
    PLANS,
    abstract,
    crash_checks,
    orchestrator_audits,
    reaction,
    record_reach,
)

from chryso_testbed import inject, probes
from chryso_testbed.blkdebug import PLAN, Expected, Plan
from chryso_testbed.crashcheck import Span
from chryso_testbed.faults import (
    Absorb,
    Arm,
    Corrupt,
    Look,
    Model,
    Rewant,
    Step,
    Want,
)
from chryso_testbed.machine import Machine, Profile
from chryso_testbed.outcomes import Outcome, render
from chryso_testbed.scenario import Settings, default_failures
from chryso_testbed.stateful import FaultMachine
from chryso_testbed.steer import MAX_STEPS


class StatefulKnobs(BaseModel):
    """The campaign's knobs, checked before any boot."""

    model_config = ConfigDict(frozen=True, extra="forbid", strict=True)

    examples: int = Field(ge=1)
    steps: int = Field(ge=1, le=64)
    shrink: bool


STATEFUL = StatefulKnobs(
    examples=int(os.environ.get("STATEFUL_FUZZ_EXAMPLES", "3")),
    steps=int(os.environ.get("STATEFUL_FUZZ_STEPS", str(MAX_STEPS))),
    shrink=os.environ.get("STATEFUL_FUZZ_SHRINK", "0") == "1",
)
EXAMPLES = itertools.count(1)


class System(FaultMachine):
    """The guest as the system. Rules are synchronous and the machine is
    asyncio, so each run owns one event loop (`asyncio.Runner`) that every
    rule drives; the console reader lives on it between steps."""

    testbed: ClassVar[Settings]

    def __init__(self) -> None:
        super().__init__()
        self.loop = asyncio.Runner()
        self.stack = AsyncExitStack()
        self.m: Machine | None = None
        self.run: inject.Interpreter | None = None
        self.workdir = self.testbed.out / f"stateful-{next(EXAMPLES)}"
        self.crash_seed = 0
        self.spans: list[Span] = []
        self.covered: set[tuple[object, str]] = set()
        self.rows: set[str] = set()

    async def _boot(self, profile: Profile) -> Machine:
        testbed = self.testbed
        m = await self.stack.enter_async_context(
            Machine("system", profile, self.workdir, testbed.tools, default_failures(testbed.abi))
        )
        async with asyncio.timeout(400):
            await m.console.wait(r"SOCKET_SMOKE\|DHCP:")
            banner = await m.console.wait("Eshell")
            await probes.load_test_modules(m, testbed.test_modules, banner)
            await probes.preload_orchestrator(m)
        return m

    @initialize(plan=PLANS, crash_seed=st.integers(0, 2**32 - 1))
    def boot(self, plan: Plan, crash_seed: int) -> None:
        testbed = self.testbed
        note(f"plan={PLAN.dump_python(plan)} console={self.workdir}")
        self.crash_seed = crash_seed
        disk = testbed.disks[KNOBS.disk] if KNOBS.disk is not None else testbed.disk
        profile = Profile(testbed.images[IMAGE], disk, blkdebug=plan, crashlog=True, reboot=True)
        self.m = m = self.loop.run(self._boot(profile))
        model = Model.start(testbed.abi.driver_budget, Expected.of(plan))
        self.run = inject.Interpreter(
            m,
            model,
            abi=testbed.abi,
            modules=testbed.test_modules,
            observe=self._observed,
            ready=probes.preload_orchestrator,
        )
        self.begin(model)

    def _observed(self, step: Step, seen: Outcome, before: Model) -> None:
        assert self.m is not None
        start = self.spans[-1].end if self.spans else 0
        self.spans.append(Span(step, seen, start, self.m.logged()))
        note(f"{step!r}: {render(seen)}")
        event(f"step {step.kind}")
        self.covered.add((abstract(before), step.kind))
        if (row := reaction(step, seen, before)) is not None:
            event(row)
            self.rows.add(row)
        if isinstance(step, Arm | Corrupt):
            event(f"aim {step.kind} -> {render(seen)}")

    def perform(self, step: Step, pick: int) -> Outcome:
        """The guest answers for itself, so `pick` is not used."""
        assert self.run is not None
        return self.loop.run(self.run.step(step))

    @invariant()
    def the_guest_is_running(self) -> None:
        assert self.m is not None
        if not self.loop.run(probes.running(self.m)):
            raise AssertionError("the guest stopped between steps")

    async def _closing_checks(self, m: Machine) -> bytes:
        decisions = list(self.history)
        if any(isinstance(step, Want | Rewant | Look | Absorb) for step, _ in decisions):
            async with asyncio.timeout(120):
                await orchestrator_audits(m, self.testbed, decisions)
        async with asyncio.timeout(60):
            await probes.call(m, "chryso_test:alive(fuzz).", r"FUZZ_ALIVE\|42")
        # The log lives in the machine's scratch, which closing it removes.
        return await asyncio.to_thread(m.write_log.read_bytes)

    def teardown(self) -> None:
        raw: bytes | None = None
        if self.m is not None:
            record_reach("machine", self.covered, self.rows)
        try:
            if self.m is not None and not self.broken:
                event(f"states visited: {len({abstract(model) for model, _ in self.trail})}")
                for driver in self.model.root.gone:
                    event(f"gave up {driver}")
                raw = self.loop.run(self._closing_checks(self.m))
        finally:
            self.loop.run(self.stack.aclose())
            self.loop.close()
        if raw is not None:
            broken, seen = crash_checks(
                raw, self.spans, self.testbed.disk, self.workdir, self.crash_seed
            )
            for name in seen:
                event(name)
            assert not broken, broken


def test_the_system_does_what_its_model_allows_step_by_step(testbed: Settings) -> None:
    """From any plan, whatever steps the model offers after each real
    outcome, every outcome is one the model allows, the guest keeps
    running, and the run's crash states keep their promises."""
    System.testbed = testbed
    phases = [Phase.reuse, Phase.generate, *([Phase.shrink] if STATEFUL.shrink else [])]
    run = settings(
        max_examples=STATEFUL.examples,
        stateful_step_count=STATEFUL.steps,
        deadline=None,
        print_blob=True,
        phases=phases,
        suppress_health_check=[HealthCheck.too_slow],
    )
    run_state_machine_as_test(System, settings=run)  # type: ignore[no-untyped-call]

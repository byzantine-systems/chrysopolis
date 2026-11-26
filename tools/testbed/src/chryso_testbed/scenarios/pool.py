"""The worker pool's first boot: readiness of every slot, and the negative
control that proves the smoke can fail.

pool-image's fixture (src/pd/test_support/pool_fixture.c) assigns slot 0
(small) and slot 12 (large) at generation 1, gives slot 1 an identity naming
slot 2, and starts all three through Root before ERTS. The smoke then holds
every one of the pool's slots to its expected record through the
`chryso_pool` probe, never through worker console lines, which 16 PDs can
splice. The judge (chryso_testbed.pool) also re-derives each slot's
conditions from its raw fields, so every boot cross-checks the BEAM's
`chryso_slot_observe` too.

pool-readiness-negative boots pool-image-nc, whose worker skips the slot
check, and must fail for exactly that reason: slot 1 initialized.
"""

from __future__ import annotations

import asyncio
import re
import time
from collections.abc import Sequence

from chryso_testbed import frames, probes
from chryso_testbed.abi import Pool
from chryso_testbed.console import ScenarioFailure
from chryso_testbed.machine import Machine
from chryso_testbed.pool import Shape, expected, fixture_steps, fixture_wants, judge
from chryso_testbed.scenario import Context, default_failures, registry
from chryso_testbed.scenarios.orch import booted

GROUP = "restart"
#: Every line the fixture can stop on: done, a step that went wrong, or a
#: precondition it refused. Waiting on done alone would turn a bad step
#: into a timeout that names nothing.
FIXTURE_END = (
    r"POOL_FIXTURE\|(?:done|[a-z-]+\|result=\d+\|unexpected"
    r"|no-pool|invalid-map|status-unreadable|later|not-stopped\|slot=\d+)"
)
STEPS = ("start-small", "start-large", "start-wrong", "retry", "live", "stale")
#: The slot the fixture gives a wrong identity, and the reason its worker names.
WRONG = {1: "identity_slot"}
#: A floor on how fast QEMU's TCG zeroes memory per second of guest CPU. The
#: measured start-to-ready time is recorded on every run, so a run that
#: comes near the deadline shows how far this floor is from the truth.
SCRUB_FLOOR_BYTES_PER_CPU_SECOND = 4 << 20
#: Polls of the probe while waiting for readiness.
POLL_SECONDS = 2.0


def readiness_deadline(pool: Pool) -> float:
    """Seconds the slowest class may take to scrub its heap: its heap at the
    scrub floor, stretched by the share of the CPU its budget gives it."""
    return max(
        c.heap_size / SCRUB_FLOOR_BYTES_PER_CPU_SECOND * c.period_us / c.budget_us
        for c in pool.classes
    )


def settle_seconds(pool: Pool) -> float:
    """How long slot 1 must stay failed: a Root hold or restart of a slot,
    and a gate re-run behind it, show within a few of the slowest class's
    periods. Five seconds is far more, and short enough to pay every run."""
    return max(5.0, 4 * max(c.period_us for c in pool.classes) / 1e6)


def slot_records(result: frames.Pass) -> Sequence[frames.Frame]:
    """The run's records, its verdict frame left out."""
    return [f for f in result.frames if f.kind != "verdict"]


def slot_events(pool: Pool) -> str:
    """Any Root line about a slot child other than the fixture's starts: a
    fault, hold, restart, give-up or stop of a worker is a failure here."""
    children = "|".join(str(c) for c in pool.children())
    return rf"ROOT\|(?!ctl-start\|)[a-z-]+\|child=(?:{children})(?:\||\r|$)"


async def run_pool_readiness(ctx: Context, m: Machine) -> None:
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    shape = Shape(slots=pool.slots, child_base=pool.child_base)

    async with ctx.step("fixture"), asyncio.timeout(400):
        end = await m.console.wait(FIXTURE_END)
        if "|done" not in end.text:
            raise m.console.fail(f"the fixture stopped: {end.text}")
        console = m.console.text().decode(errors="replace")
        steps = fixture_steps(console)
        bad = [s for s in STEPS if steps.get(s) is not True]
        if bad:
            raise m.console.fail(f"fixture steps not ok: {bad}")
        wants = fixture_wants(console)
        if [w.slot for w in wants] != [0, 1, 12]:
            raise m.console.fail(f"fixture wanted slots {[w.slot for w in wants]}, not [0, 1, 12]")
        started = time.monotonic()
        starts = m.console.findall(r"ROOT\|ctl-start\|child=(\d+)")
        children = sorted(int(g) for h in starts if (g := h.groups[0]) is not None)
        if children != sorted(pool.child_base + w.slot for w in wants):
            raise m.console.fail(f"Root started children {children}")

    await booted(ctx, m)
    small = pool.classes[0].count
    large = pool.slots - small
    call = (
        f"chryso_pool:slots(ready, {{{small}, {large}}}, {pool.child_base}, "
        f"[{','.join(f'{{{w.slot},{w.generation},{w.crc}}}' for w in wants)}])."
    )
    table = expected(shape, wants, WRONG)

    deadline = readiness_deadline(pool)
    problems: list[str] = []
    async with ctx.step("ready"):
        try:
            async with asyncio.timeout(deadline):
                while True:
                    result = await probes.run(m, call, "POOL.READY")
                    problems = judge(slot_records(result), table, wants)
                    if not problems:
                        break
                    await asyncio.sleep(POLL_SECONDS)
        except TimeoutError:
            raise m.console.fail(
                f"the pool was not ready within {deadline:.0f}s: {problems}"
            ) from None
        ready_after = time.monotonic() - started
        ctx.record("ready", seconds=round(ready_after, 3), deadline=round(deadline, 1))

    async with ctx.step("settled"):
        await probes.settle(m, settle_seconds(pool))
        result = await probes.run(m, call, "POOL.READY")
        problems = judge(slot_records(result), table, wants)
        if problems:
            raise m.console.fail(f"the pool moved after it was ready: {problems}")
        if len(m.console.findall(r"ROOT\|ctl-start\|child=")) != len(wants):
            raise m.console.fail("Root started a slot after the fixture")
        if not await probes.running(m):
            raise m.console.fail("QEMU reports the guest is not running")


@registry.scenario("pool-readiness-smoke", group=GROUP, timeout=1200)
async def pool_readiness(ctx: Context) -> None:
    """Every slot of the pool reads as the fixture left it, and stays so."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*default_failures(ctx.abi), slot_events(pool)]
    async with ctx.boot("pool-image", failures=failures) as m:
        await run_pool_readiness(ctx, m)


@registry.scenario("pool-readiness-negative", group="isolated", timeout=1200)
async def pool_readiness_negative(ctx: Context) -> None:
    """With the worker's slot check gone, the smoke fails, and for that reason."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    required = r"slot 1: (?:phase is ready, expected failed|initialized is true, expected false)"
    got = "passed"
    failures = [*default_failures(ctx.abi), slot_events(pool)]
    async with ctx.boot("pool-image-nc", failures=failures) as m:
        try:
            await run_pool_readiness(ctx, m)
        except ScenarioFailure as failure:
            got = str(failure).split("\n", 1)[0]
    if re.search(required, got) is None:
        raise ScenarioFailure(f"pool-image-nc did not fail as predicted: {got}")
    ctx.record("pool-readiness-negative", predicted=required, got=got)

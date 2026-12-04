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

pool-request-smoke drives the request side of /dev/chrysopool on slot 3,
which the fixture leaves dormant (`chryso_pool:requests/4`): commit an
identity, START it through Root, publish an echo and read its completion
from the snapshot's window, ack it, fill the request journal to `full`, and
publish at the next generation (`stale`). chryso_testbed.pool.judge_requests
holds the run to its credit model. pool-request-negative boots
pool-request-image-nc, whose beam_server publishes whatever generation a
command names, and must fail because the stale publish answered ok.

pool-busy-smoke boots pool-image and publishes one spin longer than a wake's
bounded batches: the worker returns with it still queued, so only the
tick's busy hints (HINT notifies a worker showing queued jobs) finish it.
pool-busy-negative runs the same with the tick off and must fail because
the spin never completed.

pool-fault-matrix-smoke boots pool-crash-image, whose worker traps on
workload 0xC0 when run and 0xC1 when offered, and faults one slot three
times (`chryso_pool:fault_matrix/4`): after an echo's completion is
published (the echo answers ok, the crash unknown), at offer with an echo
behind it (both `retry`), and a third time, when Root's window quarantines
the slot. A START is refused, a reclaim returns the slot, the workload is
refused as poisoned until pardoned. pool-fault-matrix-negative boots the
same image with disk-nc-settle-skip, whose lifecycle commits a newer
generation without waiting for the dispatcher's settle, and must fail
because the published echo is answered unknown.

pool-reset-smoke halts the BEAM with a workload ready, an echo completed and
unread and a spin running, and holds the restarted BEAM to adopting the
slot from its identity, stopping the old incarnation and serving at a newer
generation. pool-reset-negative uses disk-nc-reset-no-adopt, whose fleet
adopts nothing, and must fail because the slot has no owner.

pool-hang-smoke runs a worker's `stall` workload, which shows no life, and
holds the pool to stopping that slot and bringing it back at a newer
generation. pool-hang-negative uses disk-nc-hang-ignored, whose lifecycle drops
the report, and must fail because the generation never rises.

pool-notification-smoke boots pool-quiet-image, whose publish loses its
notification, and drives slot 3 through a bare `chryso_pool_port` with its
scan tick on (`chryso_pool:notified/6`): every echo published must come back,
woken only by the tick's hints. pool-notification-negative runs the same with
the tick off, and must fail because no completion arrived.

pool-early-smoke is the other arrival order: on the same image the requests
are published before the slot's START, so they wait for a worker that does not
exist yet, and all must come back. pool-early-negative turns the tick off and
must fail because none arrived, since the worker never reads its journal unasked.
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
from chryso_testbed.pool import (
    Credit,
    Shape,
    expected,
    fixture_steps,
    fixture_wants,
    judge,
    judge_drain,
    judge_fault_matrix,
    judge_hang,
    judge_lifecycle,
    judge_notified,
    judge_requests,
    judge_reset,
)
from chryso_testbed.scenario import BEAM_FAULTS_EXPECTED, Context, default_failures, registry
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


def slot_events(pool: Pool, allowed: Sequence[str] = ("ctl-start",)) -> str:
    """Any Root line about a slot child other than the allowed words (the
    fixture's starts by default): a fault, hold, restart, give-up or, unless
    allowed, a stop of a worker is a failure here."""
    children = "|".join(str(c) for c in pool.children())
    words = "|".join(re.escape(w) for w in allowed)
    return rf"ROOT\|(?!(?:{words})\|)[a-z-]+\|child=(?:{children})(?:\||\r|$)"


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


#: The slot the request script runs on: one the fixture leaves dormant.
REQUEST_SLOT = 3
#: The request journal's work reserve (journal_work_reserve in journal.h).
WORK_RESERVE = 2


async def run_pool_requests(ctx: Context, m: Machine) -> None:
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    async with ctx.step("fixture"), asyncio.timeout(400):
        end = await m.console.wait(FIXTURE_END)
        if "|done" not in end.text:
            raise m.console.fail(f"the fixture stopped: {end.text}")
    await booted(ctx, m)
    small = pool.classes[0].count
    large = pool.slots - small
    call = (
        f"chryso_pool:requests(requests, {REQUEST_SLOT}, {{{small}, {large}}}, {pool.child_base})."
    )
    credit = Credit(capacity=pool.journal_entries, reserve=WORK_RESERVE)
    async with ctx.step("requests"), asyncio.timeout(readiness_deadline(pool) + 120):
        result = await probes.run(m, call, "POOL.REQUESTS")
        records = slot_records(result)
        problems = judge_requests(records, credit)
        if problems:
            raise m.console.fail(f"the request path did not hold: {problems}")
        fill = next(dict(r.fields) for r in records if r.kind == "fill")
        ctx.record("requests", request_ack=fill.get("request_ack"), head=fill.get("head"))


@registry.scenario("pool-request-smoke", group=GROUP, timeout=1200)
async def pool_request(ctx: Context) -> None:
    """A dormant slot is committed, started, served and fenced through
    /dev/chrysopool, and its request journal fills at the credit's bound."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*default_failures(ctx.abi), slot_events(pool)]
    async with ctx.boot("pool-image", failures=failures) as m:
        await run_pool_requests(ctx, m)


@registry.scenario("pool-request-negative", group="isolated", timeout=1200)
async def pool_request_negative(ctx: Context) -> None:
    """With the generation check gone, the smoke fails, and for that reason."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    required = r"stale: result is ok, expected stale"
    got = "passed"
    failures = [*default_failures(ctx.abi), slot_events(pool)]
    async with ctx.boot("pool-request-image-nc", failures=failures) as m:
        try:
            await run_pool_requests(ctx, m)
        except ScenarioFailure as failure:
            got = str(failure).split("\n", 1)[0]
    if re.search(required, got) is None:
        raise ScenarioFailure(f"pool-request-image-nc did not fail as predicted: {got}")
    ctx.record("pool-request-negative", predicted=required, got=got)


#: Echoes published in the notification script: as many as fit without the
#: journal filling (15 entries, 2 kept for control).
NOTIFY_COUNT = 13
#: The port's scan period for the smoke, in milliseconds.
NOTIFY_SCAN_MS = 100


async def run_pool_notified(
    ctx: Context,
    m: Machine,
    scan_ms: int,
    work: str = f"{{echo, {NOTIFY_COUNT}}}",
    count: int = NOTIFY_COUNT,
) -> None:
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    async with ctx.step("fixture"), asyncio.timeout(400):
        end = await m.console.wait(FIXTURE_END)
        if "|done" not in end.text:
            raise m.console.fail(f"the fixture stopped: {end.text}")
    await booted(ctx, m)
    small = pool.classes[0].count
    large = pool.slots - small
    call = (
        f"chryso_pool:notified(notify, {REQUEST_SLOT}, {{{small}, {large}}}, "
        f"{pool.child_base}, {scan_ms}, {work})."
    )
    async with ctx.step("notified"), asyncio.timeout(readiness_deadline(pool) + 120):
        result = await probes.run(m, call, "POOL.NOTIFY")
        records = slot_records(result)
        problems = judge_notified(records, count)
        if problems:
            raise m.console.fail(f"the tick did not deliver: {problems}")
        hints = next(dict(r.fields) for r in records if r.kind == "hints")
        ctx.record("notified", **hints)


@registry.scenario("pool-notification-smoke", group=GROUP, timeout=1200)
async def pool_notification(ctx: Context) -> None:
    """Requests whose notifications were lost reach the worker through the
    port's scan tick alone."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*default_failures(ctx.abi), slot_events(pool)]
    async with ctx.boot("pool-quiet-image", failures=failures) as m:
        await run_pool_notified(ctx, m, NOTIFY_SCAN_MS)


@registry.scenario("pool-notification-negative", group="isolated", timeout=1200)
async def pool_notification_negative(ctx: Context) -> None:
    """With the scan tick off, the lost notifications are never recovered."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    required = rf"arrived: count is 0, expected {NOTIFY_COUNT}"
    got = "passed"
    failures = [*default_failures(ctx.abi), slot_events(pool)]
    async with ctx.boot("pool-quiet-image", failures=failures) as m:
        try:
            await run_pool_notified(ctx, m, 0)
        except ScenarioFailure as failure:
            got = str(failure).split("\n", 1)[0]
    if re.search(required, got) is None:
        raise ScenarioFailure(f"pool-quiet-image without a tick did not fail as predicted: {got}")
    ctx.record("pool-notification-negative", predicted=required, got=got)


#: The notification script's echoes, published before the slot's START.
EARLY_WORK = f"{{early, {{echo, {NOTIFY_COUNT}}}}}"


@registry.scenario("pool-early-smoke", group=GROUP, timeout=1200)
async def pool_early(ctx: Context) -> None:
    """Requests published before their worker starts are all answered, in
    order, with no notification but the tick's."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*default_failures(ctx.abi), slot_events(pool)]
    async with ctx.boot("pool-quiet-image", failures=failures) as m:
        await run_pool_notified(ctx, m, NOTIFY_SCAN_MS, EARLY_WORK)


@registry.scenario("pool-early-negative", group="isolated", timeout=1200)
async def pool_early_negative(ctx: Context) -> None:
    """With the scan tick off, a worker never sees work published before it."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    required = rf"arrived: count is 0, expected {NOTIFY_COUNT}"
    got = "passed"
    failures = [*default_failures(ctx.abi), slot_events(pool)]
    async with ctx.boot("pool-quiet-image", failures=failures) as m:
        try:
            await run_pool_notified(ctx, m, 0, EARLY_WORK)
        except ScenarioFailure as failure:
            got = str(failure).split("\n", 1)[0]
    if re.search(required, got) is None:
        raise ScenarioFailure(f"early work without a tick did not fail as predicted: {got}")
    ctx.record("pool-early-negative", predicted=required, got=got)


#: A spin longer than one wake's batches (8 batches of 16 chunks).
BUSY_CHUNKS = 512
BUSY_WORK = f"{{spin, {BUSY_CHUNKS}}}"


@registry.scenario("pool-busy-smoke", group=GROUP, timeout=1200)
async def pool_busy(ctx: Context) -> None:
    """A job longer than one wake finishes through the tick's busy hints."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*default_failures(ctx.abi), slot_events(pool)]
    async with ctx.boot("pool-image", failures=failures) as m:
        await run_pool_notified(ctx, m, NOTIFY_SCAN_MS, BUSY_WORK, 1)


@registry.scenario("pool-busy-negative", group="isolated", timeout=1200)
async def pool_busy_negative(ctx: Context) -> None:
    """With the scan tick off, a job longer than one wake never finishes."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    required = r"arrived: count is 0, expected 1"
    got = "passed"
    failures = [*default_failures(ctx.abi), slot_events(pool)]
    async with ctx.boot("pool-image", failures=failures) as m:
        try:
            await run_pool_notified(ctx, m, 0, BUSY_WORK, 1)
        except ScenarioFailure as failure:
            got = str(failure).split("\n", 1)[0]
    if re.search(required, got) is None:
        raise ScenarioFailure(f"pool-image without a tick did not fail as predicted: {got}")
    ctx.record("pool-busy-negative", predicted=required, got=got)


#: The lifecycle probe's workload reference (any 64-bit value the worker sees).
LIFECYCLE_REF = 4242


async def run_pool_lifecycle(ctx: Context, m: Machine) -> None:
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    async with ctx.step("fixture"), asyncio.timeout(400):
        end = await m.console.wait(FIXTURE_END)
        if "|done" not in end.text:
            raise m.console.fail(f"the fixture stopped: {end.text}")
    await booted(ctx, m)
    small = pool.classes[0].count
    large = pool.slots - small
    starts_before = len(m.console.findall(r"ROOT\|ctl-start\|child="))
    call = f"chryso_pool:lifecycle(life, {{{small}, {large}}}, {pool.child_base}, {LIFECYCLE_REF})."
    async with ctx.step("lifecycle"), asyncio.timeout(readiness_deadline(pool) + 240):
        result = await probes.run(m, call, "POOL.LIFE")
        records = slot_records(result)
        problems = judge_lifecycle(records)
        if problems:
            raise m.console.fail(f"the lifecycle broke a rule: {problems}")
    assign = next(dict(r.fields) for r in records if r.kind == "assign")
    child = pool.child_base + int(assign["slot"])
    starts = m.console.findall(rf"ROOT\|ctl-start\|child={child}(?:\||\r|$)")
    if len(m.console.findall(r"ROOT\|ctl-start\|child=")) <= starts_before or not starts:
        raise m.console.fail(f"no ctl-start from the lifecycle for child {child}")
    ready = next(dict(r.fields) for r in records if r.kind == "ready")
    ctx.record("lifecycle", slot=assign["slot"], **ready)


@registry.scenario("pool-lifecycle-smoke", group=GROUP, timeout=1500)
async def pool_lifecycle(ctx: Context) -> None:
    """The slot lifecycle commits and starts a slot itself, calls it ready only
    once its worker is, and an echo goes end to end through the dispatcher."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*default_failures(ctx.abi), slot_events(pool, ("ctl-start", "ctl-stop"))]
    async with ctx.boot("pool-image", failures=failures) as m:
        await run_pool_lifecycle(ctx, m)


@registry.scenario("pool-lifecycle-negative", group="isolated", timeout=1500)
async def pool_lifecycle_negative(ctx: Context) -> None:
    """A lifecycle that calls a slot ready when Root accepts its START (the
    disk-nc-early-ready disk) must fail: the next snapshot contradicts the
    early ready, so the slot faults into backoff and quarantine."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    # An early ready lasts only until the next snapshot, which still shows
    # Root's row below the new generation: the slot reads as faulted, backs
    # off, and after repeated early readies is quarantined. That fault loop
    # is what the guest shows (FINDINGS: the first prediction, a ready slot
    # seen with a booting worker, never occurs, since the polls miss it).
    required = r"ready: phase is (?:backoff|quarantined), expected ready"
    got = "passed"
    failures = [*default_failures(ctx.abi), slot_events(pool, ("ctl-start", "ctl-stop"))]
    async with ctx.boot(
        "pool-image", disk=ctx.settings.disks["nc-early-ready"], failures=failures
    ) as m:
        try:
            await run_pool_lifecycle(ctx, m)
        except ScenarioFailure as failure:
            got = str(failure).split("\n", 1)[0]
    if re.search(required, got) is None:
        raise ScenarioFailure(f"the early-ready lifecycle did not fail as predicted: {got}")
    ctx.record("pool-lifecycle-negative", predicted=required, got=got)


async def run_pool_drain(ctx: Context, m: Machine, mode: str) -> None:
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    async with ctx.step("fixture"), asyncio.timeout(400):
        end = await m.console.wait(FIXTURE_END)
        if "|done" not in end.text:
            raise m.console.fail(f"the fixture stopped: {end.text}")
    await booted(ctx, m)
    small = pool.classes[0].count
    large = pool.slots - small
    call = f"chryso_pool:drain(drain, {{{small}, {large}}}, {pool.child_base}, {mode})."
    async with ctx.step("drain"), asyncio.timeout(readiness_deadline(pool) + 420):
        result = await probes.run(m, call, "POOL.DRAIN")
        records = slot_records(result)
        problems = judge_drain(records, mode)
        if problems:
            raise m.console.fail(f"the drain broke a rule: {problems}")
    assign = next(dict(r.fields) for r in records if r.kind == "assign")
    child = pool.child_base + int(assign["slot"])
    if not m.console.findall(rf"ROOT\|ctl-stop\|child={child}(?:\||\r|$)"):
        raise m.console.fail(f"no ctl-stop for child {child}: Root never stopped the drained slot")
    drain = next(dict(r.fields) for r in records if r.kind == "drain")
    ctx.record(f"drain-{mode}", slot=assign["slot"], **drain)


@registry.scenario("pool-drain-smoke", group=GROUP, timeout=1500)
async def pool_drain(ctx: Context) -> None:
    """A released slot drains: the spin in flight answers ok, then Root stops
    the slot and it returns to unassigned with no owner."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*default_failures(ctx.abi), slot_events(pool, ("ctl-start", "ctl-stop"))]
    async with ctx.boot("pool-image", failures=failures) as m:
        await run_pool_drain(ctx, m, "normal")


@registry.scenario("pool-drain-timeout-smoke", group=GROUP, timeout=1500)
async def pool_drain_timeout(ctx: Context) -> None:
    """A drain past its deadline fences the slot: the spin answers unknown,
    never ok, and the slot is stopped and returns to unassigned."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*default_failures(ctx.abi), slot_events(pool, ("ctl-start", "ctl-stop"))]
    async with ctx.boot("pool-image", failures=failures) as m:
        await run_pool_drain(ctx, m, "timeout")


@registry.scenario("pool-drain-negative", group="isolated", timeout=1500)
async def pool_drain_negative(ctx: Context) -> None:
    """A gate that opens on the fence alone (disk-nc-drain-fence-only) stops
    the slot while its spin still runs, so the spin is never answered."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    required = r"work: answer is no_answer, expected ok"
    got = "passed"
    failures = [*default_failures(ctx.abi), slot_events(pool, ("ctl-start", "ctl-stop"))]
    disk = ctx.settings.disks["nc-drain-fence-only"]
    async with ctx.boot("pool-image", disk=disk, failures=failures) as m:
        try:
            await run_pool_drain(ctx, m, "normal")
        except ScenarioFailure as failure:
            got = str(failure).split("\n", 1)[0]
    if re.search(required, got) is None:
        raise ScenarioFailure(f"the fence-only gate did not fail as predicted: {got}")
    ctx.record("pool-drain-negative", predicted=required, got=got)


#: The workload the fault matrix and the reset smoke place.
MATRIX_REF = 4242
RESET_REF = 5151
#: Root's words a faulted, quarantined and reclaimed slot may log.
MATRIX_WORDS = ("ctl-start", "ctl-stop", "ctl-reclaim", "fault", "hold", "quarantine")


async def run_pool_matrix(ctx: Context, m: Machine) -> None:
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    async with ctx.step("fixture"), asyncio.timeout(400):
        end = await m.console.wait(FIXTURE_END)
        if "|done" not in end.text:
            raise m.console.fail(f"the fixture stopped: {end.text}")
    await booted(ctx, m)
    small = pool.classes[0].count
    large = pool.slots - small
    call = (
        f"chryso_pool:fault_matrix(matrix, {{{small}, {large}}}, {pool.child_base}, {MATRIX_REF})."
    )
    async with ctx.step("matrix"), asyncio.timeout(readiness_deadline(pool) * 5 + 600):
        result = await probes.run(m, call, "POOL.MATRIX")
        records = slot_records(result)
        problems = judge_fault_matrix(records)
        if problems:
            raise m.console.fail(f"the fault matrix broke a rule: {problems}")
    assign = next(dict(r.fields) for r in records if r.kind == "assign")
    child = pool.child_base + int(assign["slot"])
    for word in ("quarantine", "ctl-reclaim"):
        if not m.console.findall(rf"ROOT\|{word}\|child={child}(?:\||\r|$)"):
            raise m.console.fail(f"no ROOT|{word} for child {child}")
    faults = len(m.console.findall(rf"ROOT\|fault\|child={child}(?:\||\r|$)"))
    ctx.record("fault-matrix", slot=assign["slot"], faults=faults)


@registry.scenario("pool-fault-matrix-smoke", group=GROUP, timeout=2400)
async def pool_fault_matrix(ctx: Context) -> None:
    """Faults before acceptance, after acceptance and after completion
    publication each answer as specified with no replay; the third fault
    quarantines the slot until a fenced reclaim; a poisoned workload is
    refused until pardoned."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*default_failures(ctx.abi), slot_events(pool, MATRIX_WORDS)]
    async with ctx.boot("pool-crash-image", failures=failures) as m:
        await run_pool_matrix(ctx, m)


@registry.scenario("pool-fault-matrix-negative", group="isolated", timeout=2400)
async def pool_fault_matrix_negative(ctx: Context) -> None:
    """A lifecycle that commits a newer generation without waiting for the
    dispatcher's settle (disk-nc-settle-skip) answers the published echo
    unknown: the dispatcher learns of the fault only from the move."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    required = r"after_completion: echo is unknown, expected ok"
    got = "passed"
    failures = [*default_failures(ctx.abi), slot_events(pool, MATRIX_WORDS)]
    disk = ctx.settings.disks["nc-settle-skip"]
    async with ctx.boot("pool-crash-image", disk=disk, failures=failures) as m:
        try:
            await run_pool_matrix(ctx, m)
        except ScenarioFailure as failure:
            got = str(failure).split("\n", 1)[0]
    if re.search(required, got) is None:
        raise ScenarioFailure(f"the settle-skipping lifecycle did not fail as predicted: {got}")
    ctx.record("pool-fault-matrix-negative", predicted=required, got=got)


async def run_pool_reset(ctx: Context, m: Machine) -> None:
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    async with ctx.step("fixture"), asyncio.timeout(400):
        end = await m.console.wait(FIXTURE_END)
        if "|done" not in end.text:
            raise m.console.fail(f"the fixture stopped: {end.text}")
    await booted(ctx, m)
    small = pool.classes[0].count
    large = pool.slots - small
    shape = f"{{{small}, {large}}}, {pool.child_base}"
    async with ctx.step("before"), asyncio.timeout(readiness_deadline(pool) + 300):
        first = await probes.run(
            m, f"chryso_pool:before_reset(prior, {shape}, {RESET_REF}).", "POOL.PRIOR"
        )
        before = slot_records(first)
    assign = next((dict(r.fields) for r in before if r.kind == "assign"), {})
    slot, old = assign.get("slot", "0"), assign.get("generation", "0")
    child = pool.child_base + int(slot)
    async with ctx.step("halt"), asyncio.timeout(600):
        mark = m.console.mark()
        await m.console.send("chryso_beam:halt_vm(0).")
        await m.console.wait(rf"ROOT\|restart\|child={ctx.abi.beam}\|", since=mark)
        banner = await m.console.wait("Eshell", since=mark)
        await probes.load_test_modules(m, ctx.settings.test_modules, banner)
    async with ctx.step("after"), asyncio.timeout(readiness_deadline(pool) + 300):
        second = await probes.run(
            m,
            f"chryso_pool:after_reset(later, {shape}, {{{RESET_REF}, {slot}, {old}}}).",
            "POOL.LATER",
        )
        after = slot_records(second)
        problems = judge_reset(before, after)
        if problems:
            raise m.console.fail(f"the reset broke a rule: {problems}")
    # The old incarnation is stopped before the new one starts (law R1).
    stop = m.console.search(rf"ROOT\|ctl-stop\|child={child}(?:\||\r|$)", since=mark)
    start = m.console.search(rf"ROOT\|ctl-start\|child={child}(?:\||\r|$)", since=mark)
    if stop is None or start is None or stop.start > start.start:
        raise m.console.fail(f"child {child}: the old incarnation was not stopped before the start")
    adopt = next(dict(r.fields) for r in after if r.kind == "adopt")
    ctx.record("reset", slot=slot, **adopt)


@registry.scenario("pool-reset-smoke", group=GROUP, timeout=2400)
async def pool_reset(ctx: Context) -> None:
    """After a BEAM reset with workers still live, the slot is adopted from
    its identity, its old incarnation stopped before anything is committed,
    and a fresh echo is answered at the newer generation, never from the
    old incarnation."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*BEAM_FAULTS_EXPECTED, slot_events(pool, ("ctl-start", "ctl-stop"))]
    async with ctx.boot("pool-image", failures=failures) as m:
        await run_pool_reset(ctx, m)


@registry.scenario("pool-reset-negative", group="isolated", timeout=2400)
async def pool_reset_negative(ctx: Context) -> None:
    """A fleet that adopts nothing after a reset (disk-nc-reset-no-adopt)
    stops the old incarnation and leaves the slot unowned."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    required = r"adopt: owner is none, expected match"
    got = "passed"
    failures = [*BEAM_FAULTS_EXPECTED, slot_events(pool, ("ctl-start", "ctl-stop"))]
    disk = ctx.settings.disks["nc-reset-no-adopt"]
    async with ctx.boot("pool-image", disk=disk, failures=failures) as m:
        try:
            await run_pool_reset(ctx, m)
        except ScenarioFailure as failure:
            got = str(failure).split("\n", 1)[0]
    if re.search(required, got) is None:
        raise ScenarioFailure(f"the non-adopting fleet did not fail as predicted: {got}")
    ctx.record("pool-reset-negative", predicted=required, got=got)


HANG_REF = 6161


async def run_pool_hang(ctx: Context, m: Machine) -> None:
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    async with ctx.step("fixture"), asyncio.timeout(400):
        end = await m.console.wait(FIXTURE_END)
        if "|done" not in end.text:
            raise m.console.fail(f"the fixture stopped: {end.text}")
    await booted(ctx, m)
    small = pool.classes[0].count
    call = (
        f"chryso_pool:hang(hang, {{{small}, {pool.slots - small}}}, {pool.child_base}, {HANG_REF})."
    )
    async with ctx.step("hang"), asyncio.timeout(readiness_deadline(pool) * 2 + 600):
        result = await probes.run(m, call, "POOL.HANG")
        records = slot_records(result)
        problems = judge_hang(records)
        if problems:
            raise m.console.fail(f"the hang broke a rule: {problems}")
    slots = {r.kind: dict(r.fields) for r in records}
    ctx.record("hang", slot=slots["assign"]["slot"], generation=slots["replaced"]["generation"])


@registry.scenario("pool-hang-smoke", group=GROUP, timeout=1800)
async def pool_hang(ctx: Context) -> None:
    """A worker that shows no life is stopped and its slot comes back at a
    newer generation, with nothing it held answered as done."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    failures = [*default_failures(ctx.abi), slot_events(pool, ("ctl-start", "ctl-stop"))]
    async with ctx.boot("pool-image", failures=failures) as m:
        await run_pool_hang(ctx, m)


@registry.scenario("pool-hang-negative", group="isolated", timeout=1800)
async def pool_hang_negative(ctx: Context) -> None:
    """A lifecycle that drops the hang report (disk-nc-hang-ignored) leaves the
    hung worker in place."""
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    required = r"replaced: generation is (\d+), expected above \1\D"
    got = "passed"
    failures = [*default_failures(ctx.abi), slot_events(pool, ("ctl-start", "ctl-stop"))]
    disk = ctx.settings.disks["nc-hang-ignored"]
    async with ctx.boot("pool-image", disk=disk, failures=failures) as m:
        try:
            await run_pool_hang(ctx, m)
        except ScenarioFailure as failure:
            got = str(failure).split("\n", 1)[0]
    if re.search(required, got) is None:
        raise ScenarioFailure(f"the hang-ignoring lifecycle did not fail as predicted: {got}")
    ctx.record("pool-hang-negative", predicted=required, got=got)

"""The pool's measurements (B6.11): one exclusive scenario, `pool-measure`,
that boots twice and writes `trace.jsonl` (every record, schema
`chryso.trace/1`) and `summary.json` (chryso_testbed.measure.summarize,
with the image store paths, the accelerator and the iteration) under its
run directory.

clock-measure-image runs the clock fixture before ERTS
(src/pd/test_support/clock_fixture.c): the counter bracket's own cost and
the timer PPC's, in integer nanoseconds, each converted to a summary record
through the schema. Its shell then times `erlang:monotonic_time/0`
(`chryso_measure:clock_cost/3`) and the BEAM's tick lateness at rest
(`tick_jitter/4`, idle).

pool-image then measures the pool through `chryso_measure`: start to ready
and drain per class (`lifecycle/4`), service time per workload
(`service/4`), the queue's response to three offered rates around the
admission rate (`rate_step/5`), and tick lateness while a slot spins
(`tick_jitter/4`, spin). Its console must show no `CLOCK_FIXTURE` line: an
image that does not patch the fixture's magic runs none of it (the negative
control for the fixture; `clock-fixture-absent` keeps it out of shipped
ELFs).

The scenario fails only on a broken law (chryso_testbed.measure.judge), a
record off the schema, a missing record, or a deadline; never on a figure.
TCG timing is the emulator's, not hardware's (the arena baseline says the
same), so latency is recorded, not bounded. The one law about lateness is
relative to the tick's own period (the wake law). Five runs, `MEASURE_ITERATION`
1 to 5, give baselines/pool/measure.json.
"""

from __future__ import annotations

import asyncio
import json
import os
from collections import Counter
from typing import Final

from chryso_testbed import measure, probes
from chryso_testbed.console import ScenarioFailure
from chryso_testbed.machine import CPU, MACHINE, Machine
from chryso_testbed.scenario import Context, default_failures, registry
from chryso_testbed.scenarios.orch import booted
from chryso_testbed.scenarios.pool import FIXTURE_END, readiness_deadline, slot_events

GROUP: Final = "isolated"
#: An aarch64 guest on an x86_64 host: argv sets no -accel, so QEMU's TCG.
ACCELERATOR: Final = "tcg"
FIXTURE_DONE: Final = r"CLOCK_FIXTURE\|(?:done|unavailable)[^\r\n]*"
#: Offered rates, submits per second: below, at and above the dispatcher's
#: default admission rate (64 per 1000 ms, chryso_pool_sup).
RATES: Final = (32, 64, 128)
STEP_MS: Final = 2000
PERIODS_MS: Final = (1, 10, 100)
TICKS: Final = 100
LIFECYCLE_ROUNDS: Final = 3
SERVICE_N: Final = 30
#: The records each run must hold, by (kind, metric): at least this many.
REQUIRED: Final[dict[tuple[str, str], int]] = {
    ("summary", "clock_bracket"): 1,
    ("summary", "timer_ppc"): 1,
    ("summary", "clock_call"): 1,
    ("summary", "tick_lateness"): 2 * len(PERIODS_MS),
    ("sample", "start_to_ready"): LIFECYCLE_ROUNDS,
    ("sample", "drain"): LIFECYCLE_ROUNDS,
    ("summary", "service"): 5,
    ("window", "rate_window"): len(RATES),
    ("summary", "answer_latency"): len(RATES),
}


def iteration() -> int:
    return int(os.environ.get("MEASURE_ITERATION", "1"))


async def probe(m: Machine, call: str, run: str, seconds: float) -> list[measure.Record]:
    """One probe's framed run, every record parsed through the schema."""
    async with asyncio.timeout(seconds):
        result = await probes.run(m, call, run)
    try:
        return measure.from_frames(result)
    except measure.TraceError as error:
        raise m.console.fail(f"{run}: a record off chryso.trace/1: {error}") from None


async def clock_boot(ctx: Context) -> list[measure.Record]:
    records: list[measure.Record] = []
    async with ctx.boot("clock-measure-image") as m:
        async with ctx.step("fixture"), asyncio.timeout(600):
            done = await m.console.wait(FIXTURE_DONE)
        if "unavailable" in done.text:
            raise m.console.fail(f"the counter has no frequency: {done.text}")
        lines = m.console.findall(r"CLOCK_FIXTURE\|(floor|ppc)\|([^\r\n]*)")
        try:
            records += [measure.fixture_record(h.groups[0] or "", h.groups[1] or "") for h in lines]
        except measure.TraceError as error:
            raise m.console.fail(f"a fixture line off the schema: {error}") from None
        await booted(ctx, m)
        async with ctx.step("clock"):
            records += await probe(
                m, "chryso_measure:clock_cost(clock, 20, 10000).", "MEASURE.CLOCK", 600
            )
        async with ctx.step("jitter-idle"):
            call = f"chryso_measure:tick_jitter(jitter_idle, {list(PERIODS_MS)}, {TICKS}, idle)."
            records += await probe(
                m, call, "MEASURE.JITTER_IDLE", 120 + TICKS * max(PERIODS_MS) / 1000 * 3
            )
    return records


async def pool_boot(ctx: Context) -> list[measure.Record]:
    pool = ctx.abi.pool
    if pool is None:
        raise ScenarioFailure("the ABI names no pool")
    small = pool.classes[0].count
    layout = f"{{{small}, {pool.slots - small}}}"
    ready = readiness_deadline(pool)
    failures = [*default_failures(ctx.abi), slot_events(pool, ("ctl-start", "ctl-stop"))]
    records: list[measure.Record] = []
    async with ctx.boot("pool-image", failures=failures) as m:
        async with ctx.step("fixture"), asyncio.timeout(400):
            end = await m.console.wait(FIXTURE_END)
            if "|done" not in end.text:
                raise m.console.fail(f"the pool fixture stopped: {end.text}")
        await booted(ctx, m)
        # The negative control: no clock fixture without its magic.
        if m.console.findall(r"CLOCK_FIXTURE\|"):
            raise m.console.fail("pool-image ran the clock fixture without its patch")
        base = pool.child_base
        async with ctx.step("lifecycle"):
            call = f"chryso_measure:lifecycle(life, {layout}, {base}, {LIFECYCLE_ROUNDS})."
            records += await probe(m, call, "MEASURE.LIFE", ready * 2 * LIFECYCLE_ROUNDS + 600)
        async with ctx.step("service"):
            call = f"chryso_measure:service(svc, {layout}, {base}, {SERVICE_N})."
            records += await probe(m, call, "MEASURE.SVC", ready + 900)
        async with ctx.step("rate"):
            call = f"chryso_measure:rate_step(rate, {layout}, {base}, {list(RATES)}, {STEP_MS})."
            records += await probe(m, call, "MEASURE.RATE", ready + 120 + len(RATES) * 10)
        async with ctx.step("jitter-spin"):
            call = (
                f"chryso_measure:tick_jitter(jitter_spin, {list(PERIODS_MS)}, {TICKS}, "
                f"{{spin, {layout}, {base}}})."
            )
            records += await probe(m, call, "MEASURE.JITTER_SPIN", ready + 120 + TICKS * 0.3 * 3)
    return records


def missing(records: list[measure.Record]) -> list[str]:
    have: Counter[tuple[str, str]] = Counter((r.kind, r.metric) for r in records)
    return [
        f"{kind} {metric}: {have[(kind, metric)]} of at least {n}"
        for (kind, metric), n in REQUIRED.items()
        if have[(kind, metric)] < n
    ]


@registry.scenario("pool-measure", group=GROUP, timeout=7200, exclusive=True)
async def pool_measure(ctx: Context) -> None:
    """Every B6.11 measurement on QEMU, judged only by its laws: each record
    on chryso.trace/1, windows conserving offered work, counters that never
    fall, the sampler's figures inside the probe's own brackets."""
    records = await clock_boot(ctx) + await pool_boot(ctx)
    problems = missing(records) + measure.judge(records)
    ctx.workdir.mkdir(parents=True, exist_ok=True)
    with (ctx.workdir / "trace.jsonl").open("w") as out:
        for r in records:
            kind, fields = measure.render(r)
            out.write(json.dumps({"kind": kind, **dict(fields), "iteration": iteration()}) + "\n")
    summary = {
        **measure.summarize(records),
        "iteration": iteration(),
        "accelerator": ACCELERATOR,
        "machine": MACHINE,
        "cpu": CPU,
        "images": {i: str(ctx.settings.images[i]) for i in ("clock-measure-image", "pool-image")},
    }
    (ctx.workdir / "summary.json").write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n")
    ctx.record(
        "pool-measure",
        iteration=iteration(),
        records=len(records),
        invalid=Counter(str(r["reason"]) for r in records if not r.valid),
    )
    if problems:
        raise ScenarioFailure(f"pool-measure broke a law: {problems}")

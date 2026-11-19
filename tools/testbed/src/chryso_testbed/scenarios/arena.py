"""Arena scenarios: the BEAM arena under churn, after a warm restart, and at
exhaustion. All isolated and exclusive: they measure, so they run alone on a
quiet host, and none is in a gated group.

- `arena-zero-probe` asks whether calloc hands a warm incarnation dirty
  memory, with a three-valued verdict. It fails only when its own control
  fails: the cold boot must read zero.
- `arena-churn-measure` runs every workload in every arm and writes one JSONL
  line per chunk. It fails on an instrument bug (a broken conservation law A1,
  or consumption falling in one incarnation, M1) and on a deadline that is
  not exhaustion. An exhausted arena is a measurement, recorded with the
  workload it happened in.
- `arena-exhaust-smoke` checks the out-of-memory properties: the BEAM faults
  within a bound with no crash dump, leaves the breadcrumb, Root logs
  `cause=oom`, and the next incarnation boots.
- `arena-exhaust-negative` boots the image with crash dumps turned back on,
  and passes only when ERTS starts writing one: the hazard the smoke rules out.

The workloads are deterministic, so a run has no seed. Repeats are told apart
by `ARENA_ITERATION`, recorded on every JSONL line with the arm and the image's
store path.
"""

from __future__ import annotations

import asyncio
import os
from dataclasses import asdict, dataclass, field
from typing import Final

from chryso_testbed import arena, frames, probes
from chryso_testbed.console import Mark
from chryso_testbed.machine import Machine
from chryso_testbed.scenario import BEAM_FAULTS_EXPECTED, Context, registry

GROUP: Final = "isolated"

ARMS: Final = (("default", "test-image"), ("mcs0", "arena-mcs0-image"), ("sbc", "arena-sbc-image"))
# The control first, binary single-block carriers last: the workload most
# likely to exhaust the arena runs when everything else is measured.
WORKLOADS: Final = ("null", "heap", "ets", "binary_mbc", "literal", "binary_sbc")
CYCLES: Final = 40
EVERY: Final = 5
CHUNK_DEADLINE: Final = 300

ZERO: Final = r"ARENA_FIXTURE\|zero\|incarnation=(\d+)\|nonzero=(\d+)\|addr=(0x[0-9a-f]+)"
DUMP_STARTED: Final = r"Crash dump is being written to"
SLOGAN: Final = r"Cannot allocate \d+ bytes of memory"
CRUMB: Final = r"BEAM\|arena\|refused=(\d+)\|last_errno=(\d+)\|last_len=(\d+)\|mapped_pages=(\d+)"


def iteration() -> int:
    return int(os.environ.get("ARENA_ITERATION", "1"))


def oom(ctx: Context) -> str:
    return rf"ROOT\|exit\|child={ctx.abi.beam}\|cause=oom\|code=\d+"


async def booted(ctx: Context, m: Machine, *, after: int = 1) -> None:
    async with asyncio.timeout(400):
        banners = await m.console.wait_count("Eshell", after)
        await probes.load_test_modules(m, ctx.settings.test_modules, banners[after - 1])


async def halt_and_reboot(ctx: Context, m: Machine) -> None:
    """Halt the BEAM, wait for Root's restart and the next prompt, reload."""
    mark = m.console.mark()
    await m.console.send("chryso_beam:halt_vm(0).")
    await m.console.wait(rf"ROOT\|restart\|child={ctx.abi.beam}\|", since=mark)
    banner = await m.console.wait("Eshell", since=mark)
    await probes.load_test_modules(m, ctx.settings.test_modules, banner)


@registry.scenario("arena-zero-probe", group=GROUP, timeout=1200, exclusive=True)
async def arena_zero_probe(ctx: Context) -> None:
    async with ctx.boot("arena-zero-image", failures=BEAM_FAULTS_EXPECTED) as m:
        async with asyncio.timeout(300):
            cold = await m.console.wait(ZERO)
        incarnation, nonzero, cold_addr = cold.groups
        if incarnation != "1" or nonzero != "0":
            raise m.console.fail(f"zero probe control failed: cold boot read {cold.text!r}")
        await booted(ctx, m)
        mark = m.console.mark()
        async with asyncio.timeout(400):
            await halt_and_reboot(ctx, m)
            warm = await m.console.wait(ZERO, since=mark)
        _, warm_nonzero, warm_addr = warm.groups
        dirty = int(warm_nonzero or "0")
        match (dirty > 0, warm_addr == cold_addr):
            case (True, _):
                verdict = "confirmed"
            case (False, True):
                verdict = "refuted"
            case (False, False):
                verdict = "inconclusive"
        ctx.record(
            "zero",
            verdict=verdict,
            warm_nonzero=dirty,
            cold_addr=cold_addr,
            warm_addr=warm_addr,
            iteration=iteration(),
            image=str(ctx.settings.images["arena-zero-image"]),
        )


async def chunk_or_oom(ctx: Context, m: Machine, run: str, mark: Mark) -> frames.Pass | None:
    """The chunk's framed run, or None when Root logs an out-of-memory exit
    first. A deadline with neither is a failure, never exhaustion."""
    got_run = asyncio.ensure_future(m.console.await_run(run, since=mark))
    got_oom = asyncio.ensure_future(m.console.wait(oom(ctx), since=mark))
    try:
        async with asyncio.timeout(CHUNK_DEADLINE):
            done, _ = await asyncio.wait({got_run, got_oom}, return_when=asyncio.FIRST_COMPLETED)
    finally:
        for task in (got_run, got_oom):
            task.cancel()
    return got_run.result() if got_run in done else None


@dataclass(frozen=True, slots=True)
class ArmResult:
    arm: str
    image: str
    exhausted_in: str | None
    net_bytes_per_cycle: dict[str, float] = field(default_factory=dict)
    cycles_to_exhaust: dict[str, float | None] = field(default_factory=dict)
    fixed_relocated: dict[str, int] = field(default_factory=dict)
    reloc_pages: dict[str, int] = field(default_factory=dict)


async def measure_arm(ctx: Context, arm: str, image: str) -> ArmResult:
    """Every workload in one arm. An out-of-memory exit ends the arm and is
    recorded with the workload it happened in."""
    out = ctx.workdir / "arena.jsonl"
    store = str(ctx.settings.images[image])
    by_workload: dict[str, list[arena.Sample]] = {}
    exhausted_in: str | None = None
    async with ctx.boot(image, failures=BEAM_FAULTS_EXPECTED) as m:
        await booted(ctx, m)
        await probes.run_probe(
            m,
            "chryso_arena:device(arena).",
            "ARENA_DEV.ARENA",
            ["short_read", "record", "second_read", "open_write"],
        )
        for workload in WORKLOADS:
            tag = f"{arm}_{workload}"
            mark = m.console.mark()
            await m.console.send(f"chryso_arena:churn({tag}, {workload}, {CYCLES}, {EVERY}).")
            samples: list[arena.Sample] = []
            for chunk in range(1, CYCLES // EVERY + 1):
                result = await chunk_or_oom(ctx, m, f"ARENA_CHURN.{tag.upper()}.{chunk}", mark)
                if result is None:
                    exhausted_in = workload
                    break
                (record,) = probes.records(result, "sample")
                samples.append(arena.sample(arm, dict(record.fields)))
            arena.append_jsonl(out, samples, image=store, iteration=iteration())
            if not all(s.conserved for s in samples):
                raise m.console.fail(f"{arm}/{workload}: conservation (A1) broken: {samples}")
            if not arena.monotone(samples):
                raise m.console.fail(f"{arm}/{workload}: consumption fell (M1): {samples}")
            by_workload[workload] = samples
            if exhausted_in is not None:
                break
    control = by_workload.get("null", [])
    measured = {w: s for w, s in by_workload.items() if w != "null" and s}
    nets = {w: arena.net_slope(s, control) for w, s in measured.items()}
    return ArmResult(
        arm=arm,
        image=store,
        exhausted_in=exhausted_in,
        net_bytes_per_cycle=nets,
        cycles_to_exhaust={w: arena.cycles_to_exhaust(s, nets[w]) for w, s in measured.items()},
        fixed_relocated={w: s[-1].fixed_reloc for w, s in measured.items()},
        reloc_pages={w: s[-1].reloc_pages for w, s in measured.items()},
    )


@registry.scenario("arena-churn-measure", group=GROUP, timeout=7200, exclusive=True)
async def arena_churn_measure(ctx: Context) -> None:
    results = [await measure_arm(ctx, arm, image) for arm, image in ARMS]
    ctx.record(
        "churn",
        arms=[asdict(r) for r in results],
        cycles=CYCLES,
        every=EVERY,
        workloads=list(WORKLOADS),
        iteration=iteration(),
    )


@registry.scenario("arena-exhaust-smoke", group=GROUP, timeout=1200, exclusive=True)
async def arena_exhaust_smoke(ctx: Context) -> None:
    async with ctx.boot("test-image", failures=BEAM_FAULTS_EXPECTED) as m:
        await booted(ctx, m)
        mark = m.console.mark()
        await m.console.send("chryso_arena:exhaust(oom).")
        # oom-never-hangs: the fault comes within the bound, or the deadline
        # fails the run, never read as exhaustion.
        async with asyncio.timeout(300):
            await m.console.wait(SLOGAN, since=mark)
            crumb = await m.console.wait(CRUMB, since=mark)
            await m.console.wait(r"BEAM\|exit\|code=1\|requesting-restart", since=mark)
            await m.console.wait(oom(ctx), since=mark)
            await m.console.wait(rf"ROOT\|restart\|child={ctx.abi.beam}\|", since=mark)
        if m.console.search(DUMP_STARTED, since=mark) is not None:
            raise m.console.fail("ERTS wrote a crash dump despite ERL_CRASH_DUMP_SECONDS=0")
        # oom-costs-one-restart: the next incarnation boots and takes probes.
        async with asyncio.timeout(400):
            banner = await m.console.wait("Eshell", since=mark)
            await probes.load_test_modules(m, ctx.settings.test_modules, banner)
        refused, errno, length, pages = crumb.groups
        if int(errno or "0") != 12:
            raise m.console.fail(f"breadcrumb shows no ENOMEM refusal: {crumb.text!r}")
        ctx.record(
            "exhaust",
            refused=int(refused or "0"),
            last_errno=int(errno or "0"),
            last_len=int(length or "0"),
            mapped_pages=int(pages or "0"),
            iteration=iteration(),
        )


@registry.scenario("arena-exhaust-negative", group=GROUP, timeout=1200, exclusive=True)
async def arena_exhaust_negative(ctx: Context) -> None:
    async with ctx.boot("arena-dump-image", failures=BEAM_FAULTS_EXPECTED) as m:
        async with asyncio.timeout(300):
            await m.console.wait(r"ARENA_FIXTURE\|dump\|seconds=-1")
        await booted(ctx, m)
        mark = m.console.mark()
        await m.console.send("chryso_arena:exhaust(dump).")
        # The predicted failure of the smoke's no-dump claim: ERTS starts an
        # unbounded dump through the FAT path.
        async with asyncio.timeout(300):
            await m.console.wait(SLOGAN, since=mark)
            await m.console.wait(DUMP_STARTED, since=mark)
        ctx.record("negative", dump_started=True, iteration=iteration())

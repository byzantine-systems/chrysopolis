"""Laws of chryso_testbed.measure, the `chryso.trace/1` schema and its run
laws (the module docstring states them). Records are built constructively
through one strategy per kind, validity first: a valid record gets
`reason=none` and its figure, an invalid one a reason from the closed set
and no figure, so every generated record is in the schema's domain and the
rejection laws each break exactly one thing in it. Each property records
what it reached with `event`.

Planted defects (each on a copy of measure.py, each killing its law):

| Defect | Law |
|---|---|
| `_text` renders an int with a leading `+` | test_round_trip |
| a missing field defaulted to 0 (parse pads `raw`) | test_missing_field_is_rejected |
| the extras taken from any key (not checked against EXTRAS) | test_extra_field_is_rejected |
| `_consistent` skips the rank order | test_unordered_ranks_are_rejected |
| the window's rejections summed without `rej_expired` | test_conservation_is_judged |
| `_step` compares only adjacent `t`, not the counters | test_falling_counter_is_judged |
| an invalid summary reported with its ranks as zeros | test_summary_keeps_invalid_apart |
| the fixture's disturbed count dropped from `invalid` | test_fixture_lines |
| the wake law applied only from a 100 ms period up | test_wake_law |
"""

from __future__ import annotations

import itertools
import re

import pytest
from hypothesis import event, given
from hypothesis import strategies as st

from chryso_testbed.measure import (
    EXTRAS,
    FIXTURE_LINE,
    RANKS,
    REASONS,
    SCHEMA,
    SOURCES,
    UNITS,
    WAKE_PERIOD_MS,
    WINDOW_MS,
    Record,
    TraceError,
    Value,
    fixture_record,
    judge,
    parse,
    render,
    summarize,
)

names = st.from_regex(r"[a-z][a-z0-9_]{0,31}", fullmatch=True)
counts = st.integers(0, 10**19)
small = st.integers(0, 10**6)


@st.composite
def common(draw: st.DrawFn, valid: bool) -> list[tuple[str, Value]]:
    return [
        ("schema", SCHEMA),
        ("metric", draw(names)),
        ("workload", draw(names)),
        ("offered", draw(small)),
        ("source", draw(st.sampled_from(sorted(SOURCES)))),
        ("gen", draw(small)),
        ("valid", valid),
        ("reason", "none" if valid else draw(st.sampled_from(sorted(REASONS)))),
        ("unit", draw(st.sampled_from(sorted(UNITS)))),
    ]


@st.composite
def sample_record(draw: st.DrawFn) -> Record:
    valid = draw(st.booleans())
    fields = [
        *draw(common(valid)),
        ("class", draw(st.integers(0, 3))),
        ("slot", draw(st.none() | st.integers(0, 15))),
        ("value", draw(counts) if valid else None),
        ("probe_ms", draw(st.none() | counts)),
    ]
    return Record("sample", tuple(fields))


@st.composite
def summary_record(draw: st.DrawFn) -> Record:
    valid = draw(st.booleans())
    ranks: list[Value]
    if valid:
        ranks = list(sorted(draw(st.lists(counts, min_size=5, max_size=5))))
        count = draw(st.integers(1, 10**6))
    else:
        ranks, count = [None] * 5, 0
    fields = [*draw(common(valid)), ("count", count), *zip(RANKS, ranks, strict=True)]
    fields += [("invalid", draw(small)), ("warmup", draw(small))]
    for key, _ in EXTRAS:
        if draw(st.booleans()):
            value: Value = (
                draw(st.sampled_from(["none", "ok", "no_answer,busy", "busy,failed,unknown"]))
                if key == "answers"
                else draw(small)
            )
            fields.append((key, value))
    return Record("summary", tuple(fields))


WINDOW_COUNTERS = (
    "offered_n",
    "admitted",
    "rej_rate",
    "rej_noslot",
    "rej_full",
    "rej_expired",
    "pending",
    "in_flight",
    "terminal",
    "retries",
)


@st.composite
def window_record(draw: st.DrawFn) -> Record:
    fields = [*draw(common(True)), ("t", draw(small))]
    fields += [(k, draw(small)) for k in WINDOW_COUNTERS]
    fields += [
        ("oldest", draw(st.none() | small)),
        ("sampler", draw(st.sampled_from(["true", "false", "unreadable"]))),
    ]
    return Record("window", tuple(fields))


records = st.one_of(sample_record(), summary_record(), window_record())


# --- T1 round trip -----------------------------------------------------------------


@given(records)
def test_round_trip(r: Record) -> None:
    """parse(render(r)) == r, and the rendering is canonical: rendering the
    parsed record again gives the same text."""
    kind, fields = render(r)
    parsed = parse(kind, fields)
    event(f"{r.kind} valid={r.valid}")
    assert parsed == r
    assert render(parsed) == (kind, fields)


@given(records, st.data())
def test_non_canonical_integers_are_rejected(r: Record, data: st.DataObject) -> None:
    """One encoding per value: an integer with a sign or a leading zero is
    another spelling, rejected, never read as the same number."""
    kind, fields = render(r)
    ints = [i for i, (_, v) in enumerate(fields) if v.isdigit()]
    i = data.draw(st.sampled_from(ints))
    key, text = fields[i]
    spelled = data.draw(st.sampled_from([f"+{text}", f"0{text}", f" {text}"]))
    event(f"respelled {key}")
    with pytest.raises(TraceError, match=re.escape(key)):
        parse(kind, (*fields[:i], (key, spelled), *fields[i + 1 :]))


# --- T1 rejection ------------------------------------------------------------------


def rejected(kind: str, fields: tuple[tuple[str, str], ...], naming: str) -> None:
    """parse refuses `fields`, and its error names `naming`."""
    with pytest.raises(TraceError, match=re.escape(naming)):
        parse(kind, fields)


@given(records, st.sampled_from(["chryso.trace/2", "chryso.trace/0", "chryso.trace", "x"]))
def test_another_version_is_rejected(r: Record, version: str) -> None:
    kind, fields = render(r)
    rejected(kind, (("schema", version), *fields[1:]), "schema")


@given(records, st.data())
def test_missing_field_is_rejected(r: Record, data: st.DataObject) -> None:
    """Any one required field left out is rejected naming it, never
    defaulted; an optional extra left out leaves the record without it."""
    kind, fields = render(r)
    i = data.draw(st.integers(0, len(fields) - 1))
    key = fields[i][0]
    event(f"{kind} without {'an extra' if key in dict(EXTRAS) else key}")
    if kind == "summary" and key in dict(EXTRAS):
        # A summary's extras are optional: without one it is the same record
        # without that extra, never a record with it defaulted.
        assert parse(kind, fields[:i] + fields[i + 1 :]) == Record(
            "summary", tuple((k, v) for k, v in r.fields if k != key)
        )
    else:
        rejected(kind, fields[:i] + fields[i + 1 :], key)


@given(records, st.data(), names)
def test_extra_field_is_rejected(r: Record, data: st.DataObject, key: str) -> None:
    """A field the table does not name, anywhere, is rejected naming it."""
    kind, fields = render(r)
    if key in {k for k, _ in fields} or (kind == "summary" and key in dict(EXTRAS)):
        key = f"{key}_x"[:32]
    # The end half the time: a summary's extras sit there, and a defect that
    # takes any trailing key as an extra is visible only at the end (W21).
    i = data.draw(st.one_of(st.just(len(fields)), st.integers(0, len(fields))))
    event(f"{kind} {'end' if i == len(fields) else 'inside'}")
    rejected(kind, (*fields[:i], (key, "1"), *fields[i:]), key)


@given(records, st.data())
def test_wrong_type_is_rejected(r: Record, data: st.DataObject) -> None:
    """A value outside its field's type is rejected naming the field."""
    kind, fields = render(r)
    i = data.draw(st.integers(0, len(fields) - 1))
    key, _ = fields[i]
    bad = data.draw(st.sampled_from(["", "-1", "1.5", "TRUE", "spin|16", "chryso.trace/1 "]))
    event(f"{key}={bad!r}")
    with pytest.raises(TraceError, match=re.escape(key)):
        parse(kind, (*fields[:i], (key, bad), *fields[i + 1 :]))


@given(records, st.data())
def test_validity_and_reason_agree(r: Record, data: st.DataObject) -> None:
    """valid=true with a reason, or valid=false without one, is rejected."""
    kind, fields = render(r)
    flipped = "false" if r.valid else "true"
    i = [k for k, _ in fields].index("valid")
    rejected(kind, (*fields[:i], ("valid", flipped), *fields[i + 1 :]), "reason")
    if not r.valid:
        reason = data.draw(st.sampled_from(["late", "oops", "None", "zero"]))
        j = [k for k, _ in fields].index("reason")
        rejected(kind, (*fields[:j], ("reason", reason), *fields[j + 1 :]), "reason")


@given(summary_record().filter(lambda r: r.valid), st.data())
def test_unordered_ranks_are_rejected(r: Record, data: st.DataObject) -> None:
    kind, fields = render(r)
    ranks = [r.num(k) for k in RANKS]
    i = data.draw(st.integers(0, 3))
    if ranks[i] == ranks[i + 1]:
        ranks[i + 1] = ranks[i] + 1
    swapped = list(ranks)
    swapped[i], swapped[i + 1] = ranks[i + 1], ranks[i]
    edited = tuple((k, str(swapped[RANKS.index(k)])) if k in RANKS else (k, v) for k, v in fields)
    rejected(kind, edited, "ranks")


# --- run laws ----------------------------------------------------------------------


def window(rate: int, t: int, c: dict[str, int], sampler: str = "true") -> Record:
    fields: list[tuple[str, Value]] = [
        ("schema", SCHEMA),
        ("metric", "rate_window"),
        ("workload", "echo"),
        ("offered", rate),
        ("source", "erts"),
        ("gen", 0),
        ("valid", True),
        ("reason", "none"),
        ("unit", "count"),
        ("t", t),
    ]
    fields += [(k, c[k]) for k in WINDOW_COUNTERS]
    fields += [("oldest", None), ("sampler", sampler)]
    return Record("window", tuple(fields))


@st.composite
def rate_run(draw: st.DrawFn) -> list[Record]:
    """Windows from a cumulative counter model: each window adds admitted
    work and rejections, so offered is their sum by construction, the
    counters never fall, and t advances by the window."""
    out: list[Record] = []
    for rate in draw(st.lists(st.integers(1, 500), min_size=1, max_size=3, unique=True)):
        c = dict.fromkeys(WINDOW_COUNTERS, 0)
        for i in range(draw(st.integers(1, 25))):
            for k in ("admitted", "rej_rate", "rej_noslot", "rej_full", "rej_expired", "retries"):
                c[k] += draw(st.integers(0, 20))
            c["offered_n"] = sum(
                c[k] for k in ("admitted", "rej_rate", "rej_noslot", "rej_full", "rej_expired")
            )
            c["terminal"] = draw(st.integers(c["terminal"], c["admitted"]))
            c["pending"] = c["admitted"] - c["terminal"]
            c["in_flight"] = draw(st.integers(0, c["pending"]))
            sampler = draw(st.sampled_from(["true", "unreadable"]))
            out.append(window(rate, (i + 1) * WINDOW_MS, dict(c), sampler))
    return out


@given(rate_run())
def test_a_conserving_run_is_clean(run: list[Record]) -> None:
    event(f"windows={min(len(run), 30) // 10 * 10}+")
    assert judge(run) == []


@given(
    rate_run(), st.data(), st.sampled_from(["offered_n", "rej_expired", "rej_noslot", "admitted"])
)
def test_conservation_is_judged(run: list[Record], data: st.DataObject, key: str) -> None:
    """One window's offered no longer the sum of its parts is reported, at
    that window."""
    i = data.draw(st.integers(0, len(run) - 1))
    w = run[i]
    edited = Record(
        "window", tuple((k, v + 1 if k == key and isinstance(v, int) else v) for k, v in w.fields)
    )
    problems = judge([*run[:i], edited, *run[i + 1 :]])
    event(key)
    assert any(f"t={w['t']}: offered" in p for p in problems), problems


@given(rate_run().filter(lambda r: len(r) > 1), st.data())
def test_falling_counter_is_judged(run: list[Record], data: st.DataObject) -> None:
    """A cumulative counter that falls between two windows of a step is
    reported (conservation kept, so only the fall can be found)."""
    pairs = [
        i
        for i in range(1, len(run))
        if run[i]["offered"] == run[i - 1]["offered"] and run[i - 1].num("rej_rate") > 0
    ]
    if not pairs:
        event("no fall possible")
        return
    i = data.draw(st.sampled_from(pairs))
    w = run[i]
    fallen = run[i - 1].num("rej_rate") - 1
    delta = w.num("rej_rate") - fallen
    edited = Record(
        "window",
        tuple(
            (
                k,
                fallen
                if k == "rej_rate"
                else v - delta
                if k == "offered_n" and isinstance(v, int)
                else v,
            )
            for k, v in w.fields
        ),
    )
    problems = judge([*run[:i], edited, *run[i + 1 :]])
    assert any("rej_rate fell" in p for p in problems), problems


@given(rate_run(), st.data())
def test_a_false_sampler_is_judged(run: list[Record], data: st.DataObject) -> None:
    i = data.draw(st.integers(0, len(run) - 1))
    edited = Record(
        "window", tuple((k, "false" if k == "sampler" else v) for k, v in run[i].fields)
    )
    assert any("sampler" in p for p in judge([*run[:i], edited, *run[i + 1 :]]))


@given(st.integers(0, 10**6), st.integers(0, 10**6))
def test_start_to_ready_within_the_bracket(value: int, probe: int) -> None:
    """A sampler figure past the probe's own bracket is reported; within it,
    clean."""
    fields: list[tuple[str, Value]] = [
        ("schema", SCHEMA),
        ("metric", "start_to_ready"),
        ("workload", "none"),
        ("offered", 0),
        ("source", "sampler"),
        ("gen", 1),
        ("valid", True),
        ("reason", "none"),
        ("unit", "ms"),
        ("class", 0),
        ("slot", 3),
        ("value", value),
        ("probe_ms", probe),
    ]
    problems = judge([Record("sample", tuple(fields))])
    event("past" if value > probe else "within")
    assert (problems != []) == (value > probe)


# --- summary ------------------------------------------------------------------------


@given(st.lists(records, max_size=30))
def test_summary_keeps_invalid_apart(rs: list[Record]) -> None:
    """An invalid summary contributes no rank; an invalid sample only its
    reason; every valid sample's value is kept, in order."""
    out = summarize(rs)
    summaries = out["summaries"]
    assert isinstance(summaries, list)
    for row, r in zip(summaries, [r for r in rs if r.kind == "summary"], strict=True):
        assert all(k not in row for k in RANKS) == (not r.valid)
    samples = out["samples"]
    assert isinstance(samples, dict)
    for key, entry in samples.items():
        metric, workload = key.split("/")
        mine = [
            r for r in rs if r.kind == "sample" and r.metric == metric and r["workload"] == workload
        ]
        assert entry["values"] == [r["value"] for r in mine if r.valid]
        assert sum(entry["invalid"].values()) == sum(1 for r in mine if not r.valid)


@given(rate_run())
def test_spread_matches_the_windows(run: list[Record]) -> None:
    """The per-window admitted work is the difference of the cumulative
    counter, recomputed here from the windows directly."""
    rates = summarize(run)["rates"]
    assert isinstance(rates, dict)
    for rate, figures in rates.items():
        ws = [w for w in run if str(w["offered"]) == rate]
        cum = [w.num("admitted") for w in ws]
        diffs = [cum[0], *(b - a for a, b in itertools.pairwise(cum))]
        assert figures["admitted"] == cum[-1]
        assert figures["per_window_min"] == min(diffs)
        assert figures["per_window_max"] == max(diffs)


# --- the clock fixture's lines -----------------------------------------------------


@given(
    st.sampled_from(["floor", "ppc"]),
    st.lists(st.integers(0, 10**12), min_size=5, max_size=5).map(sorted),
    st.integers(1, 4096),
    st.integers(0, 4096),
)
def test_fixture_lines(series: str, ranks: list[int], n: int, disturbed: int) -> None:
    """A line printed as clock_fixture.c prints it (run_series) becomes a
    summary with exactly its figures; too-few is invalid as `disturbed`."""
    ok = (
        f"CLOCK_FIXTURE|{series}|n={n}|warmup=64|disturbed={disturbed}|bound_ns=1000000"
        f"|freq=62500000|min_ns={ranks[0]}|p50_ns={ranks[1]}|p90_ns={ranks[2]}"
        f"|p99_ns={ranks[3]}|max_ns={ranks[4]}|ok"
    )
    m = FIXTURE_LINE.fullmatch(ok)
    assert m is not None
    r = fixture_record(m[1], m[2])
    assert r.valid
    assert r["source"] == ("cntpct" if series == "floor" else "sddf")
    assert [r.num(k) for k in RANKS] == ranks
    assert (r.num("count"), r.num("invalid"), r.num("warmup")) == (n, disturbed, 64)
    few = FIXTURE_LINE.fullmatch(f"CLOCK_FIXTURE|{series}|too-few|n={n}|disturbed={disturbed}")
    assert few is not None
    bad = fixture_record(few[1], few[2])
    assert (bad.valid, bad["reason"], bad.num("invalid")) == (False, "disturbed", disturbed)


@pytest.mark.parametrize(
    "line",
    [
        "CLOCK_FIXTURE|tsc|n=1|ok",
        "CLOCK_FIXTURE|ppc|n=1|disturbed=0|late",
        "CLOCK_FIXTURE|ppc|n=1|warmup=64|disturbed=0|min_ns=1|ok",
    ],
)
def test_fixture_line_rejected(line: str) -> None:
    """An unknown series, an unknown status, or a missing figure is refused."""
    m = FIXTURE_LINE.fullmatch(line)
    assert m is not None
    with pytest.raises(TraceError):
        fixture_record(m[1], m[2])


# --- wake law --------------------------------------------------------------------


def tick_summary(
    workload: str, period: int | None, missed: int | None, count: int, valid: bool = True
) -> Record:
    """A tick_lateness summary as chryso_measure:tick_jitter/4 frames it."""
    ranks: list[Value] = [0] * 5 if valid else [None] * 5
    fields: list[tuple[str, Value]] = [
        ("schema", SCHEMA),
        ("metric", "tick_lateness"),
        ("workload", workload),
        ("offered", 0),
        ("source", "erts"),
        ("gen", 0),
        ("valid", valid),
        ("reason", "none" if valid else "empty"),
        ("unit", "us"),
        ("count", count if valid else 0),
        *zip(RANKS, ranks, strict=True),
        ("invalid", 0),
        ("warmup", 10),
    ]
    fields += [(k, v) for k, v in (("period_ms", period), ("missed", missed)) if v is not None]
    return Record("summary", tuple(fields))


@given(
    st.sampled_from(["idle", "spin"]),
    st.sampled_from([1, WAKE_PERIOD_MS - 1, WAKE_PERIOD_MS, 99, 100, 1000]),
    st.integers(1, 1000),
    st.integers(-2, 2) | st.integers(0, 10**4),
    st.booleans(),
)
def test_wake_law(workload: str, period: int, count: int, around: int, valid: bool) -> None:
    """An idle tick at WAKE_PERIOD_MS or more that misses as many deadlines
    as it meets is reported; a shorter period, a spinning slot, an invalid
    summary and a tick that keeps up are not. `missed` is drawn around
    `count`, so the boundary (missed == count is a failure) is always near."""
    missed = max(0, count + around) if abs(around) <= 2 else around
    r = tick_summary(workload, period, missed, count, valid)
    assert parse(*render(r)) == r
    claimed = workload == "idle" and valid and period >= WAKE_PERIOD_MS
    broken = claimed and missed >= count
    event(f"claimed={claimed} broken={broken} period={period}")
    problems = judge([r])
    assert bool(problems) == broken, problems
    if broken:
        assert f"idle tick at {period} ms" in problems[0]


def test_wake_law_on_the_first_measured_run() -> None:
    """The figures of `pool-measure` iteration 1, before the timerfd fix
    (FINDINGS S24): the 1 ms tick is outside the claim, the 10 ms tick
    breaks the law, the 100 ms tick keeps it. A summary without its extras
    claims nothing."""
    run = [
        tick_summary("idle", 1, 6036, 100),
        tick_summary("idle", 10, 956, 100),
        tick_summary("idle", 100, 5, 100),
        tick_summary("idle", None, None, 100),
    ]
    assert judge(run) == [
        "idle tick at 10 ms: missed 956 deadlines over 100 arrivals, "
        "so its wakes wait for something other than their own deadline"
    ]

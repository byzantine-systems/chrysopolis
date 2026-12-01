"""The measurement traces (B6.11), schema `chryso.trace/1`: the records the
`chryso_measure` probes print, their laws over a run, and the run's summary.
Pure: no machine, no clock.

A record is a frame of one of three kinds, each with exactly the fields of
its table, in order (an unknown version, a missing field and an extra field
are all rejected, never defaulted: nowayos's versioned records, and CRD
schemas that prune nothing silently). Every record begins with the common
fields:

| Field | Type | Meaning |
|---|---|---|
| schema | `chryso.trace/1` | the version; any other is rejected |
| metric | name | what was measured |
| workload | name | the work it was measured under (`none`, `idle`, `echo`, `spin512`, ...) |
| offered | int >= 0 | offered load, submits per second (0 for none) |
| source | erts, sampler, sddf, cntpct | the timer or reader the figure came from |
| gen | int >= 0 | the source generation (a slot's), 0 when none applies |
| valid | true, false | whether the record has a figure |
| reason | none or a reason | why it has none; `none` exactly when valid |
| unit | ms, us, ns, count | the unit of every figure in the record |

Then, by kind:

| Kind | Fields |
|---|---|
| sample | class (int), slot (int or none), value (int or none), probe_ms (int or none) |
| summary | count, min, p50, p90, p99, max (int or none), invalid, warmup, extras |
| window | t and ten counters (int), oldest (int or none), sampler |

A window's counters, in order: offered_n, admitted, rej_rate, rej_noslot,
rej_full, rej_expired, pending, in_flight, terminal, retries. Its sampler
is true, false or unreadable.

A summary's extras are a closed set, each at most once in this order:
answers (names joined by `,`), period_ms, missed, per_batch, sent.

Validity is a condition, not a log line (Kubernetes conditions: a stable
reason, True/False/Unknown): `valid=true` has `reason=none` and its figure;
`valid=false` has a reason and no figure (`value=none`, or a summary with
`count=0` and no ranks). A summary's ranks are ordered, min <= p50 <= p90
<= p99 <= max. Values are integers only: frames have no floats.

Laws (tests/test_measure.py), each killed by the planted defect beside it
on a copy:

- T1 round trip: parse(render(r)) == r for every record, and
  render(parse(f)) == f for every rendered frame (an int field rendered
  with a leading `+`)
- T1 rejection: another schema version, a missing field, an extra field, a
  wrong-typed value, a reason outside the closed set, validity and reason
  disagreeing, and unordered ranks are each rejected naming the field (a
  missing field defaulted to 0)
- run laws (`judge`): every window conserves offered = admitted + the four
  rejections and has in_flight <= pending; within one rate step the
  counters never fall and t advances by exactly the window; no window's
  sampler says `false`; a valid start_to_ready figure never exceeds the
  probe's own assign-to-ready bracket (the window's rejections summed
  without `expired`)
- wake law (`judge`): an idle tick at WAKE_PERIOD_MS or more meets more
  deadlines than it misses, which a wake waiting on some other deadline
  cannot at any emulator speed; not claimed under load or below that
  period (the law applied only from 100 ms up)
- `fixture_record` reads a clock fixture line as clock_fixture.c prints
  it into a summary with exactly its figures, `too-few` as `disturbed`,
  and refuses an unknown series or status (the disturbed count dropped
  from `invalid`)
- `summarize` reports each figure with its count and invalid tally, never
  a figure for an invalid record (an invalid summary reported as zeros)
"""

from __future__ import annotations

import itertools
import re
from collections.abc import Callable, Iterable, Mapping, Sequence
from dataclasses import dataclass
from typing import Final, Literal

from . import frames

SCHEMA: Final = "chryso.trace/1"
#: The window a rate step's records are taken over, in ms (the probe's).
WINDOW_MS: Final = 100

SOURCES: Final = frozenset({"erts", "sampler", "sddf", "cntpct"})
UNITS: Final = frozenset({"ms", "us", "ns", "count"})
#: chryso_metric's reasons, plus the probes' own: `timeout` (a phase never
#: reached within the probe's bound) and `early` (a tick before its deadline).
REASONS: Final = frozenset(
    {
        "stale",
        "generation",
        "reset",
        "not_ready",
        "unreadable",
        "disturbed",
        "window",
        "unknown_source",
        "empty",
        "detached",
        "timeout",
        "early",
    }
)
_NAME: Final = re.compile(r"[a-z][a-z0-9_]{0,31}")
_NAMES: Final = re.compile(r"[a-z][a-z0-9_]{0,31}(?:,[a-z][a-z0-9_]{0,31})*")
_INT: Final = re.compile(r"0|[1-9][0-9]{0,19}")

type Kind = Literal["sample", "summary", "window"]
type Sampler = Literal["true", "false", "unreadable"]
type Value = int | str | bool | None
type Codec = Callable[[str], Value]


class TraceError(ValueError):
    """A frame that is not a `chryso.trace/1` record, naming the field."""


# --- field types: one encoding per value ---------------------------------------


def _int(text: str) -> int:
    if _INT.fullmatch(text) is None:
        raise ValueError(f"not a canonical integer: {text!r}")
    return int(text)


def _opt_int(text: str) -> int | None:
    return None if text == "none" else _int(text)


def _bool(text: str) -> bool:
    if text not in ("true", "false"):
        raise ValueError(f"not a boolean: {text!r}")
    return text == "true"


def _name(text: str) -> str:
    if _NAME.fullmatch(text) is None:
        raise ValueError(f"not a name: {text!r}")
    return text


def _choice(allowed: frozenset[str]) -> Codec:
    def parse(text: str) -> str:
        if text not in allowed:
            raise ValueError(f"{text!r} not in {sorted(allowed)}")
        return text

    return parse


def _schema(text: str) -> str:
    if text != SCHEMA:
        raise ValueError(f"schema {text!r}, expected {SCHEMA}")
    return text


def _reason(text: str) -> str:
    if text != "none" and text not in REASONS:
        raise ValueError(f"reason {text!r} not in the closed set")
    return text


def _names(text: str) -> str:
    if text != "none" and _NAMES.fullmatch(text) is None:
        raise ValueError(f"not a name list: {text!r}")
    return text


def _sampler(text: str) -> str:
    if text not in ("true", "false", "unreadable"):
        raise ValueError(f"sampler {text!r}")
    return text


COMMON: Final[tuple[tuple[str, Codec], ...]] = (
    ("schema", _schema),
    ("metric", _name),
    ("workload", _name),
    ("offered", _int),
    ("source", _choice(SOURCES)),
    ("gen", _int),
    ("valid", _bool),
    ("reason", _reason),
    ("unit", _choice(UNITS)),
)
RANKS: Final = ("min", "p50", "p90", "p99", "max")
TABLES: Final[Mapping[str, tuple[tuple[str, Codec], ...]]] = {
    "sample": (
        ("class", _int),
        ("slot", _opt_int),
        ("value", _opt_int),
        ("probe_ms", _opt_int),
    ),
    "summary": (
        ("count", _int),
        *((r, _opt_int) for r in RANKS),
        ("invalid", _int),
        ("warmup", _int),
    ),
    "window": (
        ("t", _int),
        ("offered_n", _int),
        ("admitted", _int),
        ("rej_rate", _int),
        ("rej_noslot", _int),
        ("rej_full", _int),
        ("rej_expired", _int),
        ("pending", _int),
        ("in_flight", _int),
        ("terminal", _int),
        ("retries", _int),
        ("oldest", _opt_int),
        ("sampler", _sampler),
    ),
}
#: A summary's optional extras, in order.
EXTRAS: Final[tuple[tuple[str, Codec], ...]] = (
    ("answers", _names),
    ("period_ms", _int),
    ("missed", _int),
    ("per_batch", _int),
    ("sent", _int),
)


@dataclass(frozen=True, slots=True)
class Record:
    """One parsed record: its kind and its fields, in schema order."""

    kind: Kind
    fields: tuple[tuple[str, Value], ...]

    def __getitem__(self, key: str) -> Value:
        for k, v in self.fields:
            if k == key:
                return v
        raise KeyError(key)

    def get(self, key: str) -> Value:
        return next((v for k, v in self.fields if k == key), None)

    def num(self, key: str) -> int:
        """An integer field's value; a field that holds no integer is a
        schema mismatch, so it raises."""
        v = self[key]
        if isinstance(v, bool) or not isinstance(v, int):
            raise TraceError(f"{self.kind}.{key} holds {v!r}, not an integer")
        return v

    @property
    def metric(self) -> str:
        return str(self["metric"])

    @property
    def valid(self) -> bool:
        return self["valid"] is True


# --- parse and render -----------------------------------------------------------


def parse(kind: str, raw: Sequence[tuple[str, str]]) -> Record:
    """A record from a frame's kind and fields, or TraceError naming the
    first field that breaks the schema."""
    if kind not in TABLES:
        raise TraceError(f"kind {kind!r} is not a chryso.trace/1 kind")
    want = list(COMMON) + list(TABLES[kind])
    if kind == "summary":
        present = [k for k, _ in raw[len(want) :]]
        want += [(k, c) for k, c in EXTRAS if k in present]
    if len(raw) != len(want):
        names = [k for k, _ in raw]
        missing = [k for k, _ in want if k not in names]
        extra = [k for k in names if k not in dict(want)]
        raise TraceError(f"{kind}: missing {missing}, extra {extra}")
    out: list[tuple[str, Value]] = []
    for (key, text), (want_key, codec) in zip(raw, want, strict=True):
        if key != want_key:
            raise TraceError(f"{kind}: field {key!r} where {want_key!r} belongs")
        try:
            out.append((key, codec(text)))
        except ValueError as error:
            raise TraceError(f"{kind}.{key}: {error}") from None
    record = Record(_kind(kind), tuple(out))
    _consistent(record)
    return record


def _kind(kind: str) -> Kind:
    if kind == "sample":
        return "sample"
    if kind == "summary":
        return "summary"
    return "window"


def _consistent(r: Record) -> None:
    """Validity and figures agree, and ranks are ordered."""
    valid, reason = r["valid"], r["reason"]
    if valid != (reason == "none"):
        raise TraceError(f"{r.kind}.reason: {reason} with valid={valid}")
    if r.kind == "sample" and (r["value"] is None) == valid:
        raise TraceError(f"sample.value: {r['value']} with valid={valid}")
    if r.kind == "summary":
        ranks = [r[k] for k in RANKS]
        if (r["count"] == 0) != (not valid) or (r["count"] == 0) != all(x is None for x in ranks):
            raise TraceError(f"summary.count: {r['count']} with valid={valid} and ranks {ranks}")
        if valid:
            if any(x is None for x in ranks):
                raise TraceError(f"summary.ranks: a valid summary lacks a rank: {ranks}")
            nums = [int(x) for x in ranks if isinstance(x, int)]
            if nums != sorted(nums):
                raise TraceError(f"summary.ranks: unordered {ranks}")


def _text(v: Value) -> str:
    if v is None:
        return "none"
    if v is True:
        return "true"
    if v is False:
        return "false"
    return str(v)


def render(r: Record) -> tuple[str, tuple[tuple[str, str], ...]]:
    """A record's kind and fields as the probe prints them: parse's inverse."""
    return r.kind, tuple((k, _text(v)) for k, v in r.fields)


def from_frames(result: frames.Pass) -> list[Record]:
    """Every record of a probe's framed run; any frame off the schema fails."""
    return [parse(f.kind, f.fields) for f in result.frames]


# --- the clock fixture's lines --------------------------------------------------

#: One fixture line: CLOCK_FIXTURE|<series>|... (clock_fixture.c).
FIXTURE_LINE: Final = re.compile(r"CLOCK_FIXTURE\|([a-z-]+)\|([^\r\n]*)")
#: Each series' metric and the counter it was read against.
FIXTURE_SERIES: Final[Mapping[str, tuple[str, str]]] = {
    "floor": ("clock_bracket", "cntpct"),
    "ppc": ("timer_ppc", "sddf"),
}


def fixture_record(series: str, rest: str) -> Record:
    """A `chryso.trace/1` summary from one clock fixture line after its
    series name: the figures of an `|ok` line, `disturbed` for `too-few`,
    `unreadable` for `unconvertible`. Built through `parse`, so a fixture
    line is held to the same schema as the probes' records; a line in no
    known shape is a TraceError."""
    if series not in FIXTURE_SERIES:
        raise TraceError(f"fixture series {series!r}")
    metric, source = FIXTURE_SERIES[series]
    parts = rest.split("|")
    status = parts[0] if parts and "=" not in parts[0] else parts[-1]
    kv = dict(p.split("=", 1) for p in parts if "=" in p)
    head = [
        ("schema", SCHEMA),
        ("metric", metric),
        ("workload", "none"),
        ("offered", "0"),
        ("source", source),
        ("gen", "0"),
    ]
    try:
        if status == "ok":
            ranks = [(r, kv[f"{r}_ns"]) for r in RANKS]
            fields = [
                *head,
                ("valid", "true"),
                ("reason", "none"),
                ("unit", "ns"),
                ("count", kv["n"]),
                *ranks,
                ("invalid", kv["disturbed"]),
                ("warmup", kv["warmup"]),
            ]
        elif status in ("too-few", "unconvertible"):
            reason = "disturbed" if status == "too-few" else "unreadable"
            fields = [
                *head,
                ("valid", "false"),
                ("reason", reason),
                ("unit", "ns"),
                ("count", "0"),
                *((r, "none") for r in RANKS),
                ("invalid", kv["disturbed"]),
                ("warmup", kv.get("warmup", "0")),
            ]
        else:
            raise TraceError(f"fixture {series}: status {status!r}")
    except KeyError as missing:
        raise TraceError(f"fixture {series}: no {missing.args[0]}") from None
    return parse("summary", fields)


# --- run laws -------------------------------------------------------------------


#: The shortest period the wake law is claimed for.
WAKE_PERIOD_MS: Final = 10


def judge(records: Iterable[Record]) -> list[str]:
    """Every run law the records break, each naming its record."""
    problems: list[str] = []
    steps: dict[int, list[Record]] = {}
    samples: list[Record] = []
    for r in records:
        if r.kind == "window":
            problems += _window(r)
            steps.setdefault(r.num("offered"), []).append(r)
        elif r.kind == "sample":
            samples.append(r)
        elif r.kind == "summary":
            problems += _wake(r)
    for rate, ws in steps.items():
        problems += _step(rate, ws)
    for s in samples:
        bracketed = s.metric == "start_to_ready" and s.valid and s["probe_ms"] is not None
        if bracketed and s.num("value") > s.num("probe_ms"):
            problems.append(
                f"start_to_ready slot {s['slot']}: sampler {s['value']} ms past the probe's "
                f"{s['probe_ms']} ms bracket"
            )
    return problems


def _wake(r: Record) -> list[str]:
    """The wake law, on an idle tick_lateness summary that carries its
    period and its missed deadlines."""
    idle = r.metric == "tick_lateness" and r["workload"] == "idle" and r.valid
    if not idle or r.get("period_ms") is None or r.get("missed") is None:
        return []
    period, missed, count = r.num("period_ms"), r.num("missed"), r.num("count")
    if period < WAKE_PERIOD_MS or missed < count:
        return []
    return [
        f"idle tick at {period} ms: missed {missed} deadlines over {count} arrivals, "
        "so its wakes wait for something other than their own deadline"
    ]


def _window(w: Record) -> list[str]:
    n = w.num
    out = []
    rejected = sum(n(k) for k in ("rej_rate", "rej_noslot", "rej_full", "rej_expired"))
    if n("offered_n") != n("admitted") + rejected:
        out.append(
            f"window rate={w['offered']} t={w['t']}: offered {n('offered_n')} != admitted "
            f"{n('admitted')} + rejected {rejected}"
        )
    if n("in_flight") > n("pending"):
        out.append(
            f"window rate={w['offered']} t={w['t']}: "
            f"in_flight {n('in_flight')} > pending {n('pending')}"
        )
    if w["sampler"] == "false":
        out.append(f"window rate={w['offered']} t={w['t']}: the sampler's read broke conservation")
    return out


_CUMULATIVE: Final = (
    "offered_n",
    "admitted",
    "rej_rate",
    "rej_noslot",
    "rej_full",
    "rej_expired",
    "terminal",
    "retries",
)


def _step(rate: int, ws: list[Record]) -> list[str]:
    out = []
    for i, (a, b) in enumerate(itertools.pairwise(ws)):
        if b.num("t") - a.num("t") != WINDOW_MS:
            out.append(f"rate {rate}: window {i + 1} at t={b['t']} after t={a['t']}")
        for k in _CUMULATIVE:
            if b.num(k) < a.num(k):
                out.append(f"rate {rate} t={b['t']}: {k} fell from {a[k]} to {b[k]}")
    return out


# --- summary --------------------------------------------------------------------


def summarize(records: Iterable[Record]) -> dict[str, object]:
    """The run as JSON-ready data: each summary's figures with their counts,
    each sample series' values and invalid tallies, and per rate step the
    window-to-window spread of admitted work, the noise a scaling tolerance
    has to exceed. An invalid record contributes its reason, never a figure."""
    summaries: list[dict[str, Value]] = []
    values: dict[str, list[int]] = {}
    invalid: dict[str, dict[str, int]] = {}
    units: dict[str, str] = {}
    windows: dict[int, list[Record]] = {}
    for r in records:
        if r.kind == "summary":
            row: dict[str, Value] = {
                k: v for k, v in r.fields if k not in ("schema",) and (r.valid or k not in RANKS)
            }
            summaries.append(row)
        elif r.kind == "sample":
            key = f"{r.metric}/{r['workload']}"
            units[key] = str(r["unit"])
            series = values.setdefault(key, [])
            tally = invalid.setdefault(key, {})
            if r.valid:
                series.append(r.num("value"))
            else:
                tally[str(r["reason"])] = tally.get(str(r["reason"]), 0) + 1
        elif r.kind == "window":
            windows.setdefault(r.num("offered"), []).append(r)
    return {
        "schema": SCHEMA,
        "summaries": summaries,
        "samples": {
            k: {"unit": units[k], "values": values[k], "invalid": invalid[k]}
            for k in sorted(values)
        },
        "rates": {str(rate): _spread(ws) for rate, ws in sorted(windows.items())},
    }


def _spread(ws: list[Record]) -> dict[str, object]:
    admitted = [w.num("admitted") for w in ws]
    per_window = [b - a for a, b in zip([0, *admitted], admitted, strict=False)]
    if not per_window:
        return {"windows": 0}
    total = sum(per_window)
    mean_x1000 = total * 1000 // len(per_window)
    return {
        "windows": len(per_window),
        "admitted": total,
        "per_window_min": min(per_window),
        "per_window_max": max(per_window),
        # (max - min) / mean, in per mille; none when nothing was admitted.
        "spread_permille": (
            None
            if mean_x1000 == 0
            else (max(per_window) - min(per_window)) * 1_000_000 // mean_x1000
        ),
        "oldest_max_ms": max(
            (w.num("oldest") for w in ws if w["oldest"] is not None), default=None
        ),
        "sampler_unreadable": sum(1 for w in ws if w["sampler"] == "unreadable"),
    }

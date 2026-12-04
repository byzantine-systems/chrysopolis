"""The orchestrator's config gate through its command line.

prop_orch_config holds the decoder and validate/1 as functions. This holds the
build step that uses them, orch-release.escript --orch-config FILE run the
way mkOrchRelease runs it, judged only by what it leaves behind.

The contract has two partitions, tested separately (python skill,
hypothesis.md, "Check the contract and its boundary partitions"):

  accepted  a document built from each key's domain, the class period
            constructed from the rounds when the pool is on, never assumed
            ("Constrain, then filter, then assume"). The escript exits 0 and
            orch.config's chryso_orchestrator section, read back by the
            guest's own printer, is the document itself; an empty document
            adds no section, so images without a config do not move.
  refused   an accepted document with one value outside its key's domain, or
            any JSON object whose names leave the schema, drawn from the
            reference's recursive JSON strategy so Hypothesis owns the
            distribution ("Choose the domain; let Hypothesis own the
            distribution"). The escript exits 1 with one orch_release_failed
            report at step orch_config (naming the key, for a bad value), and
            OUT is never created, so nothing half-written can be packaged.

Boundaries are pinned with @example(...).via(...). Settings: derandomized, no
example database, no deadline (every case runs the escript), so the check is
hermetic and reproducible in a Nix build.

The generators restate each key's domain from chryso_orchestrator_app:valid/2.
That is generator knowledge, not the oracle: the oracle is the input document
itself, and a domain that drifts from the Erlang one fails here loudly.

Planted defects, each killed on a copy of the escript (recorded here):
  the escript ignoring --orch-config        accepted: the section is missing
  overrides checked after OUT is created    refused: OUT exists

Usage: test-orch-config.py ESCRIPT REBAR_CONFIG ORCH_EBIN APP_DIR...
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from hypothesis import example, given, settings
from hypothesis import strategies as st

Doc = dict[str, Any]

U32 = 2**32 - 1
POS = st.integers(1, 2**40)
NON_NEG = st.integers(0, 2**40)
TICK = st.just(0) | st.integers(10, 60_000)
BUDGET = st.just("infinity") | POS
# The defaults the cross-key rule reads when a document leaves a key out.
DEFAULT_ROUND_MS, DEFAULT_HANG_ROUNDS, DEFAULT_CLASS_PERIOD_US = 10000, 3, 4000


def ordered_pair() -> st.SearchStrategy[list[int]]:
    return st.tuples(st.integers(1, U32), st.integers(1, U32)).map(lambda p: sorted(p))


@st.composite
def pool_layout(draw: st.DrawFn) -> list[int]:
    small = draw(st.integers(0, 63))
    large = draw(st.integers(1 if small == 0 else 0, 63 - small))
    return [small, large, draw(st.integers(0, 63 - small - large))]


SIMPLE: dict[str, st.SearchStrategy[Any]] = {
    "device": st.just("chryso_root_files"),
    "drivers": st.lists(st.integers(0, 62), min_size=1, unique=True),
    "scan_ms": POS,
    "deadline_ms": POS,
    "backoff_ms": ordered_pair(),
    "settle_ms": NON_NEG,
    "floor": NON_NEG,
    "pool_device": st.just("chryso_pool_files"),
    "pool_layout": pool_layout(),
    "round_deadline_ms": POS,
    "grace_rounds": NON_NEG,
    "pool_resync_ms": POS,
    "pool_scan_ms": TICK,
    "start_deadline_ms": POS,
    "pool_drain_deadline_ms": POS,
    "pool_settle_deadline_ms": POS,
    "pool_poison_budget": BUDGET,
    "pool_completions_ms": POS,
    "pool_metrics_ms": TICK,
    "pool_metrics_ring": st.integers(1, 65_536),
    "slot_backoff_ms": ordered_pair(),
    "slot_budget": BUDGET,
    "slot_window_ms": POS,
    "degraded_percent": st.integers(0, 100),
}
ROUNDS = ("pool", "round_ms", "hang_rounds", "class_period_us")
SCHEMA = frozenset(SIMPLE) | frozenset(ROUNDS)

# Values outside each key's domain, at its boundary where one exists.
BAD: dict[str, list[Any]] = {
    "device": ["chryso_no_such_device", 1],
    "drivers": [[], [1, 1], [-1], [1.5], "0"],
    "scan_ms": [0, -1, 2.5, "ten"],
    "backoff_ms": [[5, 4], [0, 5], [1, U32 + 1], [1], 100],
    "settle_ms": [-1, 0.5],
    "pool": ["off", True, 1],
    "pool_layout": [[0, 0, 6], [12, 4, 48], [12, 4], [-1, 4, 6]],
    "hang_rounds": [1, 0, 2.0],
    "pool_scan_ms": [-1, 1, 9, 60_001, "quick"],
    "pool_metrics_ms": [9, 60_001],
    "pool_metrics_ring": [0, 65_537],
    "slot_budget": [0, "many", None],
    "degraded_percent": [-1, 101],
}


@st.composite
def accepted_document(draw: st.DrawFn) -> Doc:
    names = draw(st.sets(st.sampled_from(sorted(SIMPLE))))
    doc: Doc = {name: draw(SIMPLE[name]) for name in sorted(names)}
    if draw(st.booleans()):
        doc["round_ms"] = draw(POS)
    if draw(st.booleans()):
        doc["hang_rounds"] = draw(st.integers(2, 100))
    pool = draw(st.sampled_from(["absent", "none", "on"]))
    if pool != "absent":
        doc["pool"] = pool
    rounds = (
        doc.get("round_ms", DEFAULT_ROUND_MS)
        * doc.get("hang_rounds", DEFAULT_HANG_ROUNDS)
        * 1000
    )
    if pool == "on":
        # Rounds must outlast twice the class period: derive the period.
        limit = (rounds - 1) // 2
        needed = 2 * DEFAULT_CLASS_PERIOD_US >= rounds
        if needed or draw(st.booleans()):
            doc["class_period_us"] = draw(st.integers(1, max(1, limit)))
    elif draw(st.booleans()):
        doc["class_period_us"] = draw(POS)
    return doc


@st.composite
def one_bad_value(draw: st.DrawFn) -> tuple[Doc, str]:
    doc = draw(accepted_document())
    key = draw(st.sampled_from(sorted(BAD)))
    doc[key] = draw(st.sampled_from(BAD[key]))
    return doc, key


def json_values() -> st.SearchStrategy[Any]:
    """The reference's recursive JSON strategy (hypothesis.md, "Custom strategies")."""
    return st.recursive(
        st.none()
        | st.booleans()
        | st.integers()
        | st.floats(allow_nan=False, allow_infinity=False)
        | st.text(),
        extend=lambda xs: st.lists(xs) | st.dictionaries(st.text(), xs),
    )


@st.composite
def foreign_document(draw: st.DrawFn) -> Doc:
    doc: Doc = draw(st.dictionaries(st.text(), json_values()))
    stranger = draw(st.text().filter(lambda name: name not in SCHEMA))
    doc[stranger] = draw(json_values())
    return doc


@dataclass(frozen=True)
class Gate:
    escript: str
    rebar: str
    orch_ebin: str
    apps: list[str]

    def run(self, doc: Doc, work: Path) -> tuple[int, str, Path]:
        source = work / "orch-config.json"
        source.write_text(json.dumps(doc))
        out = work / "out"
        cmd = [
            "escript",
            self.escript,
            "--orch-config",
            str(source),
            str(out),
            self.rebar,
            "orch",
            *self.apps,
        ]
        done = subprocess.run(cmd, capture_output=True, text=True, check=False)
        return done.returncode, done.stderr, out

    def section(self, config: Path) -> Doc | None:
        """orch.config's chryso_orchestrator section through the guest's printer."""
        program = (
            "[F] = init:get_plain_arguments(), {ok, [Terms]} = file:consult(F),"
            " Out = case lists:keyfind(chryso_orchestrator, 1, Terms) of"
            '   false -> <<"absent">>;'
            "   {_, Env} -> iolist_to_binary(json:encode(chryso_orch_config:to_doc(maps:from_list(Env))))"
            " end, io:put_chars(Out), halt()."
        )
        cmd = [
            "erl",
            "-noshell",
            "-pa",
            self.orch_ebin,
            "-eval",
            program,
            "-extra",
            str(config),
        ]
        text = subprocess.run(cmd, capture_output=True, text=True, check=True).stdout
        return None if text == "absent" else json.loads(text)


GATE: Gate
SETTINGS = settings(max_examples=40, deadline=None, database=None, derandomize=True)


@SETTINGS
@example({}).via("no document: the defaults stand and orch.config does not move")
@example({"pool_scan_ms": 10}).via("the scan tick's smallest period")
@example({"pool_scan_ms": 60_000}).via("the scan tick's largest period")
@example({"pool": "on", "round_ms": 1, "hang_rounds": 2, "class_period_us": 999}).via(
    "rounds just outlast the period"
)
@given(accepted_document())
def test_accepted(doc: Doc) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        code, stderr, out = GATE.run(doc, Path(tmp))
        assert code == 0, stderr
        assert GATE.section(out / "orch.config") == (doc or None)


@SETTINGS
@example(({"pool_scan_ms": 9}, "pool_scan_ms")).via(
    "one below the scan tick's smallest period"
)
@example(({"pool_scan_ms": 60_001}, "pool_scan_ms")).via(
    "one past the scan tick's largest period"
)
@example(({"pool_layout": [12, 4, 48]}, "pool_layout")).via(
    "the last child one past Microkit's id limit"
)
@given(one_bad_value())
def test_bad_value_refused(case: tuple[Doc, str]) -> None:
    doc, key = case
    with tempfile.TemporaryDirectory() as tmp:
        code, stderr, out = GATE.run(doc, Path(tmp))
        assert code == 1, stderr
        assert (
            stderr.count("orch_release_failed") == 1
            and "orch_config" in stderr
            and key in stderr
        ), stderr
        assert not out.exists()


@SETTINGS
@example({"pool_scan_msec": 100}).via("a misspelled key, W28")
@given(foreign_document())
def test_foreign_document_refused(doc: Doc) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        code, stderr, out = GATE.run(doc, Path(tmp))
        assert code == 1, stderr
        assert stderr.count("orch_release_failed") == 1 and "orch_config" in stderr, (
            stderr
        )
        assert not out.exists()


def main(argv: list[str]) -> int:
    global GATE
    escript, rebar, orch_ebin, *apps = argv
    GATE = Gate(escript, rebar, orch_ebin, apps)
    for law in (test_accepted, test_bad_value_refused, test_foreign_document_refused):
        law()
        print(f"orch-config gate: {law.__name__} held")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

"""The pool judges against the guest's Erlang, row for row.

`pool.derive` and `chryso_slot_observe:conditions/1` are two statements of
one classification, and `pool.live_reports` and `chryso_heartbeat` two
statements of one liveness window. `packages.slot-vectors` prints the
conditions of every small slot view as the fields `chryso_pool_page:report/2`
prints, and `packages.live-vectors` prints seeded window traces with the
report after every step. A corpus that is missing or empty fails: a gate
that could not run is not a pass.

Planted defects, each killed on a copy:

- `derive` believing a failure at a generation Root never launched, and
  `derive` taking a torn page under a registered row as not initialized:
  test_derive_agrees_with_chryso_slot_observe
- the window's grace spent only by silent rounds, unreadable reached at
  `hang_rounds + 1` unknown rounds, and an echo equal to the round not
  counted as an answer: test_the_window_agrees_with_chryso_heartbeat
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

import pytest

from chryso_testbed.pool import Want, derive, live_reports


def corpus(var: str, header: str) -> list[dict[str, Any]]:
    root = os.environ.get(var)
    if root is None:
        pytest.fail(f"{var} is not set")
    manifest = (Path(root) / "manifest.txt").read_text().splitlines()
    assert manifest[0] == header
    rows = [json.loads(line) for line in (Path(root) / "vectors.jsonl").read_text().splitlines()]
    assert rows, f"{var}: an empty corpus checks nothing"
    assert manifest[1] == f"count {len(rows)}"
    return rows


def test_derive_agrees_with_chryso_slot_observe() -> None:
    rows = corpus("CHRYSO_SLOT_VECTORS", "chryso-slot-vectors 1")
    wrong = []
    for row in rows:
        w = row["want"]
        want = None if w is None else Want(0, w["generation"], w["crc"])
        got = derive(row["fields"], want)
        if got != row["expect"]:
            wrong.append((row["fields"], w, got, row["expect"]))
    assert wrong == [], wrong[:3]


def test_the_slot_vectors_reach_every_value() -> None:
    """Every condition takes each of its values somewhere in the corpus, so
    agreement is not vacuous."""
    rows = corpus("CHRYSO_SLOT_VECTORS", "chryso-slot-vectors 1")
    for key in ("launched", "registered", "initialized", "failed", "superseded"):
        assert {r["expect"][key] for r in rows} == {"true", "false", "unknown"}, key


def test_the_window_agrees_with_chryso_heartbeat() -> None:
    rows = corpus("CHRYSO_LIVE_VECTORS", "chryso-live-vectors 1")
    for row in rows:
        inputs = [s["input"] for s in row["steps"]]
        want = [s["report"] for s in row["steps"]]
        got = live_reports(row["config"], inputs)
        for n, (g, w) in enumerate(zip(got, want, strict=True)):
            assert g == w, (row["trace"], n, inputs[n], g, w)


def test_the_live_vectors_reach_every_verdict_and_reason() -> None:
    rows = corpus("CHRYSO_LIVE_VECTORS", "chryso-live-vectors 1")
    reports = [s["report"] for r in rows for s in r["steps"]]
    assert {r["verdict"] for r in reports} == {"unknown", "healthy", "busy", "hung"}
    reasons = {r["reason"] for r in reports}
    for reason in ("answered", "moved", "missed", "grace", "unreadable", "lost", "no_answer"):
        assert reason in reasons, reason

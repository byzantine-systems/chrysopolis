"""The pool gate's laws over their whole domain, on the real files.

image-gates-negative proves each rule of check-image.py pool can fail, with
one mutant each, through the command line. This proves each rule fails for
every slot and page it covers, so a rule that only looked at slot 0 or at
the identity page could not pass. The domain is small and closed (the
pool's slots, four pages, two mappers, the worker's allowlist), so it is
enumerated, not sampled.

Every mutant is an in-memory copy of the real pool-image capdl.json or of
the shipped worker.elf with one edit, and must make the gate exit 1 naming
the rule and the slot (or symbol) it concerns. The untouched inputs must
pass first.

  pool-writer for each slot k, page p and mapper m: m's write right on k's page
     flipped; and a frame cap put in cnode_worker<k>
  pool-rights for each slot k, page p and mapper m: grant set, executable set,
     cached cleared
  pool-identity for each slot k: Root's TCB slot for k emptied; k's fault badge off by
     one; beam_server's notification badge for k off by one
  worker-elf for each allowlisted writable symbol: renamed; for each sized one:
     resized

Planted defect, killed on a copy (recorded here): the gate's slot loop
reduced to range(1), which the single-mutant image-gates-negative passes.

Usage: test-pool-gate.py CHECK_IMAGE CAPDL CAPACITY ABI BOARD_DIR WORKER_ELF
"""

import copy
import importlib.util
import json
import logging
import struct
import sys
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import Any

log = logging.getLogger("test-pool-gate")


class Caught(logging.Handler):
    """The gate's error lines, so a verdict can be read back."""

    def __init__(self) -> None:
        super().__init__()
        self.lines: list[str] = []

    def emit(self, record: logging.LogRecord) -> None:
        self.lines.append(record.getMessage())


def load_gate(path: Path) -> Any:
    spec = importlib.util.spec_from_file_location("check_image", path)
    if spec is None or spec.loader is None:
        raise SystemExit(f"cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(name)s: %(message)s")
    gate_path, capdl_path, capacity, abi_path, board, worker_path = map(
        Path, sys.argv[1:7]
    )
    gate = load_gate(gate_path)
    caught = Caught()
    gate.log.addHandler(caught)
    gate.log.propagate = False

    raw = json.loads(capdl_path.read_text())
    abi = json.loads(abi_path.read_text())
    space = json.loads((board / "address_space_constants.json").read_text())
    header = board / "include" / "microkit.h"
    slots = json.loads(capacity.read_text())["pool_slots"]
    elf = worker_path.read_bytes()
    objects: list[dict[str, Any]] = raw["objects"]
    index = {o["name"]: i for i, o in enumerate(objects)}

    def verdict(capdl: Any, worker: bytes) -> tuple[int, str]:
        caught.lines.clear()
        scratch = Path("worker.elf")
        scratch.write_bytes(worker)
        try:
            gate.check_pool_capdl(gate.Capdl(capdl, space), abi, header, slots)
            gate.check_worker_elf(scratch, abi)
        except SystemExit as stop:
            return int(stop.code or 0), caught.lines[-1] if caught.lines else ""
        return 0, ""

    code, line = verdict(raw, elf)
    if code != 0:
        raise SystemExit(f"control failed: {line}")

    def frame_caps(doc: Any, table_prefix: str, frame: int) -> Iterator[dict[str, Any]]:
        for o in doc["objects"]:
            if o["name"].startswith(table_prefix):
                for entry in o["object"]["PageTable"]["slots"]:
                    cap = entry["cap"].get("Frame")
                    if cap is not None and cap["object"] == frame:
                        yield cap

    def cnode_slot(doc: Any, cnode: str, slot: int) -> dict[str, Any]:
        for entry in doc["objects"][index[cnode]]["object"]["CNode"]["slots"]:
            if entry["slot"] == slot:
                return entry
        raise SystemExit(f"{cnode} has no slot {slot}")

    cases: list[tuple[str, str, str, Callable[[Any], None] | None, bytes | None]] = []
    pages = ("identity", "status", "request", "completion")
    for k in range(slots):
        ids = gate.slot_ids(abi, header, k)
        for page in pages:
            frame = index[f"frame_mr_worker{k}_{page}_000000000"]
            for mapper in (f"worker{k}", "beam_server"):
                prefix = f"pt_{mapper}_"

                def flip(doc: Any, prefix: str = prefix, frame: int = frame) -> None:
                    for cap in frame_caps(doc, prefix, frame):
                        cap["rights"]["write"] = not cap["rights"]["write"]

                def grant(doc: Any, prefix: str = prefix, frame: int = frame) -> None:
                    for cap in frame_caps(doc, prefix, frame):
                        cap["rights"]["grant"] = True

                def execute(doc: Any, prefix: str = prefix, frame: int = frame) -> None:
                    for cap in frame_caps(doc, prefix, frame):
                        cap["executable"] = True

                def uncache(doc: Any, prefix: str = prefix, frame: int = frame) -> None:
                    for cap in frame_caps(doc, prefix, frame):
                        cap["cached"] = False

                tag = f"worker{k}_{page}"
                cases += [
                    (f"{mapper} write on {tag}", "pool-writer", tag, flip, None),
                    (f"{mapper} grant on {tag}", "pool-rights", "", grant, None),
                    (
                        f"{mapper} executable on {tag}",
                        "pool-rights",
                        tag,
                        execute,
                        None,
                    ),
                    (f"{mapper} uncached {tag}", "pool-rights", tag, uncache, None),
                ]

        def held_frame(doc: Any, k: int = k, frame: int = frame) -> None:
            node = doc["objects"][index[f"cnode_worker{k}"]]["object"]["CNode"]
            node["slots"].append(
                {
                    "slot": 500,
                    "cap": {
                        "Frame": {
                            "object": frame,
                            "rights": {
                                "read": True,
                                "write": False,
                                "grant": False,
                                "grant_reply": False,
                            },
                            "cached": True,
                            "executable": False,
                        }
                    },
                }
            )

        def no_tcb(doc: Any, slot: int = ids.root_tcb_slot) -> None:
            node = doc["objects"][index["cnode_root"]]["object"]["CNode"]
            node["slots"] = [e for e in node["slots"] if e["slot"] != slot]

        def fault_badge(doc: Any, k: int = k) -> None:
            cnode_slot(doc, f"cnode_worker{k}", 2)["cap"]["Endpoint"]["badge"] += 1

        def notify_badge(doc: Any, slot: int = ids.beam_notify_slot) -> None:
            cnode_slot(doc, "cnode_beam_server", slot)["cap"]["Notification"][
                "badge"
            ] += 1

        cases += [
            (
                f"frame cap held by cnode_worker{k}",
                "pool-writer",
                f"cnode_worker{k}",
                held_frame,
                None,
            ),
            (
                f"no Root TCB cap for worker{k}",
                "pool-identity",
                f"tcb_worker{k}",
                no_tcb,
                None,
            ),
            (
                f"worker{k} fault badge off by one",
                "pool-identity",
                f"cnode_worker{k}",
                fault_badge,
                None,
            ),
            (
                f"worker{k} notification badge off by one",
                "pool-identity",
                f"ntfn_worker{k}",
                notify_badge,
                None,
            ),
        ]

    for name, size in allowlisted(gate, abi):
        cases.append((f"{name} renamed", "worker-elf", name, None, rename(elf, name)))
        if size is not None:
            cases.append(
                (
                    f"{name} resized",
                    "worker-elf",
                    name,
                    None,
                    resize(elf, name, size + 1),
                )
            )

    survivors = []
    for name, law, mention, edit, worker in cases:
        doc = raw
        if edit is not None:
            doc = copy.deepcopy(raw)
            edit(doc)
        code, line = verdict(doc, worker if worker is not None else elf)
        if code != 1 or not line.startswith(f"{law}:") or mention not in line:
            survivors.append(
                f"{name}: exit {code}, {line!r}, wanted {law} naming {mention!r}"
            )
    for s in survivors:
        log.error("survived: %s", s)
    log.info("%d cases, %d survived", len(cases), len(survivors))
    raise SystemExit(1 if survivors else 0)


def allowlisted(gate: Any, abi: dict[str, Any]) -> list[tuple[str, int | None]]:
    pool = abi["pool"]
    setvars = {
        gate.region(pool, path)["worker_setvar"]: 8 for _, path, _, _ in gate.POOL_PAGES
    }
    setvars[pool["heap"]["setvar"]] = 8
    return sorted({**gate.MICROKIT_PATCHED, **setvars, **gate.WORKER_OWN}.items())


def symtab(elf: bytes) -> tuple[int, int, int, int]:
    shoff = struct.unpack_from("<Q", elf, 40)[0]
    shentsize, shnum = struct.unpack_from("<HH", elf, 58)
    for i in range(shnum):
        sh = shoff + i * shentsize
        if struct.unpack_from("<I", elf, sh + 4)[0] == 2:
            offset, size = struct.unpack_from("<QQ", elf, sh + 24)
            link = struct.unpack_from("<I", elf, sh + 40)[0]
            entsize = struct.unpack_from("<Q", elf, sh + 56)[0]
            strtab = struct.unpack_from("<Q", elf, shoff + link * shentsize + 24)[0]
            return offset, size, entsize, strtab
    raise SystemExit("no symbol table")


def entry_of(elf: bytes, name: str) -> tuple[int, int]:
    offset, size, entsize, strtab = symtab(elf)
    for at in range(offset, offset + size, entsize):
        name_at = strtab + struct.unpack_from("<I", elf, at)[0]
        if elf[name_at : elf.index(0, name_at)] == name.encode():
            return at, name_at
    raise SystemExit(f"no symbol {name}")


def rename(elf: bytes, name: str) -> bytes:
    out = bytearray(elf)
    _, name_at = entry_of(elf, name)
    out[name_at] = ord("Z")
    return bytes(out)


def resize(elf: bytes, name: str, size: int) -> bytes:
    out = bytearray(elf)
    at, _ = entry_of(elf, name)
    struct.pack_into("<Q", out, at + 16, size)
    return bytes(out)


if __name__ == "__main__":
    main()

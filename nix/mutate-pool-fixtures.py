"""Write copies of a pool image's capdl.json and worker.elf with one planted
defect each.

image-gates-negative runs check-image.py pool on the untouched copies first,
which must pass, then on each mutant, which must fail naming its rule:

  worker-writes      worker0 maps its identity page writable           pool-writer
  beam-grant         beam_server's status cap for slot 0 grants         pool-rights
  swap-tcbs          Root's TCB caps for worker0 and worker1 swapped    pool-identity
  index-range        a page table cap names an object past the end      capdl
  duplicate-name     two objects share a name                           capdl
  wx-segment         the writable segment is also executable            worker-elf
  data-byte          the writable segment's file part grows over
                     nonzero bytes, as a variable initialised nonzero   worker-elf
  rename-symbol      an allowlisted writable symbol renamed             worker-elf
  resize-setvar      a setvar's symbol shrunk to 4 bytes                worker-elf

Each edit asserts it applied, so a mutant can never be the control.

Usage: mutate-pool-fixtures.py MODE CAPDL WORKER_ELF OUT_DIR
"""

import json
import logging
import struct
import sys
from pathlib import Path
from typing import Any

log = logging.getLogger("mutate-pool-fixtures")

LAWS = {
    "control": None,
    "worker-writes": "pool-writer",
    "beam-grant": "pool-rights",
    "swap-tcbs": "pool-identity",
    "index-range": "capdl",
    "duplicate-name": "capdl",
    "wx-segment": "worker-elf",
    "data-byte": "worker-elf",
    "rename-symbol": "worker-elf",
    "resize-setvar": "worker-elf",
}
PT_LOAD, PF_X, PF_W, SHT_SYMTAB = 1, 1, 2, 2


def die(message: str) -> None:
    log.error("%s", message)
    sys.exit(2)


def named(objects: list[dict[str, Any]], name: str) -> int:
    hits = [i for i, o in enumerate(objects) if o["name"] == name]
    if len(hits) != 1:
        die(f"{len(hits)} objects named {name}")
    return hits[0]


def frame_caps(
    objects: list[dict[str, Any]], table_prefix: str, frame: int
) -> list[dict[str, Any]]:
    """The Frame caps for frame in the page tables whose names start with
    table_prefix."""
    caps = []
    for o in objects:
        if not o["name"].startswith(table_prefix):
            continue
        for entry in o["object"]["PageTable"]["slots"]:
            cap = entry["cap"].get("Frame")
            if cap is not None and cap["object"] == frame:
                caps.append(cap)
    if not caps:
        die(f"no {table_prefix}* table maps object {frame}")
    return caps


def root_slot(objects: list[dict[str, Any]], tcb: str) -> dict[str, Any]:
    cnode = objects[named(objects, "cnode_root")]["object"]["CNode"]
    want = named(objects, tcb)
    for entry in cnode["slots"]:
        if entry["cap"].get("Tcb", {}).get("object") == want:
            return entry
    die(f"cnode_root holds no cap to {tcb}")
    return {}


def mutate_capdl(mode: str, capdl: dict[str, Any]) -> None:
    objects = capdl["objects"]
    if mode == "worker-writes":
        frame = named(objects, "frame_mr_worker0_identity_000000000")
        for cap in frame_caps(objects, "pt_worker0_", frame):
            cap["rights"]["write"] = True
    elif mode == "beam-grant":
        frame = named(objects, "frame_mr_worker0_status_000000000")
        for cap in frame_caps(objects, "pt_beam_server_", frame):
            cap["rights"]["grant"] = True
    elif mode == "swap-tcbs":
        a, b = root_slot(objects, "tcb_worker0"), root_slot(objects, "tcb_worker1")
        a["cap"], b["cap"] = b["cap"], a["cap"]
    elif mode == "index-range":
        pud = objects[named(objects, "pud_worker0")]["object"]["PageTable"]
        pud["slots"][0]["cap"]["PageTable"]["object"] = len(objects) + 7
    elif mode == "duplicate-name":
        objects[named(objects, "ntfn_worker1")]["name"] = "ntfn_worker0"


def elf_tables(data: bytearray) -> tuple[list[int], int, int, int, int]:
    """Program header offsets, and the symbol table's offset, size, entry
    size and string table offset, of a little-endian ELF64."""
    phoff, shoff = struct.unpack_from("<QQ", data, 32)
    phentsize, phnum, shentsize, shnum = struct.unpack_from("<HHHH", data, 54)
    phs = [phoff + i * phentsize for i in range(phnum)]
    for i in range(shnum):
        sh = shoff + i * shentsize
        kind = struct.unpack_from("<I", data, sh + 4)[0]
        if kind == SHT_SYMTAB:
            offset, size = struct.unpack_from("<QQ", data, sh + 24)
            link = struct.unpack_from("<I", data, sh + 40)[0]
            entsize = struct.unpack_from("<Q", data, sh + 56)[0]
            strtab = struct.unpack_from("<Q", data, shoff + link * shentsize + 24)[0]
            return phs, offset, size, entsize, strtab
    die("worker.elf has no symbol table")
    return [], 0, 0, 0, 0


def writable_ph(data: bytearray, phs: list[int]) -> int:
    hits = [
        ph
        for ph in phs
        if struct.unpack_from("<I", data, ph)[0] == PT_LOAD
        and struct.unpack_from("<I", data, ph + 4)[0] & PF_W
    ]
    if len(hits) != 1:
        die(f"{len(hits)} writable segments")
    return hits[0]


def symbol_entry(
    data: bytearray, symtab: int, size: int, entsize: int, strtab: int, name: str
) -> int:
    for at in range(symtab, symtab + size, entsize):
        name_at = struct.unpack_from("<I", data, at)[0]
        end = data.index(0, strtab + name_at)
        if bytes(data[strtab + name_at : end]) == name.encode():
            return at
    die(f"no symbol {name}")
    return 0


def mutate_elf(mode: str, data: bytearray) -> None:
    phs, symtab, size, entsize, strtab = elf_tables(data)
    ph = writable_ph(data, phs)
    if mode == "wx-segment":
        flags = struct.unpack_from("<I", data, ph + 4)[0]
        struct.pack_into("<I", data, ph + 4, flags | PF_X)
    elif mode == "data-byte":
        offset, filesz, memsz = (
            struct.unpack_from("<Q", data, ph + o)[0] for o in (8, 32, 40)
        )
        grown = filesz + 8
        if grown > memsz or offset + grown > len(data):
            die("the writable segment cannot grow by 8 bytes")
        data[offset + filesz] = 0x5A
        struct.pack_into("<Q", data, ph + 32, grown)
    elif mode == "rename-symbol":
        at = symbol_entry(data, symtab, size, entsize, strtab, "worker_boot_sp")
        name_at = strtab + struct.unpack_from("<I", data, at)[0]
        data[name_at + len("worker_boot_s")] = ord("q")
    elif mode == "resize-setvar":
        at = symbol_entry(data, symtab, size, entsize, strtab, "worker_status")
        struct.pack_into("<Q", data, at + 16, 4)


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(name)s: %(message)s")
    if len(sys.argv) != 5 or sys.argv[1] not in LAWS:
        die(f"usage: MODE CAPDL WORKER_ELF OUT_DIR, MODE one of {', '.join(LAWS)}")
    mode = sys.argv[1]
    capdl_path, elf_path, out = (Path(arg) for arg in sys.argv[2:])
    capdl = json.loads(capdl_path.read_text())
    elf = bytearray(elf_path.read_bytes())
    before = (json.dumps(capdl, sort_keys=True), bytes(elf))
    mutate_capdl(mode, capdl)
    mutate_elf(mode, elf)
    after = (json.dumps(capdl, sort_keys=True), bytes(elf))
    if (mode == "control") != (before == after):
        die(
            f"{mode}: the edit {'changed' if mode == 'control' else 'did not change'} the inputs"
        )
    out.mkdir(parents=True, exist_ok=True)
    (out / "capdl.json").write_text(json.dumps(capdl))
    (out / "worker.elf").write_bytes(bytes(elf))
    log.info("%s: %s", mode, LAWS[mode] or "pass")


if __name__ == "__main__":
    main()

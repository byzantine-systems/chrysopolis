"""Hold an assembled image to the profile and capacity manifest it was built from.

Run inside every mkSel4Image build, so no image exists that fails it. Two
subcommands:

  sections   every config section the assembly patched holds the bytes an
             independent source gives, each section has exactly the owners the
             image's profile and fixture arguments imply, and no other
             patchable section moved. Writes image.json.
  report     Microkit's report.txt agrees with capacity.json: the frames the
             model counts exactly, its declared kernel and image figures as
             upper bounds, inside the SDK's memory. Writes
             capacity-measured.json.
  pool       the worker pool as the kernel loader will build it, read from
             Microkit's capdl.json, and the staged worker.elf (pool-writer to worker-elf). An
             image without a pool passes it trivially.

Exit status: 0 holds, 1 a law fails, 2 an input is malformed (an unknown
capDL kind, an object index out of range, a duplicate name, a truncated ELF).
Malformed input never passes.

Laws, each with the planted defect that kills it (image-gates-negative):

  section-owners owners    a section written twice, or by an owner the image does not
               imply, fails                     (a section patched twice)
  section-bytes bytes     each patched section equals its source: the sdfgen blob, the
               entries re-read from the ELFs, the channel ids re-derived from
               system-abi.json, the fixture re-encoded here
                                                (a blob written after its patch)
  profile-elfs profile   the owners and staged ELFs the profile implies are present,
               and only those, built with the SDK capacity.json names
                                                (the restart channels staged
                                                 under production, and an
                                                 SDK of another version)
  sdfgen-complete complete  every sdfgen row is patched once (one row skipped)
  untouched-sections untouched a patchable section nobody owns keeps the input ELF's bytes
                                                (an unrecorded write)
  frames-exact exact     RAM MR frames, MMIO frames and PD stack frames equal the
               manifest's mr_bytes, mmio_bytes and stack_bytes
                                                (one extra MR frame)
  kernel-objects kernel    kernel objects plus IPC buffers and the monitor's frames fit
               kernel_bytes                     (pd_kernel_bytes at 16 KiB)
  image-reserve image     the image file plus the ELF frames fit kernel_image_reserve
                                                (the reserve at 32 MiB)
  tcb-counts counts    one TCB per PD plus the monitor, every SDF PD has its TCB, and
               the report has the SDF's IRQs    (one TCB dropped)
  ram-placement placement every RAM object lies in the board's memory and no two overlap
                                                (an object past the end)
  base-total total     the measured base fits beside the reserved tiers
                                                (reserved tiers inflated)
  pool-writer writer    each slot page is mapped by exactly its worker and
               beam_server, at the ABI's addresses, one of them writing per
               the one-writer table, and each heap page by its worker alone
                                                (write set on a worker's
                                                 identity cap)
  pool-rights rights    every pool frame cap carries exactly its table's rights, cached,
               and no frame cap in the image grants or is writable and
               executable. seL4 maps ARM pages with read, write and execute
               only, so grant is held to the capDL as emitted, not as a live
               right                            (grant set on beam_server's
                                                 status cap)
  pool-identity identity  for slot k, slot_ids(k) is what the capDL holds: Root's TCB
               cap, the worker's fault badge, beam_server's notification badge
                                                (two Root TCB slots swapped)
  worker-elf worker    worker.elf has exactly one writable PT_LOAD, none writable and
               executable, its writable symbols are exactly the allowlist
               (exact sizes for every patched one), and its file-backed
               writable bytes are zero outside the patched symbols
                                                (PF_X on the writable
                                                 segment, a nonzero data
                                                 byte, a symbol renamed, a
                                                 setvar resized)

Object sizes come from the SDK's object_sizes.json, CNode sizes from
Microkit 2.3.0's PD_CAP_SIZE (512 slots) and PD_ROOT_CAP_SIZE (64), and the
report layout is Microkit 2.3.0's, so a missing heading, an unparsable row,
an unknown object type or an unclassified frame fails. Two checks keep the
sizes honest: ram-placement fails a size that is too large, and the packing check (each
class's most common spacing equals its size) one that is too small.
"""

import argparse
import collections
import functools
import hashlib
import importlib.util
import itertools
import json
import logging
import re
import struct
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path
from typing import Any, NoReturn

# Standard library only: the check runs under a bare python3. The format keeps
# the "check-image: <law>: <message>" lines the negative fixtures grep for.
log = logging.getLogger("check-image")

OBJECTS_HEADING = "# Kernel Objects Details: ID, Type, Name, Physical Address"
OBJECT_ROW = re.compile(
    r"^\t(\d+) - ([A-Za-z]+)(?:\((\d+) (KiB|MiB)\))?: '([^']+)' @ 0x([0-9a-f]+)$"
)
PD_CNODE_SLOTS = 512
PD_ROOT_CNODE_SLOTS = 64
# The minimum scheduling context Microkit allocates. object_sizes.json does not
# carry it, so the packing check holds it to the report.
SCHED_CONTEXT_BITS = 8
UNIT = {"KiB": 1 << 10, "MiB": 1 << 20}
FIXTURE_MAGIC = {
    "spec": b"SPECFIX1",
    "command": b"CMDFIX01",
    "pool": b"POOLFIX1",
    "clock": b"CLOCKFX1",
    "arena_zero": b"ARENAFX1",
    "arena_dump": b"ARENADMP",
}
FIXTURE_SECTION = {
    "spec": ".spec_fixture_config",
    "command": ".command_fixture_config",
    "pool": ".pool_fixture_config",
    "clock": ".clock_fixture_config",
    "arena": ".arena_fixture_config",
    "orch_boot": ".orchestrator_boot_config",
    "erts_args": ".erts_args_config",
}
BOOT_PROFILES = {"start": 0, "orch": 1}


def fail(law: str, message: str) -> NoReturn:
    log.error("%s: %s", law, message)
    sys.exit(1)


def phase_zero() -> Any:
    path = Path(__file__).with_name("capture-phase-zero-baseline.py")
    spec = importlib.util.spec_from_file_location("phase_zero", path)
    if spec is None or spec.loader is None:
        fail("setup", f"cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def write_json(path: Path, value: Any) -> None:
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


# ---- sections ---------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class Patch:
    owner: str
    elf: str
    section: str


def dump_section(elf: Path, section: str) -> bytes | None:
    with tempfile.TemporaryDirectory() as scratch:
        out = Path(scratch) / "section.bin"
        result = subprocess.run(
            [
                "llvm-objcopy",
                f"--dump-section={section}={out}",
                str(elf),
                str(Path(scratch) / "copy.elf"),
            ],
            check=False,
            capture_output=True,
        )
        if result.returncode != 0:
            return None
        return out.read_bytes()


def tool_output(command: list[str]) -> str:
    result = subprocess.run(command, check=False, capture_output=True, text=True)
    if result.returncode != 0:
        fail("section-bytes", f"{' '.join(command)} failed: {result.stderr.strip()}")
    return result.stdout


def elf_entry(elf: Path) -> int:
    text = tool_output(["llvm-readelf", "-h", str(elf)])
    match = re.search(r"Entry point address:\s*(0x[0-9a-fA-F]+)", text)
    if match is None:
        fail("section-bytes", f"{elf.name} has no entry point")
    return int(match.group(1), 16)


def elf_symbol(elf: Path, name: str) -> int:
    text = tool_output(["llvm-nm", str(elf)])
    for line in text.splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[2] == name:
            return int(parts[0], 16)
    fail("section-bytes", f"{elf.name} has no {name} symbol")


def read_record(path: Path) -> list[Patch]:
    patches = []
    for number, line in enumerate(path.read_text().splitlines(), 1):
        fields = line.split("\t")
        if len(fields) != 3:
            fail(
                "section-owners", f"{path.name}:{number}: expected owner, elf, section"
            )
        patches.append(Patch(*fields))
    return patches


@dataclass(frozen=True, slots=True)
class Expected:
    """What one section must end as: its writers in order, then its bytes."""

    owners: tuple[str, ...]
    data: bytes


Sections = dict[tuple[str, str], Expected]


def fixture_sections(fixtures: dict[str, Any], abi_tool: str | None) -> Sections:
    """The test fixtures beam_test.elf carries, each re-encoded here."""
    out: Sections = {}

    def put(name: str, data: bytes) -> None:
        out[("beam_server.elf", FIXTURE_SECTION[name])] = Expected(
            (f"fixture:{name}",), data
        )

    for name in ("spec", "command", "pool", "clock"):
        if fixtures.get(name):
            put(name, FIXTURE_MAGIC[name])
    if arena := fixtures.get("arena"):
        put("arena", FIXTURE_MAGIC[f"arena_{arena}"])
    if boot := fixtures.get("orch_boot"):
        version, profile = boot["version"], BOOT_PROFILES[boot["profile"]]
        put(
            "orch_boot",
            b"ORCHBOOT"
            + struct.pack("<III", version, profile, boot["safeBelow"])
            + bytes(12),
        )
    if flags := fixtures.get("erts_args"):
        if abi_tool is None:
            fail("section-bytes", "erts_args fixture without --abi-tool")
        with tempfile.TemporaryDirectory() as scratch:
            blob = Path(scratch) / "erts_args.bin"
            pairs = [f"{flag}={value}" for flag, value in sorted(flags.items())]
            tool_output([abi_tool, "erts-args", str(blob), *pairs])
            put("erts_args", blob.read_bytes())
    return out


def expected_sections(
    abi: dict[str, Any],
    manifest: dict[str, Any],
    fixtures: dict[str, Any],
    build: Path,
    cfg: Path,
    abi_tool: str | None,
) -> Sections:
    """Every section this image must patch, from sources the patcher does not use."""
    expected: Sections = {}
    for row in abi["config_sections"]:
        blob = cfg / row["blob"]
        if not blob.is_file():
            fail("sdfgen-complete", f"generated config blob {row['blob']} is missing")
        expected[(row["elf"], row["section"])] = Expected(
            ("sdfgen",), blob.read_bytes()
        )

    restart = abi["restart"]
    mask = sum(1 << child for child in set(manifest["root_children"]))
    entries = struct.pack(
        "<QQQ",
        elf_entry(build / "serial_driver.elf"),
        elf_symbol(build / "beam_server.elf", "_reset"),
        mask,
    )
    expected[("root.elf", restart["config_section"])] = Expected(
        ("restart-entry",), entries
    )

    affordances = set(manifest["affordances"])
    if "restart_debug" in affordances:
        absent = abi["microkit"]["absent_id"]
        peer = "fallback_peer" in affordances
        debug = [d["beam_debug_channel"] for d in abi["drivers"]]
        fault = [
            absent if peer and d["name"] == "timer" else d["beam_fault_channel"]
            for d in abi["drivers"]
        ]
        expected[("beam_server.elf", restart["pd_config_section"])] = Expected(
            ("profile:restart_debug",), bytes(debug + fault)
        )

    expected |= fixture_sections(fixtures, abi_tool)
    if corrupt := fixtures.get("corrupt"):
        key = (corrupt["elf"], corrupt["section"])
        if key not in expected or expected[key].owners != ("sdfgen",):
            fail(
                "section-owners", f"corrupt fixture on {key}, which sdfgen does not own"
            )
        damaged = bytearray(expected[key].data)
        damaged[0] = 0
        expected[key] = Expected(("sdfgen", "corrupt-fixture"), bytes(damaged))
    return expected


def patchable(abi: dict[str, Any]) -> set[str]:
    """Every section any owner may write, in any image."""
    restart = abi["restart"]
    return (
        {row["section"] for row in abi["config_sections"]}
        | {restart["config_section"], restart["pd_config_section"]}
        | set(FIXTURE_SECTION.values())
    )


def sections(args: argparse.Namespace) -> None:
    abi = json.loads(args.abi.read_text())
    manifest = json.loads((args.cfg / "capacity.json").read_text())
    fixtures = json.loads(args.fixtures)
    if manifest["profile"] != args.profile:
        fail(
            "profile-elfs",
            f"image profile {args.profile}, capacity.json says {manifest['profile']}",
        )
    if manifest["microkit"] != args.sdk_version:
        fail(
            "profile-elfs",
            f"SDK is {args.sdk_version}, capacity.json was made for {manifest['microkit']}",
        )

    # profile-elfs: the profile's ELFs are staged and in the SDF, and only those.
    sdf_pds = {
        element.attrib["name"]
        for element in ET.parse(args.cfg / "system.sdf")
        .getroot()
        .iter("protection_domain")
    }
    affordances = set(manifest["affordances"])
    for pd in ("crasher", "fallback_peer"):
        staged = (args.build / f"{pd}.elf").is_file()
        if (pd in affordances) != staged or (pd in affordances) != (pd in sdf_pds):
            fail(
                "profile-elfs",
                f"{pd}: affordance {pd in affordances}, staged {staged}, in SDF {pd in sdf_pds}",
            )
    # The pool is not an affordance: the manifest names its slot count, the
    # one worker ELF is staged exactly when that is nonzero, and the SDF
    # declares exactly worker0 .. worker<slots-1>.
    slots = manifest.get("pool_slots")
    # JSON gives Any: a bool is an int in Python, so it is refused by name.
    if not isinstance(slots, int) or isinstance(slots, bool) or slots < 0:
        fail(
            "profile-elfs",
            f"pool: capacity.json pool_slots is {slots!r}, not a slot count",
        )
    worker_staged = (args.build / abi["pool"]["elf"]).is_file()
    workers = {pd for pd in sdf_pds if pd.startswith("worker")}
    if (slots > 0) != worker_staged or workers != {f"worker{k}" for k in range(slots)}:
        fail(
            "profile-elfs",
            f"pool: {slots} slots, worker ELF staged {worker_staged}, "
            f"SDF workers {sorted(workers)}",
        )

    record = read_record(args.record)
    expected = expected_sections(
        abi, manifest, fixtures, args.build, args.cfg, args.abi_tool
    )

    # section-owners, profile-elfs and sdfgen-complete: the recorded writers of each section, in order, are
    # exactly the expected ones.
    written: dict[tuple[str, str], list[str]] = collections.defaultdict(list)
    for patch in record:
        written[(patch.elf, patch.section)].append(patch.owner)
    for key, owners in written.items():
        if key not in expected:
            # A profile's write in an image of another profile is a profile
            # disagreement, any other stray write an ownership one.
            law = (
                "profile-elfs"
                if any(o.startswith("profile:") for o in owners)
                else "section-owners"
            )
            fail(
                law,
                f"{key[0]} {key[1]} written by {owners}, which this image does not imply",
            )
        if tuple(owners) != expected[key].owners:
            fail(
                "section-owners",
                f"{key[0]} {key[1]} written by {owners}, expected {expected[key].owners}",
            )
    for key, want in expected.items():
        if key not in written:
            law = "sdfgen-complete" if want.owners == ("sdfgen",) else "profile-elfs"
            fail(law, f"{key[0]} {key[1]} was never patched (owner {want.owners[-1]})")

    # section-bytes: the final bytes equal the independent source.
    entries = []
    for (elf, section), want in sorted(expected.items()):
        got = dump_section(args.build / elf, section)
        if got is None:
            fail("section-bytes", f"{elf} has no {section} section")
        if got != want.data:
            fail(
                "section-bytes",
                f"{elf} {section} ({want.owners[-1]}) does not hold its source's bytes",
            )
        entries.append(
            {
                "elf": elf,
                "section": section,
                "owners": list(want.owners),
                "size": len(want.data),
                "sha256": sha256(want.data),
            }
        )

    # untouched-sections: a patchable section nobody owns here kept the input ELF's bytes.
    for elf_path in sorted(args.build.glob("*.elf")):
        pristine = args.pristine / elf_path.name
        if not pristine.is_file():
            continue
        for section in sorted(patchable(abi)):
            if (elf_path.name, section) in expected:
                continue
            before = dump_section(pristine, section)
            if before is None:
                continue
            if dump_section(elf_path, section) != before:
                fail(
                    "untouched-sections",
                    f"{elf_path.name} {section} changed with no owner",
                )

    write_json(
        args.out,
        {
            "profile": args.profile,
            "microkit": args.sdk_version,
            "affordances": sorted(affordances),
            "system_sdf_sha256": sha256((args.cfg / "system.sdf").read_bytes()),
            "capacity_json_sha256": sha256((args.cfg / "capacity.json").read_bytes()),
            "sections": entries,
        },
    )
    log.info("%d sections hold their sources, owners exact", len(entries))


# ---- report -----------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class KernelObject:
    kind: str
    name: str
    paddr: int
    size: int
    group: str


def object_size(
    kind: str, name: str, page: int | None, sizes: dict[str, int]
) -> tuple[int, str]:
    """An object's size in bytes and the class the packing check groups it in."""
    if kind == "Page":
        if page is None:
            fail("report", f"page {name} has no size")
        return page, f"page{page}"
    if kind == "CNode":
        slots = PD_ROOT_CNODE_SLOTS if name.endswith("_root") else PD_CNODE_SLOTS
        return slots << sizes["slot"], f"cnode{slots}"
    if kind == "PageTable":
        if name.startswith("pud_"):
            return 1 << sizes["vspace"], "vspace"
        return 1 << sizes["page_table"], "page_table"
    bits = {
        "TCB": sizes["tcb"],
        "Endpoint": sizes["endpoint"],
        "Notification": sizes["notification"],
        "Reply": sizes["reply"],
        "SchedContext": SCHED_CONTEXT_BITS,
    }
    if kind not in bits:
        fail("report", f"unknown kernel object type {kind} ({name})")
    return 1 << bits[kind], kind


def parse_objects(lines: list[str], sizes: dict[str, int]) -> list[KernelObject]:
    try:
        start = lines.index(OBJECTS_HEADING)
    except ValueError:
        fail(
            "report",
            f"Microkit 2.3.0 report layout changed, missing {OBJECTS_HEADING!r}",
        )
    objects = []
    for line in lines[start + 1 :]:
        if not line.strip():
            continue
        match = OBJECT_ROW.match(line)
        if match is None:
            fail("report", f"unparsable kernel object row {line!r}")
        _, kind, amount, unit, name, paddr = match.groups()
        page = int(amount) * UNIT[unit] if amount else None
        if (kind == "Page") != (page is not None):
            fail("report", f"page size on a non-page or missing on a page: {line!r}")
        size, group = object_size(kind, name, page, sizes)
        objects.append(KernelObject(kind, name, int(paddr, 16), size, group))
    if not objects:
        fail("report", "no kernel objects")
    return objects


def frame_class(name: str, pds: set[str]) -> str:
    if not name.startswith("frame_"):
        fail("report", f"page {name} is not a frame")
    rest = name.removeprefix("frame_")
    # mr_ first: the fatfs stack regions are MRs named like stacks.
    if rest.startswith("mr_"):
        return "mr"
    if rest.startswith("elf_"):
        return "elf"
    if rest.startswith("ipcbuf_") or rest == "monitor_stack":
        return "kernel"
    match = re.fullmatch(r"(.+)_stack_[0-9]+", rest)
    if match and match.group(1) in pds:
        return "stack"
    fail("report", f"frame {name} fits no class")


def report(args: argparse.Namespace) -> None:
    pz = phase_zero()
    manifest = json.loads(args.capacity.read_text())
    sizes = json.loads(args.sizes.read_text())
    memory = manifest["memory"]
    board = manifest["board"]
    ram_base, ram_end = board["ram_base"], board["ram_base"] + board["ram_size"]

    # The phase-zero parser fails closed on the IRQ, TCB and CNode sections.
    try:
        parsed = pz.parse_report(args.report)
    except pz.BaselineError as error:
        fail("report", str(error))
    lines = args.report.read_text().splitlines()
    objects = parse_objects(lines, sizes)

    root = ET.parse(args.sdf).getroot()
    pds = {element.attrib["name"] for element in root.iter("protection_domain")}
    sdf_irqs = sum(1 for _ in root.iter("irq"))

    totals: collections.Counter[str] = collections.Counter()
    counts: collections.Counter[str] = collections.Counter()
    in_ram: list[KernelObject] = []
    for obj in objects:
        counts[obj.kind] += 1
        kind = "objects"
        if obj.kind == "Page":
            kind = frame_class(obj.name, pds)
            # Only an MR may be a device's registers. Every other frame is RAM,
            # and ram-placement holds it there.
            if kind == "mr" and not ram_base <= obj.paddr < ram_end:
                kind = "mmio"
            counts[f"frame_{kind}"] += 1
        totals[kind] += obj.size
        if kind != "mmio":
            in_ram.append(obj)

    # Non-vacuity: every class the model counts is present.
    for need in (
        "frame_mr",
        "frame_stack",
        "frame_elf",
        "frame_kernel",
        "TCB",
        "SchedContext",
        "CNode",
        "PageTable",
        "Notification",
    ):
        if counts[need] == 0:
            fail("report", f"no {need} in the report, so a law would pass vacuously")

    # frames-exact: both sides count the same MRs and stacks at whole pages.
    for kind, key in (
        ("mr", "mr_bytes"),
        ("mmio", "mmio_bytes"),
        ("stack", "stack_bytes"),
    ):
        if totals[kind] != memory[key]:
            fail(
                "frames-exact",
                f"{totals[kind]} bytes of {kind} frames, capacity.json {key} is {memory[key]}",
            )

    # kernel-objects and image-reserve: the declared figures bound what was built.
    kernel = totals["objects"] + totals["kernel"]
    if kernel > memory["kernel_bytes"]:
        fail(
            "kernel-objects",
            f"kernel objects take {kernel} bytes, declared {memory['kernel_bytes']}",
        )
    image = args.image.stat().st_size + totals["elf"]
    if image > memory["kernel_image_reserve"]:
        fail(
            "image-reserve",
            f"image and ELF frames take {image} bytes, reserve {memory['kernel_image_reserve']}",
        )

    # tcb-counts: one TCB per PD plus the monitor, and the SDF's IRQs.
    tcb_names = {obj.name for obj in objects if obj.kind == "TCB"}
    if {tcb["name"] for tcb in parsed["tcbs"]} != tcb_names:
        fail("tcb-counts", "the TCB section and the object list disagree")
    if counts["TCB"] != manifest["base"]["pds"] + 1:
        fail(
            "tcb-counts",
            f"{counts['TCB']} TCBs for {manifest['base']['pds']} PDs and the monitor",
        )
    missing = sorted(pd for pd in pds if f"tcb_{pd}" not in tcb_names)
    if missing:
        fail("tcb-counts", f"no TCB for {missing}")
    report_irqs = sum(1 for line in lines if re.match(r"^\t- IRQ: '", line))
    if report_irqs != sdf_irqs:
        fail("tcb-counts", f"report has {report_irqs} IRQs, system.sdf {sdf_irqs}")

    # ram-placement: inside the board's memory and disjoint. Device frames sit outside RAM.
    in_ram.sort(key=lambda obj: obj.paddr)
    for obj in in_ram:
        if not ram_base <= obj.paddr or obj.paddr + obj.size > ram_end:
            where = f"{obj.paddr:#x}+{obj.size:#x}"
            fail(
                "ram-placement",
                f"{obj.name} at {where} is outside [{ram_base:#x}, {ram_end:#x})",
            )
    for before, after in itertools.pairwise(in_ram):
        if before.paddr + before.size > after.paddr:
            fail(
                "ram-placement",
                f"{before.name} ({before.size:#x} at {before.paddr:#x}) overlaps {after.name}",
            )

    # Packing: each class's most common spacing is its size, so no size is too small.
    groups: dict[str, list[int]] = collections.defaultdict(list)
    for obj in objects:
        groups[obj.group].append(obj.paddr)
    sized = {obj.group: obj.size for obj in objects}
    for group, addresses in groups.items():
        addresses.sort()
        gaps = collections.Counter(
            b - a for a, b in itertools.pairwise(addresses) if b > a
        )
        spacing = gaps.most_common(1)[0][0] if gaps else sized[group]
        if spacing != sized[group]:
            fail(
                "report",
                f"{group} objects sit {spacing:#x} apart, the size table says {sized[group]:#x}",
            )

    # base-total: the measured base fits beside the reserved tiers.
    base = totals["mr"] + totals["stack"] + kernel
    room = manifest["limit"]["memory_bytes"] - manifest["reserved"]["memory_bytes"]
    if base > room:
        fail(
            "base-total",
            f"measured base {base} bytes, room beside the reserved tiers {room}",
        )

    def slack(measured: int, declared: int) -> dict[str, int]:
        return {
            "measured": measured,
            "declared": declared,
            "slack": declared - measured,
        }

    write_json(
        args.out,
        {
            "profile": manifest["profile"],
            "mr_bytes": slack(totals["mr"], memory["mr_bytes"]),
            "mmio_bytes": slack(totals["mmio"], memory["mmio_bytes"]),
            "stack_bytes": slack(totals["stack"], memory["stack_bytes"]),
            "kernel_bytes": slack(kernel, memory["kernel_bytes"]),
            "kernel_image_reserve": slack(image, memory["kernel_image_reserve"]),
            "base_bytes": slack(base, room),
            "objects": dict(
                sorted(
                    (kind, n)
                    for kind, n in counts.items()
                    if not kind.startswith("frame_")
                )
            ),
        },
    )
    log.info(
        "%s: kernel %d/%d, image %d/%d, base %d/%d",
        manifest["profile"],
        kernel,
        memory["kernel_bytes"],
        image,
        memory["kernel_image_reserve"],
        base,
        room,
    )


def malformed(what: str, message: str) -> NoReturn:
    log.error("%s: malformed: %s", what, message)
    sys.exit(2)


# --- the capDL model ---------------------------------------------------------


@dataclass(frozen=True)
class FrameMap:
    """One Frame cap in a vspace: where, which frame, and its attributes."""

    vaddr: int
    frame: int
    read: bool
    write: bool
    grant: bool
    grant_reply: bool
    cached: bool
    executable: bool


# The cap kinds Microkit 2.3.0 emits for this board. Anything else is new
# output this model has not been checked against, so it is malformed input.
CAP_KINDS = {
    "ArmIrqHandler",
    "CNode",
    "Endpoint",
    "Frame",
    "Notification",
    "PageTable",
    "Reply",
    "SchedContext",
    "Tcb",
}


class Capdl:
    """capdl.json's objects by array index, the only key caps use. A
    duplicate name, an index out of range or an unknown cap kind is
    malformed input, never skipped."""

    def __init__(self, raw: Any, space: dict[str, Any]) -> None:
        objects = raw.get("objects") if isinstance(raw, dict) else None
        if not isinstance(objects, list):
            malformed("capdl", "no objects list")
        self.objects: list[dict[str, Any]] = objects
        self.index: dict[str, int] = {}
        for i, obj in enumerate(self.objects):
            name = obj.get("name")
            if not isinstance(name, str):
                malformed("capdl", f"object {i} has no name")
            if name in self.index:
                malformed("capdl", f"two objects are named {name}")
            self.index[name] = i
        self.root_bits: int = space["vspace_index_bits"]
        self.table_bits: int = space["page_table_index_bits"]
        self.user_top: int = space["vspace_user_top"]

    def kind(self, i: int) -> str:
        if not 0 <= i < len(self.objects):
            malformed("capdl", f"object index {i} is out of range")
        body = self.objects[i]["object"]
        return body if isinstance(body, str) else next(iter(body))

    def body(self, i: int) -> dict[str, Any]:
        obj = self.objects[i]["object"]
        if isinstance(obj, str):
            return {}
        body: dict[str, Any] = next(iter(obj.values()))
        return body

    def field(self, i: int, key: str) -> Any:
        """A required field of object i's body: missing is malformed."""
        body = self.body(i)
        if key not in body:
            malformed("capdl", f"{self.objects[i]['name']} has no {key}")
        return body[key]

    def named(self, name: str) -> int:
        if name not in self.index:
            malformed("capdl", f"no object named {name}")
        return self.index[name]

    def slots(self, i: int) -> list[tuple[int, str, dict[str, Any]]]:
        """(slot, cap kind, cap body) for each slot of object i."""
        out = []
        for entry in self.body(i).get("slots", []):
            try:
                slot, cap = entry["slot"], entry["cap"]
                ((kind, capbody),) = cap.items()
            except (KeyError, TypeError, ValueError, AttributeError):
                malformed(
                    "capdl", f"{self.objects[i]['name']} has a malformed slot {entry!r}"
                )
            if not isinstance(slot, int) or not isinstance(capbody, dict):
                malformed(
                    "capdl", f"{self.objects[i]['name']} has a malformed slot {entry!r}"
                )
            if kind not in CAP_KINDS:
                malformed(
                    "capdl",
                    f"{self.objects[i]['name']} holds an unknown cap kind {kind}",
                )
            if "object" in capbody:
                self.kind(capbody["object"])
            out.append((slot, kind, capbody))
        return out

    def slot(self, i: int, slot: int) -> tuple[str, dict[str, Any]] | None:
        for at, kind, capbody in self.slots(i):
            if at == slot:
                return kind, capbody
        return None

    def vspace(self, pd: str) -> list[FrameMap]:
        """Every frame mapped in pd's vspace, with its virtual address. The
        root is the one PageTable cap in the TCB's slots, and each level's
        index width comes from the SDK's address space constants."""
        tcb = self.named(f"tcb_{pd}")
        roots = [c["object"] for _, kind, c in self.slots(tcb) if kind == "PageTable"]
        if len(roots) != 1:
            malformed("capdl", f"tcb_{pd} holds {len(roots)} page table caps, not one")
        root = roots[0]
        root_level = self.field(root, "level")
        span = self.user_top.bit_length() - 12 - self.root_bits
        if span % self.table_bits != 0:
            malformed(
                "capdl", f"user top {self.user_top:#x} is no whole number of levels"
            )
        leaf = root_level + span // self.table_bits
        out: list[FrameMap] = []
        seen: set[int] = set()

        def walk(table: int, base: int) -> None:
            if table in seen:
                malformed(
                    "capdl", f"{pd}'s page tables loop at {self.objects[table]['name']}"
                )
            seen.add(table)
            level = self.field(table, "level")
            bits = self.root_bits if table == root else self.table_bits
            shift = 12 + self.table_bits * (leaf - level)
            for slot, kind, cap in self.slots(table):
                if not 0 <= slot < 1 << bits:
                    malformed(
                        "capdl",
                        f"{self.objects[table]['name']} slot {slot} is past {bits} bits",
                    )
                vaddr = base | slot << shift
                if kind == "PageTable":
                    walk(cap["object"], vaddr)
                elif kind == "Frame":
                    # Every attribute is required: a missing one must not
                    # read as the safe value.
                    try:
                        frame, rights = cap["object"], cap["rights"]
                        access = (
                            rights["read"],
                            rights["write"],
                            rights["grant"],
                            rights["grant_reply"],
                        )
                        cached, executable = cap["cached"], cap["executable"]
                    except (KeyError, TypeError):
                        malformed(
                            "capdl",
                            f"{self.objects[table]['name']} slot {slot} has a malformed frame cap",
                        )
                    if self.field(frame, "size_bits") != shift:
                        malformed(
                            "capdl",
                            f"{self.objects[frame]['name']} is mapped where a {shift}-bit page goes",
                        )
                    out.append(FrameMap(vaddr, frame, *access, cached, executable))
                else:
                    malformed(
                        "capdl", f"{self.objects[table]['name']} maps a {kind} cap"
                    )

        walk(root, 0)
        return out


@functools.cache
def header_lines(header: Path) -> tuple[str, ...]:
    return tuple(header.read_text().splitlines())


def microkit_define(header: Path, name: str) -> int:
    """A numeric #define from the SDK's microkit.h, as check-restart-topology
    reads it, so both gates use one source."""
    for line in header_lines(header):
        parts = line.split()
        if len(parts) >= 3 and parts[0] == "#define" and parts[1] == name:
            try:
                return int(parts[2], 0)
            except ValueError:
                malformed("microkit.h", f"{name} is '{parts[2]}', not a number")
    malformed("microkit.h", f"{header} does not define {name}")


# One-writer table: (page, ABI region, worker writes, beam_server writes).
POOL_PAGES = (
    ("identity", ("identity",), False, True),
    ("status", ("status",), True, False),
    ("request", ("transport", "request"), False, True),
    ("completion", ("transport", "completion"), True, False),
)
# Microkit's fault badge bit for a child's fault endpoint (FAULT_BADGE, 1 << 62).
FAULT_BADGE = 1 << 62


@dataclass(frozen=True)
class SlotIds:
    """Everything that names slot k, from one function of k."""

    pd: str
    child: int
    root_tcb_slot: int
    fault_badge: int
    beam_channel: int
    beam_notify_slot: int
    worker_notify_badge: int


def slot_ids(abi: dict[str, Any], header: Path, k: int) -> SlotIds:
    pool = abi["pool"]
    child = pool["child_base"] + k
    channel = pool["transport"]["beam_channel_base"] + k
    return SlotIds(
        pd=f"worker{k}",
        child=child,
        root_tcb_slot=microkit_define(header, "BASE_TCB_CAP") + child,
        fault_badge=FAULT_BADGE | child,
        beam_channel=channel,
        beam_notify_slot=microkit_define(header, "BASE_OUTPUT_NOTIFICATION_CAP")
        + channel,
        worker_notify_badge=1 << pool["transport"]["worker_channel"],
    )


def region(pool: dict[str, Any], path: tuple[str, ...]) -> dict[str, Any]:
    node = pool
    for key in path:
        node = node[key]
    return node


def check_pool_capdl(
    capdl: Capdl, abi: dict[str, Any], header: Path, slots: int
) -> None:
    pool = abi["pool"]
    stride = pool["beam_window_stride"]
    pds = [n[len("tcb_") :] for n in capdl.index if n.startswith("tcb_")]
    maps = {pd: capdl.vspace(pd) for pd in pds}

    # pool-writer, image-wide: no CNode holds a frame cap. A PD holding one could map
    # the page again with rights of its own choosing, or read its physical
    # address, past the one-writer table the mappings below are held to.
    for name, i in capdl.index.items():
        if capdl.kind(i) == "CNode":
            for slot, kind, cap in capdl.slots(i):
                if kind == "Frame":
                    fail(
                        "pool-writer",
                        f"{name} slot {slot} holds a frame cap to {capdl.objects[cap['object']]['name']}",
                    )

    # pool-rights, image-wide: no frame cap grants, none is writable and executable.
    for pd, frames in maps.items():
        for f in frames:
            if f.grant or f.grant_reply:
                fail(
                    "pool-rights",
                    f"{pd} maps {capdl.objects[f.frame]['name']} with grant rights",
                )
            if f.write and f.executable:
                fail(
                    "pool-rights",
                    f"{pd} maps {capdl.objects[f.frame]['name']} writable and executable",
                )

    holders: dict[int, list[tuple[str, FrameMap]]] = collections.defaultdict(list)
    for pd, frames in maps.items():
        for f in frames:
            holders[f.frame].append((pd, f))

    for k in range(slots):
        ids = slot_ids(abi, header, k)
        for name, path, worker_writes, beam_writes in POOL_PAGES:
            r = region(pool, path)
            frame = capdl.named(f"frame_mr_{ids.pd}_{name}_000000000")
            got = sorted(holders[frame], key=lambda h: h[0])
            want = {
                ids.pd: (r["worker_vaddr"], worker_writes),
                "beam_server": (r["beam_base_vaddr"] + k * stride, beam_writes),
            }
            if sorted(pd for pd, _ in got) != sorted(want):
                fail(
                    "pool-writer",
                    f"{ids.pd}_{name} is mapped by {[pd for pd, _ in got]}, not {sorted(want)}",
                )
            for pd, f in got:
                vaddr, writes = want[pd]
                if f.vaddr != vaddr:
                    fail(
                        "pool-writer",
                        f"{pd} maps {ids.pd}_{name} at {f.vaddr:#x}, not {vaddr:#x}",
                    )
                if f.write != writes:
                    fail(
                        "pool-writer",
                        f"{pd} maps {ids.pd}_{name} with write {f.write}, the table says {writes}",
                    )
                if not (f.read and f.cached and not f.executable):
                    fail(
                        "pool-rights",
                        f"{pd} maps {ids.pd}_{name} with read {f.read}, cached {f.cached}, executable {f.executable}",
                    )
        # Heap frames in name order, each at exactly the address the one
        # before it ends.
        prefix = f"frame_mr_{ids.pd}_heap_"
        heap = sorted((n, i) for n, i in capdl.index.items() if n.startswith(prefix))
        if not heap:
            malformed("capdl", f"{ids.pd} has no heap frames")
        vaddr = pool["heap"]["worker_vaddr"]
        for order, (name, frame) in enumerate(heap):
            if name != f"{prefix}{order:09d}":
                malformed("capdl", f"{ids.pd}'s heap frames skip to {name}")
            got = holders[frame]
            if [pd for pd, _ in got] != [ids.pd]:
                fail(
                    "pool-writer",
                    f"{name} is mapped by {[pd for pd, _ in got]}, not {ids.pd} alone",
                )
            f = got[0][1]
            if f.vaddr != vaddr:
                fail(
                    "pool-writer",
                    f"{ids.pd} maps {name} at {f.vaddr:#x}, not {vaddr:#x}",
                )
            if not (f.read and f.write and f.cached and not f.executable):
                fail(
                    "pool-rights",
                    f"{ids.pd} maps {name} with read {f.read}, write {f.write}, "
                    f"cached {f.cached}, executable {f.executable}",
                )
            vaddr += 1 << capdl.field(frame, "size_bits")

        # pool-identity: what names slot k, as slot_ids(k) says.
        tcb = capdl.named(f"tcb_{ids.pd}")
        held = capdl.slot(capdl.named("cnode_root"), ids.root_tcb_slot)
        if held != ("Tcb", {"object": tcb}):
            fail(
                "pool-identity",
                f"cnode_root slot {ids.root_tcb_slot} holds {held}, not tcb_{ids.pd}",
            )
        fault = capdl.slot(capdl.named(f"cnode_{ids.pd}"), 2)
        if (
            fault is None
            or fault[0] != "Endpoint"
            or fault[1].get("badge") != ids.fault_badge
        ):
            fail(
                "pool-identity",
                f"cnode_{ids.pd} slot 2 holds {fault}, not ep_root with badge {ids.fault_badge:#x}",
            )
        notify = capdl.slot(capdl.named("cnode_beam_server"), ids.beam_notify_slot)
        want_ntfn = capdl.named(f"ntfn_{ids.pd}")
        if (
            notify is None
            or notify[0] != "Notification"
            or notify[1].get("object") != want_ntfn
            or notify[1].get("badge") != ids.worker_notify_badge
        ):
            fail(
                "pool-identity",
                f"cnode_beam_server slot {ids.beam_notify_slot} holds {notify}, not ntfn_{ids.pd} with badge {ids.worker_notify_badge}",
            )


# --- the worker ELF ----------------------------------------------------------

PT_LOAD = 1
PF_X, PF_W = 1, 2
SHT_SYMTAB = 2
SHN_UNDEF, SHN_LORESERVE = 0, 0xFF00
# libmicrokit's globals the Microkit tool patches, with their sizes.
MICROKIT_PATCHED = {
    "__sel4_ipc_buffer": 8,
    "microkit_name": 64,
    "microkit_passive": 1,
    "microkit_have_signal": 1,
    "microkit_signal_cap": 8,
    "microkit_signal_msg": 8,
    "microkit_irqs": 8,
    "microkit_notifications": 8,
    "microkit_pps": 8,
    "microkit_ioports": 8,
}
# The worker's own writable state: its entry stack pointer and its machine,
# whose size follows the worker's code and so is held only by presence.
WORKER_OWN = {"worker_boot_sp": 8, "state": None}


@dataclass(frozen=True)
class Segment:
    offset: int
    vaddr: int
    filesz: int
    memsz: int
    flags: int


def take(data: bytes, offset: int, size: int, what: str) -> bytes:
    if offset < 0 or size < 0 or offset + size > len(data):
        malformed(
            "worker.elf",
            f"{what} at {offset}+{size} lies past the file's {len(data)} bytes",
        )
    return data[offset : offset + size]


def elf_segments_and_symbols(
    data: bytes,
) -> tuple[list[Segment], list[tuple[str, int, int]]]:
    """Program headers and defined, sized symbols of a little-endian ELF64."""
    if take(data, 0, 6, "ident") != b"\x7fELF\x02\x01":
        malformed("worker.elf", "not a little-endian ELF64")
    (phoff, shoff) = struct.unpack_from("<QQ", take(data, 32, 16, "header"))
    (phentsize, phnum, shentsize, shnum) = struct.unpack_from(
        "<HHHH", take(data, 54, 8, "header")
    )
    segments = []
    for i in range(phnum):
        ph = take(data, phoff + i * phentsize, 56, f"program header {i}")
        kind, flags, offset, vaddr, _, filesz, memsz, _ = struct.unpack("<IIQQQQQQ", ph)
        if kind == PT_LOAD:
            take(data, offset, filesz, f"segment {i}")
            segments.append(Segment(offset, vaddr, filesz, memsz, flags))
    symbols: list[tuple[str, int, int]] = []
    for i in range(shnum):
        sh = take(data, shoff + i * shentsize, 64, f"section header {i}")
        _, kind, _, _, offset, size, link, _, _, entsize = struct.unpack(
            "<IIQQQQIIQQ", sh
        )
        if kind != SHT_SYMTAB:
            continue
        strtab = take(data, shoff + link * shentsize, 64, "string table header")
        str_off, str_size = struct.unpack_from("<QQ", strtab, 24)
        names = take(data, str_off, str_size, "string table")
        table = take(data, offset, size, "symbol table")
        for at in range(0, size - size % max(entsize, 1), max(entsize, 24)):
            name_at, _, _, shndx, value, sym_size = struct.unpack_from(
                "<IBBHQQ", table, at
            )
            if shndx == SHN_UNDEF or shndx >= SHN_LORESERVE or sym_size == 0:
                continue
            end = names.find(b"\0", name_at)
            if end < 0:
                malformed("worker.elf", f"symbol name at {name_at} is unterminated")
            symbols.append((names[name_at:end].decode(), value, sym_size))
    return segments, symbols


def check_worker_elf(path: Path, abi: dict[str, Any]) -> None:
    data = path.read_bytes()
    segments, symbols = elf_segments_and_symbols(data)
    for s in segments:
        if s.flags & PF_W and s.flags & PF_X:
            fail(
                "worker-elf",
                f"worker.elf has a writable and executable segment at {s.vaddr:#x}",
            )
    writable = [s for s in segments if s.flags & PF_W]
    if len(writable) != 1:
        fail(
            "worker-elf",
            f"worker.elf has {len(writable)} writable PT_LOAD segments, not one",
        )
    seg = writable[0]
    inside = [
        (n, v, z) for n, v, z in symbols if seg.vaddr <= v < seg.vaddr + seg.memsz
    ]
    names = [n for n, _, _ in inside]
    if len(set(names)) != len(names):
        fail(
            "worker-elf",
            f"worker.elf names a writable symbol twice: {sorted(n for n in set(names) if names.count(n) > 1)}",
        )
    pool = abi["pool"]
    setvars = {region(pool, path)["worker_setvar"]: 8 for _, path, _, _ in POOL_PAGES}
    setvars[pool["heap"]["setvar"]] = 8
    allowed: dict[str, int | None] = {**MICROKIT_PATCHED, **setvars, **WORKER_OWN}
    got = {n: z for n, _, z in inside}
    if set(got) != set(allowed):
        fail(
            "worker-elf",
            f"worker.elf writable symbols differ: extra {sorted(set(got) - set(allowed))}, missing {sorted(set(allowed) - set(got))}",
        )
    for name, size in allowed.items():
        if size is not None and got[name] != size:
            fail("worker-elf", f"worker.elf {name} is {got[name]} bytes, not {size}")
    patched = [(v, z) for n, v, z in inside if n in MICROKIT_PATCHED or n in setvars]
    image = data[seg.offset : seg.offset + seg.filesz]
    for i, byte in enumerate(image):
        at = seg.vaddr + i
        if byte != 0 and not any(v <= at < v + z for v, z in patched):
            fail(
                "worker-elf",
                f"worker.elf has a nonzero initialised byte at {at:#x} outside the patched symbols",
            )


def read_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError) as error:
        malformed(path.name, str(error))


def pool(args: argparse.Namespace) -> None:
    manifest = read_json(args.capacity)
    slots = manifest.get("pool_slots", 0)
    if not isinstance(slots, int) or isinstance(slots, bool) or slots < 0:
        malformed("capacity.json", f"pool_slots is {slots!r}")
    if slots == 0:
        log.info("pool: no pool in %s", manifest.get("profile"))
        return
    abi = read_json(args.abi)
    space = read_json(args.board_dir / "address_space_constants.json")
    header = args.board_dir / "include" / "microkit.h"
    if not header.is_file():
        malformed("microkit.h", f"{header} is missing")
    if not args.worker.is_file():
        malformed("worker.elf", f"{args.worker} is missing")
    capdl = Capdl(read_json(args.capdl), space)
    check_pool_capdl(capdl, abi, header, slots)
    check_worker_elf(args.worker, abi)
    log.info("pool: %d slots hold every pool rule", slots)


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(name)s: %(message)s")
    parser = argparse.ArgumentParser(prog="check-image")
    sub = parser.add_subparsers(dest="command", required=True)
    s = sub.add_parser("sections")
    s.add_argument("--build", type=Path, required=True)
    s.add_argument("--pristine", type=Path, required=True)
    s.add_argument("--cfg", type=Path, required=True)
    s.add_argument("--abi", type=Path, required=True)
    s.add_argument("--record", type=Path, required=True)
    s.add_argument("--profile", required=True)
    s.add_argument("--sdk-version", required=True)
    s.add_argument("--fixtures", required=True)
    s.add_argument("--abi-tool")
    s.add_argument("--out", type=Path, required=True)
    r = sub.add_parser("report")
    r.add_argument("--report", type=Path, required=True)
    r.add_argument("--capacity", type=Path, required=True)
    r.add_argument("--image", type=Path, required=True)
    r.add_argument("--sizes", type=Path, required=True)
    r.add_argument("--sdf", type=Path, required=True)
    r.add_argument("--out", type=Path, required=True)
    q = sub.add_parser("pool")
    q.add_argument("--capdl", type=Path, required=True)
    q.add_argument("--capacity", type=Path, required=True)
    q.add_argument("--abi", type=Path, required=True)
    q.add_argument("--board-dir", type=Path, required=True)
    q.add_argument("--worker", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "sections":
        sections(args)
    elif args.command == "report":
        report(args)
    else:
        pool(args)


if __name__ == "__main__":
    main()

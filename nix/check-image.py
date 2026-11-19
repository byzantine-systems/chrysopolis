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

Laws, each with the planted defect that kills it (image-gates-negative):

  S1 owners    a section written twice, or by an owner the image does not
               imply, fails                     (a section patched twice)
  S2 bytes     each patched section equals its source: the sdfgen blob, the
               entries re-read from the ELFs, the channel ids re-derived from
               system-abi.json, the fixture re-encoded here
                                                (a blob written after its patch)
  S3 profile   the owners and staged ELFs the profile implies are present,
               and only those, built with the SDK capacity.json names
                                                (the restart channels staged
                                                 under production, and an
                                                 SDK of another version)
  S4 complete  every sdfgen row is patched once (one row skipped)
  S5 untouched a patchable section nobody owns keeps the input ELF's bytes
                                                (an unrecorded write)
  F1 exact     RAM MR frames, MMIO frames and PD stack frames equal the
               manifest's mr_bytes, mmio_bytes and stack_bytes
                                                (one extra MR frame)
  F2 kernel    kernel objects plus IPC buffers and the monitor's frames fit
               kernel_bytes                     (pd_kernel_bytes at 16 KiB)
  F3 image     the image file plus the ELF frames fit kernel_image_reserve
                                                (the reserve at 32 MiB)
  F4 counts    one TCB per PD plus the monitor, every SDF PD has its TCB, and
               the report has the SDF's IRQs    (one TCB dropped)
  F5 placement every RAM object lies in the board's memory and no two overlap
                                                (an object past the end)
  F6 total     the measured base fits beside the reserved tiers
                                                (reserved tiers inflated)

Object sizes come from the SDK's object_sizes.json, CNode sizes from
Microkit 2.3.0's PD_CAP_SIZE (512 slots) and PD_ROOT_CAP_SIZE (64), and the
report layout is Microkit 2.3.0's, so a missing heading, an unparsable row,
an unknown object type or an unclassified frame fails. Two checks keep the
sizes honest: F5 fails a size that is too large, and the packing check (each
class's most common spacing equals its size) one that is too small.
"""

import argparse
import collections
import hashlib
import importlib.util
import itertools
import json
import re
import struct
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path
from typing import Any, NoReturn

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
    "arena_zero": b"ARENAFX1",
    "arena_dump": b"ARENADMP",
}
FIXTURE_SECTION = {
    "spec": ".spec_fixture_config",
    "command": ".command_fixture_config",
    "arena": ".arena_fixture_config",
    "orch_boot": ".orchestrator_boot_config",
    "erts_args": ".erts_args_config",
}
BOOT_PROFILES = {"start": 0, "orch": 1}


def fail(law: str, message: str) -> NoReturn:
    print(f"check-image: {law}: {message}", file=sys.stderr)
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
        fail("S2", f"{' '.join(command)} failed: {result.stderr.strip()}")
    return result.stdout


def elf_entry(elf: Path) -> int:
    text = tool_output(["llvm-readelf", "-h", str(elf)])
    match = re.search(r"Entry point address:\s*(0x[0-9a-fA-F]+)", text)
    if match is None:
        fail("S2", f"{elf.name} has no entry point")
    return int(match.group(1), 16)


def elf_symbol(elf: Path, name: str) -> int:
    text = tool_output(["llvm-nm", str(elf)])
    for line in text.splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[2] == name:
            return int(parts[0], 16)
    fail("S2", f"{elf.name} has no {name} symbol")


def read_record(path: Path) -> list[Patch]:
    patches = []
    for number, line in enumerate(path.read_text().splitlines(), 1):
        fields = line.split("\t")
        if len(fields) != 3:
            fail("S1", f"{path.name}:{number}: expected owner, elf, section")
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

    for name in ("spec", "command"):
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
            fail("S2", "erts_args fixture without --abi-tool")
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
            fail("S4", f"generated config blob {row['blob']} is missing")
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
            fail("S1", f"corrupt fixture on {key}, which sdfgen does not own")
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
            "S3",
            f"image profile {args.profile}, capacity.json says {manifest['profile']}",
        )
    if manifest["microkit"] != args.sdk_version:
        fail(
            "S3",
            f"SDK is {args.sdk_version}, capacity.json was made for {manifest['microkit']}",
        )

    # S3: the profile's ELFs are staged and in the SDF, and only those.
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
                "S3",
                f"{pd}: affordance {pd in affordances}, staged {staged}, in SDF {pd in sdf_pds}",
            )

    record = read_record(args.record)
    expected = expected_sections(
        abi, manifest, fixtures, args.build, args.cfg, args.abi_tool
    )

    # S1, S3 and S4: the recorded writers of each section, in order, are
    # exactly the expected ones.
    written: dict[tuple[str, str], list[str]] = collections.defaultdict(list)
    for patch in record:
        written[(patch.elf, patch.section)].append(patch.owner)
    for key, owners in written.items():
        if key not in expected:
            # A profile's write in an image of another profile is a profile
            # disagreement, any other stray write an ownership one.
            law = "S3" if any(o.startswith("profile:") for o in owners) else "S1"
            fail(
                law,
                f"{key[0]} {key[1]} written by {owners}, which this image does not imply",
            )
        if tuple(owners) != expected[key].owners:
            fail(
                "S1",
                f"{key[0]} {key[1]} written by {owners}, expected {expected[key].owners}",
            )
    for key, want in expected.items():
        if key not in written:
            law = "S4" if want.owners == ("sdfgen",) else "S3"
            fail(law, f"{key[0]} {key[1]} was never patched (owner {want.owners[-1]})")

    # S2: the final bytes equal the independent source.
    entries = []
    for (elf, section), want in sorted(expected.items()):
        got = dump_section(args.build / elf, section)
        if got is None:
            fail("S2", f"{elf} has no {section} section")
        if got != want.data:
            fail(
                "S2",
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

    # S5: a patchable section nobody owns here kept the input ELF's bytes.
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
                fail("S5", f"{elf_path.name} {section} changed with no owner")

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
    print(f"check-image: {len(entries)} sections hold their sources, owners exact")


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
            # and F5 holds it there.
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

    # F1: both sides count the same MRs and stacks at whole pages.
    for kind, key in (
        ("mr", "mr_bytes"),
        ("mmio", "mmio_bytes"),
        ("stack", "stack_bytes"),
    ):
        if totals[kind] != memory[key]:
            fail(
                "F1",
                f"{totals[kind]} bytes of {kind} frames, capacity.json {key} is {memory[key]}",
            )

    # F2 and F3: the declared figures bound what was built.
    kernel = totals["objects"] + totals["kernel"]
    if kernel > memory["kernel_bytes"]:
        fail(
            "F2",
            f"kernel objects take {kernel} bytes, declared {memory['kernel_bytes']}",
        )
    image = args.image.stat().st_size + totals["elf"]
    if image > memory["kernel_image_reserve"]:
        fail(
            "F3",
            f"image and ELF frames take {image} bytes, reserve {memory['kernel_image_reserve']}",
        )

    # F4: one TCB per PD plus the monitor, and the SDF's IRQs.
    tcb_names = {obj.name for obj in objects if obj.kind == "TCB"}
    if {tcb["name"] for tcb in parsed["tcbs"]} != tcb_names:
        fail("F4", "the TCB section and the object list disagree")
    if counts["TCB"] != manifest["base"]["pds"] + 1:
        fail(
            "F4",
            f"{counts['TCB']} TCBs for {manifest['base']['pds']} PDs and the monitor",
        )
    missing = sorted(pd for pd in pds if f"tcb_{pd}" not in tcb_names)
    if missing:
        fail("F4", f"no TCB for {missing}")
    report_irqs = sum(1 for line in lines if re.match(r"^\t- IRQ: '", line))
    if report_irqs != sdf_irqs:
        fail("F4", f"report has {report_irqs} IRQs, system.sdf {sdf_irqs}")

    # F5: inside the board's memory and disjoint. Device frames sit outside RAM.
    in_ram.sort(key=lambda obj: obj.paddr)
    for obj in in_ram:
        if not ram_base <= obj.paddr or obj.paddr + obj.size > ram_end:
            where = f"{obj.paddr:#x}+{obj.size:#x}"
            fail(
                "F5", f"{obj.name} at {where} is outside [{ram_base:#x}, {ram_end:#x})"
            )
    for before, after in itertools.pairwise(in_ram):
        if before.paddr + before.size > after.paddr:
            fail(
                "F5",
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

    # F6: the measured base fits beside the reserved tiers.
    base = totals["mr"] + totals["stack"] + kernel
    room = manifest["limit"]["memory_bytes"] - manifest["reserved"]["memory_bytes"]
    if base > room:
        fail("F6", f"measured base {base} bytes, room beside the reserved tiers {room}")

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
    print(
        f"check-image: {manifest['profile']}: kernel {kernel}/{memory['kernel_bytes']}, "
        f"image {image}/{memory['kernel_image_reserve']}, base {base}/{room}"
    )


def main() -> None:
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
    args = parser.parse_args()
    if args.command == "sections":
        sections(args)
    else:
        report(args)


if __name__ == "__main__":
    main()

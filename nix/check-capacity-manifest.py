"""Hold gen-sdf's capacity manifests to the generated SDFs they describe.

The SDF is parsed by the phase-zero fingerprint's own parser, and every count is
recomputed here from the rules in tools/sdf/capacity.zig, so a generator that
drops a PD, an MR or an id from its model disagrees with this oracle.

Subcommands:
  oracle DIR MICROKIT SDFGEN   capacity.json in DIR agrees with DIR/system.sdf
  delta BASE DIR PROFILE       DIR differs from the production BASE by exactly
                               PROFILE's test affordances
  ram MACHINE_PY DIR PLATFORM  the board is the SDK's memory, the testbed's
                               QEMU covers it, and -smp stays within its cores
"""

import importlib.util
import json
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

ID_COUNT = 62
PAGE = 0x1000
DEFAULT_STACK = 0x2000


def phase_zero() -> Any:
    path = Path(__file__).with_name("capture-phase-zero-baseline.py")
    spec = importlib.util.spec_from_file_location("phase_zero", path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def fail(message: str) -> None:
    print(f"check-capacity-manifest: {message}", file=sys.stderr)
    sys.exit(1)


def number(value: Any) -> int:
    return value if isinstance(value, int) else int(str(value), 0)


def align(value: int, page: int) -> int:
    return (value + page - 1) // page * page


def load(sdf_dir: Path) -> tuple[dict[str, Any], dict[str, Any]]:
    parsed = phase_zero().parse_sdf(sdf_dir, ID_COUNT)
    manifest = json.loads((sdf_dir / "capacity.json").read_text())
    return parsed, manifest


def expect(name: str, ours: Any, theirs: Any) -> None:
    if ours != theirs:
        fail(f"{name}: expected {ours!r}, capacity.json says {theirs!r}")


def oracle(sdf_dir: Path, microkit: str, sdfgen: str) -> None:
    parsed, m = load(sdf_dir)
    expect("microkit version", microkit, m["microkit"])
    expect("sdfgen version", sdfgen, m["sdfgen"])
    system = parsed["system"]
    capacity = parsed["capacity"]
    board = m["board"]
    ram_base, ram_end = board["ram_base"], board["ram_base"] + board["ram_size"]

    expect("PD count", capacity["protection_domains"], m["base"]["pds"])
    expect("Root children", capacity["root_child_ids"], m["root_children"])
    expect("Root child count", capacity["root_child_count"], m["base"]["children"])
    expect(
        "ids per PD",
        {pd: usage["used"] for pd, usage in capacity["id_usage"].items()},
        m["ids"],
    )

    mr_bytes = mmio_bytes = 0
    for region in system["memory_regions"]:
        size = align(number(region["size"]), number(region.get("page_size", PAGE)))
        if "phys_addr" in region:
            paddr = number(region["phys_addr"])
            if paddr + size <= ram_base or paddr >= ram_end:
                mmio_bytes += size
                continue
        mr_bytes += size
    expect("RAM region bytes", mr_bytes, m["memory"]["mr_bytes"])
    expect("MMIO bytes", mmio_bytes, m["memory"]["mmio_bytes"])

    stacks = sum(
        number(pd["attributes"].get("stack_size", DEFAULT_STACK))
        for pd in system["protection_domains"]
    )
    expect("stack bytes", stacks, m["memory"]["stack_bytes"])
    kernel = len(system["protection_domains"]) * m["memory"]["pd_kernel_bytes"]
    expect("kernel object bytes", kernel, m["memory"]["kernel_bytes"])
    expect("base memory", mr_bytes + stacks + kernel, m["base"]["memory_bytes"])

    total = {
        k: m["base"][k] + m["reserved"][k] for k in ("pds", "children", "memory_bytes")
    }
    for key, value in total.items():
        if value > m["limit"][key] or m["free"][key] != m["limit"][key] - value:
            fail(f"{key}: base plus reserved {value} against limit {m['limit'][key]}")
    carved = m["memory"]["kernel_image_reserve"] + m["memory"]["headroom"]
    expect("memory limit", board["ram_size"] - carved, m["limit"]["memory_bytes"])
    print(f"{sdf_dir.name}: {m['profile']} agrees with system.sdf")


def elements(sdf_dir: Path) -> dict[str, set[str]]:
    parsed = phase_zero().parse_sdf(sdf_dir, ID_COUNT)
    system = parsed["system"]

    def key(value: Any) -> str:
        return json.dumps(value, sort_keys=True)

    maps: set[str] = set()
    pds: set[str] = set()
    for pd in system["protection_domains"]:
        pds.add(pd["name"])
    # The summary keeps map lists only as a hash, so read them from the XML.
    root = ET.parse(sdf_dir / "system.sdf").getroot()
    for element in root.iter("protection_domain"):
        for child in element:
            if child.tag == "map":
                maps.add(key([element.attrib["name"], child.attrib["mr"]]))
    return {
        "pds": pds,
        "mrs": {region["name"] for region in system["memory_regions"]},
        "maps": maps,
        "channels": {
            key(sorted([end["pd"], str(end["id"])] for end in channel["ends"]))
            for channel in system["channels"]
        },
    }


def between(channel: str, a: str, b: str) -> bool:
    return {end[0] for end in json.loads(channel)} == {a, b}


def delta(base_dir: Path, sdf_dir: Path, profile: str) -> None:
    base, other = elements(base_dir), elements(sdf_dir)
    added = {kind: other[kind] - base[kind] for kind in base}
    removed = {kind: base[kind] - other[kind] for kind in base}
    expected: dict[str, tuple[int, int, int, int, int, int]] = {
        # added pds, mrs, maps, root-beam channels, root-peer channels, removed mrs
        "restart": (1, 0, 0, 8, 0, 0),
        "fallback": (1, 0, 1, 7, 2, 0),
        "nomap": (0, 0, 0, 8, 0, 2),
    }
    if profile not in expected:
        fail(f"no expected delta for {profile}")
    pds, mrs, maps, debug, peer, gone = expected[profile]
    affordance_pds = (
        {"crasher"}
        if profile == "restart"
        else {"fallback_peer"}
        if profile == "fallback"
        else set()
    )
    if added["pds"] != affordance_pds or len(added["pds"]) != pds:
        fail(f"{profile}: added PDs {sorted(added['pds'])}")
    if len(added["mrs"]) != mrs:
        fail(f"{profile}: added MRs {sorted(added['mrs'])}")
    if len(added["maps"]) != maps or any(
        json.loads(m)[0] != "fallback_peer" for m in added["maps"]
    ):
        fail(f"{profile}: added maps {sorted(added['maps'])}")
    debug_added = sum(between(c, "root", "beam_server") for c in added["channels"])
    peer_added = sum(between(c, "root", "fallback_peer") for c in added["channels"])
    if debug_added != debug or peer_added != peer:
        fail(f"{profile}: added channels {sorted(added['channels'])}")
    if len(added["channels"]) != debug + peer:
        fail(f"{profile}: unexpected channels {sorted(added['channels'])}")
    if removed["pds"] or removed["channels"]:
        fail(f"{profile}: removed {removed['pds'] | removed['channels']}")
    if profile == "nomap":
        if removed["mrs"] != {"root_status", "orchestrator_spec"}:
            fail(f"nomap: removed MRs {sorted(removed['mrs'])}")
        if {json.loads(m)[1] for m in removed["maps"]} != removed["mrs"] or len(
            removed["maps"]
        ) != 4:
            fail(f"nomap: removed maps {sorted(removed['maps'])}")
    elif removed["mrs"] or removed["maps"]:
        fail(f"{profile}: removed {removed['mrs'] | removed['maps']}")
    expect(f"{profile} removed MRs", gone, len(removed["mrs"]))

    # The manifests agree with the delta: one PD costs its stack and kernel objects.
    mb = json.loads((base_dir / "capacity.json").read_text())
    mo = json.loads((sdf_dir / "capacity.json").read_text())
    expect(f"{profile} PD delta", pds, mo["base"]["pds"] - mb["base"]["pds"])
    expect(f"{profile} reserved", mb["reserved"], mo["reserved"])
    # The manifest names what the SDF delta shows: the crasher or the peer as a
    # PD, the debug channels, and nomap's missing control pages.
    affordances = {"restart_debug"} | affordance_pds
    expect(f"{profile} affordances", sorted(affordances), sorted(mo["affordances"]))
    expect("production affordances", [], mb["affordances"])
    expect(f"{profile} control pages", profile != "nomap", mo["control_pages"])
    expect("production control pages", True, mb["control_pages"])
    print(f"{profile}: production plus exactly its affordances")


# QEMU's virt machine places its RAM here, whatever -m says.
QEMU_VIRT_RAM_BASE = 0x4000_0000


def ram(machine_py: Path, sdf_dir: Path, platform_gen: Path) -> None:
    manifest = json.loads((sdf_dir / "capacity.json").read_text())
    board = manifest["board"]
    ram_base, ram_end = board["ram_base"], board["ram_base"] + board["ram_size"]

    # The board's memory is the SDK's, as the Microkit tool's boot emulation reads it.
    memory = json.loads(platform_gen.read_text())["memory"]
    sdk = [(region["start"], region["end"]) for region in memory]
    expect("board memory", sdk, [(ram_base, ram_end)])

    text = machine_py.read_text()
    found = re.findall(r'"-m",\s*"size=([0-9]+)G"', text)
    if len(found) != 1:
        fail(f"{machine_py}: expected one -m size=<n>G, found {found}")
    qemu_end = QEMU_VIRT_RAM_BASE + (int(found[0]) << 30)
    if ram_base < QEMU_VIRT_RAM_BASE or ram_end > qemu_end:
        fail(
            f"QEMU RAM [{QEMU_VIRT_RAM_BASE:#x}, {qemu_end:#x}) does not cover "
            f"the board's [{ram_base:#x}, {ram_end:#x})"
        )
    for smp in re.findall(r'"-smp",\s*"([^"]+)"', text):
        cpus = int(smp.split(",")[0].removeprefix("cpus="))
        if cpus > board["cores"]:
            fail(f"QEMU -smp {smp} exceeds the board's {board['cores']} core(s)")
    print("QEMU RAM covers the SDK's memory, with no more CPUs than the board")


def main() -> None:
    command, *args = sys.argv[1:]
    if command == "oracle":
        oracle(Path(args[0]), args[1], args[2])
    elif command == "delta":
        delta(Path(args[0]), Path(args[1]), args[2])
    elif command == "ram":
        ram(Path(args[0]), Path(args[1]), Path(args[2]))
    else:
        fail(f"unknown subcommand {command}")


if __name__ == "__main__":
    main()

"""Hold gen-sdf's capacity manifests to the generated SDFs they describe.

The SDF is parsed by the phase-zero fingerprint's own parser, and every count is
recomputed here from the rules in tools/sdf/capacity.zig, so a generator that
drops a PD, an MR or an id from its model disagrees with this oracle.

Subcommands:
  oracle DIR MICROKIT SDFGEN   capacity.json in DIR agrees with DIR/system.sdf
  delta BASE DIR PROFILE       DIR differs from the production BASE by exactly
                               PROFILE's test affordances
  pool-delta BASE DIR SLOTS    DIR is the production BASE plus exactly SLOTS
                               worker slots, each costing its reserved tier
  ram MACHINE_PY DIR PLATFORM  the board is the SDK's memory, the testbed's
                               QEMU covers it, and -smp stays within its cores
"""

import importlib.util
import json
import logging
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, NoReturn

# Standard library only: the check runs under a bare python3.
log = logging.getLogger("check-capacity-manifest")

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


def fail(message: str) -> NoReturn:
    log.error("%s", message)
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
    log.info("%s: %s agrees with system.sdf", sdf_dir.name, m["profile"])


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
        # Placement only: the regions that carry a fixed physical address.
        "fixed": {
            region["name"]
            for region in system["memory_regions"]
            if "phys_addr" in region
        },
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
        # (pinned addresses are checked below, not counted here)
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
    # restart pins exactly the net queues (fixed_net_queues); no profile
    # pins anything else or unpins anything production fixes.
    pinned = {name for name in added["fixed"] if "/net/queue/" in name}
    if profile == "restart":
        queues = {name for name in other["mrs"] if "/net/queue/" in name}
        if not queues or added["fixed"] != queues or pinned != queues:
            fail(
                f"restart: pinned {sorted(added['fixed'])}, net queues {sorted(queues)}"
            )
    elif added["fixed"]:
        fail(f"{profile}: pinned {sorted(added['fixed'])}")
    if removed["fixed"] - removed["mrs"]:
        fail(f"{profile}: unpinned {sorted(removed['fixed'] - removed['mrs'])}")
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
    if profile == "restart":
        affordances.add("fixed_net_queues")
    expect(f"{profile} affordances", sorted(affordances), sorted(mo["affordances"]))
    expect("production affordances", [], mb["affordances"])
    expect(f"{profile} control pages", profile != "nomap", mo["control_pages"])
    expect("production control pages", True, mb["control_pages"])
    log.info("%s: production plus exactly its affordances", profile)


SLOT_PAGES = ("identity", "status", "request", "completion")


def same_elements(name: str, ours: set[str], sdf: set[str]) -> None:
    if ours != sdf:
        fail(f"{name}: missing {sorted(ours - sdf)}, unexpected {sorted(sdf - ours)}")


def pool_delta(base_dir: Path, sdf_dir: Path, slots: int) -> None:
    """pool is production plus SLOTS worker PDs and nothing else.

    Each slot adds its PD, five MRs (four pages and the heap), the worker's
    five maps, beam_server's four page maps and one beam_server channel. The
    reserved pool tier becomes these base PDs, so base plus reserved equals
    production's on every dimension: a slot costs what its tier said.
    """
    base, other = elements(base_dir), elements(sdf_dir)
    added = {kind: other[kind] - base[kind] for kind in base}
    removed = {kind: base[kind] - other[kind] for kind in base}
    if any(removed.values()):
        fail(f"pool: removed {sorted(set().union(*removed.values()))}")
    names = [f"worker{k}" for k in range(slots)]
    same_elements("pool added PDs", set(names), added["pds"])
    mrs = {f"{n}_{page}" for n in names for page in (*SLOT_PAGES, "heap")}
    same_elements("pool added MRs", mrs, added["mrs"])
    maps = {
        json.dumps([n, f"{n}_{page}"]) for n in names for page in (*SLOT_PAGES, "heap")
    }
    maps |= {
        json.dumps(["beam_server", f"{n}_{page}"]) for n in names for page in SLOT_PAGES
    }
    same_elements("pool added maps", maps, added["maps"])
    if len(added["channels"]) != slots or not all(
        any(between(c, "beam_server", n) for c in added["channels"]) for n in names
    ):
        fail(f"pool: added channels {sorted(added['channels'])}")

    mb = json.loads((base_dir / "capacity.json").read_text())
    mo = json.loads((sdf_dir / "capacity.json").read_text())
    for key in ("pds", "children", "memory_bytes"):
        expect(
            f"pool base plus reserved {key}",
            mb["base"][key] + mb["reserved"][key],
            mo["base"][key] + mo["reserved"][key],
        )
    expect("pool PD delta", slots, mo["base"]["pds"] - mb["base"]["pds"])
    expect("pool affordances", [], mo["affordances"])
    expect("pool control pages", True, mo["control_pages"])
    expect("pool slots", slots, mo["pool_slots"])
    expect("production slots", 0, mb["pool_slots"])
    log.info("pool: production plus exactly %d slots, each costing its tier", slots)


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
    log.info("QEMU RAM covers the SDK's memory, with no more CPUs than the board")


def main() -> None:
    logging.basicConfig(
        level=logging.INFO, format="%(name)s: %(levelname)s %(message)s"
    )
    command, *args = sys.argv[1:]
    if command == "oracle":
        oracle(Path(args[0]), args[1], args[2])
    elif command == "delta":
        delta(Path(args[0]), Path(args[1]), args[2])
    elif command == "pool-delta":
        pool_delta(Path(args[0]), Path(args[1]), int(args[2]))
    elif command == "ram":
        ram(Path(args[0]), Path(args[1]), Path(args[2]))
    else:
        fail(f"unknown subcommand {command}")


if __name__ == "__main__":
    main()

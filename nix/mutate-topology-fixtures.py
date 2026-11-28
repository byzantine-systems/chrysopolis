"""Build restart-topology fixtures with one planted failure each.

Usage: mutate-topology-fixtures.py <report.txt> <system.sdf> <out-dir>
         --ppc-slot N --ppc-badge 0x... --fault-badge 0x...
         [--mode production|fallback|nomap] [--base-notify N --abi system-abi.json]

The mode picks the case set; each matches the checker mode of the same name.

Writes <out-dir>/control with verbatim copies, and one <out-dir>/fail-<name>
directory per planted difference. Every edit asserts it changed exactly one
place, so a report or SDF layout drift breaks this generator loudly instead of
producing a vacuous fixture the checker would pass.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import sys

PPC_BADGE_BIT = 0x8000000000000000


def read(path: str) -> list[str]:
    return pathlib.Path(path).read_text(encoding="utf-8").splitlines(keepends=True)


def write_case(out: pathlib.Path, name: str, report: list[str], sdf: list[str]) -> None:
    case = out / name
    (case).mkdir(parents=True, exist_ok=True)
    (case / "report.txt").write_text("".join(report), encoding="utf-8")
    (case / "system.sdf").write_text("".join(sdf), encoding="utf-8")


def cnode_block(lines: list[str], cnode: str) -> tuple[int, int]:
    """Line range (start inclusive, end exclusive) of one CNode report block."""
    header = f"\t- CNode: '{cnode}'"
    start = None
    for index, line in enumerate(lines):
        if line.rstrip("\n") == header:
            start = index
            continue
        if start is not None and line.startswith("\t- "):
            return start, index
    if start is None:
        raise SystemExit(f"fixture: no {header!r} block in report")
    return start, len(lines)


def slot_span(lines: list[str], start: int, end: int, slot: int) -> tuple[int, int]:
    """Line range of one '* Slot:' entry inside a CNode block."""
    marker = f"\t\t* Slot: {slot}\n"
    for index in range(start, end):
        if lines[index] == marker:
            for stop in range(index + 1, end + 1):
                if stop == end or lines[stop].startswith("\t\t* "):
                    return index, stop
    raise SystemExit(f"fixture: no slot {slot} in the CNode block")


def set_badge(lines: list[str], start: int, stop: int, new: str) -> None:
    for index in range(start, stop):
        if lines[index].startswith("\t\t\t-> Badge: "):
            lines[index] = f"\t\t\t-> Badge: {new}\n"
            return
    raise SystemExit("fixture: slot has no Badge line")


def set_object(lines: list[str], start: int, stop: int, new: str) -> None:
    for index in range(start, stop):
        if lines[index].startswith("\t\t\t-> Object: "):
            lines[index] = f"\t\t\t-> Object: {new}\n"
            return
    raise SystemExit("fixture: slot has no Object line")


def insert_slot(
    lines: list[str], start: int, end: int, slot: int, obj: str, badge: str
) -> None:
    """Add one signaling cap to a CNode block, keeping slots in order."""
    entry = [
        f"\t\t* Slot: {slot}\n",
        f"\t\t\t-> Object: {obj}\n",
        "\t\t\t-> Rights: Read, Write\n",
        f"\t\t\t-> Badge: {badge}\n",
    ]
    at = end
    for index in range(start, end):
        if lines[index].startswith("\t\t* Slot: "):
            existing = int(lines[index].split(": ")[1])
            if existing == slot:
                raise SystemExit(f"fixture: slot {slot} is already occupied")
            if existing > slot:
                at = index
                break
    else:
        # Appending: keep the block's trailing blank line after the new slot.
        while at > start and lines[at - 1].strip() == "":
            at -= 1
    lines[at:at] = entry


def sdf_line(lines: list[str], *needles: str) -> int:
    hits = [i for i, line in enumerate(lines) if all(n in line for n in needles)]
    if len(hits) != 1:
        raise SystemExit(
            f"fixture: expected one SDF line matching {needles}, found {len(hits)}"
        )
    return hits[0]


def pd_line(lines: list[str], pd: str, *needles: str) -> int:
    """The one line inside a PD's own element (not a child's) matching needles."""
    start = sdf_line(lines, f'<protection_domain name="{pd}"')
    depth = 0
    hits = []
    for index in range(start, len(lines)):
        line = lines[index]
        if "<protection_domain " in line:
            depth += 1
        elif depth == 1 and all(n in line for n in needles):
            hits.append(index)
        if "</protection_domain>" in line:
            depth -= 1
            if depth == 0:
                break
    if len(hits) != 1:
        raise SystemExit(
            f"fixture: expected one {pd} line matching {needles}, found {len(hits)}"
        )
    return hits[0]


def fallback_cases(
    out: pathlib.Path, args: argparse.Namespace, report: list[str], sdf: list[str]
) -> None:
    abi = json.loads(pathlib.Path(args.abi).read_text(encoding="utf-8"))
    timer = next(d for d in abi["drivers"] if d["name"] == "timer")
    beam_start, beam_end = cnode_block(report, "cnode_beam_server")
    peer_start, peer_end = cnode_block(report, "cnode_fallback_peer")

    # The peer may write the status page it only observes.
    case = read(args.sdf)
    index = pd_line(case, "fallback_peer", '<map mr="root_status"')
    case[index] = case[index].replace('perms="r"', 'perms="rw"')
    assert case[index] != sdf[index], "fixture: peer map edit did not apply"
    write_case(out, "fail-peer-write-map", report, case)

    # The peer gains a PPC endpoint to Root next to its fault-inject cap.
    case = read(args.report)
    insert_slot(case, peer_start, peer_end, 5, "'ep_root'", args.ppc_badge)
    write_case(out, "fail-peer-ppc", case, sdf)

    # beam_server keeps the timer fault-inject end the peer was given.
    case = read(args.report)
    insert_slot(
        case,
        beam_start,
        beam_end,
        args.base_notify + timer["beam_fault_channel"],
        "'ntfn_root'",
        hex(1 << timer["root_fault_channel"]),
    )
    write_case(out, "fail-timer-inject-on-beam", case, sdf)


def nomap_cases(out: pathlib.Path, report: list[str], sdf: list[str]) -> None:
    # A control map survives in the topology that must have none.
    case = list(sdf)
    index = pd_line(case, "beam_server", "<program_image ")
    indent = case[index][: len(case[index]) - len(case[index].lstrip())]
    case.insert(
        index + 1,
        f'{indent}<map mr="root_status" vaddr="0x32000000" perms="r" setvar_vaddr="root_status_view" />\n',
    )
    write_case(out, "fail-nomap-control-map", report, case)


def pool_cases(out: pathlib.Path, report: list[str], sdf: list[str]) -> None:
    # Root's TCB cap for worker3 is gone from its CNode.
    case = list(report)
    start, end = cnode_block(case, "cnode_root")
    held = [
        i for i in range(start, end) if case[i] == "\t\t\t-> Object: 'tcb_worker3'\n"
    ]
    if len(held) != 1:
        raise SystemExit(f"fixture: cnode_root holds tcb_worker3 {len(held)} times")
    slot = int(case[held[0] - 1].split(": ")[1])
    first, stop = slot_span(case, start, end, slot)
    del case[first:stop]
    write_case(out, "fail-pool-tcb-missing", case, sdf)

    # worker3 declared at a child id the ABI does not give it.
    case = list(sdf)
    index = sdf_line(case, '<protection_domain name="worker3"', 'id="9"')
    case[index] = case[index].replace('id="9"', 'id="40"')
    write_case(out, "fail-pool-wrong-id", report, case)

    # worker0 maps its own identity page writable.
    case = list(sdf)
    index = sdf_line(case, 'mr="worker0_identity"', 'perms="r"')
    case[index] = case[index].replace('perms="r"', 'perms="rw"')
    write_case(out, "fail-pool-identity-rw", report, case)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("report")
    parser.add_argument("sdf")
    parser.add_argument("out")
    parser.add_argument(
        "--mode",
        choices=("production", "fallback", "nomap", "pool"),
        default="production",
    )
    parser.add_argument("--ppc-slot", type=int, required=True)
    parser.add_argument("--ppc-badge", required=True)
    parser.add_argument("--fault-badge", required=True)
    parser.add_argument("--base-notify", type=int)
    parser.add_argument("--abi")
    args = parser.parse_args()
    if args.mode == "fallback" and (args.base_notify is None or args.abi is None):
        parser.error("fallback mode needs --base-notify and --abi")

    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    report = read(args.report)
    sdf = read(args.sdf)
    write_case(out, "control", report, sdf)

    if args.mode == "fallback":
        fallback_cases(out, args, report, sdf)
    elif args.mode == "nomap":
        nomap_cases(out, report, sdf)
    elif args.mode == "pool":
        pool_cases(out, report, sdf)
    else:
        production_cases(out, args, report, sdf)

    names = sorted(p.name for p in out.iterdir() if p.is_dir())
    print(f"fixtures: {', '.join(names)}", file=sys.stderr)
    return 0


def production_cases(
    out: pathlib.Path, args: argparse.Namespace, report: list[str], sdf: list[str]
) -> None:
    beam_start, beam_end = cnode_block(report, "cnode_beam_server")
    root_start, root_end = cnode_block(report, "cnode_root")
    virt_start, virt_end = cnode_block(report, "cnode_serial_virt_tx")

    # The PPC badge low bits no longer name root's channel.
    case = read(args.report)
    start, stop = slot_span(case, beam_start, beam_end, args.ppc_slot)
    set_badge(case, start, stop, hex(int(args.ppc_badge, 16) ^ 1))
    write_case(out, "fail-ppc-badge", case, sdf)

    # The PPC endpoint cap is gone from the caller's CNode entirely.
    case = read(args.report)
    start, stop = slot_span(case, beam_start, beam_end, args.ppc_slot)
    del case[start:stop]
    write_case(out, "fail-ppc-cap-removed", case, sdf)

    # Root's CNode gains a signaling cap to beam_server.
    case = read(args.report)
    start, stop = slot_span(case, root_start, root_end, 3)
    set_object(case, start, stop, "'ntfn_beam_server'")
    write_case(out, "fail-root-signal", case, sdf)

    # Root's CNode carries a PPC-badged cap: control authority on the wrong
    # side of the transport. Slot 20 is the give-up notification cap; only its
    # badge changes, so the give-up object checks still hold.
    case = read(args.report)
    start, stop = slot_span(case, root_start, root_end, 20)
    set_badge(case, start, stop, hex(PPC_BADGE_BIT))
    write_case(out, "fail-ppc-in-root", case, sdf)

    # A virtualiser obtains a second PPC endpoint to Root, independently of
    # BEAM's declared cap. The checker must inspect all CNodes, not just BEAM.
    case = read(args.report)
    start, stop = slot_span(case, virt_start, virt_end, 1)
    set_object(case, start, stop, "'ep_root'")
    set_badge(case, start, stop, args.ppc_badge)
    write_case(out, "fail-second-ppc-caller", case, sdf)

    # beam_server's fault cap badge carries a different child id.
    case = read(args.report)
    start, stop = slot_span(case, beam_start, beam_end, 2)
    set_badge(case, start, stop, hex(int(args.fault_badge, 16) ^ 1))
    write_case(out, "fail-fault-badge", case, sdf)

    # One-writer rights drift: beam_server may write the status page.
    case = read(args.sdf)
    index = sdf_line(case, '<map mr="root_status"', 'setvar_vaddr="root_status_view"')
    case[index] = case[index].replace('perms="r"', 'perms="rw"')
    assert case[index] != sdf[index], "fixture: status map edit did not apply"
    write_case(out, "fail-status-write", report, case)

    # One-writer rights drift: root may write the spec page.
    case = read(args.sdf)
    index = sdf_line(
        case, '<map mr="orchestrator_spec"', 'setvar_vaddr="orchestrator_spec_view"'
    )
    case[index] = case[index].replace('perms="r"', 'perms="rw"')
    assert case[index] != sdf[index], "fixture: spec map edit did not apply"
    write_case(out, "fail-spec-write", report, case)

    # One alias pins a non-default cache attribute the other alias does not.
    case = read(args.sdf)
    index = sdf_line(case, '<map mr="root_status"', 'setvar_vaddr="root_status_view"')
    case[index] = case[index].replace(" />", ' cached="false" />')
    assert case[index] != sdf[index], "fixture: cache-attribute edit did not apply"
    write_case(out, "fail-alias-attribute", report, case)

    # The SDF and the ABI disagree on where the status window sits.
    case = read(args.sdf)
    index = sdf_line(case, '<map mr="root_status"', 'setvar_vaddr="root_status_view"')
    old = case[index]
    vaddr = old.split('vaddr="')[1].split('"')[0]
    moved = hex(int(vaddr, 16) + 0x8000)
    case[index] = old.replace(f'vaddr="{vaddr}"', f'vaddr="{moved}"')
    assert case[index] != old, "fixture: vaddr edit did not apply"
    write_case(out, "fail-vaddr", report, case)


if __name__ == "__main__":
    raise SystemExit(main())

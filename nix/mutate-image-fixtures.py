"""Write copies of an image's report inputs, each with one planted defect.

image-gates-negative runs check-image.py report on the untouched copy first,
which must pass, then on each mutant, which must fail naming its law:

  extra-mr-frame   one more MR frame than capacity.json counts      frames-exact
  kernel-16k       capacity.json declares 16 KiB of kernel objects
                   per PD                                           kernel-objects
  reserve-32m      the image reserve shrunk to 32 MiB               image-reserve
  drop-tcb         one TCB gone from the object list                tcb-counts
  past-end         one ELF frame moved past the end of RAM          ram-placement
  tiers-inflated   the reserved tiers take all but 1 MiB of room    base-total
  tcb-understated  object_sizes.json says a TCB is 2 KiB            report
  unknown-type     an object type the parser does not know          report
  heading          the kernel objects heading renamed               report

Usage: mutate-image-fixtures.py MODE REPORT CAPACITY SIZES OUT_DIR
"""

import json
import re
import sys
from pathlib import Path
from typing import Any

LAWS = {
    "control": None,
    "extra-mr-frame": "frames-exact",
    "kernel-16k": "kernel-objects",
    "reserve-32m": "image-reserve",
    "drop-tcb": "tcb-counts",
    "past-end": "ram-placement",
    "tiers-inflated": "base-total",
    "tcb-understated": "report",
    "unknown-type": "report",
    "heading": "report",
}
HEADING = "# Kernel Objects Details: ID, Type, Name, Physical Address"


def die(message: str) -> None:
    print(f"mutate-image-fixtures: {message}", file=sys.stderr)
    sys.exit(2)


def first(lines: list[str], pattern: str) -> int:
    for index, line in enumerate(lines):
        if re.search(pattern, line):
            return index
    die(f"no line matches {pattern!r}")
    return -1


def mutate(
    mode: str, lines: list[str], manifest: dict[str, Any], sizes: dict[str, int]
) -> None:
    memory = manifest["memory"]
    if mode == "extra-mr-frame":
        # A RAM region's frame, not a device's: RAM starts at 0x60000000.
        index = first(lines, r"Page\(4 KiB\): 'frame_mr_.*' @ 0x0000[6-9a-b]")
        lines.insert(
            index + 1, lines[index].replace("'frame_mr_", "'frame_mr_planted_")
        )
    elif mode == "kernel-16k":
        memory["kernel_bytes"] = manifest["base"]["pds"] * 16384
    elif mode == "reserve-32m":
        memory["kernel_image_reserve"] = 32 << 20
    elif mode == "drop-tcb":
        index = first(lines, r"^\t[0-9]+ - TCB: 'tcb_beam_server'")
        del lines[index]
    elif mode == "past-end":
        board = manifest["board"]
        end = board["ram_base"] + board["ram_size"]
        index = first(lines, r"Page\(4 KiB\): 'frame_elf_")
        lines[index] = re.sub(r"@ 0x[0-9a-f]+$", f"@ 0x{end:012x}", lines[index])
    elif mode == "tiers-inflated":
        reserved = manifest["limit"]["memory_bytes"] - (1 << 20)
        manifest["reserved"]["memory_bytes"] = reserved
    elif mode == "tcb-understated":
        sizes["tcb"] = 11
    elif mode == "unknown-type":
        index = first(lines, r"^\t[0-9]+ - Endpoint: ")
        lines[index] = lines[index].replace(" - Endpoint: ", " - Mystery: ")
    elif mode == "heading":
        lines[lines.index(HEADING)] = "# Kernel Object Details"


def main() -> None:
    if len(sys.argv) != 6 or sys.argv[1] not in LAWS:
        die(f"usage: MODE REPORT CAPACITY SIZES OUT_DIR, MODE one of {', '.join(LAWS)}")
    mode = sys.argv[1]
    report, capacity, sizes_path, out = (Path(arg) for arg in sys.argv[2:])
    lines = report.read_text().splitlines()
    manifest = json.loads(capacity.read_text())
    sizes = json.loads(sizes_path.read_text())
    mutate(mode, lines, manifest, sizes)
    out.mkdir(parents=True, exist_ok=True)
    (out / "report.txt").write_text("\n".join(lines) + "\n")
    (out / "capacity.json").write_text(json.dumps(manifest, indent=2) + "\n")
    (out / "object_sizes.json").write_text(json.dumps(sizes) + "\n")
    print(LAWS[mode] or "pass")


if __name__ == "__main__":
    main()

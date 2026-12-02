"""The sDDF net queues of an image, where they sit in guest physical memory
and what their header says (W30).

Each hop of the net chain (driver, virtualisers, copier, client) shares a
pair of single-producer single-consumer rings per direction, one memory
region each, named `<device>/net/queue/<producer>/<consumer>/<free|active>`
by sdfgen. Unpinned, the capDL loader places them at boot, and the address
the Microkit tool prints for such a frame in report.txt is not where it lands
on QEMU (a read there finds zeros, even in the serial buffer). So the
`restart` profile pins them (`fixed_net_queues` in tools/sdf), and their
addresses are the `phys_addr` of their regions in the image's `system.sdf`:

    <memory_region name="virtio_mmio@a000000/net/queue/eth_driver/net_virt_rx/free"
                   size="0x3000" phys_addr="0x9f9c3000" />

An image whose queues are not pinned has none to read, and `queues` gives an
empty map.

A queue's header is the first eight bytes of its first page, sDDF
`include/sddf/network/queue.h` (pinned `835d6c7`): `uint16_t tail`,
`uint16_t head`, `uint32_t consumer_signalled`, little endian. `tail - head`
(mod 2**16) is how many buffers wait for the consumer.

Laws (`tests/test_netqueues.py`): `queues` finds every pinned queue exactly
once, at the address its region names, and no unpinned one (an unpinned
queue read at 0); a header decodes to the fields it was encoded from, and the
waiting count is the 16-bit difference.
"""

from __future__ import annotations

import re
import struct
from dataclasses import dataclass

_REGION = re.compile(r"<memory_region\b[^>]*>")
_ATTR = re.compile(r'(\w+)="([^"]*)"')
_QUEUE = re.compile(r"/net/queue/(?P<producer>[^/]+)/(?P<consumer>[^/]+)/(?P<kind>free|active)$")
HEADER: struct.Struct = struct.Struct("<HHI")


@dataclass(frozen=True, order=True)
class Queue:
    """One net queue: who produces into it, who consumes, free or active."""

    producer: str
    consumer: str
    kind: str

    @property
    def name(self) -> str:
        return f"{self.producer}->{self.consumer}/{self.kind}"


@dataclass(frozen=True)
class Header:
    tail: int
    head: int
    consumer_signalled: int

    @property
    def waiting(self) -> int:
        """Buffers the producer has put and the consumer not yet taken."""
        return (self.tail - self.head) % 2**16

    @classmethod
    def decode(cls, raw: bytes) -> Header:
        return cls(*HEADER.unpack(raw[: HEADER.size]))


def queues(sdf: str) -> dict[Queue, int]:
    """Each pinned net queue's physical address in a `system.sdf`."""
    found: dict[Queue, int] = {}
    for element in _REGION.finditer(sdf):
        attrs = dict(_ATTR.findall(element.group()))
        m = _QUEUE.search(attrs.get("name", ""))
        if m is None or "phys_addr" not in attrs:
            continue
        queue = Queue(m["producer"], m["consumer"], m["kind"])
        if queue in found:
            raise ValueError(f"{queue.name} listed twice")
        found[queue] = int(attrs["phys_addr"], 16)
    return found

"""Laws of `chryso_testbed.netqueues`. SDFs are rendered from a drawn map of
pinned queues to addresses, with unpinned queues and other regions between,
so the oracle is the map itself. An anchor pins the format with regions as
sdfgen writes them.

| Planted defect | Killed by |
|---|---|
| an unpinned queue read at 0 | test_every_pinned_queue_is_found_at_its_address |
| head and tail swapped in `HEADER` | test_a_header_decodes_to_its_fields |
| the waiting count without the 16-bit wrap | test_a_header_decodes_to_its_fields |
"""

from __future__ import annotations

from hypothesis import example, given
from hypothesis import strategies as st

from chryso_testbed.netqueues import HEADER, Header, Queue, queues

PDS = st.sampled_from(["eth_driver", "net_virt_rx", "net_virt_tx", "net_copy", "beam_server"])
QUEUE = st.builds(Queue, PDS, PDS, st.sampled_from(["free", "active"]))
PAGE_ADDR = st.integers(0x40000, 0xBFFFF).map(lambda page: page * 4096)


def region(q: Queue, addr: int | None) -> str:
    name = f"virtio_mmio@a000000/net/queue/{q.producer}/{q.consumer}/{q.kind}"
    fixed = "" if addr is None else f' phys_addr="0x{addr:x}"'
    return f'    <memory_region name="{name}" size="0x3000"{fixed} />'


def render(pinned: dict[Queue, int], unpinned: set[Queue]) -> str:
    lines = [
        "<system>",
        '    <memory_region name="virtio_mmio@a000000/net/rx/data/device" size="0x100000" '
        'phys_addr="0x9fad6000" />',
    ]
    lines += [region(q, a) for q, a in sorted(pinned.items())]
    lines += [region(q, None) for q in sorted(unpinned - pinned.keys())]
    return "\n".join([*lines, "</system>"])


@given(st.dictionaries(QUEUE, PAGE_ADDR, max_size=10), st.sets(QUEUE, max_size=5))
def test_every_pinned_queue_is_found_at_its_address(
    pinned: dict[Queue, int], unpinned: set[Queue]
) -> None:
    assert queues(render(pinned, unpinned)) == pinned


@given(st.integers(0, 2**16 - 1), st.integers(0, 2**16 - 1), st.integers(0, 2**32 - 1))
@example(3, 65534, 1).via("a tail that wrapped past the head")
def test_a_header_decodes_to_its_fields(tail: int, head: int, signalled: int) -> None:
    header = Header.decode(HEADER.pack(tail, head, signalled) + b"\0" * 8)
    assert (header.tail, header.head, header.consumer_signalled) == (tail, head, signalled)
    assert header.waiting == (tail - head) % 2**16
    assert 0 <= header.waiting < 2**16


def test_the_real_format() -> None:
    """Regions as sdfgen 0.35.0 renders them, one pinned and one not."""
    sdf = (
        '    <memory_region name="virtio_mmio@a000000/net/queue/eth_driver/net_virt_rx/free"'
        ' size="0x3000" phys_addr="0x9f9c3000" />\n'
        '    <memory_region name="virtio_mmio@a000000/net/queue/eth_driver/net_virt_rx/active"'
        ' size="0x3000" />\n'
    )
    assert queues(sdf) == {Queue("eth_driver", "net_virt_rx", "free"): 0x9F9C3000}
    assert Header.decode(bytes([0x05, 0, 0x02, 0, 1, 0, 0, 0])) == Header(5, 2, 1)

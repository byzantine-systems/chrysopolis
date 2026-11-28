-module(chryso_pool_identity).
-moduledoc """
The CRC of the identity page beam_server writes for a commit: the page
`identity_write` (`src/lib/abi/identity_writer.c`) builds from the slot,
its class, the generation and the workload reference, with `desired` run
and every live and reserved field zero, sealed by the codec's
`seal_worker_identity/1`. The slot lifecycle needs it before the worker
reports it, since readiness is the page `initialized` under the CRC the
BEAM committed, never under one the page claims. The fake device seals
its commits with it too, so the two cannot drift apart unseen:
`pool-lifecycle-smoke` reaches `ready` only if this CRC equals the real
writer's.
""".

-include("orchestrator_abi.hrl").

-export([crc/4]).

-doc "The sealed identity CRC for slot `K` of `Class` at generation `G` running workload `Ref`.".
-spec crc(non_neg_integer(), non_neg_integer(), pos_integer(), non_neg_integer()) ->
    non_neg_integer().
crc(K, Class, G, Ref) ->
    Header = chryso_abi_codec:worker_identity_header_to_binary(#{
        magic => ?CHRYSO_MAGIC_WORKER_IDENTITY,
        abi_version => ?CHRYSO_ABI_VERSION,
        slot => K,
        class => Class,
        generation => G,
        workload_ref => Ref,
        crc32 => 0,
        desired => ?CHRYSO_SLOT_DESIRED_RUN,
        completion_ack => 0,
        round => 0
    }),
    Page = <<Header/binary, 0:((4096 - byte_size(Header)) * 8)>>,
    <<_:32/binary, Crc:32/little, _/binary>> = chryso_abi_codec:seal_worker_identity(Page),
    Crc.

-module(chryso_pool_identity_tests).
-moduledoc """
`chryso_pool_identity:crc/4` against the C writer, and the codec's seal
against its own checker.

The pinned CRCs are the ones `pool_fixture.c` printed on the guest
(`POOL_FIXTURE|identity|slot=K|gen=G|crc=C`, pool-readiness-smoke) for the
identities it wrote through `identity_write`: slot 0 (small) and slot 12
(large) at their own references, and slot 1's identity naming slot 2. A
CRC computed any other way than the writer's fails them.

| Planted defect | Caught by |
|---|---|
| the seal over the whole page (the bug this found) | crc_matches_the_c_writer_test, a_sealed_page_passes_the_checker_test |
| the class left out | crc_matches_the_c_writer_test |
""".
-include_lib("eunit/include/eunit.hrl").
-include("orchestrator_abi.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

crc_matches_the_c_writer_test() ->
    ?assertEqual(2747437627, chryso_pool_identity:crc(0, 0, 1, 0)),
    ?assertEqual(183179675, chryso_pool_identity:crc(12, 1, 1, 12)),
    ?assertEqual(3780907611, chryso_pool_identity:crc(2, 0, 1, 1)).

%% The codec's seal and checker agree on a page with live fields set, as
%% beam_server writes it (`desired` run after the seal).
a_sealed_page_passes_the_checker_test() ->
    Header = chryso_abi_codec:worker_identity_header_to_binary(#{
        magic => ?CHRYSO_MAGIC_WORKER_IDENTITY,
        abi_version => ?CHRYSO_ABI_VERSION,
        slot => 3,
        class => 0,
        generation => 7,
        workload_ref => 99,
        crc32 => 0,
        desired => ?CHRYSO_SLOT_DESIRED_RUN,
        completion_ack => 0,
        round => 0
    }),
    Page = <<Header/binary, 0:((?CHRYSO_WORKER_IDENTITY_SIZE - byte_size(Header)) * 8)>>,
    ?assertEqual(
        ok, chryso_abi_codec:check_worker_identity(chryso_abi_codec:seal_worker_identity(Page))
    ).

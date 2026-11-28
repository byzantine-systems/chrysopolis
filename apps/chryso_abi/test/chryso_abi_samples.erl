-module(chryso_abi_samples).
-moduledoc "Valid sample pages, mirroring `tools/abi/samples.zig`. Each passes its checker.".

-include("orchestrator_abi.hrl").

-export([page/1, checkers/0, reseal_bank/2]).

-doc "Every generated checker, by name.".
-spec checkers() -> [atom()].
checkers() ->
    [
        root_status_page,
        spec_header,
        spec_bank,
        ctl_command,
        ctl_reply,
        arena_status,
        erts_args,
        pool_command,
        pool_reply,
        pool_empty_body,
        pool_commit_body,
        pool_ack_body,
        pool_publish_body,
        worker_identity,
        worker_status,
        request_journal,
        completion_journal
    ].

-doc "A valid snapshot for the named checker.".
-spec page(atom()) -> binary().
page(root_status_page) ->
    Zero = chryso_abi_codec:root_status_page_from_binary(
        <<0:(?CHRYSO_ROOT_STATUS_PAGE_SIZE * 8)>>
    ),
    #{header := Header, children := [First | Rest]} = Zero,
    Event = #{
        ticks => 1,
        kind => ?CHRYSO_ROOT_EVENT_KIND_BOOT,
        child => 255,
        flags => 0,
        detail => 0,
        a => 0,
        b => 0
    },
    chryso_abi_codec:root_status_page_to_binary(Zero#{
        header := Header#{
            magic := ?CHRYSO_MAGIC_STATUS,
            abi_version := ?CHRYSO_ABI_VERSION,
            child_count := ?CHRYSO_CHILD_COUNT,
            seq := 2,
            root_generation := 1,
            beam_incarnation := 1,
            now_ticks := 9,
            cntfrq := 62500000,
            event_head := 130,
            event_dropped := 2,
            applied_spec_generation := 1
        },
        children := [
            First#{
                state := ?CHRYSO_ROOT_CHILD_WIRE_STATE_LIVE,
                desired := ?CHRYSO_ROOT_DESIRED_RUNNING
            }
            | Rest
        ],
        events := lists:duplicate(?CHRYSO_EVENT_COUNT, Event)
    });
page(Spec) when Spec =:= spec_header; Spec =:= spec_bank ->
    Header = chryso_abi_codec:spec_header_to_binary(#{
        magic => ?CHRYSO_MAGIC_SPEC,
        abi_version => ?CHRYSO_ABI_VERSION,
        active_bank => 0
    }),
    Bank = chryso_abi_codec:seal_spec_bank(
        chryso_abi_codec:spec_bank_to_binary(#{
            generation => 1,
            length => ?CHRYSO_SPEC_BANK_SIZE,
            crc32 => 0,
            record_count => ?CHRYSO_CHILD_COUNT,
            bank_seq => 2,
            budget => lists:duplicate(?CHRYSO_CHILD_COUNT, 3),
            desired => binary:copy(<<?CHRYSO_ROOT_DESIRED_RUNNING>>, ?CHRYSO_CHILD_COUNT)
        })
    ),
    <<Header/binary, Bank/binary, 0:(?CHRYSO_SPEC_BANK_SIZE * 8)>>;
page(ctl_command) ->
    chryso_abi_codec:ctl_command_to_binary(#{
        magic => ?CHRYSO_MAGIC_COMMAND,
        version => ?CHRYSO_ABI_VERSION,
        opcode => ?CHRYSO_PP_OPCODE_HELLO,
        args => [1, 2, 3, 4]
    });
page(ctl_reply) ->
    chryso_abi_codec:ctl_reply_to_binary(#{
        magic => ?CHRYSO_MAGIC_REPLY,
        version => ?CHRYSO_ABI_VERSION,
        result => ?CHRYSO_CTL_RESULT_OK,
        values => [5, 6, 7, 8]
    });
page(pool_command) ->
    chryso_abi_codec:pool_command_to_binary(#{
        magic => ?CHRYSO_MAGIC_POOL_COMMAND,
        version => ?CHRYSO_ABI_VERSION,
        op => ?CHRYSO_POOL_OP_BUMP_ROUND,
        slot => 3,
        generation => 7,
        body => <<0:2048>>
    });
page(pool_reply) ->
    chryso_abi_codec:pool_reply_to_binary(#{
        magic => ?CHRYSO_MAGIC_POOL_REPLY,
        version => ?CHRYSO_ABI_VERSION,
        result => ?CHRYSO_POOL_RESULT_OK,
        slot => 3,
        generation => 7,
        round => 12,
        ticks => 16#1234_5678,
        value => 5
    });
page(pool_empty_body) ->
    chryso_abi_codec:pool_empty_body_to_binary(#{});
page(pool_commit_body) ->
    chryso_abi_codec:pool_commit_body_to_binary(#{workload_ref => 16#0123_4567_89ab_cdef});
page(pool_ack_body) ->
    chryso_abi_codec:pool_ack_body_to_binary(#{ack => 3});
%% A WORK request as the BEAM hands it to beam_server: no generation or
%% sequence yet, four payload bytes.
page(pool_publish_body) ->
    chryso_abi_codec:journal_entry_to_binary(#{
        generation => 0,
        sequence => 0,
        request_id => 9,
        workload_id => ?CHRYSO_NATIVE_WORKLOAD_ECHO,
        deadline_ticks => 1000,
        kind => ?CHRYSO_REQUEST_KIND_WORK,
        status => 0,
        payload_length => 4,
        flags => 0,
        payload => <<1, 2, 3, 4, 0:(188 * 8)>>
    });
page(arena_status) ->
    chryso_abi_codec:arena_status_to_binary(#{
        magic => ?CHRYSO_MAGIC_ARENA,
        version => ?CHRYSO_ABI_VERSION,
        last_refused_call => ?CHRYSO_ARENA_CALL_MMAP,
        last_refused_errno => 12,
        seq => 9,
        arena_base => 16#4000_0000,
        arena_size => 16#2000_0000,
        calls => [3, 4, 1, 1],
        refused => 1,
        fixed => 1,
        fixed_relocated => 1,
        mapped_bytes => 16#1_0000,
        unmapped_bytes => 16#1000,
        brk_high => 16#4001_0000,
        map_low => 16#5fff_0000,
        last_refused_len => 16#4000_0000,
        mapped_pages => 16,
        incarnation => 2,
        relocated_pages => 1,
        map_start => 16#6000_0000,
        map_top => 16#5fff_0000,
        live_pages => 15,
        hole_pages => 1,
        none_pages => 4,
        zeroed_pages => 12
    });
page(erts_args) ->
    Unused = #{flag => ?CHRYSO_ERTS_FLAG_NONE, value => 0},
    chryso_abi_codec:erts_args_to_binary(#{
        magic => ?CHRYSO_MAGIC_ERTS_ARGS,
        version => ?CHRYSO_ABI_VERSION,
        entries => [#{flag => ?CHRYSO_ERTS_FLAG_MM_MCS, value => 0}, Unused, Unused, Unused]
    });
page(worker_identity) ->
    Header = chryso_abi_codec:worker_identity_header_to_binary(#{
        magic => ?CHRYSO_MAGIC_WORKER_IDENTITY,
        abi_version => ?CHRYSO_ABI_VERSION,
        slot => 3,
        class => 0,
        generation => 7,
        workload_ref => 11,
        crc32 => 0,
        desired => ?CHRYSO_SLOT_DESIRED_RUN,
        completion_ack => 4,
        round => 9
    }),
    chryso_abi_codec:seal_worker_identity(pad(Header, ?CHRYSO_WORKER_IDENTITY_SIZE));
page(worker_status) ->
    Header = chryso_abi_codec:worker_status_header_to_binary(#{
        magic => ?CHRYSO_MAGIC_WORKER_STATUS,
        abi_version => ?CHRYSO_ABI_VERSION,
        slot => 3,
        class => 0,
        generation => 7,
        phase => ?CHRYSO_WORKER_PHASE_READY,
        health => ?CHRYSO_WORKER_HEALTH_HEALTHY,
        request_ack => 4,
        heartbeat_ticks => 100,
        accepted_count => 4,
        completed_count => 3,
        queue_depth => 1,
        failed_count => 0,
        status_seq => 6,
        round_echo => 9,
        progress => 512,
        fail_reason => ?CHRYSO_WORKER_FAIL_REASON_NONE,
        identity_crc32 => identity_crc32()
    }),
    pad(Header, ?CHRYSO_WORKER_STATUS_SIZE);
page(request_journal) ->
    journal(?CHRYSO_MAGIC_REQUEST, ?CHRYSO_REQUEST_KIND_WORK);
page(completion_journal) ->
    journal(?CHRYSO_MAGIC_COMPLETION, ?CHRYSO_COMPLETION_KIND_WORK).

%% The status page repeats the CRC of the identity the worker accepted.
identity_crc32() ->
    #{header := #{crc32 := Crc}} = chryso_abi_codec:worker_identity_from_binary(
        page(worker_identity)
    ),
    Crc.

%% Sequences 6..20 are live, so the ring has wrapped; sequence 20 carries a full payload.
journal(Magic, Kind) ->
    Header = chryso_abi_codec:journal_header_to_binary(#{
        magic => Magic,
        abi_version => ?CHRYSO_ABI_VERSION,
        slot => 3,
        generation => 7,
        published_seq => 20,
        capacity => ?CHRYSO_JOURNAL_CAPACITY,
        entry_size => ?CHRYSO_JOURNAL_ENTRY_SIZE
    }),
    Slots = maps:from_list([
        {(Seq - 1) rem ?CHRYSO_JOURNAL_CAPACITY, entry(Seq, Kind)}
     || Seq <- lists:seq(6, 20)
    ]),
    Entries = <<
        <<(maps:get(Slot, Slots))/binary>>
     || Slot <- lists:seq(0, ?CHRYSO_JOURNAL_CAPACITY - 1)
    >>,
    <<Header/binary, Entries/binary>>.

entry(Seq, Kind) ->
    Length =
        case Seq of
            20 -> ?CHRYSO_JOURNAL_PAYLOAD_SIZE;
            _ -> Seq * 13 rem ?CHRYSO_JOURNAL_PAYLOAD_SIZE
        end,
    Payload = <<
        (binary:copy(<<Seq>>, Length))/binary, 0:((?CHRYSO_JOURNAL_PAYLOAD_SIZE - Length) * 8)
    >>,
    chryso_abi_codec:journal_entry_to_binary(#{
        generation => 7,
        sequence => Seq,
        request_id => Seq,
        workload_id => 1,
        deadline_ticks => 0,
        kind => Kind,
        status => 0,
        payload_length => Length,
        flags => 0,
        payload => Payload
    }).

pad(Bin, Size) ->
    <<Bin/binary, 0:((Size - byte_size(Bin)) * 8)>>.

-doc "Recomputes bank `Index`'s CRC after a test edits it.".
-spec reseal_bank(binary(), 0 | 1) -> binary().
reseal_bank(Page, Index) ->
    Offset = ?CHRYSO_SPEC_PAGE_BANKS_OFFSET + Index * ?CHRYSO_SPEC_BANK_SIZE,
    <<Pre:Offset/binary, Bank:?CHRYSO_SPEC_BANK_SIZE/binary, Post/binary>> = Page,
    <<Pre/binary, (chryso_abi_codec:seal_spec_bank(Bank))/binary, Post/binary>>.

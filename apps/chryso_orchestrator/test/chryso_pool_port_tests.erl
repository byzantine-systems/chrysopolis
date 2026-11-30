-module(chryso_pool_port_tests).
-moduledoc """
`chryso_pool_port` against `pool_device_script`: its closed and open table,
the reopen backoff, a lost bump closing the channel, the refusals, a fresh
snapshot for every slot read, every request op's answer read from its reply
alone, malformed arguments refused before the device, and the scan tick.

| Planted defect | Caught by |
|---|---|
| a cached snapshot served to later reads | every_read_takes_a_fresh_snapshot |
| a failed call answered `{not_sent, closed}` | a_failed_call_is_lost_and_reopens |
| an ok with round 0 read as a refusal | new_ops_answer_from_the_reply_alone |
| publish's refusal dropping the judged ack | new_ops_answer_from_the_reply_alone |
| the local body check skipped | malformed_arguments_are_refused_here |
| the tick skipping a committed slot | the_tick_hints_committed_slots_and_forgets_stale_ones |
| a stale hint keeping its slot | the_tick_hints_committed_slots_and_forgets_stale_ones |
| a commit ok not adding its slot | the_tick_hints_committed_slots_and_forgets_stale_ones |
""".
-include_lib("eunit/include/eunit.hrl").
-include("orchestrator_abi.hrl").

-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).

port_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun closed_refuses_bumps_until_it_opens/1,
        fun a_failed_call_is_lost_and_reopens/1,
        fun refusals_and_answers_decode/1,
        fun every_read_takes_a_fresh_snapshot/1,
        fun unreadable_files_read_unknown_and_torn/1,
        fun new_ops_answer_from_the_reply_alone/1,
        fun malformed_arguments_are_refused_here/1,
        fun the_tick_hints_committed_slots_and_forgets_stale_ones/1,
        fun no_tick_sends_nothing/1
    ]}.

setup() ->
    {ok, _} = pool_device_script:start(),
    ok.

cleanup(_) ->
    case whereis(chryso_pool_port) of
        undefined ->
            ok;
        Pid ->
            unlink(Pid),
            exit(Pid, kill),
            wait_down(Pid)
    end,
    ok = pool_device_script:stop().

start_port() ->
    start_port(0).

start_port(ScanMs) ->
    {ok, Pid} = chryso_pool_port:start_link(pool_device_script, ?LAYOUT, #{scan_ms => ScanMs}),
    unlink(Pid),
    Pid.

request({Server, Req}) ->
    gen_server:call(Server, Req, 1000).

reply(Result, Round, Ticks) ->
    chryso_abi_codec:pool_reply_to_binary(#{
        magic => ?CHRYSO_MAGIC_POOL_REPLY,
        version => ?CHRYSO_ABI_VERSION,
        result => Result,
        slot => 1,
        generation => 1,
        round => Round,
        ticks => Ticks,
        value => 0
    }).

reply(Result, Value) ->
    chryso_abi_codec:pool_reply_to_binary(#{
        magic => ?CHRYSO_MAGIC_POOL_REPLY,
        version => ?CHRYSO_ABI_VERSION,
        result => Result,
        slot => 1,
        generation => 1,
        round => 0,
        ticks => 0,
        value => Value
    }).

decoded_calls() ->
    [
        begin
            {ok, D} = chryso_abi_codec:decode_pool_command(C),
            D
        end
     || C <- pool_device_script:calls()
    ].

echo(Id, Payload) ->
    #{id => Id, workload => 1, deadline => 0, kind => work, payload => Payload}.

closed_refuses_bumps_until_it_opens(_) ->
    ok = pool_device_script:push(open, {error, ebusy}),
    ok = pool_device_script:push(open, {ok, h}),
    _ = start_port(),
    First = request(chryso_pool_port:bump_request(1, 1)),
    ok = until(fun() -> pool_device_script:count(open) =:= 2 end),
    ok = pool_device_script:push(call, {ok, reply(?CHRYSO_POOL_RESULT_OK, 5, 77)}),
    Second = request(chryso_pool_port:bump_request(1, 1)),
    [?_assertEqual({not_sent, closed}, First), ?_assertEqual({ok, 5, 77}, Second)].

a_failed_call_is_lost_and_reopens(_) ->
    ok = pool_device_script:push(open, {ok, h}),
    ok = pool_device_script:push(open, {ok, h}),
    _ = start_port(),
    ok = until(fun() -> pool_device_script:count(open) =:= 1 end),
    ok = pool_device_script:push(call, {error, eio}),
    Lost = request(chryso_pool_port:bump_request(0, 1)),
    Closed = request(chryso_pool_port:bump_request(0, 1)),
    ok = until(fun() -> pool_device_script:count(open) =:= 2 end),
    [
        ?_assertEqual(lost, Lost),
        ?_assertEqual({not_sent, closed}, Closed),
        ?_assertEqual(1, pool_device_script:count(close))
    ].

refusals_and_answers_decode(_) ->
    ok = pool_device_script:push(open, {ok, h}),
    _ = start_port(),
    ok = until(fun() -> pool_device_script:count(open) =:= 1 end),
    ok = pool_device_script:push(call, {ok, reply(?CHRYSO_POOL_RESULT_STALE, 3, 0)}),
    ok = pool_device_script:push(call, {ok, <<"garbage">>}),
    Stale = request(chryso_pool_port:bump_request(2, 9)),
    Garbage = request(chryso_pool_port:bump_request(2, 9)),
    [Cmd | _] = pool_device_script:calls(),
    {ok, Decoded} = chryso_abi_codec:decode_pool_command(Cmd),
    [
        ?_assertEqual({refused, stale}, Stale),
        ?_assertEqual(lost, Garbage),
        ?_assertMatch(#{op := ?CHRYSO_POOL_OP_BUMP_ROUND, slot := 2, generation := 9}, Decoded)
    ].

every_read_takes_a_fresh_snapshot(_) ->
    _ = start_port(),
    ok = pool_device_script:set(pool, <<0:(3 * (2 * 4096 + 64) * 8)>>),
    _ = [request(chryso_pool_port:read_request(K)) || K <- [0, 1, 2, 1]],
    [
        ?_assertEqual(4, pool_device_script:count(read_pool)),
        ?_assertEqual(4, pool_device_script:count(read_root))
    ].

unreadable_files_read_unknown_and_torn(_) ->
    _ = start_port(),
    ok = pool_device_script:set(pool, <<0:(3 * (2 * 4096 + 64) * 8)>>),
    Dormant = request(chryso_pool_port:read_request(2)),
    ok = pool_device_script:set(pool, <<>>),
    Torn = request(chryso_pool_port:read_request(0)),
    [
        ?_assertMatch(
            #{root := unknown, root_stamp := {0, 0, 0}, worker := dormant, seq := 0, now := 0},
            Dormant
        ),
        ?_assertMatch(#{worker := torn}, Torn)
    ].

%% P3: every op's answer is a function of the reply alone. The new ops'
%% replies carry round 0, so an ok must not read as a refusal; publish's
%% value is the sequence on ok and the judged ack on a refusal.
new_ops_answer_from_the_reply_alone(_) ->
    ok = pool_device_script:push(open, {ok, h}),
    _ = start_port(),
    ok = until(fun() -> pool_device_script:count(open) =:= 1 end),
    Replies = [
        reply(?CHRYSO_POOL_RESULT_OK, 0),
        reply(?CHRYSO_POOL_RESULT_OK, 7),
        reply(?CHRYSO_POOL_RESULT_FULL, 3),
        reply(?CHRYSO_POOL_RESULT_STALE, 3),
        reply(?CHRYSO_POOL_RESULT_OK, 2),
        reply(?CHRYSO_POOL_RESULT_OK, 5),
        reply(?CHRYSO_POOL_RESULT_IDLE, 4)
    ],
    [ok = pool_device_script:push(call, {ok, R}) || R <- Replies],
    Got = [
        request(chryso_pool_port:commit_request(1, 4, 99)),
        request(chryso_pool_port:publish_request(1, 4, echo(10, <<"hi">>))),
        request(chryso_pool_port:publish_request(1, 4, echo(11, <<>>))),
        request(chryso_pool_port:publish_request(1, 4, echo(12, <<>>))),
        request(chryso_pool_port:ack_request(1, 4, 2)),
        request(chryso_pool_port:hint_request(1, 4)),
        request(chryso_pool_port:hint_request(1, 4))
    ],
    [Commit, Publish | _] = Calls = decoded_calls(),
    Ops = [Op || #{op := Op} <- Calls],
    Entry = chryso_abi_codec:journal_entry_from_binary(maps:get(body, Publish)),
    [
        ?_assertEqual(
            [ok, {ok, 7}, {full, 3}, {refused, stale, 3}, {ok, 2}, {ok, 5}, {idle, 4}], Got
        ),
        ?_assertEqual(
            [
                ?CHRYSO_POOL_OP_COMMIT_IDENTITY,
                ?CHRYSO_POOL_OP_PUBLISH_REQUEST,
                ?CHRYSO_POOL_OP_PUBLISH_REQUEST,
                ?CHRYSO_POOL_OP_PUBLISH_REQUEST,
                ?CHRYSO_POOL_OP_ACK_COMPLETION,
                ?CHRYSO_POOL_OP_HINT,
                ?CHRYSO_POOL_OP_HINT
            ],
            Ops
        ),
        ?_assertMatch(
            #{workload_ref := 99},
            chryso_abi_codec:pool_commit_body_from_binary(maps:get(body, Commit))
        ),
        ?_assertMatch(
            #{request_id := 10, generation := 0, sequence := 0, payload_length := 2}, Entry
        )
    ].

%% A body built from a malformed argument is refused here and never sent,
%% so the channel stays open for everyone else.
malformed_arguments_are_refused_here(_) ->
    ok = pool_device_script:push(open, {ok, h}),
    _ = start_port(),
    ok = until(fun() -> pool_device_script:count(open) =:= 1 end),
    TooLong = request(chryso_pool_port:publish_request(0, 1, echo(1, binary:copy(<<1>>, 193)))),
    ZeroAck = request(chryso_pool_port:ack_request(0, 1, 0)),
    BadSlot = request(chryso_pool_port:hint_request(70000, 1)),
    [
        ?_assertEqual({refused, bad_request, 0}, TooLong),
        ?_assertEqual({refused, bad_request}, ZeroAck),
        ?_assertEqual({refused, bad_request}, BadSlot),
        ?_assertEqual(0, pool_device_script:count(call)),
        ?_assertEqual(0, pool_device_script:count(close))
    ].

%% P6: the tick hints every slot this port committed, in slot order, and
%% forgets one whose hint is refused stale.
the_tick_hints_committed_slots_and_forgets_stale_ones(_) ->
    ok = pool_device_script:push(open, {ok, h}),
    [
        ok = pool_device_script:push(call, {ok, R})
     || R <- [
            reply(?CHRYSO_POOL_RESULT_OK, 0),
            reply(?CHRYSO_POOL_RESULT_OK, 0),
            reply(?CHRYSO_POOL_RESULT_IDLE, 0),
            reply(?CHRYSO_POOL_RESULT_STALE, 0)
        ]
    ],
    _ = start_port(25),
    ok = until(fun() -> pool_device_script:count(open) =:= 1 end),
    ok = request(chryso_pool_port:commit_request(2, 3, 0)),
    ok = request(chryso_pool_port:commit_request(0, 5, 0)),
    ok = until(fun() -> pool_device_script:count(call) >= 4 end),
    Hints = [
        {Op, K, G}
     || #{op := Op, slot := K, generation := G} <- lists:sublist(decoded_calls(), 3, 2)
    ],
    Stats = request(chryso_pool_port:stats_request()),
    [
        ?_assertEqual([{?CHRYSO_POOL_OP_HINT, 0, 5}, {?CHRYSO_POOL_OP_HINT, 2, 3}], Hints),
        ?_assertMatch(#{committed := #{0 := 5}}, Stats),
        ?_assertNot(is_map_key(2, maps:get(committed, Stats))),
        ?_assertMatch(#{idle := 1}, Stats)
    ].

no_tick_sends_nothing(_) ->
    ok = pool_device_script:push(open, {ok, h}),
    ok = pool_device_script:push(call, {ok, reply(?CHRYSO_POOL_RESULT_OK, 0)}),
    _ = start_port(0),
    ok = until(fun() -> pool_device_script:count(open) =:= 1 end),
    ok = request(chryso_pool_port:commit_request(1, 1, 0)),
    timer:sleep(150),
    [?_assertEqual(1, pool_device_script:count(call))].

until(Pred) -> until(Pred, 100).
until(_Pred, 0) ->
    timeout;
until(Pred, N) ->
    case Pred() of
        true ->
            ok;
        false ->
            timer:sleep(10),
            until(Pred, N - 1)
    end.

wait_down(Pid) ->
    Ref = monitor(process, Pid),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end.

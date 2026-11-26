-module(chryso_pool_port_tests).
-moduledoc """
`chryso_pool_port` against `pool_device_script`: its closed and open table,
the reopen backoff, a lost bump closing the channel, the refusals, and a
fresh snapshot for every slot read.

| Planted defect | Caught by |
|---|---|
| a cached snapshot served to later reads | every_read_takes_a_fresh_snapshot |
| a failed call answered `{not_sent, closed}` | a_failed_call_is_lost_and_reopens |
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
        fun unreadable_files_read_unknown_and_torn/1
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
    {ok, Pid} = chryso_pool_port:start_link(pool_device_script, ?LAYOUT),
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
        ticks => Ticks
    }).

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
    ok = pool_device_script:set(pool, <<0:(3 * 4096 * 8)>>),
    _ = [request(chryso_pool_port:read_request(K)) || K <- [0, 1, 2, 1]],
    [
        ?_assertEqual(4, pool_device_script:count(read_pool)),
        ?_assertEqual(4, pool_device_script:count(read_root))
    ].

unreadable_files_read_unknown_and_torn(_) ->
    _ = start_port(),
    ok = pool_device_script:set(pool, <<0:(3 * 4096 * 8)>>),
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

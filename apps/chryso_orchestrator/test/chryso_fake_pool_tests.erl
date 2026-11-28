-module(chryso_fake_pool_tests).
-moduledoc """
`chryso_fake_pool` through the real `chryso_pool_port`, so every answer goes
through the codec, `chryso_pool_page` and `chryso_slot_observe` as on the
guest. One case per row of the bump decision, in the C order, and one per
worker mode.

| Planted defect | Caught by |
|---|---|
| the stale check before the identity check | a_corrupt_identity_is_refused_before_a_stale_generation |
| a stalled worker answering the round | a_stall_never_answers |
| a page stamp taken after Root's counter | stamps_never_pass_roots_counter |
""".
-include_lib("eunit/include/eunit.hrl").

-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).

fake_pool_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun a_wanted_slot_reads_initialized/1,
        fun an_idle_worker_answers_each_round/1,
        fun a_stall_never_answers/1,
        fun a_spinning_worker_moves_progress/1,
        fun refusals_follow_the_c_order/1,
        fun a_corrupt_identity_is_refused_before_a_stale_generation/1,
        fun the_last_round_is_exhausted/1,
        fun a_dropped_reply_is_lost_but_applied/1,
        fun garbage_and_torn_pages_never_crash_a_read/1,
        fun a_dead_worker_reads_stopped/1,
        fun stamps_never_pass_roots_counter/1,
        fun a_hint_wakes_a_worker_with_queued_jobs/1
    ]}.

setup() ->
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, Pid} = chryso_pool_port:start_link(chryso_fake_pool, ?LAYOUT),
    unlink(Pid),
    ok = until(fun chryso_fake_pool:held/0),
    Pid.

cleanup(Pid) ->
    exit(Pid, kill),
    wait_down(Pid),
    ok = chryso_fake_pool:stop().

request({Server, Req}) ->
    gen_server:call(Server, Req, 1000).

read(K) -> request(chryso_pool_port:read_request(K)).
bump(K, G) -> request(chryso_pool_port:bump_request(K, G)).

conditions(K, Want) ->
    #{root := Root, worker := Worker} = read(K),
    chryso_slot_observe:conditions(#{root => Root, worker => Worker, want => Want}).

a_wanted_slot_reads_initialized(_) ->
    ok = chryso_fake_pool:want(1, 3, 99),
    C = conditions(1, #{generation => 3, identity_crc => 99}),
    Other = read(0),
    [
        ?_assertMatch({true, 3}, maps:get(initialized, C)),
        ?_assertMatch(#{root := #{state := live, slot_generation := 3}}, read(1)),
        ?_assertMatch(#{worker := dormant}, Other)
    ].

an_idle_worker_answers_each_round(_) ->
    ok = chryso_fake_pool:want(0, 1, 5),
    {ok, 1, _} = bump(0, 1),
    #{worker := #{round_echo := E1}} = read(0),
    {ok, 2, _} = bump(0, 1),
    #{worker := #{round_echo := E2}, seq := Seq} = read(0),
    [?_assertEqual({1, 2}, {E1, E2}), ?_assertEqual(6, Seq)].

a_stall_never_answers(_) ->
    ok = chryso_fake_pool:want(0, 1, 5),
    ok = chryso_fake_pool:mode(0, stall),
    {ok, 1, _} = bump(0, 1),
    {ok, 2, _} = bump(0, 1),
    #{worker := #{round_echo := Echo, progress := P}} = read(0),
    [?_assertEqual(0, Echo), ?_assertEqual(0, P), ?_assertEqual(2, chryso_fake_pool:round(0))].

a_spinning_worker_moves_progress(_) ->
    ok = chryso_fake_pool:want(2, 1, 5),
    ok = chryso_fake_pool:mode(2, spin),
    _ = [{ok, _, _} = bump(2, 1) || _ <- [1, 2, 3]],
    ?_assertMatch(#{worker := #{round_echo := 3, progress := 3}}, read(2)).

refusals_follow_the_c_order(_) ->
    ok = chryso_fake_pool:want(0, 4, 5),
    [
        ?_assertEqual({refused, bad_slot}, bump(3, 1)),
        ?_assertEqual({refused, dormant}, bump(1, 1)),
        ?_assertEqual({refused, stale}, bump(0, 3)),
        ?_assertEqual(#{}, chryso_fake_pool:bumps())
    ].

a_corrupt_identity_is_refused_before_a_stale_generation(_) ->
    ok = chryso_fake_pool:want(0, 4, 5),
    ok = chryso_fake_pool:corrupt_identity(0),
    ?_assertEqual({refused, invalid_identity}, bump(0, 3)).

the_last_round_is_exhausted(_) ->
    ok = chryso_fake_pool:want(0, 1, 5),
    ok = chryso_fake_pool:near_exhaustion(0),
    Last = bump(0, 1),
    [
        ?_assertMatch({ok, 16#FFFFFFFFFFFFFFFF, _}, Last),
        ?_assertEqual({refused, exhausted}, bump(0, 1))
    ].

a_dropped_reply_is_lost_but_applied(_) ->
    ok = chryso_fake_pool:want(0, 1, 5),
    ok = chryso_fake_pool:drop_next(),
    Lost = bump(0, 1),
    Closed = bump(0, 1),
    ok = until(fun chryso_fake_pool:held/0),
    Again = bump(0, 1),
    [
        ?_assertEqual(lost, Lost),
        ?_assertEqual({not_sent, closed}, Closed),
        ?_assertMatch({ok, 2, _}, Again),
        ?_assertEqual(#{0 => 2}, chryso_fake_pool:bumps())
    ].

garbage_and_torn_pages_never_crash_a_read(_) ->
    ok = chryso_fake_pool:want(0, 1, 5),
    ok = chryso_fake_pool:want(1, 1, 5),
    ok = chryso_fake_pool:mode(0, garbage),
    ok = chryso_fake_pool:mode(1, torn),
    #{worker := Garbage} = read(0),
    #{worker := Torn} = read(1),
    [?_assert(lists:member(Garbage, [torn, invalid, dormant])), ?_assertEqual(torn, Torn)].

a_dead_worker_reads_stopped(_) ->
    ok = chryso_fake_pool:want(0, 2, 5),
    ok = chryso_fake_pool:mode(0, dead),
    C = conditions(0, #{generation => 2, identity_crc => 5}),
    [
        ?_assertMatch(#{root := #{state := stopped, slot_generation := 2}}, read(0)),
        ?_assertMatch({false, _}, maps:get(initialized, C))
    ].

stamps_never_pass_roots_counter(_) ->
    ok = chryso_fake_pool:want(0, 1, 5),
    {ok, 1, Ticks} = bump(0, 1),
    #{worker := #{heartbeat_ticks := Stamp}, now := Now} = read(0),
    [?_assert(Stamp =< Now), ?_assertEqual(Ticks, Stamp)].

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

%% HINT as runtime_pool_hint decides it: with nothing waiting it is idle
%% unless the worker's page shows queued jobs, and then it wakes the worker.
a_hint_wakes_a_worker_with_queued_jobs(_) ->
    ok = chryso_fake_pool:stop_row(1),
    ok = request(chryso_pool_port:commit_request(1, 2, 0)),
    ok = chryso_fake_pool:start(1, 2),
    Before = chryso_fake_pool:wakes(1),
    Idle = request(chryso_pool_port:hint_request(1, 2)),
    ok = chryso_fake_pool:queued(1, 1),
    Busy = request(chryso_pool_port:hint_request(1, 2)),
    After = chryso_fake_pool:wakes(1),
    [
        ?_assertEqual({idle, 0}, Idle),
        ?_assertEqual({ok, 0}, Busy),
        ?_assertEqual(Before + 1, After)
    ].

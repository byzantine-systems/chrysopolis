-module(chryso_dispatch_tests).
-moduledoc """
The dispatcher's process against the real port over the fake device: one
request end to end, the refusals a caller can see, the caller-side bound
under a flood (D4), and the decision log replaying through the core.

| Planted defect | Caught by |
|---|---|
| the bound not checked | a_flood_is_held_to_the_bound |
| a place not given back on a reply | a_flood_is_held_to_the_bound |
| the log's base not advanced when it drops its oldest step | the_log_replays |
| a port answer dropped instead of fed | an_echo_comes_back_through_the_pool |
""".
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).

config(Overrides) ->
    maps:merge(
        #{
            slot_max => 13,
            keep => 8,
            burst => 64,
            window => 1000,
            max_pending => 64,
            drain_ms => 10,
            routes_ms => 20,
            routes => fun() -> [#{slot => 1, class => 0, generation => 2}] end
        },
        Overrides
    ).

until(F) -> until(F, 300).
until(_F, 0) ->
    timeout;
until(F, N) ->
    case F() of
        true ->
            ok;
        _ ->
            timer:sleep(10),
            until(F, N - 1)
    end.

request({Server, Req}) -> gen_server:call(Server, Req, 1000).

%% The fake pool, its port, and slot 1 committed and started at generation 2
%% when Started is true (otherwise left stopped and uncommitted).
pool(Started) ->
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, Port} = chryso_pool_port:start_link(chryso_fake_pool, ?LAYOUT),
    unlink(Port),
    ok = until(fun chryso_fake_pool:held/0),
    case Started of
        true ->
            ok = chryso_fake_pool:stop_row(1),
            ok = request(chryso_pool_port:commit_request(1, 2, 0)),
            ok = chryso_fake_pool:start(1, 2);
        false ->
            ok
    end,
    Port.

dispatcher(Overrides) ->
    %% The dispatcher emits telemetry events (B6.11).
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, D} = chryso_dispatch:start_link(config(Overrides)),
    unlink(D),
    %% The first routes read is in before any submit.
    ok = until(fun() -> lists:keymember(routes, 1, [I || {I, _} <- chryso_dispatch:decisions()]) end),
    D.

stop(Pids) ->
    [
        begin
            Ref = monitor(process, P),
            exit(P, kill),
            receive
                {'DOWN', Ref, process, P, _} -> ok
            end
        end
     || P <- Pids
    ],
    ok = chryso_fake_pool:stop().

an_echo_comes_back_through_the_pool_test() ->
    Port = pool(true),
    D = dispatcher(#{}),
    Answer = chryso_dispatch:submit(0, #{workload => 1, payload => <<"hi">>}, 2000),
    Stats = chryso_dispatch:stats(),
    stop([D, Port]),
    ?assertEqual({ok, <<"hi">>}, Answer),
    ?assertMatch(#{offered := 1, pending := 0, core := #{offered := 1, admitted := 1}}, Stats).

no_route_is_rejected_test() ->
    Port = pool(true),
    D = dispatcher(#{routes => fun() -> [] end}),
    Other = chryso_dispatch:submit(1, #{workload => 1, payload => <<>>}, 500),
    stop([D, Port]),
    ?assertEqual({rejected, noslot}, Other).

the_rate_refuses_past_the_burst_test() ->
    Port = pool(true),
    D = dispatcher(#{burst => 2, window => 100000}),
    Answers = [
        chryso_dispatch:submit(0, #{workload => 1, payload => <<N>>}, 2000)
     || N <- [1, 2, 3]
    ],
    stop([D, Port]),
    ?assertEqual([{ok, <<1>>}, {ok, <<2>>}, {busy, rate}], Answers).

%% Slot 1 is routed but never committed, so its publish is refused and the
%% request waits queued until its deadline settles it.
a_queued_request_expires_test() ->
    Port = pool(false),
    D = dispatcher(#{}),
    Answer = chryso_dispatch:submit(0, #{workload => 1, payload => <<>>}, 100),
    Stats = chryso_dispatch:stats(),
    stop([D, Port]),
    ?assertEqual(expired, Answer),
    ?assertMatch(#{pending := 0}, Stats).

%% D4: 40 callers at once against a bound of 4 on a slot that never serves.
%% Exactly 4 get a place and later expire; the rest are refused at once,
%% and the dispatcher's mailbox never holds more than the bound of submits.
a_flood_is_held_to_the_bound_test() ->
    Port = pool(false),
    D = dispatcher(#{max_pending => 4}),
    Self = self(),
    Callers = [
        spawn_link(fun() ->
            Self !
                {answer, self(), chryso_dispatch:submit(0, #{workload => 1, payload => <<>>}, 300)}
        end)
     || _ <- lists:seq(1, 40)
    ],
    Peak = peak_queue(D, 50, 0),
    Answers = [
        receive
            {answer, C, A} -> A
        end
     || C <- Callers
    ],
    Stats = chryso_dispatch:stats(),
    stop([D, Port]),
    Busy = length([x || {busy, pending} <- Answers]),
    Expired = length([x || expired <- Answers]),
    ?assertEqual({36, 4}, {Busy, Expired}),
    ?assert(Peak =< 4),
    ?assertMatch(#{offered := 40, pending := 0, pending_refused := 36}, Stats).

%% The most submit calls seen waiting in the dispatcher's mailbox at once.
peak_queue(_D, 0, Peak) ->
    Peak;
peak_queue(D, N, Peak) ->
    Submits =
        case erlang:process_info(D, messages) of
            {messages, Ms} -> length([x || {'$gen_call', _, {submit, _, _, _}} <- Ms]);
            undefined -> 0
        end,
    timer:sleep(1),
    peak_queue(D, N - 1, max(Peak, Submits)).

%% With a log of 16 steps, the run drops many, so the base must follow.
the_log_replays_test() ->
    Port = pool(true),
    D = dispatcher(#{log_limit => 16}),
    _ = [
        chryso_dispatch:submit(0, #{workload => 1, payload => <<N>>}, 2000)
     || N <- lists:seq(1, 5)
    ],
    _ = chryso_dispatch:submit(1, #{workload => 1, payload => <<>>}, 2000),
    Replay = chryso_dispatch:replay(),
    stop([D, Port]),
    ?assertEqual(ok, Replay).

a_stopped_dispatcher_answers_down_test() ->
    Port = pool(true),
    D = dispatcher(#{}),
    stop([D, Port]),
    ?assertEqual({error, down}, chryso_dispatch:submit(0, #{workload => 1, payload => <<>>}, 100)).

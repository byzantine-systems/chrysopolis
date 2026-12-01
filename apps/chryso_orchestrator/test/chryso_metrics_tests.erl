-module(chryso_metrics_tests).
-moduledoc """
The sampler's process (`chryso_metrics`) against fake servers: a port that
answers a snapshot, a fleet that answers a real `chryso_slot_fleet` model,
and a dispatcher that answers stats. Each fake is a registered process that
answers calls from a fun, or never (a hung server).

What is checked: a read with every server answering is in the ring with its
samples valid; a server that is gone or hung makes exactly its samples
`unreadable` (never zero) and never blocks the sampler, which keeps
answering calls; a late answer is never counted in a later read; the ring
keeps its bound and counts drops (S1, live); telemetry replies are counted
per window by kind; and a detached handler is reattached and that window's
reply figures marked `detached`.

| Planted defect | Caught by |
|---|---|
| a hung read awaited with `receive_response` (the sampler blocks) | a_hung_server_never_blocks_the_sampler |
| the request collection kept across reads (a late answer lands in the next read) | a_late_answer_is_not_counted_later |
| the `detached` mark left out | a_detached_handler_marks_its_window |
| `aggregate/0` validating on a clock an hour late (every sample stale) | aggregate_folds_the_newest_read |
| a killed sampler's handler taken for the next one's (`already_exists` ignored) | a_killed_sampler_does_not_blind_the_next |
| `read_now` answered with a read already out | a_read_now_is_requested_after_its_call |
| a tick finishing a read however young | a_tick_does_not_cut_a_read_short |
""".
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(CLASSES, [0, 0, 1]).
-define(SNAP, chryso_metrics_test_snapshot).
-define(FLEET, chryso_metrics_test_fleet).
-define(DISPATCH, chryso_metrics_test_dispatch).

%% --- fixture --------------------------------------------------------------------

%% Another suite in the same VM may have left telemetry running with a
%% killed sampler's handler attached: each case starts from none.
setup() ->
    {ok, Apps} = application:ensure_all_started(telemetry),
    _ = telemetry:detach({chryso_metrics, reply}),
    Apps.

cleanup(Apps) ->
    [ok = application:stop(A) || A <- lists:reverse(Apps)],
    ok.

metrics_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun every_answer_gives_valid_samples/1,
        fun a_gone_server_is_unreadable/1,
        fun a_hung_server_never_blocks_the_sampler/1,
        fun a_late_answer_is_not_counted_later/1,
        fun the_ring_keeps_its_bound/1,
        fun replies_are_counted_by_kind/1,
        fun a_detached_handler_marks_its_window/1,
        fun a_killed_sampler_does_not_blind_the_next/1,
        fun a_read_now_is_requested_after_its_call/1,
        fun a_tick_does_not_cut_a_read_short/1,
        fun aggregate_folds_the_newest_read/1,
        fun off_reads_nothing/1
    ]}.

%% A registered fake: each call is answered by `Answer(Request)`, or left
%% unanswered when it returns `hang`.
fake(Name, Answer) ->
    Pid = spawn(fun() -> fake_loop(Answer) end),
    true = register(Name, Pid),
    Pid.

fake_loop(Answer) ->
    receive
        {'$gen_call', From, Request} ->
            case Answer(Request) of
                hang -> ok;
                Reply -> gen:reply(From, Reply)
            end,
            fake_loop(Answer);
        stop ->
            ok
    end.

snapshot() ->
    #{
        fence => #{root_generation => 1, seq => 2},
        slots => [
            #{
                slot => K,
                root => #{state => stopped, slot_generation => 0},
                worker => dormant,
                identity => none
            }
         || K <- [0, 1, 2]
        ]
    }.

fleet_model() ->
    {ok, M} = chryso_slot_fleet:init(#{
        classes => ?CLASSES,
        life => #{
            start_deadline_ms => 400,
            command_ms => 30,
            backoff => #{
                first_ms => 10,
                cap_ms => 1000,
                jitter => equal,
                clear_ms => infinity,
                budget => 3,
                window_ms => 100000,
                reset_on_success => false,
                seed => 7
            }
        },
        budgets => [#{limit => {count, 1}, window => always}]
    }),
    M.

stats() ->
    #{
        core => #{offered => 5, admitted => 3, rate => 1, noslot => 1, full => 0, expired => 0},
        per_slot => #{0 => 1},
        in_flight => #{0 => 1},
        answers => #{ok => 2, busy => 1, rejected => 1},
        oldest_pending_ms => 7
    }.

fakes(Overrides) ->
    Answers = maps:merge(
        #{
            ?SNAP => fun(snapshot) -> snapshot() end,
            ?FLEET => fun(model) -> fleet_model() end,
            ?DISPATCH => fun(stats) -> stats() end
        },
        Overrides
    ),
    [fake(Name, A) || Name := A <- Answers, A =/= gone].

start(Config) ->
    {ok, Pid} = chryso_metrics:start_link(
        maps:merge(
            #{
                period_ms => 60000,
                ring => 8,
                classes => ?CLASSES,
                servers => #{snapshot => ?SNAP, fleet => ?FLEET, dispatch => ?DISPATCH}
            },
            Config
        )
    ),
    unlink(Pid),
    Pid.

stop(Pids) ->
    [
        begin
            exit(P, kill),
            wait_dead(P)
        end
     || P <- Pids
    ],
    ok.

wait_dead(P) ->
    Ref = monitor(process, P),
    receive
        {'DOWN', Ref, process, P, _} -> ok
    end.

by_metric(Samples, Metric) ->
    [S || S <- Samples, chryso_metric:metric(S) =:= Metric].

%% The read the sampler takes at start, once it is in.
first_read() ->
    first_read(50).

first_read(0) ->
    error(no_read);
first_read(N) ->
    case chryso_metrics:latest() of
        none ->
            timer:sleep(10),
            first_read(N - 1);
        Entry ->
            Entry
    end.

%% --- cases ----------------------------------------------------------------------

every_answer_gives_valid_samples(_) ->
    Fakes = fakes(#{}),
    S = start(#{}),
    {1, #{samples := Samples}} = first_read(),
    stop([S | Fakes]),
    Counts = by_metric(Samples, slots_unassigned),
    [
        ?_assertEqual([2, 1], [chryso_metric:value(C) || C <- Counts]),
        ?_assertEqual([], [R || X <- Samples, R <- [chryso_metric:reason(X)], R =:= unreadable]),
        ?_assertEqual([3], [chryso_metric:value(X) || X <- by_metric(Samples, admitted)]),
        ?_assertEqual([2], [chryso_metric:value(X) || X <- by_metric(Samples, terminal)])
    ].

%% aggregate/0 folds the newest read, validated at the call: its values are
%% the ones the fakes fix (classes [0, 0, 1], every slot unassigned, five
%% offered, the oldest pending 7 ms), and nothing fresh is tallied invalid.
aggregate_folds_the_newest_read(_) ->
    Fakes = fakes(#{}),
    S = start(#{}),
    _ = first_read(),
    Agg = chryso_metrics:aggregate(),
    stop([S | Fakes]),
    One = fun(V) -> #{count => 1, sum => V, min => V, max => V} end,
    [
        ?_assertMatch(#{value := #{count := 1, sum := 2}}, maps:get({slots_unassigned, 0}, Agg)),
        ?_assertEqual(One(1), maps:get(value, maps:get({slots_unassigned, 1}, Agg))),
        ?_assertEqual(One(5), maps:get(value, maps:get({offered, pool}, Agg))),
        ?_assertEqual(One(7), maps:get(value, maps:get({oldest_pending, pool}, Agg))),
        ?_assertEqual(#{}, maps:get(invalid, maps:get({offered, pool}, Agg))),
        ?_assertEqual(
            [],
            [
                K
             || K := #{invalid := I} <- Agg, maps:is_key(unreadable, I) orelse maps:is_key(stale, I)
            ]
        )
    ].

a_gone_server_is_unreadable(_) ->
    Fakes = fakes(#{?DISPATCH => gone}),
    S = start(#{}),
    {1, #{samples := Samples}} = first_read(),
    stop([S | Fakes]),
    Dispatch = by_metric(Samples, offered) ++ by_metric(Samples, accepted_to_terminal),
    Counts = by_metric(Samples, slots_ready),
    [
        ?_assertEqual([unreadable, unreadable], [chryso_metric:reason(X) || X <- Dispatch]),
        ?_assertEqual([none, none], [chryso_metric:value(X) || X <- Dispatch]),
        ?_assertEqual([none, none], [chryso_metric:reason(X) || X <- Counts])
    ].

%% A hung fleet: the sampler still answers calls at once, and the read
%% completes at the next tick with the fleet's samples unreadable.
a_hung_server_never_blocks_the_sampler(_) ->
    Fakes = fakes(#{?FLEET => fun(model) -> hang end}),
    S = start(#{period_ms => 100}),
    T0 = erlang:monotonic_time(millisecond),
    none = chryso_metrics:latest(),
    Quick = erlang:monotonic_time(millisecond) - T0,
    {1, #{samples := Samples}} = first_read(),
    stop([S | Fakes]),
    [
        ?_assert(Quick < 50),
        ?_assertEqual([unreadable, unreadable], [
            chryso_metric:reason(X)
         || X <- by_metric(Samples, slots_ready)
        ]),
        ?_assertEqual(
            [none], lists:usort([chryso_metric:reason(X) || X <- by_metric(Samples, offered)])
        )
    ].

%% A dispatcher that answers the first read's request only after that read
%% was finished without it, and never answers a later one: the late answer
%% must not complete the second read, which it was never sent for.
a_late_answer_is_not_counted_later(_) ->
    Fakes = fakes(#{?DISPATCH => gone}),
    Late = spawn(fun() -> late_loop(none) end),
    true = register(?DISPATCH, Late),
    S = start(#{period_ms => 100}),
    {1, #{samples := First}} = first_read(),
    Late ! release,
    {2, #{samples := Second}} = wait_read(2),
    stop([S, Late | Fakes]),
    [
        ?_assertEqual([unreadable], [chryso_metric:reason(X) || X <- by_metric(First, offered)]),
        ?_assertEqual([unreadable], [chryso_metric:reason(X) || X <- by_metric(Second, offered)])
    ].

late_loop(Held) ->
    receive
        {'$gen_call', From, stats} when Held =:= none ->
            late_loop(From);
        {'$gen_call', _From, stats} ->
            late_loop(Held);
        release when Held =/= none ->
            gen:reply(Held, stats()),
            late_loop(Held)
    end.

wait_read(N) ->
    wait_read(N, 100).

wait_read(_N, 0) ->
    error(no_read);
wait_read(N, Tries) ->
    case chryso_metrics:latest() of
        {M, _} = E when M >= N ->
            E;
        _ ->
            timer:sleep(10),
            wait_read(N, Tries - 1)
    end.

%% S1 in the process: five reads into a ring of three keep the last three
%% and count two dropped.
the_ring_keeps_its_bound(_) ->
    Fakes = fakes(#{}),
    S = start(#{ring => 3}),
    _ = first_read(),
    lists:foreach(fun(_) -> _ = chryso_metrics:read_now() end, lists:seq(1, 4)),
    #{entries := Entries, dropped := Dropped} = chryso_metrics:history(),
    stop([S | Fakes]),
    [
        ?_assertEqual([3, 4, 5], [N || {N, _} <- Entries]),
        ?_assertEqual(2, Dropped)
    ].

replies_are_counted_by_kind(_) ->
    Fakes = fakes(#{}),
    S = start(#{}),
    _ = first_read(),
    [
        telemetry:execute([chryso, dispatch, reply], #{latency_ms => L}, #{answer => K, class => 0})
     || {K, L} <- [{ok, 4}, {ok, 6}, {busy, 1}, {surprise, 3}]
    ],
    %% An event the handler does not understand is ignored, never a crash.
    telemetry:execute([chryso, dispatch, reply], #{latency_ms => -1}, #{answer => ok}),
    {2, #{samples := Samples}} = chryso_metrics:read_now(),
    Replies =
        #{
            maps:get(reason, chryso_metric:labels(X)) => chryso_metric:value(X)
         || X <- by_metric(Samples, replies)
        },
    Latency =
        #{
            maps:get(reason, chryso_metric:labels(X)) => {
                chryso_metric:value(X), chryso_metric:reason(X)
            }
         || X <- by_metric(Samples, reply_latency)
        },
    {3, #{samples := Next}} = chryso_metrics:read_now(),
    Attached = [
        H
     || #{id := {chryso_metrics, reply}} = H <- telemetry:list_handlers([chryso, dispatch, reply])
    ],
    stop([S | Fakes]),
    [
        ?_assertMatch(#{ok := 2, busy := 1, other := 1, failed := 0}, Replies),
        ?_assertEqual({5.0, none}, maps:get(ok, Latency)),
        ?_assertEqual({none, empty}, maps:get(failed, Latency)),
        ?_assertEqual([0], lists:usort([chryso_metric:value(X) || X <- by_metric(Next, replies)])),
        ?_assertMatch([_], Attached)
    ].

a_detached_handler_marks_its_window(_) ->
    Fakes = fakes(#{}),
    S = start(#{}),
    _ = first_read(),
    ok = telemetry:detach({chryso_metrics, reply}),
    {2, #{samples := Marked}} = chryso_metrics:read_now(),
    telemetry:execute([chryso, dispatch, reply], #{latency_ms => 2}, #{answer => ok}),
    {3, #{samples := After}} = chryso_metrics:read_now(),
    stop([S | Fakes]),
    [
        ?_assertEqual(
            [detached], lists:usort([chryso_metric:reason(X) || X <- by_metric(Marked, replies)])
        ),
        ?_assertEqual([1], [
            chryso_metric:value(X)
         || X <- by_metric(After, replies), chryso_metric:labels(X) =:= #{reason => ok}
        ])
    ].

%% A sampler killed outright runs no `terminate`, so its handler stays
%% attached, bumping counters nobody reads. The next sampler must count its
%% own replies, never report zero for a window in which one was answered.
a_killed_sampler_does_not_blind_the_next(_) ->
    Fakes = fakes(#{}),
    Old = start(#{}),
    _ = first_read(),
    stop([Old]),
    S = start(#{}),
    _ = first_read(),
    telemetry:execute([chryso, dispatch, reply], #{latency_ms => 4}, #{answer => ok, class => 0}),
    {2, #{samples := Samples}} = chryso_metrics:read_now(),
    Ok = [
        chryso_metric:value(X)
     || X <- by_metric(Samples, replies), chryso_metric:labels(X) =:= #{reason => ok}
    ],
    stop([S | Fakes]),
    ?_assertEqual([1], Ok).

%% `read_now` is for a sample at a known moment, so its answer must come
%% from a read requested after the call. The dispatcher here answers each
%% request with how many it has been asked, the second one after a pause:
%% a caller that arrives during that pause must see the third.
a_read_now_is_requested_after_its_call(_) ->
    Fakes = fakes(#{?DISPATCH => gone}),
    Counting = spawn(fun() -> counting_loop(0) end),
    true = register(?DISPATCH, Counting),
    S = start(#{}),
    _ = first_read(),
    Self = self(),
    spawn(fun() -> Self ! {early, chryso_metrics:read_now()} end),
    timer:sleep(50),
    {_, #{samples := Late}} = chryso_metrics:read_now(),
    Early =
        receive
            {early, {_, #{samples := E}}} -> E
        after 2000 -> []
        end,
    stop([S, Counting | Fakes]),
    [
        ?_assertEqual([2], [chryso_metric:value(X) || X <- by_metric(Early, offered)]),
        ?_assertEqual([3], [chryso_metric:value(X) || X <- by_metric(Late, offered)])
    ].

%% A read taken outside the schedule is this period's read: the tick that
%% falls while it is out must let it finish, not answer its caller with
%% whatever had arrived. The dispatcher takes 250 ms per answer and the
%% period is 400 ms, so a read asked for at 300 ms is out across the tick.
a_tick_does_not_cut_a_read_short(_) ->
    Fakes = fakes(#{?DISPATCH => gone}),
    Slow = spawn(fun() -> slow_loop(250) end),
    true = register(?DISPATCH, Slow),
    S = start(#{period_ms => 400}),
    _ = first_read(),
    timer:sleep(50),
    {_, #{samples := Samples}} = chryso_metrics:read_now(),
    stop([S, Slow | Fakes]),
    ?_assertEqual([none], [chryso_metric:reason(X) || X <- by_metric(Samples, offered)]).

slow_loop(Ms) ->
    receive
        {'$gen_call', From, stats} ->
            timer:sleep(Ms),
            gen:reply(From, stats()),
            slow_loop(Ms)
    end.

counting_loop(N) ->
    receive
        {'$gen_call', From, stats} ->
            N1 = N + 1,
            N1 =:= 2 andalso timer:sleep(200),
            #{core := Core} = Stats = stats(),
            gen:reply(From, Stats#{core := Core#{offered := N1}}),
            counting_loop(N1)
    end.

off_reads_nothing(_) ->
    Fakes = fakes(#{}),
    S = start(#{period_ms => 0}),
    timer:sleep(50),
    Latest = chryso_metrics:latest(),
    Handlers = telemetry:list_handlers([chryso, dispatch, reply]),
    stop([S | Fakes]),
    [?_assertEqual(none, Latest), ?_assertEqual([], Handlers)].

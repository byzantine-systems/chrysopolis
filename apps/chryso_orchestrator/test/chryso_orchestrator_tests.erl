-module(chryso_orchestrator_tests).
-moduledoc """
The tree against `chryso_fake_root`. Scans are driven by hand (`scan/0`), so
the only clock a test waits on is the command deadline. Every case ends with
the decision log replaying through the pure step, and the root port handed
exactly the commands the controller decided.

| Planted defect | Caught by |
|---|---|
| the controller sends every command twice | the send accounting in want_restarts_once and lost_reply_restarts_once. Root's fence makes the copy `already_done`, so the restart counts alone miss it, and the log, written before the effects, still replays |
""".
-include_lib("eunit/include/eunit.hrl").

-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(DEADLINE, 100).
-define(CONFIG, #{
    drivers => [0, 1, 2, 3],
    scan_ms => 600000,
    deadline_ms => ?DEADLINE,
    backoff_ms => {50, 400},
    settle_ms => 0,
    floor => 0
}).

orchestrator_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun every_driver_ready/1,
        fun torn_page_is_unknown/1,
        fun want_restarts_once/1,
        fun lost_reply_restarts_once/1,
        fun port_crash_forgets_nothing/1,
        fun gone_is_never_commanded/1,
        fun busy_channel_restarts_once/1,
        fun suspended_port_leaves_the_controller_answering/1,
        fun crash_looping_port_stops_the_tree/1
    ]}.

setup() ->
    _ = persistent_term:erase({chryso_orchestrator, wants}),
    {ok, _} = chryso_fake_root:start(),
    %% The dispatcher emits telemetry events (B6.11).
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, Sup} = chryso_orchestrator_sup:start_link(chryso_fake_root, ?CONFIG),
    unlink(Sup),
    Sup.

cleanup(Sup) ->
    Ref = monitor(process, Sup),
    exit(Sup, shutdown),
    receive
        {'DOWN', Ref, process, Sup, _} -> ok
    after 5000 -> error(sup_did_not_stop)
    end,
    ok = chryso_fake_root:stop(),
    _ = persistent_term:erase({chryso_orchestrator, wants}),
    ok.

%% The root port was handed exactly the commands the controller decided.
sent_as_decided() ->
    #{decided := Decided, sent := Sent} = chryso_orchestrator:accounting(),
    Decided =:= Sent.

%% --- cases ----------------------------------------------------------------------

every_driver_ready(_) ->
    ok = chryso_orchestrator:scan(),
    #{conditions := Conditions, observed := Observed} = chryso_orchestrator:status(),
    [
        ?_assertEqual(#{C => {ready, settled} || C <- [0, 1, 2, 3]}, Conditions),
        ?_assertMatch(#{root_generation := 1, beam_incarnation := 1}, Observed),
        ?_assertEqual(match, chryso_orchestrator:replay()),
        ?_assertEqual(true, sent_as_decided())
    ].

%% A torn read after a known page changes nothing. A controller whose first
%% read is torn knows nothing and commands nothing.
torn_page_is_unknown(_) ->
    ok = chryso_orchestrator:scan(),
    Known = chryso_orchestrator:status(),
    ok = chryso_fake_root:tear(true),
    ok = chryso_orchestrator:scan(),
    Kept = chryso_orchestrator:status(),
    Ctl = whereis(chryso_lifecycle_ctl),
    exit(Ctl, kill),
    ok = until(fun() -> fresh(chryso_lifecycle_ctl, Ctl) end),
    ok = chryso_orchestrator:scan(),
    #{conditions := Conditions, observed := Observed} = chryso_orchestrator:status(),
    Want = chryso_orchestrator:want(1),
    ok = chryso_fake_root:tear(false),
    [
        ?_assertEqual(Known, Kept),
        ?_assertEqual(#{C => {unknown, no_observation} || C <- [0, 1, 2, 3]}, Conditions),
        ?_assertEqual(unknown, Observed),
        ?_assertEqual({error, no_observation}, Want),
        ?_assertEqual([], chryso_fake_root:accepted()),
        ?_assertEqual(match, chryso_orchestrator:replay()),
        ?_assertEqual(true, sent_as_decided())
    ].

want_restarts_once(_) ->
    ok = chryso_orchestrator:scan(),
    {ok, T} = chryso_orchestrator:want(1),
    ok = until(fun() -> length(chryso_fake_root:accepted()) =:= 1 end),
    ok = rounds(3),
    {ok, T} = chryso_orchestrator:want(1, T),
    ok = rounds(3),
    #{conditions := #{1 := Timer}} = chryso_orchestrator:status(),
    [
        ?_assertMatch([{1, _}], chryso_fake_root:accepted()),
        ?_assertEqual({ready, settled}, Timer),
        ?_assertEqual(match, chryso_orchestrator:replay()),
        ?_assertEqual(true, sent_as_decided())
    ].

%% Root acts, the reply is lost, the deadline fires, and the next read shows
%% the restart, so nothing is resent.
lost_reply_restarts_once(_) ->
    ok = chryso_orchestrator:scan(),
    ok = chryso_fake_root:drop_next(),
    {ok, _} = chryso_orchestrator:want(1),
    ok = chryso_root_port:sync(1000),
    ok = until(fun deadline_fired/0),
    ok = rounds(3),
    ok = until(fun deadline_fired/0),
    ok = rounds(3),
    [
        ?_assertMatch([{1, _}], chryso_fake_root:accepted()),
        ?_assertEqual(match, chryso_orchestrator:replay()),
        ?_assertEqual(true, sent_as_decided())
    ].

%% A port crash restarts the controller, which keeps the want and finds it
%% already satisfied.
port_crash_forgets_nothing(_) ->
    ok = chryso_orchestrator:scan(),
    {ok, _} = chryso_orchestrator:want(1),
    ok = until(fun() -> length(chryso_fake_root:accepted()) =:= 1 end),
    Ctl = whereis(chryso_lifecycle_ctl),
    exit(whereis(chryso_root_port), kill),
    ok = until(fun() -> fresh(chryso_lifecycle_ctl, Ctl) end),
    ok = rounds(3),
    #{conditions := #{1 := Timer}} = chryso_orchestrator:status(),
    [
        ?_assertEqual({ready, settled}, Timer),
        ?_assertMatch([{1, _}], chryso_fake_root:accepted()),
        ?_assertEqual(match, chryso_orchestrator:replay()),
        ?_assertEqual(true, sent_as_decided())
    ].

%% Driver 3 has a budget of 1: the second fault gives it up.
gone_is_never_commanded(_) ->
    ok = chryso_orchestrator:scan(),
    resume = chryso_fake_root:fault(3),
    _ = chryso_fake_root:fault(3),
    ok = chryso_orchestrator:scan(),
    {ok, _} = chryso_orchestrator:want(3),
    ok = rounds(3),
    #{conditions := #{3 := Eth}} = chryso_orchestrator:status(),
    [
        ?_assertEqual({gone, gave_up}, Eth),
        ?_assertEqual([], chryso_fake_root:accepted()),
        ?_assertEqual(match, chryso_orchestrator:replay()),
        ?_assertEqual(true, sent_as_decided())
    ].

%% Another opener holds the channel: the port's open gets ebusy, Root never
%% sees the command, the deadline fires and the unchanged page allows the
%% resend. The port holds no handle between commands.
busy_channel_restarts_once(_) ->
    ok = chryso_orchestrator:scan(),
    Idle = chryso_fake_root:held(),
    ok = chryso_fake_root:busy_next(),
    {ok, _} = chryso_orchestrator:want(1),
    ok = chryso_root_port:sync(1000),
    Refused = chryso_fake_root:accepted(),
    ok = until(fun deadline_fired/0),
    ok = until(fun() -> length(chryso_fake_root:accepted()) =:= 1 end),
    ok = rounds(3),
    [
        ?_assertEqual(false, Idle),
        ?_assertEqual([], Refused),
        ?_assertMatch([{1, _}], chryso_fake_root:accepted()),
        ?_assertEqual(false, chryso_fake_root:held()),
        ?_assertEqual(match, chryso_orchestrator:replay()),
        ?_assertEqual(true, sent_as_decided())
    ].

%% The chosen failure: past the drivers' supervisor's intensity (3 in 10 s)
%% the tree shuts down instead of looping, since the top restarts no half.
crash_looping_port_stops_the_tree(Sup) ->
    Ref = monitor(process, Sup),
    lists:foreach(
        fun(_) ->
            Port = whereis(chryso_root_port),
            exit(Port, kill),
            _ = until(fun() -> fresh(chryso_root_port, Port) end, 20)
        end,
        lists:seq(1, 4)
    ),
    Down =
        receive
            {'DOWN', Ref, process, Sup, Reason} -> Reason
        after 2000 -> alive
        end,
    ?_assertEqual(shutdown, Down).

%% --- helpers --------------------------------------------------------------------

%% The explicit event a lost command waits for: its deadline reached the
%% controller, as the decision log shows.
%% The controller never waits on the port: with the port suspended mid-run, a
%% want still goes out as a request and every view still answers at once.
suspended_port_leaves_the_controller_answering(_) ->
    ok = chryso_orchestrator:scan(),
    ok = sys:suspend(chryso_root_port),
    Views = [
        fun chryso_orchestrator:status/0,
        fun() -> chryso_orchestrator:want(1) end,
        fun chryso_orchestrator:decisions/0,
        fun chryso_orchestrator:replay/0
    ],
    Took = [element(1, timer:tc(V, millisecond)) || V <- Views],
    ok = sys:resume(chryso_root_port),
    [
        ?_assert(lists:all(fun(T) -> T < 100 end, Took)),
        ?_assertEqual(match, chryso_orchestrator:replay())
    ].

deadline_fired() ->
    {Entries, _Dropped} = chryso_orchestrator:decisions(),
    lists:any(fun({Input, _}) -> element(1, Input) =:= deadline end, Entries).

%% Let queued commands reach the fake, their replies reach the controller, and
%% the controller read the result.
rounds(0) ->
    ok;
rounds(N) ->
    ok = chryso_root_port:sync(1000),
    ok = chryso_orchestrator:scan(),
    rounds(N - 1).

until(Pred) ->
    until(Pred, 100).

%% One `Request` to the process registered as `Name` (the root port's `sync`
%% or the controller's `scan`), through the request API: `{reply, _}`,
%% `timeout`, or `down` when it is not registered or died with the request.
nudge(Name, Request) ->
    case whereis(Name) of
        undefined ->
            down;
        Pid ->
            case gen_server:receive_response(gen_server:send_request(Pid, Request), 1000) of
                {reply, Reply} -> {reply, Reply};
                timeout -> timeout;
                {error, {_Reason, _ServerRef}} -> down
            end
    end.

until(_Pred, 0) ->
    timeout;
until(Pred, N) ->
    %% Nudge the port and the controller; either may be down mid-restart,
    %% which the request answers instead of an exit.
    _ = nudge(chryso_root_port, sync),
    _ = nudge(chryso_lifecycle_ctl, scan),
    case Pred() of
        true ->
            ok;
        false ->
            timer:sleep(10),
            until(Pred, N - 1)
    end.

fresh(Name, Old) ->
    case whereis(Name) of
        undefined -> false;
        Old -> false;
        _ -> true
    end.

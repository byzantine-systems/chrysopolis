-module(prop_slots).
-moduledoc """
The running pool tree against `chryso_fake_pool`, as a `proper_statem`: wants,
worker modes (idle, spin, stall, dead, garbage, torn) and kills of a slot
controller, the pool port, the keeper and the operator interleave.

Laws, checked after every command:

- **replay**: the operator's decision log and every running slot
  controller's replay through their pure steps.
- **one controller per slot**: every child of the slot supervisor is the
  registered controller of exactly one slot.
- **crashes are the kills**: the keeper's crash window for each slot holds
  exactly the kills of that slot's controller since the keeper last started.
  No worker mode (garbage and torn pages included) crashes a controller.

After the run, once the tree settles:

- **quarantine is per slot**: a slot is quarantined exactly when it was
  killed more than its budget since the keeper last started, and every other
  slot has a controller.
- **converges**: a wanted slot that is not quarantined is deployed at its
  newest generation when its worker answers (idle, spin), reads hung when
  it stalls, and is never deployed when its page is dead, garbage or torn.

The process kills stay within the pool supervisor's intensity (3 in 10 s),
so the tree itself never gives up here; `chryso_slots_tests` covers that.

| Planted defect | Caught by |
|---|---|
| the keeper ignores a controller's death | crashes are the kills |
| the operator adapter drops `crashed` | quarantine is per slot |
| the operator adapter feeds a read's observation before its crashes | quarantine is per slot |
| the operator adapter drops `recovered` (a restarted operator forgets the budget) | quarantine is per slot |
| a stalled worker answers rounds in the fake | converges |
""".
-behaviour(proper_statem).
-include_lib("proper/include/proper.hrl").

-export([prop_slots/0]).
-export([initial_state/0, command/1, precondition/2, postcondition/3, next_state/3]).
-export([want/1, mode/2, kill_slot/1, crash_loop/2, kill/1, wait/1]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(SLOTS, [0, 1, 2]).
-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).
-define(BUDGET, 2).
-define(ROUND_MS, 40).
-define(HANG, 2).
-define(MODES, [idle, spin, stall, dead, garbage, torn]).
-define(DRIVERS, #{
    drivers => [0, 1, 2, 3],
    scan_ms => 600000,
    deadline_ms => 30,
    backoff_ms => {10, 40},
    settle_ms => 0,
    floor => 0
}).
-define(POOL, #{
    device => chryso_fake_pool,
    layout => ?LAYOUT,
    round_ms => ?ROUND_MS,
    round_deadline_ms => 30,
    hang_rounds => ?HANG,
    grace_rounds => 0,
    resync_ms => 20,
    start_deadline_ms => 500,
    backoff => #{
        first_ms => 10,
        cap_ms => 40,
        jitter => none,
        clear_ms => 600000,
        budget => ?BUDGET,
        window_ms => 600000,
        reset_on_success => false,
        seed => 0
    },
    degraded_percent => 50
}).

prop_slots() ->
    ?FORALL(
        Cmds,
        commands(?MODULE),
        begin
            Sup = start(),
            {History, State, Result} = run_commands(?MODULE, Cmds),
            Final = settled(State),
            stop(Sup),
            ?WHENFAIL(
                io:format(
                    "history: ~p~nstate: ~p~nresult: ~p~nsettled: ~p~n",
                    [History, State, Result, Final]
                ),
                aggregate(
                    command_names(Cmds),
                    Result =:= ok andalso Final =:= []
                )
            )
        end
    ).

%% --- model --------------------------------------------------------------------

%% wants: newest generation per slot. hits: kills of each slot's controller
%% since the keeper last started. restarts: kills of the pool's own
%% processes, bounded below the pool supervisor's intensity.
initial_state() ->
    #{wants => #{}, modes => #{K => idle || K <- ?SLOTS}, hits => #{}, restarts => 0}.

%% Random single kills seldom spend one slot's budget, so `crash_loop` kills
%% one slot until it is quarantined, and once a slot is, the operator is a
%% likelier victim: that is where a restarted operator must read the budget
%% back.
command(#{wants := Wants, hits := Hits, restarts := R}) ->
    Live = [K || K <- ?SLOTS, maps:get(K, Hits, 0) =< ?BUDGET],
    Quarantined = length(Live) < length(?SLOTS),
    frequency(
        [{3, {call, ?MODULE, want, [{K, maps:get(K, Wants, 0) + 1}]}} || K <- Live] ++
            [{3, {call, ?MODULE, mode, [elements(?SLOTS), elements(?MODES)]}}] ++
            [{2, {call, ?MODULE, kill_slot, [elements(Live)]}} || Live =/= []] ++
            [
                {1,
                    ?LET(
                        K,
                        elements(Live),
                        {call, ?MODULE, crash_loop, [K, ?BUDGET + 1 - maps:get(K, Hits, 0)]}
                    )}
             || Live =/= []
            ] ++
            [{4, {call, ?MODULE, kill, [chryso_pool_operator]}} || Quarantined, R < 2] ++
            [
                {1,
                    {call, ?MODULE, kill, [
                        elements([chryso_pool_port, chryso_slot_keeper, chryso_pool_operator])
                    ]}}
             || R < 2
            ] ++
            [{2, {call, ?MODULE, wait, [elements([?ROUND_MS, 3 * ?ROUND_MS])]}}]
    ).

%% A quarantined slot has no controller to kill or to admit a want.
precondition(#{hits := Hits}, {call, _, kill_slot, [K]}) ->
    maps:get(K, Hits, 0) =< ?BUDGET;
precondition(#{hits := Hits}, {call, _, crash_loop, [K, N]}) ->
    N =:= ?BUDGET + 1 - maps:get(K, Hits, 0) andalso N > 0;
precondition(#{hits := Hits, wants := Wants}, {call, _, want, [{K, G}]}) ->
    maps:get(K, Hits, 0) =< ?BUDGET andalso G =:= maps:get(K, Wants, 0) + 1;
precondition(#{restarts := R}, {call, _, kill, _}) ->
    R < 2;
precondition(_S, _Call) ->
    true.

next_state(#{wants := W} = S, _V, {call, _, want, [{K, G}]}) ->
    S#{wants := W#{K => G}};
next_state(#{modes := M} = S, _V, {call, _, mode, [K, Mode]}) ->
    S#{modes := M#{K => Mode}};
next_state(#{hits := H} = S, _V, {call, _, kill_slot, [K]}) ->
    S#{hits := H#{K => maps:get(K, H, 0) + 1}};
next_state(#{hits := H} = S, _V, {call, _, crash_loop, [K, N]}) ->
    S#{hits := H#{K => maps:get(K, H, 0) + N}};
next_state(#{restarts := R} = S, _V, {call, _, kill, [Name]}) ->
    %% A new keeper starts with no crash history, and so does the operator
    %% it reads back from. A restarted operator alone reads it back.
    case Name of
        chryso_pool_operator -> S#{restarts := R + 1};
        _ -> S#{restarts := R + 1, hits := #{}}
    end;
next_state(S, _V, _Call) ->
    S.

postcondition(S, Call, Result) ->
    Expected = next_state(S, Result, Call),
    Broken =
        case Result of
            timeout -> [timeout];
            _ -> laws(Expected)
        end,
    Broken =:= [] orelse io:format("after ~p: ~p~n", [Call, Broken]),
    Broken =:= [].

%% --- commands -----------------------------------------------------------------

%% Write the identity and the worker's page, then ask the slot's controller,
%% waiting for it to be up (it may be backing off after a kill).
want({K, G}) ->
    ok = chryso_fake_pool:want(K, G, G * 7),
    until(fun() ->
        case catch chryso_slots:want(K, G, G * 7) of
            ok -> true;
            _ -> false
        end
    end).

mode(K, Mode) ->
    chryso_fake_pool:mode(K, Mode).

%% Kill the slot's controller once it is up, then wait until the keeper saw
%% the crash.
kill_slot(K) ->
    Name = chryso_slots:name(K),
    maybe
        ok ?= until(fun() -> is_pid(whereis(Name)) end),
        Before = crashes(K),
        exit(whereis(Name), kill),
        until(fun() -> crashes(K) > Before end)
    end.

%% Kill one of the pool's own processes and wait for its replacement and,
%% after a keeper or port restart, for every slot's controller.
kill(Name) ->
    Old = whereis(Name),
    exit(Old, kill),
    maybe
        ok ?= until(fun() -> fresh(Name, Old) end),
        until(fun() ->
            is_pid(whereis(chryso_pool_operator)) andalso is_pid(whereis(chryso_slot_keeper))
        end)
    end.

%% `N` kills of slot `K`, each once its controller is back.
crash_loop(K, N) ->
    lists:foldl(
        fun
            (_, ok) -> kill_slot(K);
            (_, Failed) -> Failed
        end,
        ok,
        lists:seq(1, N)
    ).

wait(Ms) ->
    timer:sleep(Ms).

%% --- laws ---------------------------------------------------------------------

laws(#{hits := Hits}) ->
    Replay = [operator | [K || K <- ?SLOTS, is_pid(whereis(chryso_slots:name(K)))]],
    [{replay, W} || W <- Replay, replay(W) =/= match] ++
        [{orphan, P} || P <- children(), not lists:member(P, named())] ++
        [
            {crashes, K, crashes(K), maps:get(K, Hits, 0)}
         || K <- ?SLOTS, crashes(K) =/= maps:get(K, Hits, 0)
        ].

replay(operator) ->
    catch chryso_controller:replay(chryso_pool_operator, 1000);
replay(K) ->
    catch chryso_controller:replay(chryso_slots:name(K), 1000).

crashes(K) ->
    case catch gen_server:call(chryso_slot_keeper, read, 1000) of
        #{windows := W} -> length(maps:get(K, W, []));
        _ -> -1
    end.

children() ->
    [Pid || {_, Pid, _, _} <- supervisor:which_children(chryso_slot_sup), is_pid(Pid)].

named() ->
    [P || K <- ?SLOTS, P <- [whereis(chryso_slots:name(K))], is_pid(P)].

%% Every failed final claim, after the tree settles.
settled(#{wants := Wants, modes := Modes, hits := Hits}) ->
    timer:sleep(10 * ?ROUND_MS),
    lists:flatmap(
        fun(K) ->
            Quarantined = maps:get(K, Hits, 0) > ?BUDGET,
            Mode = maps:get(K, Modes),
            Want = maps:get(K, Wants, none),
            quarantine(K, Quarantined) ++ converged(K, Quarantined, Mode, Want)
        end,
        ?SLOTS
    ).

quarantine(K, true) ->
    case {whereis(chryso_slots:name(K)), reason(K)} of
        {undefined, quarantined} -> [];
        Other -> [{not_quarantined, K, Other}]
    end;
quarantine(K, false) ->
    case until(fun() -> is_pid(whereis(chryso_slots:name(K))) end) of
        ok -> [];
        timeout -> [{no_controller, K, reason(K)}]
    end.

converged(_K, true, _Mode, _Want) ->
    [];
converged(_K, false, _Mode, none) ->
    [];
converged(K, false, Mode, G) when Mode =:= idle; Mode =:= spin ->
    case until(fun() -> chryso_slots:deployed(K, G) end) of
        ok -> [];
        timeout -> [{not_deployed, K, G, Mode, live(K)}]
    end;
converged(K, false, stall, G) ->
    case until(fun() -> live(K) =:= {false, hung} end) of
        ok -> [];
        timeout -> [{not_hung, K, G, live(K)}]
    end;
converged(K, false, Mode, G) ->
    case chryso_slots:deployed(K, G) of
        false -> [];
        true -> [{deployed_without_a_page, K, G, Mode}]
    end.

reason(K) ->
    case catch chryso_controller:report(chryso_pool_operator, 1000) of
        #{conditions := #{K := Conds}} ->
            case chryso_cond:get(controller, Conds) of
                #{reason := R} -> R;
                absent -> absent
            end;
        _ ->
            unknown
    end.

live(K) ->
    case chryso_slots:describe(K) of
        #{conditions := #{K := Conds}} ->
            case chryso_cond:get(live, Conds) of
                #{status := S, reason := R} -> {S, R};
                absent -> absent
            end;
        unknown ->
            unknown
    end.

%% --- harness ------------------------------------------------------------------

start() ->
    erase_wants(),
    {ok, _} = chryso_fake_root:start(),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    %% The dispatcher emits telemetry events (B6.11).
    {ok, _} = application:ensure_all_started(telemetry),
    {ok, Sup} = chryso_orchestrator_sup:start_link(chryso_fake_root, ?DRIVERS, ?POOL),
    unlink(Sup),
    ok = until(fun() -> length(children()) =:= length(?SLOTS) end),
    Sup.

stop(_Sup) ->
    case whereis(chryso_orchestrator_sup) of
        undefined ->
            ok;
        Sup ->
            Ref = monitor(process, Sup),
            exit(Sup, shutdown),
            receive
                {'DOWN', Ref, process, Sup, _} -> ok
            end
    end,
    ok = chryso_fake_pool:stop(),
    ok = chryso_fake_root:stop(),
    erase_wants().

erase_wants() ->
    [persistent_term:erase({chryso_slots, want, K}) || K <- ?SLOTS],
    ok.

fresh(Name, Old) ->
    case whereis(Name) of
        Pid when is_pid(Pid) -> Pid =/= Old;
        undefined -> false
    end.

until(Pred) -> until(Pred, 150).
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

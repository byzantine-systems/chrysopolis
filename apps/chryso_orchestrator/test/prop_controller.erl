-module(prop_controller).
-moduledoc """
`chryso_controller` running `toy_reconciler` through `controller_toy_adapter`
against `controller_fake_server`, driven by random command sequences:
intents, scans, waits, a suspended and resumed server, a killed server and a
killed engine. After every command:

- replay: the decision log replays to the live model
- one input once: read numbers rise strictly through the log, so neither a
  duplicate reply nor an abandoned read's late reply reaches the model
- one read out: at most one read request is pending
- phase: the `gen_statem` state is `toy_reconciler:phase/1` of the model
- marks: every reply and deadline carries the number of reads requested when
  its command was sent
- never blocks: `report` answers within 50 ms while the server is suspended
- server death: a killed server never takes the engine down
- bounded: the log keeps at most its bound
- accounting: the server handled exactly the commands the engine decided
- intents: the kept intents change only on an intent call, and an engine
  restart feeds them back with no read out
- present time: the input the log holds just before an intent's event is a
  tick not before the call, so the intent is admitted, and what it starts
  is timed, at the time it was asked for

and `prop_wake_drives_reads`: with the resync an hour away, the model's
requeue wake alone keeps reads coming.

Each run draws the log's bound, the read deadline and the mix of commands.

Planted defects, each killed by the law named:

| Planted defect | Killed by |
|---|---|
| an intent's events applied without being recorded | replay |
| an abandoned read left in the request collection | one input once |
| the read timer requesting a read while one is out | one read out |
| the state taken before the step | phase |
| the mark taken when the outcome arrives | marks |
| `{error, _}` answers to a read unmatched | server death |
| the wake ignored | `prop_wake_drives_reads` |
| intents kept on every feed | intents |
| every command sent twice | accounting |
| an intent fed with no tick before it | present time |
| the tick fed after the intent's events | present time |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_controller_laws/0, prop_wake_drives_reads/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(ENGINE, prop_controller_engine).
-define(KEY, {?MODULE, kept}).

prop_controller_laws() ->
    ?FORALL(
        {Ring, ReadDeadline, Cmds},
        {oneof([4, 16, 64]), oneof([20, 40]), commands()},
        begin
            {Result, Problem} = run(Ring, ReadDeadline, Cmds),
            ?WHENFAIL(
                io:format("ring ~p read deadline ~p~ncommands ~p~nproblem ~p~n", [
                    Ring, ReadDeadline, Cmds, Problem
                ]),
                aggregate([element(1, C) || C <- Cmds], Result)
            )
        end
    ).

prop_wake_drives_reads() ->
    ?FORALL(
        Period,
        oneof([20, 40]),
        begin
            ok = start(64, 30, Period),
            ok = chryso_controller:intent(?ENGINE, {desire, a, 2}, 1000),
            #{asked := Before} = data(),
            %% Wait for the reads, not for a fixed time: three reads are due
            %% within a few periods, and the bound is far above that, so a
            %% loaded host cannot fail the law (W19). With the wake ignored no
            %% read ever comes, which the bound still catches.
            After = await_asked(Before + 3, 60, Period),
            ok = stop(),
            ?WHENFAIL(
                io:format("period ~p: asked ~p before, ~p after 60 periods~n", [
                    Period, Before, After
                ]),
                After - Before >= 3
            )
        end
    ).

%% `asked` once it reaches Want, or as it stands after Polls periods.
await_asked(Want, Polls, Period) ->
    #{asked := Asked} = data(),
    case Asked >= Want orelse Polls =:= 0 of
        true ->
            Asked;
        false ->
            timer:sleep(Period),
            await_asked(Want, Polls - 1, Period)
    end.

%% --- commands ---------------------------------------------------------------------

commands() ->
    ?LET(
        Weights,
        vector(7, integer(0, 4)),
        ?LET(N, integer(1, 25), vector(N, command(Weights)))
    ).

command([Wi, Ws, Ww, Wp, Wk, We, Wq]) ->
    frequency([
        {1 + Wi, {intent, oneof([a, b]), integer(0, 3)}},
        {1 + Wq, {intent_held, oneof([a, b]), integer(0, 3), oneof([30, 60])}},
        {1 + Ws, {scan}},
        {1 + Ww, {wait, oneof([5, 20, 60])}},
        {Wp, {suspend_for, oneof([10, 50, 120])}},
        {Wk, {kill_server}},
        {We, {kill_engine}}
    ]).

run(Ring, ReadDeadline, Cmds) ->
    ok = start(Ring, ReadDeadline, 3600000),
    try
        %% A killed server forgets its counts while the engine keeps its own,
        %% unlike the real tree, where the port's restart restarts the engine.
        %% So accounting is judged only while the two share an incarnation.
        {Result, Problem, _Paired} = lists:foldl(
            fun
                (Cmd, {true, none, Paired}) ->
                    Kept = kept(),
                    Paired1 =
                        case Cmd of
                            {kill_server} -> false;
                            {kill_engine} -> true;
                            _ -> Paired
                        end,
                    Asked = engine_clock(),
                    case step(Cmd, Ring, ReadDeadline) of
                        none ->
                            {R, P} = check(Cmd, Kept, Ring, Paired1, Asked),
                            {R, P, Paired1};
                        Problem0 ->
                            {false, Problem0, Paired1}
                    end;
                (_Cmd, Failed) ->
                    Failed
            end,
            {true, none, true},
            Cmds
        ),
        {Result, Problem}
    after
        ok = stop()
    end.

step({intent, K, N}, _Ring, _RD) ->
    ok = chryso_controller:intent(?ENGINE, {desire, K, N}, 1000),
    none;
%% A command held at the suspended server while reads time out and new ones
%% go out, so its answer arrives after more reads were requested than when
%% it was sent: the case the marks exist for.
step({intent_held, K, N, Ms}, _Ring, _RD) ->
    ok = controller_fake_server:suspend(),
    ok = chryso_controller:intent(?ENGINE, {desire, K, N}, 1000),
    timer:sleep(Ms),
    ok = controller_fake_server:resume(),
    none;
step({scan}, _Ring, _RD) ->
    ok = chryso_controller:scan(?ENGINE, 2000),
    none;
step({wait, Ms}, _Ring, _RD) ->
    timer:sleep(Ms),
    none;
step({suspend_for, Ms}, _Ring, _RD) ->
    ok = controller_fake_server:suspend(),
    {Took, _} = timer:tc(fun() -> chryso_controller:report(?ENGINE, 1000) end, millisecond),
    timer:sleep(Ms),
    ok = controller_fake_server:resume(),
    case Took > 50 of
        true -> {blocked, Took};
        false -> none
    end;
step({kill_server}, _Ring, _RD) ->
    ok = controller_fake_server:stop(),
    timer:sleep(10),
    {ok, _} = controller_fake_server:start(),
    case whereis(?ENGINE) of
        undefined -> engine_died;
        _ -> none
    end;
step({kill_engine}, Ring, RD) ->
    Kept = kept(),
    stop_engine(),
    {ok, _} = chryso_controller:start_link(?ENGINE, spec(Ring, RD, 3600000, 50)),
    {_State, #{model := M}} = sys:get_state(?ENGINE),
    Desired = maps:get(desired, M),
    Expected = maps:from_list([{K, N} || {desire, K, N} <- controller_toy_adapter:recall(Kept)]),
    case Desired =:= Expected of
        true -> none;
        false -> {intents_lost, Kept, Desired}
    end.

%% --- laws after a command ---------------------------------------------------------

%% The engine's clock now, in its own milliseconds since it started.
engine_clock() ->
    {_State, #{origin := Origin}} = sys:get_state(?ENGINE),
    erlang:monotonic_time(millisecond) - Origin.

check(Cmd, KeptBefore, Ring, Paired, Asked) ->
    _ = controller_fake_server:sync(),
    timer:sleep(2),
    {State, Data} = sys:get_state(?ENGINE),
    #{model := M, ring := Log, requests := Requests} = Data,
    Entries = chryso_decisions:entries(Log),
    Problems = lists:append([
        [{replay, R} || R <- [chryso_decisions:replay(Log)], R =/= match],
        [{log_behind_model} || chryso_decisions:final(Log) =/= M],
        [{phase, State, toy_reconciler:phase(M)} || State =/= toy_reconciler:phase(M)],
        [{reads_out, Reads} || Reads <- [read_labels(Requests)], length(Reads) > 1],
        [{read_twice, Ns} || Ns <- [read_numbers(Entries)], not strictly_rising(Ns)],
        [{bounded, length(Entries)} || length(Entries) > Ring],
        [{mark, Bad} || Bad <- [bad_marks(Entries, chryso_decisions:dropped(Log))], Bad =/= []],
        [
            {kept_changed, Cmd}
         || not lists:member(element(1, Cmd), [intent, intent_held]), kept() =/= KeptBefore
        ],
        [{accounting, D, S} || Paired, #{decided := D, sent := S} <- [accounting()], D =/= S],
        [{intent_before_its_time, Before, Asked} || Before <- untimely(Cmd, Entries, Asked)]
    ]),
    case Problems of
        [] -> {true, none};
        _ -> {false, Problems}
    end.

%% The input logged just before the newest event of this intent, unless it
%% is a tick at or after the call. A log too short to hold it says nothing.
untimely({Kind, K, N}, Entries, Asked) when Kind =:= intent ->
    before_desire({desire, K, N}, Entries, Asked);
untimely({intent_held, K, N, _Ms}, Entries, Asked) ->
    before_desire({desire, K, N}, Entries, Asked);
untimely(_Cmd, _Entries, _Asked) ->
    [].

before_desire(Desire, Entries, Asked) ->
    Inputs = [In || {In, _} <- Entries],
    case lists:splitwith(fun(In) -> In =/= Desire end, lists:reverse(Inputs)) of
        {_After, [Desire, {tick, T} | _]} when T >= Asked -> [];
        {_After, [Desire, Before | _]} -> [Before];
        _ -> []
    end.

%% Commands still out are counted once the server answers them, so the
%% snapshot is taken once the server is idle.
accounting() ->
    _ = controller_fake_server:sync(),
    maps:with([decided, sent], chryso_controller:snapshot(?ENGINE, 1000)).

read_labels(Requests) ->
    [L || {_, {read, _} = L} <- gen_server:reqids_to_list(Requests)].

read_numbers(Entries) ->
    [N || {{observed, Obs}, _} <- Entries, N <- [obs_number(Obs)]].

obs_number({counts, _, _, N}) -> N;
obs_number({unknown, N}) -> N.

strictly_rising([A, B | Rest]) -> A < B andalso strictly_rising([B | Rest]);
strictly_rising(_) -> true.

%% A command sent after C reads were fed carries C, or C + 1 when a read was
%% out at the time. Judged only on a log that dropped nothing.
bad_marks(_Entries, Dropped) when Dropped > 0 ->
    [];
bad_marks(Entries, 0) ->
    Indexed = lists:enumerate(Entries),
    Fed = fun(I) -> length([x || {J, {{observed, _}, _}} <- Indexed, J < I]) end,
    SentAt = #{Ref => I || {I, {_In, {_W, Effects}}} <- Indexed, {command, Ref, _, _} <- Effects},
    [
        {Ref, Mark, Fed(I)}
     || {_, {In, _}} <- Indexed,
        {Ref, Mark} <- marked(In),
        I <- [maps:get(Ref, SentAt, undefined)],
        I =/= undefined,
        Mark =/= Fed(I),
        Mark =/= Fed(I) + 1
    ].

marked({reply, Ref, _, Mark}) -> [{Ref, Mark}];
marked({deadline, Ref, Mark}) -> [{Ref, Mark}];
marked(_) -> [].

%% --- rig --------------------------------------------------------------------------

spec(Ring, ReadDeadline, Resync, Period) ->
    #{
        mod => toy_reconciler,
        params => #{period_ms => Period, deadline_ms => 200},
        adapter => controller_toy_adapter,
        adapter_params => #{},
        resync_ms => Resync,
        read_deadline_ms => ReadDeadline,
        ring => Ring,
        intent_key => ?KEY
    }.

start(Ring, ReadDeadline, Period) when Period < 1000 ->
    clean(),
    {ok, _} = controller_fake_server:start(),
    {ok, Pid} = chryso_controller:start_link(?ENGINE, spec(Ring, ReadDeadline, 3600000, Period)),
    unlink(Pid),
    ok;
start(Ring, ReadDeadline, Resync) ->
    clean(),
    {ok, _} = controller_fake_server:start(),
    {ok, Pid} = chryso_controller:start_link(?ENGINE, spec(Ring, ReadDeadline, Resync, 50)),
    unlink(Pid),
    ok.

stop() ->
    stop_engine(),
    ok = controller_fake_server:stop(),
    clean().

stop_engine() ->
    case whereis(?ENGINE) of
        undefined ->
            ok;
        Pid ->
            unlink(Pid),
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end
    end.

clean() ->
    _ = persistent_term:erase(?KEY),
    ok.

kept() ->
    persistent_term:get(?KEY, none).

data() ->
    {_State, Data} = sys:get_state(?ENGINE),
    Data.

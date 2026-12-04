-module(chryso_slot_keeper).
-moduledoc """
The one process that starts slot controllers, under `chryso_slot_sup`, and
watches them. It numbers each slot's incarnations, monitors every controller
it started or found, and keeps the crashes it saw, so the pool operator
(`chryso_pool_set`, through `chryso_operator_adapter`) learns children,
crashes and verdicts in one read, level-triggered: a crash is reported on
every read until it falls out of the slot's window.

It never stops a controller. Times leave the keeper as ages in milliseconds,
so the operator places them on its own clock.

| Request | Answer |
|---|---|
| `start_request(K)` | `{started, Incarnation}`, or `{start_failed, Why}` |
| `read_request()` | `#{children, crashes, windows, live, hung}` |

`children` lists `{Slot, Incarnation}` for every live controller, `crashes`
the newest crash per slot as `{Slot, Incarnation, AgeMs}`, `windows` every
kept crash age per slot, `live` each live slot's liveness verdict, or
`unknown` when its controller did not answer in time, and `hung` the running
generation of each slot whose verdict is `hung`.

A restarted keeper adopts the controllers the slot supervisor still runs,
numbering them afresh. Crash history does not survive it.
""".
-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([start_link/1, start_request/1, read_request/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([read/0]).

-define(NAME, ?MODULE).
-define(META, #{domain => [chryso, orchestrator, pool]}).
%% Crashes kept per slot: enough for any backoff budget the config allows.
-define(WINDOW, 16).
%% How long one controller may take to report its verdict.
-define(VERDICT_MS, 200).

-doc "One read of the keeper.".
-type read() :: #{
    children := [{non_neg_integer(), pos_integer()}],
    crashes := [{non_neg_integer(), pos_integer(), non_neg_integer()}],
    windows := #{non_neg_integer() => [non_neg_integer()]},
    live := #{non_neg_integer() => chryso_heartbeat:verdict()},
    hung := #{non_neg_integer() => pos_integer()}
}.

-type state() :: #{
    slots := [non_neg_integer()],
    incarnations := #{non_neg_integer() => non_neg_integer()},
    running := #{non_neg_integer() => {pid(), reference(), pos_integer()}},
    crashes := #{non_neg_integer() => [{pos_integer(), integer()}]}
}.

-doc "Start the keeper for slots `Slots`.".
-spec start_link(Slots :: [non_neg_integer()]) -> gen_server:start_ret().
start_link(Slots) ->
    gen_server:start_link({local, ?NAME}, ?MODULE, Slots, []).

-doc "The server and request that start slot `K`'s controller.".
-spec start_request(K :: non_neg_integer()) -> {atom(), term()}.
start_request(K) ->
    {?NAME, {start, K}}.

-doc "The server and request for one read.".
-spec read_request() -> {atom(), term()}.
read_request() ->
    {?NAME, read}.

-doc false.
-spec init([non_neg_integer()]) -> {ok, state()}.
init(Slots) ->
    S0 = #{slots => Slots, incarnations => #{}, running => #{}, crashes => #{}},
    {ok, lists:foldl(fun adopt/2, S0, Slots)}.

%% A controller the slot supervisor already runs (the keeper restarted).
-spec adopt(non_neg_integer(), state()) -> state().
adopt(K, S) ->
    case whereis(chryso_slots:name(K)) of
        undefined -> S;
        Pid -> watch(K, Pid, S)
    end.

-spec watch(non_neg_integer(), pid(), state()) -> state().
watch(K, Pid, #{incarnations := Incs, running := Running} = S) ->
    Inc = maps:get(K, Incs, 0) + 1,
    Ref = monitor(process, Pid),
    S#{incarnations := Incs#{K => Inc}, running := Running#{K => {Pid, Ref, Inc}}}.

-doc false.
-spec handle_call(term(), gen_server:from(), state()) -> {reply, term(), state()}.
handle_call({start, K}, _From, #{slots := Slots, running := Running} = S) ->
    case {lists:member(K, Slots), Running} of
        {false, _} ->
            {reply, {start_failed, not_a_slot}, S};
        {true, #{K := {_, _, Inc}}} ->
            {reply, {started, Inc}, S};
        {true, _} ->
            case supervisor:start_child(chryso_slot_sup, [K]) of
                {ok, Pid} ->
                    S1 = watch(K, Pid, S),
                    {reply, {started, element(3, maps:get(K, maps:get(running, S1)))}, S1};
                {error, {already_started, Pid}} ->
                    S1 = watch(K, Pid, S),
                    {reply, {started, element(3, maps:get(K, maps:get(running, S1)))}, S1};
                {error, Why} ->
                    ?LOG_WARNING(#{what => slot_start_failed, slot => K, reason => Why}, ?META),
                    {reply, {start_failed, refused}, S}
            end
    end;
handle_call(read, _From, S) ->
    {reply, read(S), S};
handle_call(_Other, _From, S) ->
    {reply, {error, unknown_call}, S}.

-doc false.
-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Msg, S) ->
    {noreply, S}.

-doc false.
-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({'DOWN', Ref, process, _Pid, Reason}, #{running := Running, crashes := Crashes} = S) ->
    case [K || K := {_, R, _} <- Running, R =:= Ref] of
        [K] ->
            {_, _, Inc} = maps:get(K, Running),
            ?LOG_WARNING(#{what => slot_controller_down, slot => K, reason => Reason}, ?META),
            Kept = lists:sublist([{Inc, now_ms()} | maps:get(K, Crashes, [])], ?WINDOW),
            {noreply, S#{running := maps:remove(K, Running), crashes := Crashes#{K => Kept}}};
        [] ->
            {noreply, S}
    end;
handle_info(_Msg, S) ->
    {noreply, S}.

-spec read(state()) -> read().
read(#{running := Running, crashes := Crashes}) ->
    Now = now_ms(),
    Verdicts = #{K => verdict(K) || K := _ <- Running},
    #{
        children => lists:sort([{K, Inc} || K := {_, _, Inc} <- Running]),
        crashes => lists:sort([{K, Inc, Now - At} || K := [{Inc, At} | _] <- Crashes]),
        windows => #{K => [Now - At || {_, At} <- List] || K := List <- Crashes},
        live => #{K => V || K := {V, _} <- Verdicts},
        hung => #{K => G || K := {_, G} <- Verdicts, is_integer(G)}
    }.

%% The controller never blocks, so a short call is enough. One that is busy
%% dying or restarting answers nothing, and reads as unknown.
-spec verdict(non_neg_integer()) -> {chryso_heartbeat:verdict(), none | pos_integer()}.
verdict(K) ->
    case chryso_controller:ask(chryso_slots:name(K), model, ?VERDICT_MS) of
        {reply, Model} -> {chryso_slot_live:verdict(Model), chryso_slot_live:hung(Model)};
        unknown -> {unknown, none}
    end.

-spec now_ms() -> integer().
now_ms() ->
    erlang:monotonic_time(millisecond).

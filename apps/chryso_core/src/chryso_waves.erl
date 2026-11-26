-module(chryso_waves).
-moduledoc """
Health-gated sequencing, the rollout algebra after Argo CD's sync waves:
reconcilers in order, each released only while every one before it is
ready. A waves is itself a `chryso_reconciler` callback module.

| Input | Goes to |
|---|---|
| `{observed, #{Index => Obs}}` | each named wave's `observe/2` |
| `{to, Index, Event}` | that wave's `event/2` |
| `{all, Event}` | every wave's `event/2` |

Waves are numbered from 1. Every wave absorbs its inputs whatever the gate.
`plan/1` plans the waves the last input touched, in order, and releases a
wave's effects, tagged `{Index, Effect}`, only while every earlier wave is
ready (`chryso_reconciler:ready/2`), read after that wave planned. A
gated wave stays due and plans when its gate opens, from its model then.
Nothing is queued: plans are pure and level-triggered, so the effects held
back are re-derived, never replayed stale. Health is the contract, never
time.

The wake is the earliest of the open waves' wakes, and waits while a due
wave is gated. The phase is `in_flight` while any wave is.

Laws (`prop_waves`): no wave emits while an earlier one is not ready; an
open gate is transparent (a wave behind an always-ready one decides as it
would alone); a closed gate holds everything; opening a gate releases
exactly what the wave plans then; and `waves(A ++ B)` decides as
`waves([waves(A) | B])`, tags nested, so waves compose as a monoid.
""".
-behaviour(chryso_reconciler).

-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).
-export([wave/2, size/1, ready/1]).
-export_type([waves/0]).

-doc "The waves in order, and those due to plan.".
-opaque waves() :: #{
    waves := #{pos_integer() => {module(), chryso_reconciler:model()}},
    due := [pos_integer()]
}.

-doc """
Waves from `#{waves := [{Mod, Params}]}`, each built by its own `init/1`.
The first wave refused refuses them all.
""".
-spec init(Params :: term()) -> {ok, waves()} | {error, {bad_config, atom()}}.
init(#{waves := [_ | _] = Waves}) ->
    Built = lists:foldl(
        fun
            ({I, {Mod, P}}, {ok, Acc}) when is_atom(Mod) ->
                case Mod:init(P) of
                    {ok, M} -> {ok, Acc#{I => {Mod, M}}};
                    {error, {bad_config, _}} = Error -> Error
                end;
            ({_I, _Bad}, {ok, _}) ->
                {error, {bad_config, waves}};
            (_, Error) ->
                Error
        end,
        {ok, #{}},
        lists:enumerate(Waves)
    ),
    case Built of
        {ok, Ws} -> {ok, #{waves => Ws, due => []}};
        Error -> Error
    end;
init(_) ->
    {error, {bad_config, waves}}.

-doc "Each named wave absorbs its part of the read.".
-spec observe(Observation :: #{pos_integer() => term()}, Waves :: waves()) -> waves().
observe(Obs, #{waves := Ws, due := Due} = W) when is_map(Obs) ->
    Touched = [I || I := _ <- Obs, is_map_key(I, Ws)],
    W#{
        waves := maps:map(
            fun(I, {Mod, M}) ->
                case Obs of
                    #{I := O} -> {Mod, Mod:observe(O, M)};
                    #{} -> {Mod, M}
                end
            end,
            Ws
        ),
        due := lists:usort(Touched ++ Due)
    }.

-doc "Route an event to one wave, or to all. An unknown index changes nothing.".
-spec event(Event :: {to, pos_integer(), term()} | {all, term()}, Waves :: waves()) -> waves().
event({to, I, Ev}, #{waves := Ws, due := Due} = W) ->
    case Ws of
        #{I := {Mod, M}} ->
            W#{waves := Ws#{I := {Mod, Mod:event(Ev, M)}}, due := lists:usort([I | Due])};
        #{} ->
            W
    end;
event({all, Ev}, #{waves := Ws} = W) ->
    W#{
        waves := maps:map(fun(_I, {Mod, M}) -> {Mod, Mod:event(Ev, M)} end, Ws),
        due := lists:sort(maps:keys(Ws))
    }.

-doc """
Plan, in order, each due wave whose earlier waves are all ready, and tag its
effects. A due wave behind one that is not ready stays due.
""".
-spec plan(Waves :: waves()) -> {[{pos_integer(), chryso_reconciler:effect()}], waves()}.
plan(#{waves := Ws0, due := Due} = W) ->
    {Effects, Ws, Held, _Open} = lists:foldl(
        fun(I, {Acc, Ws, Held, Open}) ->
            {Mod, M} = maps:get(I, Ws),
            case {Open, lists:member(I, Due)} of
                {true, true} ->
                    {E, M1} = Mod:plan(M),
                    {
                        [[{I, X} || X <- E] | Acc],
                        Ws#{I := {Mod, M1}},
                        Held,
                        Open andalso is_ready(Mod, M1)
                    };
                {true, false} ->
                    {Acc, Ws, Held, Open andalso is_ready(Mod, M)};
                {false, true} ->
                    {Acc, Ws, [I | Held], false};
                {false, false} ->
                    {Acc, Ws, Held, false}
            end
        end,
        {[], Ws0, [], true},
        lists:sort(maps:keys(Ws0))
    ),
    {lists:append(lists:reverse(Effects)), W#{waves := Ws, due := lists:sort(Held)}}.

-doc "Each wave's conditions under `{Index, Key}`, and when to run next.".
-spec report(Waves :: waves()) ->
    #{conditions := #{term() => chryso_cond:conds()}, wake := chryso_wake:wake()}.
report(#{waves := Ws, due := Due}) ->
    Open = open(Ws),
    Reports = [{I, Mod:report(M)} || I := {Mod, M} <- Ws],
    Gated = [I || I <- Due, not lists:member(I, Open)],
    #{
        conditions => #{{I, K} => C || {I, #{conditions := Cs}} <- Reports, K := C <- Cs},
        wake => chryso_wake:all(
            [Wk || {I, #{wake := Wk}} <- Reports, lists:member(I, Open)] ++
                [chryso_wake:wait() || Gated =/= []]
        )
    }.

-doc "`in_flight` while any wave is.".
-spec phase(Waves :: waves()) -> chryso_reconciler:phase().
phase(#{waves := Ws}) ->
    case [x || _ := {Mod, M} <- Ws, Mod:phase(M) =:= in_flight] of
        [] -> idle;
        _ -> in_flight
    end.

-doc "The table column of an input.".
-spec kind(Input :: chryso_reconciler:input()) -> chryso_reconciler:kind().
kind({observed, _}) -> observed;
kind({to, _, _}) -> to;
kind({all, _}) -> all.

-doc "Every move, on every kind: the other waves keep their phase.".
-spec transitions() ->
    [{chryso_reconciler:phase(), chryso_reconciler:kind(), chryso_reconciler:phase()}].
transitions() ->
    [{From, K, To} || From <- [idle, in_flight], K <- [observed, to, all], To <- [idle, in_flight]].

-doc "Route intent `{to, Index, Intent}` to that wave's `admit/2`.".
-spec admit(Intent :: term(), Waves :: waves()) ->
    {ok, term(), [{to, pos_integer(), term()}]} | {error, atom()}.
admit({to, I, Intent}, #{waves := Ws}) ->
    case Ws of
        #{I := {Mod, M}} ->
            case Mod:admit(Intent, M) of
                {ok, Reply, Events} -> {ok, Reply, [{to, I, E} || E <- Events]};
                {error, _} = Error -> Error
            end;
        #{} ->
            {error, no_such_wave}
    end;
admit(_Intent, _Waves) ->
    {error, bad_intent}.

-doc "One wave's model, or `none`.".
-spec wave(Index :: pos_integer(), Waves :: waves()) -> chryso_reconciler:model() | none.
wave(I, #{waves := Ws}) ->
    case Ws of
        #{I := {_Mod, M}} -> M;
        #{} -> none
    end.

-doc "How many waves.".
-spec size(Waves :: waves()) -> pos_integer().
size(#{waves := Ws}) ->
    map_size(Ws).

-doc "Whether every wave is ready (`chryso_reconciler:ready/2`): a later wave's gate.".
-spec ready(Waves :: waves()) -> boolean().
ready(#{waves := Ws}) ->
    lists:all(fun({Mod, M}) -> is_ready(Mod, M) end, maps:values(Ws)).

%% The waves whose earlier waves are all ready.
-spec open(#{pos_integer() => {module(), chryso_reconciler:model()}}) -> [pos_integer()].
open(Ws) ->
    {Open, _} = lists:foldl(
        fun(I, {Acc, Gate}) ->
            {Mod, M} = maps:get(I, Ws),
            case Gate of
                true -> {[I | Acc], is_ready(Mod, M)};
                false -> {Acc, false}
            end
        end,
        {[], true},
        lists:sort(maps:keys(Ws))
    ),
    lists:reverse(Open).

-spec is_ready(module(), chryso_reconciler:model()) -> boolean().
is_ready(Mod, M) ->
    chryso_reconciler:ready(Mod, M).

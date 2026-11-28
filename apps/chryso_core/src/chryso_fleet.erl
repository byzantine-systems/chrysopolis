-module(chryso_fleet).
-moduledoc """
The keyed product of reconcilers: one controller over many children, each a
`chryso_reconciler` callback module with its own model. A fleet is itself a
callback module, so fleets nest.

| Input | Goes to |
|---|---|
| `{observed, #{Key => Obs}}` | each named child's `observe/2`, the rest untouched |
| `{to, Key, Event}` | that child's `event/2` |
| `{all, Event}` | every child's `event/2` (a tick, say) |

`plan/1` plans the children the last input touched, in key order, and tags
each effect `{Key, Effect}`, so a shell routes replies back with
`{to, Key, ...}`. A child is planned exactly when it would be alone, after
each of its own inputs, so it decides in a fleet exactly what it decides
alone: the fleet is a product, and one child's faults never change a
sibling's effects. Planning every child instead would plan a fresh child
before its first input, which is not quiet.

The wake is `chryso_wake:all/1` of the children's wakes, so the earliest
timer wins and a blocked child hides no other. The phase is `in_flight`
while any child is. Every phase move is possible on every kind, since the
other children keep theirs; each child's own move follows its own table.
`summary/1` counts children ready, not ready and unknown, after
Kubernetes' ReadyReplicas: a child is ready by `chryso_reconciler:ready/2`,
not ready when one of its keys has `ready` false, else unknown. `ready/1`
is true when every child is, so a fleet gates a later wave.
""".
-behaviour(chryso_reconciler).

-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).
-export([child/2, keys/1, summary/1, ready/1]).
-export_type([fleet/0, summary/0]).

-doc "Children by key, each a callback module and its model, and those to plan next.".
-opaque fleet() :: #{
    children := #{term() => {module(), chryso_reconciler:model()}},
    dirty := [term()]
}.

-doc "How many children are ready, not ready and unknown.".
-type summary() :: #{
    total := non_neg_integer(),
    ready := non_neg_integer(),
    not_ready := non_neg_integer(),
    unknown := non_neg_integer()
}.

-doc """
A fleet from `#{children := #{Key => {Mod, Params}}}`, each child built by
its own `init/1`. The first child refused, by key order, refuses the fleet.
""".
-spec init(Params :: term()) -> {ok, fleet()} | {error, {bad_config, atom()}}.
init(#{children := Children}) when is_map(Children), map_size(Children) > 0 ->
    Built = lists:foldl(
        fun
            ({Key, {Mod, P}}, {ok, Acc}) when is_atom(Mod) ->
                case Mod:init(P) of
                    {ok, M} -> {ok, Acc#{Key => {Mod, M}}};
                    {error, {bad_config, _}} = Error -> Error
                end;
            ({_Key, _Bad}, {ok, _}) ->
                {error, {bad_config, children}};
            (_, Error) ->
                Error
        end,
        {ok, #{}},
        lists:sort(maps:to_list(Children))
    ),
    case Built of
        {ok, Kids} -> {ok, #{children => Kids, dirty => []}};
        Error -> Error
    end;
init(_) ->
    {error, {bad_config, children}}.

-doc "Each named child absorbs its part of the read. Idempotent when each child's is.".
-spec observe(Observation :: #{term() => term()}, Fleet :: fleet()) -> fleet().
observe(Obs, #{children := Kids, dirty := Dirty} = Fleet) when is_map(Obs) ->
    Touched = [K || K := _ <- Obs, is_map_key(K, Kids)],
    Fleet#{
        children := maps:map(
            fun(Key, {Mod, M}) ->
                case Obs of
                    #{Key := O} -> {Mod, Mod:observe(O, M)};
                    #{} -> {Mod, M}
                end
            end,
            Kids
        ),
        dirty := lists:usort(Touched ++ Dirty)
    }.

-doc "Route an event to one child, or to all. An unknown key changes nothing.".
-spec event(Event :: {to, term(), term()} | {all, term()}, Fleet :: fleet()) -> fleet().
event({to, Key, Ev}, #{children := Kids, dirty := Dirty} = Fleet) ->
    case Kids of
        #{Key := {Mod, M}} ->
            Fleet#{
                children := Kids#{Key := {Mod, Mod:event(Ev, M)}},
                dirty := lists:usort([Key | Dirty])
            };
        #{} ->
            Fleet
    end;
event({all, Ev}, #{children := Kids} = Fleet) ->
    Fleet#{
        children := maps:map(fun(_Key, {Mod, M}) -> {Mod, Mod:event(Ev, M)} end, Kids),
        dirty := keys(Fleet)
    }.

-doc "Plan the children the last input touched, in key order, tagging each effect.".
-spec plan(Fleet :: fleet()) -> {[{term(), chryso_reconciler:effect()}], fleet()}.
plan(#{children := Kids0, dirty := Dirty} = Fleet) ->
    {Tagged, Kids} = lists:foldl(
        fun(Key, {Acc, Kids}) ->
            {Mod, M} = maps:get(Key, Kids),
            {E, M1} = Mod:plan(M),
            {[[{Key, X} || X <- E] | Acc], Kids#{Key := {Mod, M1}}}
        end,
        {[], Kids0},
        Dirty
    ),
    {lists:append(lists:reverse(Tagged)), Fleet#{children := Kids, dirty := []}}.

-doc "Each child's conditions under `{Key, ChildKey}`, and the earliest wake of any child.".
-spec report(Fleet :: fleet()) ->
    #{conditions := #{term() => chryso_cond:conds()}, wake := chryso_wake:wake()}.
report(#{children := Kids}) ->
    Reports = [{Key, Mod:report(M)} || Key := {Mod, M} <- Kids],
    #{
        conditions =>
            #{
                {Key, K} => C
             || {Key, #{conditions := Cs}} <- Reports, K := C <- Cs
            },
        wake => chryso_wake:all([W || {_, #{wake := W}} <- Reports])
    }.

-doc "`in_flight` while any child is.".
-spec phase(Fleet :: fleet()) -> chryso_reconciler:phase().
phase(#{children := Kids}) ->
    case [x || _Key := {Mod, M} <- Kids, Mod:phase(M) =:= in_flight] of
        [] -> idle;
        _ -> in_flight
    end.

-doc "The table column of an input.".
-spec kind(Input :: chryso_reconciler:input()) -> chryso_reconciler:kind().
kind({observed, _}) -> observed;
kind({to, _, _}) -> to;
kind({all, _}) -> all.

-doc "Every move, on every kind: the other children keep their phase.".
-spec transitions() ->
    [{chryso_reconciler:phase(), chryso_reconciler:kind(), chryso_reconciler:phase()}].
transitions() ->
    [{From, K, To} || From <- [idle, in_flight], K <- [observed, to, all], To <- [idle, in_flight]].

-doc "Route intent `{to, Key, Intent}` to that child's `admit/2`.".
-spec admit(Intent :: term(), Fleet :: fleet()) ->
    {ok, term(), [{to, term(), term()}]} | {error, atom()}.
admit({to, Key, Intent}, #{children := Kids}) ->
    case Kids of
        #{Key := {Mod, M}} ->
            case Mod:admit(Intent, M) of
                {ok, Reply, Events} -> {ok, Reply, [{to, Key, E} || E <- Events]};
                {error, _} = Error -> Error
            end;
        #{} ->
            {error, no_such_key}
    end;
admit(_Intent, _Fleet) ->
    {error, bad_intent}.

-doc "One child's model, or `none`.".
-spec child(Key :: term(), Fleet :: fleet()) -> chryso_reconciler:model() | none.
child(Key, #{children := Kids}) ->
    case Kids of
        #{Key := {_Mod, M}} -> M;
        #{} -> none
    end.

-doc "The children's keys, in order.".
-spec keys(Fleet :: fleet()) -> [term()].
keys(#{children := Kids}) ->
    lists:sort(maps:keys(Kids)).

-doc "How many children are ready, not ready and unknown.".
-spec summary(Fleet :: fleet()) -> summary().
summary(#{children := Kids}) ->
    States = [readiness(Mod, M) || _Key := {Mod, M} <- Kids],
    #{
        total => length(States),
        ready => length([x || ready <- States]),
        not_ready => length([x || not_ready <- States]),
        unknown => length([x || unknown <- States])
    }.

-doc "Whether every child is ready (`chryso_reconciler:ready/2`).".
-spec ready(Fleet :: fleet()) -> boolean().
ready(#{children := Kids}) ->
    lists:all(fun({Mod, M}) -> chryso_reconciler:ready(Mod, M) end, maps:values(Kids)).

%% A child is ready by `chryso_reconciler:ready/2`. Otherwise it is not
%% ready when one of its keys has `ready` false, else unknown (an unknown or
%% absent `ready`, or no keys yet).
-spec readiness(module(), chryso_reconciler:model()) -> ready | not_ready | unknown.
readiness(Mod, M) ->
    #{conditions := Cs} = Mod:report(M),
    Statuses = [chryso_cond:status(ready, C) || _ := C <- Cs],
    case {chryso_reconciler:ready(Mod, M), lists:member(false, Statuses)} of
        {true, _} -> ready;
        {false, true} -> not_ready;
        {false, false} -> unknown
    end.

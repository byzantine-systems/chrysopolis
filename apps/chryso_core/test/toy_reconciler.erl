-module(toy_reconciler).
-moduledoc """
A replica controller, the second `chryso_reconciler` instance the generic
laws run at. Keys `a` and `b` each have a desired count and an observed
one. It scales one key at a time through `chryso_effect`, reads counts
through a `chryso_stamp` register, publishes `ready` per key through
`chryso_cond`, and requeues on a fixed period. A negative desired count,
which `admit/2` refuses but an event can still carry, blocks its key and
never hides the other key's timer.

It takes two input shapes: the synchronous one the generic laws drive
(`{counts, Stamp, Counts}`, `{reply, Ref, Class}`, `{deadline, Ref}`), and
the engine's (`{counts, Stamp, Counts, N}` from read `N`, and replies and
deadlines carrying their command's mark), which `prop_controller` drives
through `chryso_controller`.
""".
-behaviour(chryso_reconciler).

-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(KEYS, [a, b]).
%% Reads are synchronous here: commands carry mark 0, every read is 1.
-define(SENT, 0).
-define(READ, 1).

init(#{period_ms := P, deadline_ms := D}) when is_integer(P), P > 0, is_integer(D), D > 0 ->
    {ok, #{
        period => P,
        deadline => D,
        now => 0,
        desired => #{},
        observed => chryso_stamp:unknown(),
        effects => chryso_effect:new(),
        next_ref => 1,
        conds => #{}
    }};
init(#{period_ms := _}) ->
    {error, {bad_config, deadline_ms}};
init(_) ->
    {error, {bad_config, period_ms}}.

observe({counts, Stamp, Counts}, #{observed := O, effects := E} = M) when is_map(Counts) ->
    O1 = chryso_stamp:merge(O, chryso_stamp:known(Stamp, Counts)),
    {_, E1} = chryso_effect:observe(chryso_stamp:stamp(O1), ?READ, E),
    M#{observed := O1, effects := E1};
%% Read N, judged by what it saw.
observe({counts, Stamp, Counts, N}, #{observed := O, effects := E} = M) when is_map(Counts) ->
    {_, E1} = chryso_effect:observe(Stamp, N, E),
    M#{observed := chryso_stamp:merge(O, chryso_stamp:known(Stamp, Counts)), effects := E1};
observe({unknown, _N}, M) ->
    M.

event({tick, Now}, #{now := Then} = M) ->
    M#{now := max(Now, Then)};
event({desire, K, N}, #{desired := D} = M) ->
    M#{desired := D#{K => N}};
event({reply, Ref, Class}, #{effects := E} = M) ->
    case chryso_effect:reply(Ref, Class, E) of
        {ok, _, E1} -> M#{effects := E1};
        {late, _} -> M
    end;
event({deadline, Ref}, #{effects := E} = M) ->
    case chryso_effect:deadline(Ref, E) of
        {ok, _, E1} -> M#{effects := E1};
        {late, _} -> M
    end;
event({reply, Ref, Class, Mark}, #{effects := E} = M) ->
    case chryso_effect:reply(Ref, Class, Mark, E) of
        {ok, _, E1} -> M#{effects := E1};
        {late, _} -> M
    end;
event({deadline, Ref, Mark}, #{effects := E} = M) ->
    case chryso_effect:deadline(Ref, Mark, E) of
        {ok, _, E1} -> M#{effects := E1};
        {late, _} -> M
    end.

%% One scale command at a time, for the first key whose observed count
%% differs from a valid desired one. Conditions are published on change.
plan(#{effects := E} = M) ->
    {Commands, M1} =
        case chryso_effect:in_flight(E) of
            [] -> scale(M);
            _ -> {[], M}
        end,
    publish(Commands, M1).

scale(
    #{observed := O, desired := D, effects := E, next_ref := Ref, now := Now, deadline := Dl} = M
) ->
    case chryso_stamp:view(O) of
        unknown ->
            {[], M};
        {Stamp, Counts} ->
            Due = [
                {K, N}
             || K <- ?KEYS,
                #{K := N} <- [D],
                N >= 0,
                maps:get(K, Counts, 0) =/= N,
                chryso_effect:phase(K, E) =:= idle
            ],
            case Due of
                [] ->
                    {[], M};
                [{K, N} | _] ->
                    {ok, E1} = chryso_effect:send(K, Ref, Stamp, ?SENT, E),
                    {[{command, Ref, K, {scale, N}}, {arm, Ref, Now + Dl}], M#{
                        effects := E1, next_ref := Ref + 1
                    }}
            end
    end.

publish(Commands, #{conds := C, now := Now} = M) ->
    {Changed, C1} = lists:foldl(
        fun(K, {Any, Acc}) ->
            {S, R, G} = ready(K, M),
            {O, Acc1} = chryso_cond:set(ready, S, R, G, Now, cond_of(K, Acc)),
            {Any orelse O =:= changed, Acc#{K => Acc1}}
        end,
        {false, C},
        ?KEYS
    ),
    Published =
        case Changed of
            true -> [{publish, conds(C1)}];
            false -> []
        end,
    {Commands ++ Published, M#{conds := C1}}.

cond_of(K, C) -> maps:get(K, C, chryso_cond:new()).

conds(C) -> #{K => chryso_cond:list(V) || K := V <- C}.

ready(K, #{observed := O, desired := D}) ->
    case {chryso_stamp:view(O), maps:find(K, D)} of
        {unknown, _} ->
            {unknown, no_observation, 0};
        {{{G, _}, _}, error} ->
            {true, nothing_wanted, G};
        {{{G, _}, _}, {ok, N}} when N < 0 -> {false, bad_count, G};
        {{{G, _}, Counts}, {ok, N}} ->
            case maps:get(K, Counts, 0) of
                N -> {true, scaled, G};
                _ -> {false, scaling, G}
            end
    end.

report(#{conds := C, desired := D, effects := E, now := Now, period := P}) ->
    Blocked = [chryso_wake:blocked(bad_count) || _ := N <- D, N < 0],
    Waiting = [chryso_wake:wait() || not idle_all(E)],
    Requeue = chryso_wake:at((Now div P + 1) * P, requeue),
    #{
        conditions => #{K => cond_of(K, C) || K <- ?KEYS},
        wake => chryso_wake:all([Requeue | Blocked ++ Waiting])
    }.

idle_all(E) ->
    lists:all(fun(K) -> chryso_effect:phase(K, E) =:= idle end, ?KEYS).

phase(#{effects := E}) ->
    case chryso_effect:in_flight(E) of
        [] -> idle;
        _ -> in_flight
    end.

kind({observed, _}) -> observed;
kind({tick, _}) -> tick;
kind({desire, _, _}) -> desire;
kind({reply, _, _}) -> reply;
kind({reply, _, _, _}) -> reply;
kind({deadline, _}) -> deadline;
kind({deadline, _, _}) -> deadline.

%% Nothing in the plan depends on time, so a tick alone never starts a
%% command: any due command went out with the step that made it due.
transitions() ->
    Absorb = [observed, tick, desire],
    Answer = [reply, deadline],
    [{idle, K, To} || K <- [observed, desire], To <- [idle, in_flight]] ++
        [{idle, tick, idle}] ++
        [{in_flight, K, in_flight} || K <- Absorb] ++
        [{idle, K, idle} || K <- Answer] ++
        [{in_flight, K, To} || K <- Answer, To <- [idle, in_flight]].

admit({desire, K, N}, _M) ->
    case {lists:member(K, ?KEYS), is_integer(N) andalso N >= 0} of
        {false, _} -> {error, bad_key};
        {true, false} -> {error, bad_count};
        {true, true} -> {ok, ok, [{desire, K, N}]}
    end;
admit(_Intent, _M) ->
    {error, unknown_intent}.

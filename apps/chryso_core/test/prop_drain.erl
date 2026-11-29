-module(prop_drain).
-moduledoc """
Laws of `chryso_drain` over histories of acks (around the DRAIN's
sequence), completions (the drain's generation and id, a neighbour of
either, and kinds `drained`, `work` and `rejected`) and ledger counts
(mostly 0 and 1). A reference restates each fact from the history alone.

| Law | Planted defect | Caught by |
|---|---|---|
| the gate is the meet of the facts | the ledger fact dropped from the meet | prop_gate_is_the_meet |
| facts known stay known | a smaller ack unsetting the fence | prop_facts_only_rise |
| order does not matter | the drained fact taken from the last completion only | prop_order_free |
| stale completions change nothing | the id not compared | prop_stale_changes_nothing |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_gate_is_the_meet/0, prop_facts_only_rise/0, prop_order_free/0, prop_stale_changes_nothing/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(G, 5).
-define(ID, 40).
-define(SEQ, 7).

event() ->
    frequency([
        {3, {ack, oneof([0, ?SEQ - 1, ?SEQ, ?SEQ + 3])}},
        {3,
            {completion, oneof([?G, ?G - 1, ?G + 1]), oneof([?ID, ?ID + 1, ?ID - 1]),
                oneof([drained, drained, work, rejected])}},
        {2, {ledger, oneof([0, 0, 1, 3])}}
    ]).

apply_event({ack, A}, D) -> chryso_drain:ack(A, D);
apply_event({completion, G, Id, Kind}, D) -> chryso_drain:completion(G, Id, Kind, D);
apply_event({ledger, N}, D) -> chryso_drain:ledger(N, D).

run(Events) ->
    lists:foldl(fun apply_event/2, chryso_drain:new(?G, ?ID, ?SEQ), Events).

%% The facts as the history alone states them.
reference(Events) ->
    Fence = lists:any(
        fun
            ({ack, A}) -> A >= ?SEQ;
            (_) -> false
        end,
        Events
    ),
    Drained = lists:member({completion, ?G, ?ID, drained}, Events),
    Ledger =
        case [N || {ledger, N} <- Events] of
            [] -> false;
            Ns -> lists:last(Ns) =:= 0
        end,
    #{fence => known(Fence), drained => known(Drained), ledger => known(Ledger)}.

known(true) -> known;
known(false) -> unknown.

prop_gate_is_the_meet() ->
    ?FORALL(
        Events,
        list(event()),
        begin
            D = run(Events),
            Ref = reference(Events),
            Open = lists:all(fun(F) -> maps:get(F, Ref) =:= known end, [fence, drained, ledger]),
            aggregate(
                [chryso_drain:gate(D) =:= open],
                chryso_drain:view(D) =:= Ref andalso (chryso_drain:gate(D) =:= open) =:= Open
            )
        end
    ).

%% Once the fence or drained fact is known, no later event unsets it.
prop_facts_only_rise() ->
    ?FORALL(
        Events,
        list(event()),
        begin
            {_, Ok} = lists:foldl(
                fun(E, {D, Acc}) ->
                    D1 = apply_event(E, D),
                    #{fence := F0, drained := R0} = chryso_drain:view(D),
                    #{fence := F1, drained := R1} = chryso_drain:view(D1),
                    {D1,
                        Acc andalso (F0 =/= known orelse F1 =:= known) andalso
                            (R0 =/= known orelse R1 =:= known)}
                end,
                {chryso_drain:new(?G, ?ID, ?SEQ), true},
                Events
            ),
            Ok
        end
    ).

%% Acks and completions in any order give the same facts (ledger counts,
%% the latest of which counts, keep their own order).
prop_order_free() ->
    ?FORALL(
        {Events, Seed},
        {list(event()), integer()},
        begin
            {Ledger, Rest} = lists:partition(
                fun
                    ({ledger, _}) -> true;
                    (_) -> false
                end,
                Events
            ),
            Shuffled = shuffle(Rest, Seed) ++ Ledger,
            chryso_drain:view(run(Rest ++ Ledger)) =:= chryso_drain:view(run(Shuffled))
        end
    ).

prop_stale_changes_nothing() ->
    ?FORALL(
        {Events, G, Id},
        {list(event()), oneof([?G - 1, ?G + 1, ?G]), oneof([?ID - 1, ?ID + 1])},
        begin
            D = run(Events),
            chryso_drain:view(chryso_drain:completion(G, Id, drained, D)) =:= chryso_drain:view(D) andalso
                chryso_drain:view(chryso_drain:completion(?G - 1, ?ID, drained, D)) =:=
                    chryso_drain:view(D)
        end
    ).

shuffle(L, Seed) ->
    S0 = rand:seed_s(exsss, {Seed, 9, 11}),
    {Keyed, _} = lists:mapfoldl(
        fun(X, S) ->
            {R, S1} = rand:uniform_s(S),
            {{R, X}, S1}
        end,
        S0,
        L
    ),
    [X || {_, X} <- lists:sort(Keyed)].

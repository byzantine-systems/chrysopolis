-module(prop_cond).
-moduledoc """
Laws of `chryso_cond`, over histories of sets drawn per run: types from a
small menu so they collide, statuses and reasons from their closed sets,
generations from 0, 1, 2, 2^64 - 1 and the neighbours of the type's last
one (so stale, equal and newer observations all occur), and a clock that
only moves forward. The reference keeps every set, drops those observed
below the highest generation seen for their type, and finds each `since`
by scanning back to where the latest run of one status began, so it
shares no incremental state with the module.

| Planted defect | Caught by |
|---|---|
| `since` restamped on every set | prop_set_is_idempotent |
| `since` restamped on a reason change | prop_since_moves_exactly_on_status_change |
| a stale write accepted | prop_stale_write_changes_nothing |
| a set that clears the other types | prop_types_commute |
| `changed` reported on every set | prop_changed_exactly_when_it_differs |
| `unknown` counted healthy | prop_healthy_exactly_at_the_generation |
| the generation not compared by `healthy` | prop_healthy_exactly_at_the_generation |
| a pair with two next statuses | prop_the_table_is_deterministic |
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    prop_agrees_with_history/0,
    prop_set_is_idempotent/0,
    prop_since_moves_exactly_on_status_change/0,
    prop_stale_write_changes_nothing/0,
    prop_types_commute/0,
    prop_changed_exactly_when_it_differs/0,
    prop_healthy_exactly_at_the_generation/0,
    prop_every_set_follows_the_table/0,
    prop_the_table_is_deterministic/0,
    prop_every_transition_is_reached/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(U64, 16#FFFFFFFFFFFFFFFF).
-define(TYPES, [ready, live, synced]).
-define(STATUSES, [true, false, unknown]).
-define(REASONS, [answered, missed, grace, stale]).

%% --- laws -----------------------------------------------------------------

%% After every set the conditions are what the reference computes from the
%% whole history.
prop_agrees_with_history() ->
    ?FORALL(
        Sets,
        history(),
        begin
            {_, Trace} = run(Sets),
            Wrong = [
                {N, Want, Got}
             || {N, #{prefix := Prefix, conds := C}} <- number(Trace),
                Want <- [model(Prefix)],
                Got <- [chryso_cond:list(C)],
                Want =/= Got
            ],
            verdict(Wrong, Trace)
        end
    ).

prop_set_is_idempotent() ->
    ?FORALL(
        {Sets, Set},
        {history(), set_after()},
        begin
            {C, _} = run(Sets),
            {First, C1} = apply_set(Set, C),
            {Second, C2} = apply_set(bump_time(Set), C1),
            %% A refused set is refused again; any other repeats as `same`.
            Want =
                case First of
                    stale -> stale;
                    _ -> same
                end,
            aggregate([First], equal({Want, C1}, {Second, C2}))
        end
    ).

%% `since` is the time of the latest status transition: a set moves it
%% exactly when it changes the type's status.
prop_since_moves_exactly_on_status_change() ->
    ?FORALL(
        Sets,
        history(),
        begin
            {_, Trace} = run(Sets),
            Wrong = [
                {N, Set, Before, After}
             || {N, #{set := {T, S, _, _, Now} = Set, before := B, conds := A}} <- number(Trace),
                Before <- [chryso_cond:get(T, B)],
                After <- [chryso_cond:get(T, A)],
                After =/= Before,
                Moved <- [since(After) =/= since(Before)],
                Changed <- [status_of(Before) =/= S],
                Moved =/= Changed orelse (Moved andalso since(After) =/= Now)
            ],
            verdict(Wrong, Trace)
        end
    ).

prop_stale_write_changes_nothing() ->
    ?FORALL(
        Sets,
        history(),
        begin
            {_, Trace} = run(Sets),
            Wrong = [
                {N, Set}
             || {N, #{set := {T, _, _, G, _} = Set, before := B, conds := A, outcome := O}} <-
                    number(Trace),
                #{observed_generation := Old} <- [chryso_cond:get(T, B)],
                G < Old,
                O =/= stale orelse A =/= B
            ],
            aggregate([O || #{outcome := O} <- Trace], verdict(Wrong, Trace))
        end
    ).

%% Writers owning different types never interfere: their sets commute.
prop_types_commute() ->
    ?FORALL(
        {Sets, {T1, S1, R1, G1}, {T2, S2, R2, G2}, Now},
        ?LET(
            {H, {T, S, R, G}, Second, Now0},
            {history(), part(), part(), integer(1 bsl 40, 1 bsl 41)},
            %% The second type is another one, by construction.
            {H, {T, S, R, G}, setelement(1, Second, other_type(T, element(1, Second))), Now0}
        ),
        begin
            {C, _} = run(Sets),
            {_, A1} = chryso_cond:set(T1, S1, R1, G1, Now, C),
            {_, A} = chryso_cond:set(T2, S2, R2, G2, Now, A1),
            {_, B1} = chryso_cond:set(T2, S2, R2, G2, Now, C),
            {_, B} = chryso_cond:set(T1, S1, R1, G1, Now, B1),
            equal(chryso_cond:list(A), chryso_cond:list(B))
        end
    ).

%% A set reports `changed` exactly when it changes the condition apart from
%% `since`, `same` when it changes nothing, so publishing on `changed` is
%% publishing on change.
prop_changed_exactly_when_it_differs() ->
    ?FORALL(
        Sets,
        history(),
        begin
            {_, Trace} = run(Sets),
            Wrong = [
                {N, O, Before, After}
             || {N, #{set := {T, _, _, _, _}, before := B, conds := A, outcome := O}} <- number(
                    Trace
                ),
                O =/= stale,
                Before <- [strip(chryso_cond:get(T, B))],
                After <- [strip(chryso_cond:get(T, A))],
                (O =:= changed) =/= (Before =/= After)
            ],
            verdict(Wrong, Trace)
        end
    ).

%% `healthy` is true exactly when every named type is `true` and was
%% observed at the generation asked, judged from the reference.
prop_healthy_exactly_at_the_generation() ->
    ?FORALL(
        {Sets, Types, Pick},
        {history(), non_empty(list(oneof(?TYPES))), non_neg_integer()},
        begin
            {C, _} = run(Sets),
            Model = maps:from_list(model([S || S <- Sets])),
            Gens = [G || _ := #{observed_generation := G} <- Model],
            Gen =
                case Gens of
                    [] -> 0;
                    _ -> lists:nth(1 + Pick rem length(Gens), Gens)
                end,
            Want = lists:all(
                fun(T) ->
                    case Model of
                        #{T := #{status := true, observed_generation := Gen}} -> true;
                        #{} -> false
                    end
                end,
                Types
            ),
            aggregate([Want], equal(Want, chryso_cond:healthy(Types, Gen, C)))
        end
    ).

prop_every_set_follows_the_table() ->
    ?FORALL(
        Sets,
        history(),
        begin
            {_, Trace} = run(Sets),
            Table = chryso_cond:transitions(),
            Wrong = [Row || #{row := Row} <- Trace, not lists:member(Row, Table)],
            verdict(Wrong, Trace)
        end
    ).

prop_the_table_is_deterministic() ->
    ?FORALL(
        Table,
        exactly(chryso_cond:transitions()),
        begin
            Keys = [{S, E} || {S, E, _} <- Table],
            equal(lists:usort(Keys), lists:sort(Keys))
        end
    ).

prop_every_transition_is_reached() ->
    ?FORALL(
        Histories,
        vector(30, history()),
        begin
            Seen = lists:usort([Row || H <- Histories, #{row := Row} <- element(2, run(H))]),
            Missing = chryso_cond:transitions() -- Seen,
            ?WHENFAIL(?LOG_ERROR("never taken: ~p", [Missing]), Missing =:= [])
        end
    ).

%% --- running and the reference --------------------------------------------

run(Sets) ->
    {C, _, Trace} = lists:foldl(
        fun({T, S, _, G, _} = Set, {C, Prefix, Acc}) ->
            {O, C1} = apply_set(Set, C),
            Prefix1 = Prefix ++ [Set],
            Event =
                case O of
                    stale -> stale;
                    _ -> S
                end,
            _ = G,
            Step = #{
                set => Set,
                before => C,
                conds => C1,
                outcome => O,
                prefix => Prefix1,
                row => {chryso_cond:status(T, C), Event, chryso_cond:status(T, C1)}
            },
            {C1, Prefix1, [Step | Acc]}
        end,
        {chryso_cond:new(), [], []},
        Sets
    ),
    {C, lists:reverse(Trace)}.

apply_set({T, S, R, G, Now}, C) ->
    chryso_cond:set(T, S, R, G, Now, C).

%% The conditions a history leaves, recomputed from the list: per type, the
%% sets not observed below the highest generation before them, then the
%% last one's fields, with `since` taken from the first set of the final
%% run of its status.
model(Sets) ->
    lists:sort([
        {T, judge(Accepted)}
     || T <- ?TYPES, Accepted <- [accepted(T, Sets)], Accepted =/= []
    ]).

accepted(T, Sets) ->
    {Kept, _} = lists:foldl(
        fun
            ({T1, S, R, G, Now}, {Acc, High}) when T1 =:= T, G >= High ->
                {Acc ++ [{S, R, G, Now}], G};
            (_, Acc) ->
                Acc
        end,
        {[], 0},
        Sets
    ),
    Kept.

judge(Accepted) ->
    {S, R, G, _} = lists:last(Accepted),
    Run = lists:takewhile(fun({S1, _, _, _}) -> S1 =:= S end, lists:reverse(Accepted)),
    {_, _, _, Since} = lists:last(Run),
    #{status => S, reason => R, observed_generation => G, since => Since}.

strip(absent) -> absent;
strip(C) -> maps:remove(since, C).

since(absent) -> none;
since(#{since := S}) -> S.

status_of(absent) -> absent;
status_of(#{status := S}) -> S.

%% --- generators -----------------------------------------------------------

%% Sets with times that only move forward, and generations drawn near the
%% type's last one so stale, equal and newer observations are all common.
history() ->
    ?LET(
        Parts,
        ?LET(N, integer(5, 30), vector(N, {part(), integer(1, 5), oneof([near, any])})),
        begin
            {Sets, _, _} = lists:foldl(
                fun({{T, S, R, G0}, Dt, How}, {Acc, Now, Last}) ->
                    G =
                        case How of
                            any -> G0;
                            near -> near(maps:get(T, Last, 0), G0)
                        end,
                    {Acc ++ [{T, S, R, G, Now + Dt}], Now + Dt, Last#{
                        T => max(G, maps:get(T, Last, 0))
                    }}
                end,
                {[], 0, #{}},
                Parts
            ),
            Sets
        end
    ).

near(Last, G0) ->
    case G0 rem 3 of
        0 -> max(0, Last - 1);
        1 -> Last;
        _ -> min(?U64, Last + 1)
    end.

part() ->
    {oneof(?TYPES), oneof(?STATUSES), oneof(?REASONS), oneof([0, 1, 2, ?U64, integer(0, 6)])}.

%% A set to apply after a history, at a time after any of it.
set_after() ->
    ?LET({T, S, R, G}, part(), {T, S, R, G, 1 bsl 40}).

other_type(T, T) -> hd(?TYPES -- [T]);
other_type(_T, Other) -> Other.

bump_time({T, S, R, G, Now}) ->
    {T, S, R, G, Now + 1}.

%% --- helpers --------------------------------------------------------------

number(List) ->
    lists:zip(lists:seq(1, length(List)), List).

equal(Want, Got) ->
    ?WHENFAIL(?LOG_ERROR("want ~p~ngot  ~p", [Want, Got]), Want =:= Got).

verdict(Wrong, Trace) ->
    ?WHENFAIL(
        ?LOG_ERROR("violations: ~p~nsets: ~p", [Wrong, [maps:get(set, S) || S <- Trace]]),
        Wrong =:= []
    ).

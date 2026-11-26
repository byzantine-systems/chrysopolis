-module(prop_decisions).
-moduledoc """
Laws of `chryso_decisions`, at every `chryso_reconciler` instance
`prop_reconciler` runs (the toy replica controller and `chryso_lifecycle`):

- a faithful log replays to `match` at any bound, wrapped or not;
- a log whose wake, effects or model differs from what the step returned is
  caught at the first entry that differs;
- replay is a fold: in a log of `A ++ B`, a doctored entry of `B` is caught
  at `length(A)` plus its index in a log of `B` started from `A`'s final
  model. It compares replay with replay, so it holds a defect that changes
  every replay alike (the faithful law catches those) and guards resuming
  from `final/1`;
- `record/2` logs a decision before handing it back, so its effects are the
  newest entry's;
- `audit/1` checks every entry, and names a move the table forbids at its
  index;
- entries and models are plain data;
- the log keeps at most `Limit` entries and counts every one it drops.

| Planted defect | Caught by |
|---|---|
| `Base` not moved past a dropped entry | prop_faithful_log_replays |
| `replay` comparing effects only, not the wake and model | prop_doctored_log_is_caught |
| replay stepping every entry from `Base` | prop_faithful_log_replays |
| `final/1` returning `Base`, so a log cannot be continued | prop_replay_is_a_fold |
| `record` returning the decision without logging it | prop_record_logs_before_it_returns |
| `audit` checking only the first entry | prop_audit_names_a_forbidden_move |
| the count of dropped entries not kept | prop_the_log_is_bounded |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_faithful_log_replays/0,
    prop_doctored_log_is_caught/0,
    prop_replay_is_a_fold/0,
    prop_record_logs_before_it_returns/0,
    prop_audit_clean_on_a_faithful_log/0,
    prop_audit_names_a_forbidden_move/0,
    prop_entries_are_plain_data/0,
    prop_the_log_is_bounded/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

prop_faithful_log_replays() ->
    ?FORALL(
        {{I, Params, Inputs}, Limit},
        {logged_case(), integer(1, 64)},
        begin
            Ring = log_all(Limit, I, Params, Inputs, fun keep/3),
            Wrapped = chryso_decisions:dropped(Ring) > 0,
            aggregate([{I, {wrapped, Wrapped}}], equals(chryso_decisions:replay(Ring), match))
        end
    ).

%% One entry's wake, effects or model is doctored. The replay names that
%% entry.
prop_doctored_log_is_caught() ->
    ?FORALL(
        {{I, Params, Inputs}, Pick, What},
        {non_empty_case(), nat(), elements([wake, effects, model])},
        begin
            At = Pick rem length(Inputs) + 1,
            Ring = log_all(length(Inputs), I, Params, Inputs, doctor(I, At, What)),
            aggregate([{I, What}], equals(chryso_decisions:replay(Ring), {mismatch, At}))
        end
    ).

%% A log of A ++ B, doctored at one entry, against a log of A and a log of B
%% started from A's final model.
prop_replay_is_a_fold() ->
    ?FORALL(
        {{I, Params, Inputs}, Split, Pick, What},
        {non_empty_case(), nat(), nat(), elements([wake, effects, model])},
        begin
            N = length(Inputs),
            At = Pick rem N + 1,
            {A, B} = lists:split(Split rem (N + 1), Inputs),
            Whole = log_all(N, I, Params, Inputs, doctor(I, At, What)),
            RA = log_all(N, I, Params, A, doctor(I, At, What)),
            Mod = prop_reconciler:mod(I),
            Mid = chryso_decisions:final(log_all(N, I, Params, A, fun keep/3)),
            RB = log_from(
                Mod, chryso_decisions:new(N, Mod, Mid), B, doctor(I, At - length(A), What)
            ),
            Expected =
                case {chryso_decisions:replay(RA), chryso_decisions:replay(RB)} of
                    {{mismatch, J}, _} -> {mismatch, J};
                    {match, {mismatch, J}} -> {mismatch, length(A) + J};
                    {match, match} -> match
                end,
            %% A's final model is the one a direct fold of A reaches.
            Direct =
                case steps(I, Params, A) of
                    [] -> element(2, Mod:init(Params));
                    Steps -> element(4, lists:last(Steps))
                end,
            aggregate(
                [{I, At =< length(A)}],
                equals({chryso_decisions:replay(Whole), Mid}, {Expected, Direct})
            )
        end
    ).

%% Each record/2 returns exactly the decision and model it just logged.
prop_record_logs_before_it_returns() ->
    ?FORALL(
        {I, Params, Inputs},
        logged_case(),
        begin
            Mod = prop_reconciler:mod(I),
            {ok, M0} = Mod:init(Params),
            {_, Bad} = lists:foldl(
                fun(Input, {R, Acc}) ->
                    {Decision, Model, R1} = chryso_decisions:record(Input, R),
                    Newest = lists:last(chryso_decisions:entries(R1)),
                    Ok = Newest =:= {Input, Decision} andalso chryso_decisions:final(R1) =:= Model,
                    {R1,
                        case Ok of
                            true -> Acc;
                            false -> [Input | Acc]
                        end}
                end,
                {chryso_decisions:new(4, Mod, M0), []},
                Inputs
            ),
            ?WHENFAIL(io:format("not logged: ~p~n", [Bad]), Bad =:= [])
        end
    ).

prop_audit_clean_on_a_faithful_log() ->
    ?FORALL(
        {{I, Params, Inputs}, Limit},
        {logged_case(), integer(1, 64)},
        begin
            Ring = log_all(Limit, I, Params, Inputs, fun keep/3),
            Kept = length(chryso_decisions:entries(Ring)),
            equals(chryso_decisions:audit(Ring), {Kept, []})
        end
    ).

%% One entry's model is replaced by one in a phase its move forbids. The
%% audit's first finding is that entry.
prop_audit_names_a_forbidden_move() ->
    ?FORALL(
        {I, Params, Inputs, Pick},
        ?LET({Ii, P, In}, non_empty_case(), {Ii, P, In, nat()}),
        begin
            Mod = prop_reconciler:mod(I),
            Steps = steps(I, Params, Inputs),
            ByPhase = maps:from_list([{Mod:phase(M), M} || {_, _, _, M} <- Steps]),
            Forbidden = chryso_reconciler:forbidden(Mod),
            Candidates = [
                {Index, Swap}
             || {Index, {Before, Input, _Decision, _After}} <- lists:enumerate(Steps),
                {From, Kind, To} <- Forbidden,
                From =:= Mod:phase(Before),
                Kind =:= Mod:kind(Input),
                Swap <- [maps:get(To, ByPhase, none)],
                Swap =/= none
            ],
            case Candidates of
                [] ->
                    collect({I, no_forbidden_move}, true);
                _ ->
                    {At, Swap} = lists:nth(1 + Pick rem length(Candidates), Candidates),
                    Ring = log_all(length(Inputs), I, Params, Inputs, swap_at(At, Swap)),
                    {_, Bad} = chryso_decisions:audit(Ring),
                    collect(
                        {I, doctored},
                        ?WHENFAIL(
                            io:format("at ~p, audit ~p~n", [At, Bad]),
                            case Bad of
                                [{At, _} | _] -> true;
                                _ -> false
                            end
                        )
                    )
            end
        end
    ).

prop_entries_are_plain_data() ->
    ?FORALL(
        {I, Params, Inputs},
        logged_case(),
        begin
            Ring = log_all(4, I, Params, Inputs, fun keep/3),
            plain([chryso_decisions:entries(Ring), chryso_decisions:final(Ring)])
        end
    ).

prop_the_log_is_bounded() ->
    ?FORALL(
        {{I, Params, Inputs}, Limit},
        {logged_case(), integer(1, 64)},
        begin
            Ring = log_all(Limit, I, Params, Inputs, fun keep/3),
            Kept = length(chryso_decisions:entries(Ring)),
            Kept =< Limit andalso Kept + chryso_decisions:dropped(Ring) =:= length(Inputs)
        end
    ).

%% --- helpers ----------------------------------------------------------------

%% An instance, valid params, and the inputs a run of it fed, with replies
%% and deadlines aimed at references that run really sent.
logged_case() ->
    ?LET(
        I,
        oneof(prop_reconciler:instances()),
        ?LET({I1, Params, Plan}, prop_reconciler:case_of(I), {I1, Params, inputs(I1, Params, Plan)})
    ).

non_empty_case() ->
    ?SUCHTHAT({_, _, Inputs}, logged_case(), Inputs =/= []).

inputs(I, Params, Plan) ->
    {_, Steps} = prop_reconciler:run(I, Params, Plan),
    [Input || #{input := Input} <- Steps].

%% Before, input, decision and after, for each input.
steps(I, Params, Inputs) ->
    Mod = prop_reconciler:mod(I),
    {ok, M0} = Mod:init(Params),
    {_, Steps} = lists:foldl(
        fun(Input, {M, Acc}) ->
            {W, E, M1} = chryso_reconciler:step(Mod, Input, M),
            {M1, [{M, Input, {W, E}, M1} | Acc]}
        end,
        {M0, []},
        Inputs
    ),
    lists:reverse(Steps).

%% Step each input from init and log what Doctor makes of each result. The
%% real model goes on, so only the logged entry differs.
log_all(Limit, I, Params, Inputs, Doctor) ->
    Mod = prop_reconciler:mod(I),
    {ok, M0} = Mod:init(Params),
    log_from(Mod, chryso_decisions:new(Limit, Mod, M0), Inputs, Doctor).

log_from(Mod, Ring0, Inputs, Doctor) ->
    {_, _, Ring} = lists:foldl(
        fun(Input, {M, Index, R}) ->
            {W, E, M1} = chryso_reconciler:step(Mod, Input, M),
            {Decision, After} = Doctor(Index, {W, E}, M1),
            {M1, Index + 1, chryso_decisions:log(Input, Decision, After, R)}
        end,
        {chryso_decisions:final(Ring0), 1, Ring0},
        Inputs
    ),
    Ring.

keep(_Index, Decision, After) ->
    {Decision, After}.

doctor(I, At, What) ->
    Mod = prop_reconciler:mod(I),
    fun
        (Index, {W, E}, After) when Index =:= At ->
            case What of
                wake -> {{chryso_wake:combine(W, chryso_wake:blocked(doctored)), E}, After};
                effects -> {{W, [{doctored, Index} | E]}, After};
                model -> {{W, E}, element(3, chryso_reconciler:step(Mod, tick(I, 1 bsl 40), After))}
            end;
        (_Index, Decision, After) ->
            {Decision, After}
    end.

%% A tick in the instance's own shape: a fleet broadcasts it.
tick(fleet, T) -> {all, {tick, T}};
tick(_I, T) -> {tick, T}.

swap_at(At, Swap) ->
    fun
        (Index, Decision, _After) when Index =:= At -> {Decision, Swap};
        (_Index, Decision, After) -> {Decision, After}
    end.

plain(T) when is_pid(T); is_port(T); is_reference(T); is_function(T) -> false;
plain(T) when is_list(T) -> lists:all(fun plain/1, T);
plain(T) when is_tuple(T) -> plain(tuple_to_list(T));
plain(T) when is_map(T) -> plain(maps:to_list(T));
plain(_) -> true.

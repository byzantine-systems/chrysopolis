-module(prop_budget).
-moduledoc """
Laws of `chryso_budget`, held to a reference that computes each cap as the
least applicable limit, with the percent ceiling taken by remainder.

| Planted defect | Caught by |
|---|---|
| the least restrictive budget wins (`max`) | prop_cap_matches_the_reference, prop_cap_is_a_homomorphism |
| percent rounded down | prop_cap_matches_the_reference, prop_a_percent_of_a_pool_allows_one |
| a window applying at its `Until` | prop_cap_matches_the_reference, prop_a_budget_outside_its_window_is_absent |
| not-ready members not subtracted | prop_not_ready_costs_one_each |
| the allowance going negative | prop_allowed_is_never_negative |
| a count above 2^64 accepted | prop_new_accepts_exactly_the_valid |
| an extra key accepted | prop_new_accepts_exactly_the_valid |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_new_accepts_exactly_the_valid/0,
    prop_cap_matches_the_reference/0,
    prop_cap_is_a_homomorphism/0,
    prop_cap_ignores_order_and_repeats/0,
    prop_a_percent_of_a_pool_allows_one/0,
    prop_adding_a_budget_never_raises_the_allowance/0,
    prop_allowed_is_never_negative/0,
    prop_not_ready_costs_one_each/0,
    prop_zero_freezes/0,
    prop_a_budget_outside_its_window_is_absent/0,
    prop_bad_counts_are_refused_at_the_call/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(U64, 16#FFFFFFFFFFFFFFFF).

prop_new_accepts_exactly_the_valid() ->
    ?FORALL(
        Budgets,
        %% At most one malformed budget, so one missed rule is never masked by
        %% another malformed budget in the same list.
        ?LET(
            {Good, Bad, Pos},
            {budgets(), oneof([none, bad_budget()]), nat()},
            case Bad of
                none ->
                    Good;
                _ ->
                    {L, R} = lists:split(Pos rem (length(Good) + 1), Good),
                    L ++ [Bad | R]
            end
        ),
        begin
            Valid = lists:all(fun ref_valid/1, Budgets),
            Accepted =
                case chryso_budget:new(Budgets) of
                    {ok, _} -> true;
                    {error, {bad_budget, _}} -> false
                end,
            aggregate([Valid], equals(Accepted, Valid))
        end
    ).

prop_cap_matches_the_reference() ->
    ?FORALL(
        {Budgets, Total, Now},
        {budgets(), total(), at()},
        begin
            {ok, B} = chryso_budget:new(Budgets),
            collect(
                kind(ref_cap(Budgets, Total, Now)),
                equals(chryso_budget:cap(B, Total, Now), ref_cap(Budgets, Total, Now))
            )
        end
    ).

%% cap(A ++ B) = min(cap A, cap B), and cap([]) = infinity.
prop_cap_is_a_homomorphism() ->
    ?FORALL(
        {A, B, Total, Now},
        {budgets(), budgets(), total(), at()},
        begin
            Cap = fun(L) -> chryso_budget:cap(ok(L), Total, Now) end,
            equals({Cap(A ++ B), Cap([])}, {least(Cap(A), Cap(B)), infinity})
        end
    ).

prop_cap_ignores_order_and_repeats() ->
    ?FORALL(
        {Budgets, Total, Now, Seed},
        {?SUCHTHAT(Bs, budgets(), Bs =/= []), total(), at(), nat()},
        begin
            Shuffled = shuffle(Budgets ++ [lists:nth(1 + Seed rem length(Budgets), Budgets)], Seed),
            equals(
                chryso_budget:cap(ok(Shuffled), Total, Now),
                chryso_budget:cap(ok(Budgets), Total, Now)
            )
        end
    ).

prop_a_percent_of_a_pool_allows_one() ->
    ?FORALL(
        {P, Total},
        {integer(1, 100), ?SUCHTHAT(T, total(), T > 0)},
        chryso_budget:cap(ok([#{limit => {percent, P}, window => always}]), Total, 0) >= 1
    ).

prop_adding_a_budget_never_raises_the_allowance() ->
    ?FORALL(
        {Budgets, Extra, Total, Disrupting, NotReady, Now},
        {budgets(), budget(), total(), members(), members(), at()},
        begin
            Before = chryso_budget:allowed(ok(Budgets), Total, Disrupting, NotReady, Now),
            After = chryso_budget:allowed(ok([Extra | Budgets]), Total, Disrupting, NotReady, Now),
            at_most(After, Before)
        end
    ).

prop_allowed_is_never_negative() ->
    ?FORALL(
        {Budgets, Total, Disrupting, NotReady, Now},
        {budgets(), total(), members(), members(), at()},
        begin
            Allowed = chryso_budget:allowed(ok(Budgets), Total, Disrupting, NotReady, Now),
            collect(kind(Allowed), Allowed =:= infinity orelse Allowed >= 0)
        end
    ).

%% One more member not ready lowers a finite allowance by exactly one, to
%% zero at least.
prop_not_ready_costs_one_each() ->
    ?FORALL(
        {Budgets, Total, Disrupting, NotReady, Now},
        {budgets(), total(), members(), members(), at()},
        begin
            B = ok(Budgets),
            A0 = chryso_budget:allowed(B, Total, Disrupting, NotReady, Now),
            A1 = chryso_budget:allowed(B, Total, Disrupting, NotReady + 1, Now),
            Expected =
                case A0 of
                    infinity -> infinity;
                    N -> max(0, N - 1)
                end,
            collect(kind(A0), equals(A1, Expected))
        end
    ).

prop_zero_freezes() ->
    ?FORALL(
        {Budgets, Total, Disrupting, NotReady, Now},
        {budgets(), total(), members(), members(), at()},
        begin
            Frozen = ok([#{limit => zero, window => always} | Budgets]),
            equals(chryso_budget:allowed(Frozen, Total, Disrupting, NotReady, Now), 0)
        end
    ).

prop_a_budget_outside_its_window_is_absent() ->
    ?FORALL(
        {Budgets, Limit, Total, Now, Before},
        {budgets(), limit(), total(), integer(1, ?U64 - 1), boolean()},
        begin
            %% A window ending at Now, or starting just after it.
            Window =
                case Before of
                    true -> {0, Now};
                    false -> {Now + 1, ?U64}
                end,
            Outside = #{limit => Limit, window => Window},
            equals(
                chryso_budget:cap(ok([Outside | Budgets]), Total, Now),
                chryso_budget:cap(ok(Budgets), Total, Now)
            )
        end
    ).

prop_bad_counts_are_refused_at_the_call() ->
    ?FORALL(
        {Budgets, Which, Bad},
        {budgets(), elements([disrupting, not_ready]), oneof([integer(-3, -1), half])},
        begin
            {D, N} =
                case Which of
                    disrupting -> {Bad, 0};
                    not_ready -> {0, Bad}
                end,
            Raised =
                try chryso_budget:allowed(ok(Budgets), 4, D, N, 0) of
                    _ -> false
                catch
                    error:function_clause -> true
                end,
            Raised
        end
    ).

%% --- generators ---------------------------------------------------------------

%% A pool has a handful of budgets.
budgets() ->
    ?LET(N, frequency([{1, 0}, {4, 1}, {3, 2}, {2, 3}]), vector(N, budget())).

budget() ->
    ?LET({L, W}, {limit(), window()}, #{limit => L, window => W}).

%% Zero limits stay one choice among many: one in a list floors the cap,
%% and the laws about finite caps need finite caps to reach.
limit() ->
    frequency([
        {6, {percent, frequency([{1, 0}, {8, oneof([1, 10, 50, 99, 100, integer(1, 100)])}])}},
        {4, {count, frequency([{1, 0}, {8, oneof([1, 2, 5, ?U64, integer(1, 20)])}])}},
        {1, zero},
        {2, unlimited}
    ]).

window() ->
    frequency([
        {3, always},
        {2, ?LET({F, L}, {at(), oneof([1, 2, 100, 5000])}, {F, min(?U64, F + L)})}
    ]).

%% Malformed in one place: a limit out of range or of another shape, a
%% window empty, reversed or past 2^64, an extra or missing key, or not a map.
bad_budget() ->
    oneof([
        %% PropEr expands generators in tuples and lists, not in maps, so every
        %% choice is drawn before the map is built.
        ?LET(
            {L, W},
            {
                oneof([{percent, 101}, {percent, -1}, {count, -1}, {count, ?U64 + 1}, half]),
                window()
            },
            #{limit => L, window => W}
        ),
        ?LET(
            {L, W},
            {limit(), oneof([{5, 5}, {6, 5}, {0, ?U64 + 1}, {-1, 3}, never])},
            #{limit => L, window => W}
        ),
        ?LET(B, budget(), B#{extra => 1}),
        ?LET(L, limit(), #{limit => L}),
        {zero, always}
    ]).

total() ->
    oneof([0, 1, 2, 3, 7, 16, 100, 1 bsl 32, ?U64, integer(0, 1000)]).

%% Members disrupting or not ready: a few, so allowances stay above zero
%% often enough to test subtraction, with an occasional crowd.
members() ->
    frequency([{6, oneof([0, 1, 2])}, {3, integer(0, 6)}, {1, oneof([100, ?U64])}]).

at() ->
    oneof([0, 1, 4999, 5000, 5001, ?U64 - 1, integer(0, 10000)]).

%% --- reference ----------------------------------------------------------------

ref_valid(#{limit := L, window := W} = B) when map_size(B) =:= 2 ->
    ref_limit_valid(L) andalso ref_window_valid(W);
ref_valid(_) ->
    false.

ref_limit_valid({percent, P}) -> is_integer(P) andalso 0 =< P andalso P =< 100;
ref_limit_valid({count, N}) -> is_integer(N) andalso 0 =< N andalso N =< ?U64;
ref_limit_valid(zero) -> true;
ref_limit_valid(unlimited) -> true;
ref_limit_valid(_) -> false.

ref_window_valid(always) ->
    true;
ref_window_valid({F, U}) ->
    is_integer(F) andalso is_integer(U) andalso 0 =< F andalso F < U andalso U =< ?U64;
ref_window_valid(_) ->
    false.

ref_cap(Budgets, Total, Now) ->
    Caps = [
        ref_limit(L, Total)
     || #{limit := L, window := W} <- Budgets,
        W =:= always orelse (element(1, W) =< Now andalso Now < element(2, W))
    ],
    lists:foldl(fun least/2, infinity, Caps).

ref_limit({percent, P}, Total) ->
    X = Total * P,
    case X rem 100 of
        0 -> X div 100;
        _ -> X div 100 + 1
    end;
ref_limit({count, N}, _) ->
    N;
ref_limit(zero, _) ->
    0;
ref_limit(unlimited, _) ->
    infinity.

%% --- helpers ------------------------------------------------------------------

ok(Budgets) ->
    {ok, B} = chryso_budget:new(Budgets),
    B.

least(infinity, B) -> B;
least(A, infinity) -> A;
least(A, B) -> min(A, B).

at_most(_, infinity) -> true;
at_most(infinity, _) -> false;
at_most(A, B) -> A =< B.

kind(infinity) -> infinity;
kind(0) -> zero;
kind(_) -> finite.

shuffle(L, Seed) ->
    Keyed = lists:zip([erlang:phash2({Seed, I}) || I <- lists:seq(1, length(L))], L),
    [X || {_, X} <- lists:sort(Keyed)].

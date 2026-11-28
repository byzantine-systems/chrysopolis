-module(prop_stamp).
-moduledoc """
Laws of `chryso_stamp`, compared through `view/1`, at three instances drawn
per case: Root's page (`{root_generation, seq}` with page maps), a worker's
page (`{generation, status_seq}` with integers) and a three-field stamp with
atoms, since one law set must hold at every payload it is used with. Stamp
fields come from menus with neighbours (0, 1, 2 and 2^64 - 2 to 2^64 - 1),
so equal stamps, stamps differing in one field and stamps differing only
after the first field all occur, and an unknown register is drawn one time
in five. Pairs and triples also share a stamp by construction, so ties
reach every law.

| Planted defect | Caught by |
|---|---|
| the first argument kept on a tie | prop_merge_commutes |
| the older kept | prop_newest_wins |
| a third value made up on a tie | prop_a_tie_keeps_one_of_the_two |
| stamps compared by their first field alone | prop_merge_is_inflationary |
| an equal stamp counted as newer | prop_newer_follows_the_order |
| `map` ignores its function | prop_map_applies_to_the_value |
| `unknown` absorbs instead of being the identity | prop_unknown_is_the_identity |

`prop_map_on_a_tie_needs_an_order` pins the tempting false law: on a tie,
`map` with a value-order-reversing function does not commute with `merge`.
`prop_every_case_is_reached` is the reach claim: ties, distinct stamps,
stamps equal in their first field only, and unknowns all occur.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    prop_merge_is_associative/0,
    prop_merge_commutes/0,
    prop_merge_is_idempotent/0,
    prop_unknown_is_the_identity/0,
    prop_fold_ignores_order_and_repeats/0,
    prop_newest_wins/0,
    prop_a_tie_keeps_one_of_the_two/0,
    prop_merge_is_inflationary/0,
    prop_newer_follows_the_order/0,
    prop_map_applies_to_the_value/0,
    prop_map_commutes_when_stamps_differ/0,
    prop_map_on_a_tie_needs_an_order/0,
    prop_every_case_is_reached/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(U64, 16#FFFFFFFFFFFFFFFF).

%% --- the semilattice ------------------------------------------------------

prop_merge_is_associative() ->
    ?FORALL(
        {A, B, C},
        three(),
        same(merge(merge(A, B), C), merge(A, merge(B, C)))
    ).

prop_merge_commutes() ->
    ?FORALL({A, B}, two(), aggregate([kind(A, B)], same(merge(A, B), merge(B, A)))).

prop_merge_is_idempotent() ->
    ?FORALL(A, one(), same(A, merge(A, A))).

prop_unknown_is_the_identity() ->
    ?FORALL(
        A,
        one(),
        conjunction([
            {left, same(A, merge(chryso_stamp:unknown(), A))},
            {right, same(A, merge(A, chryso_stamp:unknown()))}
        ])
    ).

%% Replaying reads in any order, any number of times, knows the same.
prop_fold_ignores_order_and_repeats() ->
    ?FORALL(
        {Rs, Seed},
        {instance_list(), non_neg_integer()},
        begin
            Replayed = shuffle(Rs ++ Rs, Seed),
            same(fold(Rs), fold(Replayed))
        end
    ).

%% --- what merge keeps -----------------------------------------------------

prop_newest_wins() ->
    ?FORALL(
        {A, B},
        two(),
        aggregate(
            [kind(A, B)],
            case {chryso_stamp:view(A), chryso_stamp:view(B)} of
                {{SA, _} = VA, {SB, _}} when SA > SB -> equal(VA, view(merge(A, B)));
                {{SA, _}, {SB, _} = VB} when SB > SA -> equal(VB, view(merge(A, B)));
                _ -> true
            end
        )
    ).

%% On a tie the result is one of the two reads, a membership claim, and the
%% same one whichever comes first.
prop_a_tie_keeps_one_of_the_two() ->
    ?FORALL(
        {A, B},
        tied(),
        begin
            Got = view(merge(A, B)),
            ?WHENFAIL(
                ?LOG_ERROR("got ~p from ~p and ~p", [Got, view(A), view(B)]),
                lists:member(Got, [view(A), view(B)]) andalso Got =:= view(merge(B, A))
            )
        end
    ).

prop_merge_is_inflationary() ->
    ?FORALL(
        {A, B},
        two(),
        begin
            S = chryso_stamp:stamp(merge(A, B)),
            Stamps = [chryso_stamp:stamp(X) || X <- [A, B]],
            Below = [St || St <- Stamps, St =/= unknown, St > S],
            ?WHENFAIL(?LOG_ERROR("merged ~p below ~p", [S, Below]), Below =:= [])
        end
    ).

prop_newer_follows_the_order() ->
    ?FORALL(
        {A, Than},
        ?LET(I, instance(), {register(I), stamp(I)}),
        equal(
            case chryso_stamp:stamp(A) of
                unknown -> false;
                S -> S > Than
            end,
            chryso_stamp:newer(A, Than)
        )
    ).

%% --- map ------------------------------------------------------------------

prop_map_applies_to_the_value() ->
    ?FORALL(
        {S, V},
        ?LET(I, instance(), {stamp(I), value(I)}),
        equal({S, {mapped, V}}, view(chryso_stamp:map(fun tag/1, chryso_stamp:known(S, V))))
    ).

%% Naturality where it holds: for distinct stamps the value plays no part in
%% the choice, so mapping before or after merging agrees.
prop_map_commutes_when_stamps_differ() ->
    ?FORALL(
        {A, B},
        apart(),
        same(
            chryso_stamp:map(fun negate/1, merge(A, B)),
            merge(chryso_stamp:map(fun negate/1, A), chryso_stamp:map(fun negate/1, B))
        )
    ).

%% The false law, pinned: on a tie the value breaks it, so negating values
%% changes which read wins.
prop_map_on_a_tie_needs_an_order() ->
    ?FORALL(
        {A, B},
        exactly({chryso_stamp:known({1, 1}, 1), chryso_stamp:known({1, 1}, 2)}),
        begin
            MapAfter = view(chryso_stamp:map(fun negate/1, merge(A, B))),
            MapBefore = view(
                merge(chryso_stamp:map(fun negate/1, A), chryso_stamp:map(fun negate/1, B))
            ),
            equal({{{1, 1}, -2}, {{1, 1}, -1}}, {MapAfter, MapBefore})
        end
    ).

%% --- reach ----------------------------------------------------------------

prop_every_case_is_reached() ->
    ?FORALL(
        Pairs,
        vector(200, two()),
        begin
            Seen = lists:usort([kind(A, B) || {A, B} <- Pairs]),
            Missing = [tie, distinct, first_field_tie, unknown] -- Seen,
            ?WHENFAIL(?LOG_ERROR("never drawn: ~p", [Missing]), Missing =:= [])
        end
    ).

kind(A, B) ->
    case {chryso_stamp:stamp(A), chryso_stamp:stamp(B)} of
        {unknown, _} -> unknown;
        {_, unknown} -> unknown;
        {S, S} -> tie;
        {SA, SB} when element(1, SA) =:= element(1, SB) -> first_field_tie;
        _ -> distinct
    end.

%% --- generators -----------------------------------------------------------

%% One instance per case: how stamps and values are drawn.
instance() ->
    oneof([root, worker, triple]).

stamp(root) -> {field(), field()};
stamp(worker) -> {field(), field()};
stamp(triple) -> {field(), field(), field()}.

value(root) ->
    ?LET(
        {Seq, Child},
        {field(), oneof([live, stopped, gone])},
        #{seq => Seq, children => #{0 => #{state => Child}}}
    );
value(worker) ->
    integer();
value(triple) ->
    oneof([ready, failed, booting]).

%% Fields from neighbourhoods of 0 and of 2^64, so ties and near-ties are
%% common and the top of the range is reached.
field() ->
    oneof([integer(0, 2), integer(?U64 - 1, ?U64)]).

register(I) ->
    frequency([
        {1, chryso_stamp:unknown()},
        {4, ?LET({S, V}, {stamp(I), value(I)}, chryso_stamp:known(S, V))}
    ]).

one() ->
    ?LET(I, instance(), register(I)).

%% Pairs and triples are drawn independently, or sharing the first stamp, so
%% ties reach every law and not only by chance (an exact tie of independent
%% draws is about one case in 25 to 125).
two() ->
    frequency([
        {3, ?LET(I, instance(), {register(I), register(I)})},
        {1, tied()},
        {1, apart()}
    ]).

three() ->
    frequency([
        {3, ?LET(I, instance(), {register(I), register(I), register(I)})},
        {1,
            ?LET(
                I,
                instance(),
                ?LET(
                    {S, V1, V2, V3, Third},
                    {stamp(I), value(I), value(I), value(I), register(I)},
                    {
                        chryso_stamp:known(S, V1),
                        chryso_stamp:known(S, V2),
                        oneof([chryso_stamp:known(S, V3), Third])
                    }
                )
            )}
    ]).

tied() ->
    ?LET(
        I,
        instance(),
        ?LET(
            {S, V1, V2},
            {stamp(I), value(I), value(I)},
            {chryso_stamp:known(S, V1), chryso_stamp:known(S, V2)}
        )
    ).

%% Two reads whose stamps differ by construction: the second changes one
%% field of the first, so no case is discarded (one side may be unknown).
apart() ->
    ?LET(
        I,
        instance(),
        ?LET(
            {S, At, V1, V2, Unknown},
            {stamp(I), non_neg_integer(), value(I), value(I), frequency([{4, no}, {1, yes}])},
            begin
                N = 1 + At rem tuple_size(S),
                F = element(N, S),
                S2 = setelement(N, S, other(F)),
                A = chryso_stamp:known(S, V1),
                B =
                    case Unknown of
                        yes -> chryso_stamp:unknown();
                        no -> chryso_stamp:known(S2, V2)
                    end,
                {A, B}
            end
        )
    ).

%% Another value in the same neighbourhood menu.
other(0) -> 1;
other(F) when F =:= ?U64 -> ?U64 - 1;
other(F) -> F + 1.

instance_list() ->
    ?LET(I, instance(), list(register(I))).

%% --- helpers --------------------------------------------------------------

merge(A, B) -> chryso_stamp:merge(A, B).
view(R) -> chryso_stamp:view(R).

fold(Rs) ->
    lists:foldl(fun chryso_stamp:merge/2, chryso_stamp:unknown(), Rs).

tag(V) -> {mapped, V}.

negate(V) when is_integer(V) -> -V;
negate(V) -> {negated, V}.

same(A, B) ->
    equal(view(A), view(B)).

shuffle(List, Seed) ->
    S = rand:seed_s(exsss, Seed),
    {Keyed, _} = lists:mapfoldl(
        fun(X, St) ->
            {U, St1} = rand:uniform_s(St),
            {{U, X}, St1}
        end,
        S,
        List
    ),
    [X || {_, X} <- lists:keysort(1, Keyed)].

equal(Want, Got) ->
    ?WHENFAIL(?LOG_ERROR("want ~p~ngot  ~p", [Want, Got]), Want =:= Got).

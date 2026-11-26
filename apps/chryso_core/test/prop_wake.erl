-module(prop_wake).
-moduledoc """
Laws of `chryso_wake`, over wakes built only through its constructors and
`combine/2`, from a list of constructor terms (the free monoid on them).
Times come from a small menu with neighbours, so equal times with
different reasons, the tie `combine` must keep both reasons of, are
common, and from the far end of the range too. The reference computes the
expected view straight from the list: the least time and every reason
given for it, whether any term waits, and every blocked reason. The list
is the free monoid, and `all/1` must be the homomorphism out of it.

| Planted defect | Caught by |
|---|---|
| the first argument's reasons kept on a tie | prop_combine_commutes |
| the later time kept | prop_next_is_the_earliest |
| blocked dominating everything | prop_blocked_never_hides_a_time |
| `wait` dropped by `combine` | prop_all_is_the_list_model |

`prop_every_case_is_reached` is the reach claim: every constructor, a tie
of two timers, and a blocked key beside a timer occur.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    prop_combine_is_associative/0,
    prop_combine_commutes/0,
    prop_combine_is_idempotent/0,
    prop_converged_is_the_identity/0,
    prop_all_is_the_list_model/0,
    prop_next_is_the_earliest/0,
    prop_blocked_never_hides_a_time/0,
    prop_every_case_is_reached/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(U64, 16#FFFFFFFFFFFFFFFF).

prop_combine_is_associative() ->
    ?FORALL(
        {A, B, C},
        {wake(), wake(), wake()},
        same(combine(combine(A, B), C), combine(A, combine(B, C)))
    ).

prop_combine_commutes() ->
    ?FORALL({A, B}, {wake(), wake()}, same(combine(A, B), combine(B, A))).

prop_combine_is_idempotent() ->
    ?FORALL(A, wake(), same(A, combine(A, A))).

prop_converged_is_the_identity() ->
    ?FORALL(
        A,
        wake(),
        conjunction([
            {left, same(A, combine(chryso_wake:converged(), A))},
            {right, same(A, combine(A, chryso_wake:converged()))}
        ])
    ).

%% `all/1` folds any list of constructors to what the list itself says.
prop_all_is_the_list_model() ->
    ?FORALL(
        Terms,
        list(ctor()),
        equal(model(Terms), chryso_wake:view(chryso_wake:all([build(T) || T <- Terms])))
    ).

%% `next/1` is a homomorphism from `combine` to the earlier of two times,
%% `none` being later than every time.
prop_next_is_the_earliest() ->
    ?FORALL(
        {A, B},
        {wake(), wake()},
        equal(earlier(chryso_wake:next(A), chryso_wake:next(B)), chryso_wake:next(combine(A, B)))
    ).

prop_blocked_never_hides_a_time() ->
    ?FORALL(
        {Reason, W},
        {reason(), wake()},
        equal(chryso_wake:next(W), chryso_wake:next(combine(chryso_wake:blocked(Reason), W)))
    ).

prop_every_case_is_reached() ->
    ?FORALL(
        Lists,
        %% Lists long enough to hold a tie or a blocked key beside a timer,
        %% bounded where they are built.
        vector(80, ?LET(N, integer(4, 12), vector(N, ctor()))),
        begin
            Seen = lists:usort(lists:flatmap(fun kinds/1, Lists)),
            Missing = [converged, wait, at, blocked, tie, blocked_beside_timer] -- Seen,
            ?WHENFAIL(?LOG_ERROR("never drawn: ~p", [Missing]), Missing =:= [])
        end
    ).

kinds(Terms) ->
    Times = [T || {at, T, _} <- Terms],
    [element(1, T) || T <- Terms, is_tuple(T)] ++
        [K || K <- Terms, is_atom(K)] ++
        [tie || length(Times) > length(lists:usort(Times))] ++
        [blocked_beside_timer || Times =/= [], lists:keymember(blocked, 1, Terms)].

%% --- the reference --------------------------------------------------------

model(Terms) ->
    Times = [{T, W} || {at, T, W} <- Terms],
    At =
        case Times of
            [] ->
                none;
            _ ->
                Least = lists:min([T || {T, _} <- Times]),
                {Least, lists:usort([W || {T, W} <- Times, T =:= Least])}
        end,
    #{
        at => At,
        wait => lists:member(wait, Terms),
        blocked => lists:usort([R || {blocked, R} <- Terms])
    }.

earlier(none, B) -> B;
earlier(A, none) -> A;
earlier(A, B) -> min(A, B).

%% --- generators -----------------------------------------------------------

%% A constructor term: built into a wake by `build/1`.
ctor() ->
    frequency([
        {1, converged},
        {1, wait},
        {4, {at, tick(), oneof([requeue, retry])}},
        {1, {blocked, reason()}}
    ]).

tick() ->
    oneof([integer(0, 3), integer(?U64 - 1, ?U64)]).

reason() ->
    oneof([not_watched, bad_generation, no_layout]).

wake() ->
    ?LET(Terms, list(ctor()), chryso_wake:all([build(T) || T <- Terms])).

build(converged) -> chryso_wake:converged();
build(wait) -> chryso_wake:wait();
build({at, T, W}) -> chryso_wake:at(T, W);
build({blocked, R}) -> chryso_wake:blocked(R).

%% --- helpers --------------------------------------------------------------

combine(A, B) -> chryso_wake:combine(A, B).

same(A, B) ->
    equal(chryso_wake:view(A), chryso_wake:view(B)).

equal(Want, Got) ->
    ?WHENFAIL(?LOG_ERROR("want ~p~ngot  ~p", [Want, Got]), Want =:= Got).

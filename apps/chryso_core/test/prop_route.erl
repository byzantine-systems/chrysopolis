-module(prop_route).
-moduledoc """
Laws of `chryso_route:pick/4` (D2), over route sets of up to 16 slots in
two classes (a slot may be missing, or appear at any of three generations),
pending counts drawn around the bound (0, 1, one under, at and over), and
bounds 1, 2 and 13.

| Planted defect | Caught by |
|---|---|
| a class mismatch accepted | prop_sound |
| a full slot answered when it is the only one | prop_sound |
| a slot with room skipped | prop_complete |
| the tie broken by the highest id | prop_least_loaded_then_lowest_id |
| the first route in list order taken | prop_order_free |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_sound/0, prop_complete/0, prop_least_loaded_then_lowest_id/0, prop_order_free/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

routes() ->
    ?LET(
        Slots,
        list({range(0, 15), range(0, 1), oneof([1, 2, 77])}),
        %% One route per slot: the readiness source never names a slot twice.
        maps:values(
            maps:from_list([
                {K, #{slot => K, class => C, generation => G}}
             || {K, C, G} <- Slots
            ])
        )
    ).

world() ->
    ?LET(
        {Routes, Max, Class},
        {routes(), oneof([1, 2, 13]), range(0, 1)},
        ?LET(
            Counts,
            [{K, oneof([0, 1, max(0, Max - 1), Max, Max + 1])} || #{slot := K} <- Routes],
            {Class, Routes, maps:from_list(Counts), Max}
        )
    ).

candidates(Class, Routes, Pending, Max) ->
    [R || #{slot := K, class := C} = R <- Routes, C =:= Class, maps:get(K, Pending, 0) < Max].

prop_sound() ->
    ?FORALL(
        {Class, Routes, Pending, Max},
        world(),
        case chryso_route:pick(Class, Routes, Pending, Max) of
            none ->
                aggregate([none], true);
            {ok, K, G} ->
                aggregate(
                    [chosen],
                    lists:member(#{slot => K, class => Class, generation => G}, Routes) andalso
                        maps:get(K, Pending, 0) < Max
                )
        end
    ).

prop_complete() ->
    ?FORALL(
        {Class, Routes, Pending, Max},
        world(),
        begin
            Answer = chryso_route:pick(Class, Routes, Pending, Max),
            Any = candidates(Class, Routes, Pending, Max) =/= [],
            aggregate([Any], (Answer =:= none) =:= (not Any))
        end
    ).

prop_least_loaded_then_lowest_id() ->
    ?FORALL(
        {Class, Routes, Pending, Max},
        world(),
        case chryso_route:pick(Class, Routes, Pending, Max) of
            none ->
                true;
            {ok, K, _} ->
                P = maps:get(K, Pending, 0),
                Better = [
                    K2
                 || #{slot := K2} <- candidates(Class, Routes, Pending, Max),
                    maps:get(K2, Pending, 0) < P orelse
                        (maps:get(K2, Pending, 0) =:= P andalso K2 < K)
                ],
                Ties = length([
                    x
                 || #{slot := K2} <- candidates(Class, Routes, Pending, Max),
                    maps:get(K2, Pending, 0) =:= P
                ]),
                aggregate([{ties, min(Ties, 3)}], Better =:= [])
        end
    ).

prop_order_free() ->
    ?FORALL(
        {{Class, Routes, Pending, Max}, Seed},
        {world(), integer()},
        begin
            Shuffled = shuffle(Routes, Seed),
            chryso_route:pick(Class, Routes, Pending, Max) =:=
                chryso_route:pick(Class, Shuffled, Pending, Max)
        end
    ).

shuffle(L, Seed) ->
    S0 = rand:seed_s(exsss, {Seed, 1, 2}),
    {Keyed, _} = lists:mapfoldl(
        fun(X, S) ->
            {R, S1} = rand:uniform_s(S),
            {{R, X}, S1}
        end,
        S0,
        L
    ),
    [X || {_, X} <- lists:sort(Keyed)].

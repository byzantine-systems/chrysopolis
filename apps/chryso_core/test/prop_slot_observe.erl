-module(prop_slot_observe).
-moduledoc """
Laws of `chryso_slot_observe`. Views come from boundary menus (generations
0, 1, the wanted one, one either side, a large one; every phase and reason;
dormant, torn and invalid pages; every Root state and an unknown row), and
each law reports its coverage so none passes vacuously.

| Planted defect | Caught by |
|---|---|
| a torn page read as ready | prop_unknown_or_torn_is_never_initialized |
| the generation comparison dropped from `initialized` | prop_other_generation_is_not_initialized |
| `initialized` taken from the page alone | prop_conditions_imply_in_order |
| `superseded` at an equal generation | prop_superseded_excludes_launched |
| `initialized` also requiring progress to move | prop_liveness_fields_do_not_decide |
| `initialized` also requiring a heartbeat (`heartbeat_ticks > 0`) | prop_liveness_fields_do_not_decide |
| `failed` taken from the page alone | prop_failed_implies_launched |
| no want read as launched (the generation 0 clause dropped) | prop_dormant_stopped_slot_is_quiet |

`prop_every_class_is_reached` is the reachability claim behind the safety
laws: a law over views that never reach a class says nothing about it.
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_unknown_or_torn_is_never_initialized/0,
    prop_other_generation_is_not_initialized/0,
    prop_conditions_imply_in_order/0,
    prop_liveness_fields_do_not_decide/0,
    prop_dormant_stopped_slot_is_quiet/0,
    prop_superseded_excludes_launched/0,
    prop_failed_implies_launched/0,
    prop_every_class_is_reached/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% Generations and counters are u64 words on the page.
-define(GEN_MAX, 16#FFFFFFFFFFFFFFFF).

%% An unknown Root row or a torn page never yields initialized = true.
prop_unknown_or_torn_is_never_initialized() ->
    ?FORALL(
        {View, Which},
        {view(), oneof([root, worker])},
        begin
            V =
                case Which of
                    root -> View#{root := unknown};
                    worker -> View#{worker := torn}
                end,
            aggregate([Which], holds(V, truth(initialized, V) =/= true))
        end
    ).

%% A page ready at any generation but the wanted one is not initialized,
%% even when Root and the CRC agree with the want. The other generation is
%% built to differ (one either side, or far off) and stays a u64.
prop_other_generation_is_not_initialized() ->
    ?FORALL(
        {G, Other, Crc},
        ?LET(
            G,
            pos_integer_menu(),
            {G, oneof([G - 1, min(G + 1, ?GEN_MAX), integer(0, ?GEN_MAX)]), crc()}
        ),
        ?IMPLIES(
            Other =/= G,
            begin
                V = #{
                    root => #{state => live, slot_generation => G},
                    worker => ready_page(Other, Crc),
                    want => #{generation => G, identity_crc => Crc}
                },
                aggregate([sign(Other - G)], holds(V, truth(initialized, V) =:= false))
            end
        )
    ).

%% Initialized implies registered implies launched, all at one
%% generation, for every view.
prop_conditions_imply_in_order() ->
    ?FORALL(
        View,
        view(),
        begin
            C = chryso_slot_observe:conditions(View),
            {L, G1} = maps:get(launched, C),
            {R, G2} = maps:get(registered, C),
            {I, G3} = maps:get(initialized, C),
            Implies = fun(A, B) -> A =/= true orelse B =:= true end,
            aggregate(
                [{L, R, I}],
                holds(
                    View,
                    Implies(I, R) andalso Implies(R, L) andalso G1 =:= G2 andalso G2 =:= G3
                )
            )
        end
    ).

%% Metamorphic: progress, the round echo and the heartbeat ticks are
%% liveness evidence, never readiness. Changing them leaves every condition
%% as it was.
prop_liveness_fields_do_not_decide() ->
    ?FORALL(
        {View, Progress, Round, Ticks},
        {view(), u64(), u64(), u64()},
        begin
            Moved =
                case maps:get(worker, View) of
                    #{} = Page ->
                        View#{
                            worker := Page#{
                                progress := Progress, round_echo := Round, heartbeat_ticks := Ticks
                            }
                        };
                    _ ->
                        View
                end,
            holds(
                Moved,
                chryso_slot_observe:conditions(Moved) =:= chryso_slot_observe:conditions(View)
            )
        end
    ).

%% With no want, a dormant page under a stopped row is not launched and
%% never failed, whatever generation Root's row holds.
prop_dormant_stopped_slot_is_quiet() ->
    ?FORALL(
        G,
        generation(),
        begin
            V = #{
                root => #{state => stopped, slot_generation => G},
                worker => dormant,
                want => none
            },
            C = chryso_slot_observe:conditions(V),
            holds(
                V,
                maps:get(launched, C) =:= {false, 0} andalso
                    maps:get(failed, C) =:= {false, 0} andalso
                    maps:get(reason, C) =:= none
            )
        end
    ).

%% Root cannot hold the wanted generation and a newer one at once.
prop_superseded_excludes_launched() ->
    ?FORALL(
        View,
        view(),
        begin
            L = truth(launched, View),
            S = truth(superseded, View),
            aggregate([{L, S}], holds(View, not (L =:= true andalso S =:= true)))
        end
    ).

%% A failure is believed only where Root may have started the generation.
prop_failed_implies_launched() ->
    ?FORALL(
        View,
        view(),
        begin
            F = truth(failed, View),
            L = truth(launched, View),
            aggregate([{F, L}], holds(View, F =/= true orelse L =/= false))
        end
    ).

%% Reachability: across a batch of generated views every condition takes
%% every value it can, so the safety laws above are not vacuous.
prop_every_class_is_reached() ->
    Keys = [launched, registered, initialized, failed, superseded],
    ?FORALL(
        Views,
        vector(400, view()),
        begin
            Seen = lists:usort([{K, truth(K, V)} || V <- Views, K <- Keys]),
            Missing = [{K, T} || K <- Keys, T <- [true, false, unknown]] -- Seen,
            ?WHENFAIL(io:format("never reached: ~p~n", [Missing]), Missing =:= [])
        end
    ).

%% --- helpers --------------------------------------------------------------

%% One condition's value, read without a pattern match, so a wrong shape
%% fails the property with the view printed rather than as a badmatch.
truth(Key, View) ->
    element(1, maps:get(Key, chryso_slot_observe:conditions(View))).

%% A law's verdict, printing the view and its conditions when it fails.
holds(View, Verdict) ->
    ?WHENFAIL(
        io:format("view: ~p~nconditions: ~p~n", [View, chryso_slot_observe:conditions(View)]),
        Verdict
    ).

sign(0) -> equal;
sign(N) when N < 0 -> older;
sign(_) -> newer.

%% --- generators -----------------------------------------------------------

u64() ->
    integer(0, ?GEN_MAX).

pos_integer_menu() ->
    oneof([1, 2, 7, ?GEN_MAX - 1, ?GEN_MAX, integer(1, ?GEN_MAX)]).

%% Around the wanted generation and the boundaries.
generation() ->
    oneof([0, 1, 2, 7, 8, 9, ?GEN_MAX - 1, ?GEN_MAX, u64()]).

crc() ->
    oneof([0, 16#FFFFFFFF, integer(0, 16#FFFFFFFF)]).

phase() ->
    oneof([unset, booting, scrubbing, reconciling, ready, failed, draining, drained]).

reason() ->
    oneof([
        none,
        identity_magic,
        identity_version,
        identity_slot,
        identity_class,
        identity_generation,
        identity_reserved,
        identity_checksum,
        identity_desired,
        journal
    ]).

ready_page(G, Crc) ->
    #{
        generation => G,
        phase => ready,
        reason => none,
        progress => 0,
        round_echo => 0,
        heartbeat_ticks => 0,
        identity_crc => Crc
    }.

page() ->
    ?LET(
        {G, Phase, Reason, Progress, Round, Ticks, Crc},
        {generation(), phase(), reason(), u64(), u64(), u64(), crc()},
        #{
            generation => G,
            phase => Phase,
            reason => Reason,
            progress => Progress,
            round_echo => Round,
            heartbeat_ticks => Ticks,
            identity_crc => Crc
        }
    ).

worker() ->
    frequency([{1, dormant}, {1, torn}, {1, invalid}, {5, page()}]).

root_row() ->
    frequency([
        {1, unknown},
        {6,
            ?LET(
                {State, G},
                {oneof([live, stopped, gone, quarantined, unset]), generation()},
                #{state => State, slot_generation => G}
            )}
    ]).

want() ->
    frequency([
        {1, none},
        {4,
            ?LET({G, Crc}, {pos_integer_menu(), crc()}, #{
                generation => G, identity_crc => Crc
            })}
    ]).

%% Views whose parts often agree, so the true branches are reached: the
%% Root row and the page are pulled to the want's generation and CRC half
%% the time.
view() ->
    frequency([
        {4,
            ?LET(
                {Root, Worker, Want, Align},
                {root_row(), worker(), want(), boolean()},
                align(#{root => Root, worker => Worker, want => Want}, Align)
            )},
        {1, healthy_view()},
        {1, failed_view()}
    ]).

%% A slot whose worker refused its identity: Root live at the wanted
%% generation, the page failed there with a reason. Since `failed` is gated
%% on `launched`, a random view reaches it so rarely that one case in about
%% 300 met no failed slot in 400 views, so it is built.
failed_view() ->
    ?LET(
        {G, Crc, Reason},
        {pos_integer_menu(), crc(), ?SUCHTHAT(R, reason(), R =/= none)},
        #{
            root => #{state => live, slot_generation => G},
            worker => (ready_page(G, Crc))#{phase := failed, reason := Reason},
            want => #{generation => G, identity_crc => Crc}
        }
    ).

%% A slot as it looks once it works: Root live at the wanted generation and
%% the page ready with the wanted CRC. Built, not hoped for, since a random
%% view agrees on all four facts well under one time in a hundred.
healthy_view() ->
    ?LET(
        {G, Crc},
        {pos_integer_menu(), crc()},
        #{
            root => #{state => live, slot_generation => G},
            worker => ready_page(G, Crc),
            want => #{generation => G, identity_crc => Crc}
        }
    ).

align(#{want := #{generation := G, identity_crc := Crc}} = V, true) ->
    Root =
        case maps:get(root, V) of
            unknown -> unknown;
            Row -> Row#{slot_generation := G}
        end,
    Worker =
        case maps:get(worker, V) of
            #{} = Page -> Page#{generation := G, identity_crc := Crc};
            Other -> Other
        end,
    V#{root := Root, worker := Worker};
align(V, _) ->
    V.

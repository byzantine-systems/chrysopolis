-module(prop_pool_metrics).
-moduledoc """
Laws of `chryso_pool_metrics`, the pool's metrics adapter. Observation: the
samples one read gives, by metric and labels, their validity and values.

M5 draws a pool of up to 16 slots in up to three classes, each slot's fleet
view (any of the life's eight phases, or absent) and its snapshot facts
(Root's row and the worker's page). A fleet-ready slot is aimed at the join
half the time, so joins and every way to miss one are both met. The join is
restated here over the slot's facts, and checked two more ways: the six
counts of a class sum to its slots, and breaking one part of a joined
slot's join moves exactly one slot from ready to pending (metamorphic).

M6 runs `prop_dispatch_core`'s simulated pool and reads
`chryso_dispatch_core:stats/2` after every step, so the dispatcher figures
are held to the conservation laws over real histories, not built inputs.

| Law | Planted defect | Caught by |
|---|---|---|
| M5 ready is the join | a starting slot counted ready | prop_ready_is_the_join |
| M5 ready is the join | the worker's generation not compared | prop_ready_is_the_join |
| M6 conservation | an expiry counted twice (`expired` rejected tallied as `full` too) | prop_conservation |
| M6 conservation | `retry` left out of the terminal answers | prop_conservation |
| M6 anchors | every dispatcher figure read as 0 (conservation alone holds) | prop_conservation |
| M6 anchors | `in_flight` read as `pending` (queued work counted in flight) | prop_conservation |
| M6 anchors | the ratio taken over offered, not admitted | prop_conservation |
| M5 start to ready | an older start's `ready_at` reported (`R - S` clamped at 0) | prop_start_to_ready |
| windows | the window passed to `samples/3` ignored | prop_start_to_ready |
| M1 here | a missing snapshot read as an empty pool | prop_unreadable_is_never_zero |
| M7 bounded labels | the slot's owner as a label | prop_labels_are_bounded |
| M7 label values | the slot index given as the `class` label | prop_labels_are_bounded |
| M5 start to ready moves | the figure taken as `ready_at` alone, not from the start | prop_start_to_ready_moves |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_ready_is_the_join/0,
    prop_conservation/0,
    prop_start_to_ready/0,
    prop_start_to_ready_moves/0,
    prop_unreadable_is_never_zero/0,
    prop_labels_are_bounded/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LIFE_PHASES, [unassigned, starting, ready, draining, stopping, backoff, quarantined, gone]).
-define(COUNTS, [
    slots_ready, slots_pending, slots_draining, slots_quarantined, slots_gone, slots_unassigned
]).
-define(NOW, 50000).

%% --- generators -------------------------------------------------------------------

classes() -> ?LET(N, range(1, 16), vector(N, range(0, 2))).

root_row() ->
    oneof([
        unknown,
        ?LET({S, G}, {oneof([live, stopped, gone, quarantined, unset]), range(0, 4)}, #{
            state => S, slot_generation => G
        })
    ]).

worker() ->
    oneof([
        dormant,
        torn,
        invalid,
        ?LET(
            {G, P},
            {
                range(0, 4),
                oneof([unset, booting, scrubbing, reconciling, ready, failed, draining, drained])
            },
            #{generation => G, phase => P}
        )
    ]).

%% A slot's fleet view (or none) and its snapshot facts. A ready view is
%% aimed at the join half the time.
slot() ->
    ?LET(
        {Phase, G, Started, Ready, Present, Aim, Root, Worker},
        {
            oneof(?LIFE_PHASES),
            range(1, 4),
            range(0, 1000),
            oneof([none, range(0, 2000)]),
            frequency([{5, true}, {1, false}]),
            boolean(),
            root_row(),
            worker()
        },
        begin
            View = #{phase => Phase, gen => G, started_at => Started, ready_at => Ready},
            case {Phase, Aim} of
                {ready, true} ->
                    {Present, View, #{state => live, slot_generation => G}, #{
                        generation => G, phase => ready
                    }};
                _ ->
                    {Present, View, Root, Worker}
            end
        end
    ).

pool() ->
    ?LET(
        Classes,
        classes(),
        ?LET(
            {Slots, Fence},
            {
                vector(length(Classes), slot()),
                oneof([none, ?LET(G, range(0, 3), #{root_generation => G, seq => 2})])
            },
            {Classes, Slots, Fence}
        )
    ).

inputs({Classes, Slots, Fence}) ->
    Indexed = lists:zip(lists:seq(0, length(Slots) - 1), Slots),
    #{
        classes => Classes,
        snapshot => #{
            fence => Fence,
            slots => [#{slot => K, root => R, worker => W} || {K, {_, _, R, W}} <- Indexed]
        },
        fleet => #{K => V || {K, {true, V, _, _}} <- Indexed},
        dispatch => unreadable
    }.

%% --- M5 ---------------------------------------------------------------------------

%% A class's ready count is its slots the fleet calls ready whose Root row is
%% live and whose worker page is ready, both at the fleet's generation; the
%% six counts sum to the class's slots; and breaking one part of a joined
%% slot's join moves it from ready to pending.
prop_ready_is_the_join() ->
    ?FORALL(
        {{Classes, Slots, _} = Pool, Break, Pick},
        {
            ?LET(P, pool(), setelement(3, P, #{root_generation => 1, seq => 2})),
            oneof([fleet, root_state, root_gen, worker_gen, worker_phase]),
            range(0, 15)
        },
        begin
            In = inputs(Pool),
            Counts = counts(chryso_pool_metrics:samples(In, ?NOW)),
            Want =
                #{
                    C => length([x || {C1, S} <- lists:zip(Classes, Slots), C1 =:= C, joined(S)])
                 || C <- Classes
                },
            Sums = lists:all(
                fun(C) ->
                    lists:sum([maps:get({M, C}, Counts) || M <- ?COUNTS]) =:=
                        length([x || C1 <- Classes, C1 =:= C])
                end,
                lists:usort(Classes)
            ),
            Joined = [K || {K, S} <- lists:zip(lists:seq(0, length(Slots) - 1), Slots), joined(S)],
            Moves =
                case Joined of
                    [] ->
                        true;
                    _ ->
                        K = lists:nth(Pick rem length(Joined) + 1, Joined),
                        C = lists:nth(K + 1, Classes),
                        Broken = inputs(
                            setelement(
                                2,
                                Pool,
                                replace(K + 1, break(Break, lists:nth(K + 1, Slots)), Slots)
                            )
                        ),
                        After = counts(chryso_pool_metrics:samples(Broken, ?NOW)),
                        maps:get({slots_ready, C}, After) =:= maps:get({slots_ready, C}, Counts) - 1 andalso
                            maps:get({slots_pending, C}, After) =:=
                                maps:get({slots_pending, C}, Counts) + 1
                end,
            Ready = #{C => maps:get({slots_ready, C}, Counts) || C <- Classes},
            ?WHENFAIL(
                io:format("want ~p~ngot ~p~n", [Want, Ready]),
                aggregate(
                    [{joined, length(Joined) > 0}, {broken, Break}],
                    Ready =:= Want andalso Sums andalso Moves
                )
            )
        end
    ).

joined(
    {true, #{phase := ready, gen := G}, #{state := live, slot_generation := G}, #{
        generation := G, phase := ready
    }}
) ->
    true;
joined(_) ->
    false.

break(fleet, {P, V, R, W}) -> {P, V#{phase := starting}, R, W};
break(root_state, {P, V, R, W}) -> {P, V, R#{state := stopped}, W};
break(root_gen, {P, #{gen := G} = V, R, W}) -> {P, V, R#{slot_generation := G + 1}, W};
break(worker_gen, {P, #{gen := G} = V, R, W}) -> {P, V, R, W#{generation := G + 1}};
break(worker_phase, {P, V, R, W}) -> {P, V, R, W#{phase := reconciling}}.

replace(I, X, L) ->
    {Before, [_ | After]} = lists:split(I - 1, L),
    Before ++ [X | After].

counts(Samples) ->
    #{
        {chryso_metric:metric(S), maps:get(class, chryso_metric:labels(S))} => chryso_metric:value(
            S
        )
     || S <- Samples, lists:member(chryso_metric:metric(S), ?COUNTS)
    }.

%% --- M5, start to ready ------------------------------------------------------------

%% Every slot the fleet has started gives one `start_to_ready`: its last
%% start's time to ready when `ready_at` is at or after `started_at`, else
%% `not_ready`; a slot never started (unassigned, quarantined, gone, or
%% absent) gives none. Every sample carries the window it was read with.
prop_start_to_ready() ->
    ?FORALL(
        {Pool, Window},
        {
            ?LET(P, pool(), setelement(3, P, #{root_generation => 1, seq => 2})),
            oneof([1, 250, 2000, 60000])
        },
        begin
            {_, Slots, _} = Pool,
            Samples = chryso_pool_metrics:samples(inputs(Pool), ?NOW, Window),
            Got =
                #{
                    maps:get(slot, chryso_metric:labels(S)) => {
                        chryso_metric:value(S), chryso_metric:reason(S)
                    }
                 || S <- Samples, chryso_metric:metric(S) =:= start_to_ready
                },
            Want =
                #{
                    K => want_start(V)
                 || {K, {true, #{phase := P} = V, _, _}} <- lists:zip(
                        lists:seq(0, length(Slots) - 1), Slots
                    ),
                    lists:member(P, [starting, backoff, ready, draining, stopping])
                },
            Count = length([x || S <- Samples, chryso_metric:metric(S) =:= start_to_ready]),
            ?WHENFAIL(
                io:format("want ~p~ngot ~p~n", [Want, Got]),
                aggregate(
                    [element(2, W) || W <- maps:values(Want)],
                    Got =:= Want andalso Count =:= maps:size(Want) andalso
                        lists:all(fun(S) -> chryso_metric:window(S) =:= Window end, Samples)
                )
            )
        end
    ).

want_start(#{ready_at := R, started_at := S}) when is_integer(R), R >= S -> {R - S, none};
want_start(_) -> {none, not_ready}.

%% Metamorphic, so the law does not restate the code's comparison: a start
%% and its ready shifted together keep the figure; a ready delayed by D
%% raises it by exactly D; a ready before its start is `not_ready` however
%% far before.
prop_start_to_ready_moves() ->
    ?FORALL(
        {Phase, Started, Took, Shift, Delay, Early},
        {
            oneof([starting, backoff, ready, draining, stopping]),
            range(0, 100000),
            range(0, 100000),
            range(0, 100000),
            range(1, 100000),
            range(1, 100000)
        },
        begin
            Fig = fun(S, R) -> start_figure(Phase, S, R) end,
            Base = Fig(Started, Started + Took),
            ?WHENFAIL(
                io:format("phase ~p base ~p~n", [Phase, Base]),
                collect(
                    Phase,
                    Base =:= {Took, none} andalso
                        Fig(Started + Shift, Started + Shift + Took) =:= Base andalso
                        Fig(Started, Started + Took + Delay) =:= {Took + Delay, none} andalso
                        Fig(Started + Early, Started) =:= {none, not_ready}
                )
            )
        end
    ).

%% The one start_to_ready sample for slot 0 of a one-slot pool whose fleet
%% view is Phase with that start and ready.
start_figure(Phase, Started, Ready) ->
    In = #{
        classes => [0],
        snapshot => #{fence => #{root_generation => 1, seq => 2}, slots => []},
        fleet => #{0 => #{phase => Phase, gen => 1, started_at => Started, ready_at => Ready}},
        dispatch => unreadable
    },
    [S] = [
        X
     || X <- chryso_pool_metrics:samples(In, ?NOW), chryso_metric:metric(X) =:= start_to_ready
    ],
    {chryso_metric:value(S), chryso_metric:reason(S)}.

%% --- M6 ---------------------------------------------------------------------------

%% At every step of a dispatcher history: offered is admitted plus every
%% rejection, admitted is terminal (counted from the answers) plus pending,
%% in flight is within pending, and the ratio is a figure exactly when
%% something was admitted.
prop_conservation() ->
    ?FORALL(
        {Config, Plan},
        {prop_dispatch_core:config(), prop_dispatch_core:plan()},
        case prop_dispatch_core:run(Config, Plan) of
            {error, Why} ->
                ?WHENFAIL(io:format("dispatch history broke its own laws: ~p~n", [Why]), false);
            #{models := Models, inputs := Inputs, effects := Effects} ->
                History = {Inputs, lists:append(Effects)},
                Bad = [
                    {Figures, M}
                 || M <- Models,
                    Figures <- [figures(chryso_dispatch_core:stats(M, maps:get(now, M)))],
                    not conserved(Figures)
                ],
                Last = figures(chryso_dispatch_core:stats(hd(Models), maps:get(now, hd(Models)))),
                Anchored = anchored(Last, History),
                ?WHENFAIL(
                    io:format("not conserved: ~p~n", [[F || {F, _} <- lists:sublist(Bad, 1)]]),
                    aggregate(
                        [
                            {terminal, maps:get(terminal, Last) > 0},
                            {retries, maps:get(retries, Last) > 0},
                            {rejected,
                                lists:sum([
                                    maps:get({rejected, R}, Last)
                                 || R <- [rate, noslot, full, expired]
                                ]) > 0}
                        ],
                        ?WHENFAIL(
                            io:format("anchors: ~p~n", [Anchored]),
                            Bad =:= [] andalso Anchored =:= ok
                        )
                    )
                );
            #{} ->
                %% A plan that never stepped the model: nothing to read.
                aggregate([no_step], true)
        end
    ).

figures(Stats) ->
    Samples = chryso_pool_metrics:samples(
        #{classes => [], snapshot => unreadable, fleet => unreadable, dispatch => Stats}, ?NOW
    ),
    maps:from_list([
        {name(S), chryso_metric:value(S)}
     || S <- Samples
    ]).

name(S) ->
    case chryso_metric:labels(S) of
        #{reason := R} -> {chryso_metric:metric(S), R};
        #{} -> chryso_metric:metric(S)
    end.

%% The final model's figures against its own history since the last BEAM
%% reset (the world clears both there): offers are the submits fed, and each
%% count is a count of reply effects by answer, never the core's tallies.
anchored(Fs, {Inputs, Effects}) ->
    Replies = [A || {reply, _, A} <- Effects],
    Count = fun(Pred) -> length([x || A <- Replies, Pred(A)]) end,
    Want = #{
        offered => length([x || {submit, _, _, _, _, _} <- Inputs]),
        {rejected, rate} => Count(fun(A) -> A =:= {busy, rate} end),
        {rejected, full} => Count(fun(A) -> A =:= {busy, full} end),
        {rejected, noslot} => Count(fun(A) -> A =:= {rejected, noslot} end),
        {rejected, expired} => Count(fun(A) -> A =:= {rejected, expired} end),
        terminal => Count(fun terminal_answer/1),
        retries => Count(fun(A) -> is_tuple(A) andalso element(1, A) =:= retry end)
    },
    Got = maps:with(maps:keys(Want), Fs),
    %% Requests by id: every submit is answered once, so the unanswered
    %% ones are the pending; of those, only ones a publish carried can be in
    %% flight (queued work is not).
    Submitted = [Id || {submit, Id, _, _, _, _} <- Inputs],
    Replied = [Id || {reply, Id, _} <- Effects],
    Unanswered = lists:usort(Submitted) -- lists:usort(Replied),
    Published = lists:usort([Id || {publish, _, _, #{kind := work, id := Id}} <- Effects]),
    Admitted =
        maps:get(offered, Want) -
            lists:sum([maps:get({rejected, R}, Want) || R <- [rate, noslot, full, expired]]),
    Ratio = maps:get(accepted_to_terminal, Fs),
    Checks = [
        {pending, maps:get(pending, Fs) =:= length(Unanswered)},
        {in_flight,
            maps:get(in_flight, Fs) =< length([x || Id <- Unanswered, lists:member(Id, Published)])},
        {oldest_pending, (maps:get(oldest_pending, Fs) =:= none) =:= (Unanswered =:= [])},
        {ratio,
            case Admitted of
                0 -> Ratio =:= none;
                _ -> Ratio == maps:get(terminal, Want) / Admitted
            end}
    ],
    case {Got =:= Want, [K || {K, false} <- Checks]} of
        {true, []} -> ok;
        {_, Broken} -> {Want, Got, Broken}
    end.

terminal_answer({ok, _}) -> true;
terminal_answer({failed, _, _}) -> true;
terminal_answer({retry, _}) -> true;
terminal_answer(A) -> lists:member(A, [expired, cancelled, unknown]).

conserved(#{offered := O, admitted := A, terminal := T, pending := P, in_flight := F} = Fs) ->
    Rejected = lists:sum([maps:get({rejected, R}, Fs) || R <- [rate, noslot, full, expired]]),
    Ratio = maps:get(accepted_to_terminal, Fs),
    O =:= A + Rejected andalso A =:= T + P andalso F =< P andalso
        (A > 0) =:= (Ratio =/= none).

%% --- M1 here ----------------------------------------------------------------------

%% An unreadable snapshot, fleet or dispatcher makes its samples
%% `unreadable`: none has a value.
prop_unreadable_is_never_zero() ->
    ?FORALL(
        {Pool, Lost},
        {
            ?LET(P, pool(), setelement(3, P, #{root_generation => 1, seq => 2})),
            oneof([snapshot, fence, fleet, dispatch])
        },
        begin
            %% Every input readable, then exactly one lost.
            In0 = (inputs(Pool))#{
                dispatch := #{
                    core => #{
                        offered => 0, admitted => 0, rate => 0, noslot => 0, full => 0, expired => 0
                    }
                }
            },
            In =
                case Lost of
                    fence -> In0#{snapshot := (maps:get(snapshot, In0))#{fence := none}};
                    _ -> In0#{Lost := unreadable}
                end,
            Samples = chryso_pool_metrics:samples(In, ?NOW),
            Hit = [S || S <- Samples, lost_by(Lost, S)],
            Rest = [S || S <- Samples, not lost_by(Lost, S)],
            collect(
                Lost,
                Hit =/= [] andalso
                    lists:all(
                        fun(S) ->
                            chryso_metric:reason(S) =:= unreadable andalso
                                chryso_metric:value(S) =:= none
                        end,
                        Hit
                    ) andalso
                    not lists:any(fun(S) -> chryso_metric:reason(S) =:= unreadable end, Rest)
            )
        end
    ).

%% Which samples a lost input owns: the class counts for the snapshot, its
%% fence or the fleet; the dispatcher figures for the dispatcher.
lost_by(dispatch, S) -> not maps:is_key(class, chryso_metric:labels(S));
lost_by(_, S) -> lists:member(chryso_metric:metric(S), ?COUNTS).

%% --- M7 ---------------------------------------------------------------------------

%% Every sample's labels are from the closed set and name no owner.
label_value_ok(class, C, Classes) -> lists:member(C, Classes);
label_value_ok(slot, K, Classes) -> is_integer(K) andalso K >= 0 andalso K < length(Classes);
label_value_ok(reason, R, _Classes) -> lists:member(R, [rate, noslot, full, expired]);
label_value_ok(_Key, _Value, _Classes) -> false.

prop_labels_are_bounded() ->
    ?FORALL(
        Pool,
        pool(),
        begin
            {Classes, Slots, _} = Pool,
            Owned = [setelement(2, S, (element(2, S))#{owner => make_ref()}) || S <- Slots],
            Samples = chryso_pool_metrics:samples(
                inputs({Classes, Owned, #{root_generation => 1, seq => 2}}), ?NOW
            ),
            Keys = lists:usort(lists:append([maps:keys(chryso_metric:labels(S)) || S <- Samples])),
            Values = lists:append([maps:values(chryso_metric:labels(S)) || S <- Samples]),
            %% Label values are closed too: a class from the pool's classes,
            %% a slot within the pool, a reason from the rejection set.
            BadValues = [
                {K, V}
             || S <- Samples,
                K := V <- chryso_metric:labels(S),
                not label_value_ok(K, V, Classes)
            ],
            ?WHENFAIL(
                io:format("labels out of their domain: ~p~n", [BadValues]),
                collect(
                    lists:member(slot, Keys),
                    Keys -- chryso_metric:label_keys() =:= [] andalso
                        not lists:any(fun erlang:is_reference/1, Values) andalso BadValues =:= []
                )
            )
        end
    ).

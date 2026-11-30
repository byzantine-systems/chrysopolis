-module(prop_root_command).
-moduledoc """
Laws of `chryso_root_command`. Observation: the decision (result, action,
values) and the tallies. Views are generated around one driver so the
restart path is reached often.
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_fenced_idempotence/0,
    prop_stale_has_no_effect/0,
    prop_only_accepted_commands_act/0,
    prop_tallies_add_up/0,
    prop_one_generation_one_start/0,
    prop_stop_names_the_incarnation/0,
    prop_reclaim_names_the_quarantine/0,
    prop_no_start_while_quarantined/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(PP, 11).
-define(RESTART, 2).
-define(PRESENT, 16#2f).
-define(DRIVERS, 16#0f).
-define(START, 3).
-define(STOP, 4).
-define(RECLAIM, 6).
%% Slots 6..9, present only in slot_view/0.
-define(SLOTS, 16#3c0).

%% After complete/2, the same opcode and words get already_done with the
%% stored values and no second action.
prop_fenced_idempotence() ->
    ?FORALL(
        {Child, View, Values},
        {integer(0, 3), view(live), vector(4, integer(0, 99))},
        begin
            Args = fresh_args(Child, View),
            S0 = chryso_root_command:new(bucket()),
            {D1, S1} = chryso_root_command:decide(S0, View, ?RESTART, Args, 1000, true),
            #{result := ok, action := {restart, Child}} = D1,
            S2 = chryso_root_command:complete(S1, D1#{values := Values}),
            {D2, _} = chryso_root_command:decide(S2, View, ?RESTART, Args, 1000, true),
            maps:with([result, action, values], D2) =:=
                #{result => already_done, action => none, values => Values}
        end
    ).

%% Any precondition word that differs from Root's view is stale, with no
%% action, and the reply carries Root's current words.
prop_stale_has_no_effect() ->
    ?FORALL(
        {Child, View, Word, Delta},
        {integer(0, 3), view(live), integer(1, 3), integer(1, 5)},
        begin
            Args0 = fresh_args(Child, View),
            Args =
                lists:sublist(Args0, Word) ++
                    [lists:nth(Word + 1, Args0) + Delta] ++ lists:nthtail(Word + 1, Args0),
            {D, _} = chryso_root_command:decide(
                chryso_root_command:new(bucket()), View, ?RESTART, Args, 1000, true
            ),
            #{generation := G, seq := Seq, records := Records} = View,
            #{lifetime := L} = maps:get(Child, Records),
            maps:with([result, action, values], D) =:=
                #{result => stale, action => none, values => [G, Seq, L, 0]}
        end
    ).

%% Only an accepted restart_child, start_slot or stop_child carries an
%% action, and the action matches its opcode.
prop_only_accepted_commands_act() ->
    ?FORALL(
        {View, Op, Args},
        {oneof([view(any), slot_view()]), opcode(), args()},
        begin
            {D, _} = chryso_root_command:decide(
                chryso_root_command:new(bucket()), View, Op, Args, 1000, true
            ),
            #{action := Action, result := Result} = D,
            Matches =
                case Action of
                    none -> true;
                    {restart, _} -> Op =:= ?RESTART;
                    {start_slot, _, _} -> Op =:= ?START;
                    {stop_slot, _} -> Op =:= ?STOP;
                    {reclaim_slot, _} -> Op =:= ?RECLAIM
                end,
            collect(Result, Matches andalso (Action =:= none orelse Result =:= ok))
        end
    ).

%% A start acts only on a stopped slot at a generation newer than the
%% slot's. Folding accepted starts and stops over a slot's record, the
%% generations of the accepted starts strictly increase, so none repeats.
prop_one_generation_one_start() ->
    ?FORALL(
        Calls,
        list({oneof([?START, ?STOP]), integer(6, 10), generation_menu()}),
        begin
            {_, _, Starts} = lists:foldl(fun slot_call/2, {slot_view(), 1000, []}, Calls),
            PerSlot = maps:groups_from_list(
                fun({C, _}) -> C end, fun({_, G}) -> G end, lists:reverse(Starts)
            ),
            aggregate(
                [length(Starts) > 0],
                lists:all(fun(Gens) -> increasing(Gens) end, maps:values(PerSlot))
            )
        end
    ).

%% A stop acts only on a running slot and only at its own generation.
prop_stop_names_the_incarnation() ->
    ?FORALL(
        {Slot, Started, Asked},
        {integer(6, 9), integer(1, 5), generation_menu()},
        begin
            View0 = slot_view(),
            View = put_record(View0, Slot, #{
                state => live, lifetime => 0, slot_generation => Started
            }),
            {D, _} = chryso_root_command:decide(
                chryso_root_command:new(bucket()),
                View,
                ?STOP,
                slot_args(View, Slot, Asked),
                1000,
                true
            ),
            case Asked =:= Started of
                true -> maps:get(action, D) =:= {stop_slot, Slot};
                false -> maps:with([result, action], D) =:= #{result => stale, action => none}
            end
        end
    ).

%% A reclaim acts only on a quarantined slot and only at its own generation;
%% on a slot in any other state it is refused.
prop_reclaim_names_the_quarantine() ->
    ?FORALL(
        {Slot, State, Held, Asked},
        {integer(6, 9), oneof([quarantined, stopped, live]), integer(1, 5), generation_menu()},
        begin
            View = put_record(slot_view(), Slot, #{
                state => State, lifetime => 3, slot_generation => Held
            }),
            {D, _} = chryso_root_command:decide(
                chryso_root_command:new(bucket()),
                View,
                ?RECLAIM,
                slot_args(View, Slot, Asked),
                1000,
                true
            ),
            Got = maps:with([result, action], D),
            collect(
                {State, Asked =:= Held},
                case {State, Asked =:= Held} of
                    {quarantined, true} -> Got =:= #{result => ok, action => {reclaim_slot, Slot}};
                    {quarantined, false} -> Got =:= #{result => stale, action => none};
                    _ -> Got =:= #{result => refused, action => none}
                end
            )
        end
    ).

%% Over any sequence of starts, stops and reclaims with running slots
%% quarantined at random, no start acts on a quarantined slot, and a reclaim
%% is the only way out of quarantine.
prop_no_start_while_quarantined() ->
    ?FORALL(
        Calls,
        list(
            frequency([
                {4, {oneof([?START, ?STOP, ?RECLAIM]), integer(6, 10), generation_menu()}},
                {1, {quarantine, integer(6, 9)}}
            ])
        ),
        begin
            {View, Ok} = lists:foldl(fun quarantine_call/2, {slot_view(), true}, Calls),
            Held = [C || C := #{state := quarantined} <- maps:get(records, View)],
            Reclaims = length([x || {?RECLAIM, _, _} <- Calls]),
            aggregate([{quarantined_at_end, Held =/= []}, {reclaims, min(Reclaims, 3)}], Ok)
        end
    ).

quarantine_call({quarantine, Slot}, {View, Ok}) ->
    case maps:get(Slot, maps:get(records, View)) of
        #{state := live} = R -> {put_record(View, Slot, R#{state := quarantined}), Ok};
        _ -> {View, Ok}
    end;
quarantine_call({Op, Slot, Gen}, {View, Ok}) ->
    {D, _} = chryso_root_command:decide(
        chryso_root_command:new(bucket()), View, Op, slot_args(View, Slot, Gen), 1000, true
    ),
    Records = maps:get(records, View),
    case maps:get(action, D) of
        {start_slot, C, G} ->
            #{state := Was} = R = maps:get(C, Records),
            {
                bump(put_record(View, C, R#{state := live, slot_generation => G})),
                Ok andalso Was =:= stopped
            };
        {stop_slot, C} ->
            R = maps:get(C, Records),
            {bump(put_record(View, C, R#{state := stopped})), Ok};
        {reclaim_slot, C} ->
            #{state := Was} = R = maps:get(C, Records),
            {
                bump(put_record(View, C, chryso_root_policy:reclaim(R))),
                Ok andalso Was =:= quarantined
            };
        none ->
            {View, Ok}
    end.

%% Every call adds one to exactly one tally, through frame and decide.
prop_tallies_add_up() ->
    ?FORALL(
        {View, Calls},
        {view(any), list({opcode(), oneof([3, 4, 5]), args(), integer(0, 300)})},
        begin
            {_, S} = lists:foldl(
                fun({Op, Count, Args, Dt}, {Now, St}) ->
                    Now1 = Now + Dt,
                    case chryso_root_command:frame(St, ?PP, ?PP, Op, Count) of
                        {ok, St1} ->
                            {_, St2} = chryso_root_command:decide(St1, View, Op, Args, Now1, true),
                            {Now1, St2};
                        {_, St1} ->
                            {Now1, St1}
                    end
                end,
                {1000, chryso_root_command:new(bucket())},
                Calls
            ),
            {A, L, R} = chryso_root_command:tallies(S),
            A + L + R =:= length(Calls)
        end
    ).

%% --- slot helpers -----------------------------------------------------------------

slot_call({Op, Slot, Gen}, {View, Now, Starts}) ->
    {D, _} = chryso_root_command:decide(
        chryso_root_command:new(bucket()), View, Op, slot_args(View, Slot, Gen), Now, true
    ),
    case maps:get(action, D) of
        {start_slot, C, G} ->
            #{lifetime := L} = maps:get(C, maps:get(records, View)),
            View1 = put_record(View, C, #{state => live, lifetime => L, slot_generation => G}),
            {bump(View1), Now + 1, [{C, G} | Starts]};
        {stop_slot, C} ->
            Record = maps:get(C, maps:get(records, View)),
            {bump(put_record(View, C, Record#{state := stopped})), Now + 1, Starts};
        none ->
            {View, Now + 1, Starts}
    end.

slot_args(#{generation := G, seq := Seq}, Slot, Gen) ->
    [Slot, G, Seq, Gen].

put_record(#{records := Records} = View, Slot, Record) ->
    View#{records := Records#{Slot => Record}}.

%% Every completed command publishes, so the next observation is newer.
bump(#{seq := Seq} = View) ->
    View#{seq := Seq + 2}.

increasing([A, B | Rest]) -> A < B andalso increasing([B | Rest]);
increasing(_) -> true.

%% --- generators -----------------------------------------------------------------

bucket() ->
    chryso_root_bucket:new(4, 400, 1000, true).

fresh_args(Child, #{generation := G, seq := Seq, records := Records}) ->
    #{lifetime := L} = maps:get(Child, Records),
    [Child, G, Seq, L].

view(Liveness) ->
    ?LET(
        {Seq, Lifetimes, States},
        {integer(2, 40), vector(6, integer(0, 5)), vector(6, state(Liveness))},
        #{
            abi => 1,
            generation => 1,
            incarnation => 1,
            cntfrq => 62500000,
            seq => Seq,
            publishing => true,
            present => ?PRESENT,
            drivers => ?DRIVERS,
            records => maps:from_list([
                {C, #{state => S, lifetime => L}}
             || {C, S, L} <- lists:zip3(lists:seq(0, 5), States, Lifetimes)
            ])
        }
    ).

%% Boundary values around the generations a slot reaches here.
generation_menu() ->
    frequency([{3, integer(0, 6)}, {1, 16#FFFFFFFFFFFFFFFF}]).

%% The base view plus slots 6..9, all stopped at generation 0.
slot_view() ->
    #{records := Records} = View = base_view(),
    Slots = maps:from_list([
        {C, #{state => stopped, lifetime => 0, slot_generation => 0}}
     || C <- lists:seq(6, 9)
    ]),
    View#{
        present := ?PRESENT bor ?SLOTS,
        records := maps:merge(Records, Slots),
        slots => ?SLOTS,
        slot_entry => 16#200000
    }.

base_view() ->
    #{
        abi => 1,
        generation => 1,
        incarnation => 1,
        cntfrq => 62500000,
        seq => 2,
        publishing => true,
        present => ?PRESENT,
        drivers => ?DRIVERS,
        records => maps:from_list([{C, #{state => live, lifetime => 0}} || C <- lists:seq(0, 5)])
    }.

state(live) -> live;
state(any) -> frequency([{4, live}, {1, gone}]).

opcode() ->
    frequency([{4, ?RESTART}, {2, 1}, {2, 7}, {1, integer(3, 6)}, {1, integer(8, 40)}]).

args() ->
    ?LET(
        {C, G, S, L},
        {integer(0, 7), integer(0, 2), integer(0, 40), integer(0, 5)},
        frequency([{3, [C, G, S, L]}, {1, [1, 0, 0, 0]}, {1, [0, 0, 0, 0]}])
    ).

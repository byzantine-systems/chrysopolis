-module(prop_journal).
-moduledoc """
Laws of `chryso_journal`, against a plain list of what was published.
Generations, acks and fill levels come from menus around their bounds.

| Planted defect | Caught by |
|---|---|
| take of the entry after the one asked for | prop_taken_is_published |
| credit counted from the head | prop_any_split_is_the_whole |
| the capacity bound dropped | prop_bad_acks_are_corrupt |
| the head allowed past 2^64 - 1 | prop_exhausted_for_good |
| the reserve dropped | prop_work_keeps_the_reserve |
| the generation check skipped | prop_other_generation_is_stale |
| the lookup made partial (a crash, not lost) | prop_unheld_entries_are_lost |
| the payload length check dropped | prop_oversized_payload_is_invalid |
| publish answering ok without moving the head | prop_conservation_across_restarts |
| the generation check skipped | prop_restart_is_stale_identity |
| the ack bound dropped on publish | prop_restart_is_stale_identity |
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    prop_taken_is_published/0,
    prop_any_split_is_the_whole/0,
    prop_bad_acks_are_corrupt/0,
    prop_exhausted_for_good/0,
    prop_work_keeps_the_reserve/0,
    prop_other_generation_is_stale/0,
    prop_unheld_entries_are_lost/0,
    prop_oversized_payload_is_invalid/0,
    prop_conservation_across_restarts/0,
    prop_restart_is_stale_identity/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(U64, 16#FFFFFFFFFFFFFFFF).
-define(CAP, 15).
-define(RESERVE, 2).

%% A run of publishes and takes delivers exactly the published items, in
%% order, each once.
prop_taken_is_published() ->
    ?FORALL(
        {G, Ops},
        {generation(), list(op())},
        begin
            {Published, Taken} = run(G, Ops),
            aggregate(
                [length(Taken) div 5],
                equal(lists:sublist(Published, length(Taken)), Taken)
            )
        end
    ).

%% Publishing A, draining it, then publishing B and draining it takes
%% the same entries as publishing and taking A ++ B one at a time. Together
%% they pass capacity while each half fits, so credit must follow the ack:
%% counted from the head, B would not fit.
prop_any_split_is_the_whole() ->
    ?FORALL(
        {G, Items, Cut},
        ?LET(
            Is,
            ?LET(N, integer(0, 2 * ?CAP), [item(I) || I <- lists:seq(1, N)]),
            {generation(), Is, integer(max(0, length(Is) - ?CAP), min(?CAP, length(Is)))}
        ),
        begin
            {A, B} = lists:split(Cut, Items),
            Whole = one_at_a_time(G, Items),
            J1 = publish_all(A, 0, chryso_journal:new(G, ?CAP, ?RESERVE)),
            First = drain(G, J1, 0),
            Second = drain(G, publish_all(B, length(First), J1), length(First)),
            aggregate([length(Items) > ?CAP], equal(Whole, First ++ Second))
        end
    ).

%% Publishes each item and takes it at once: never short of credit.
one_at_a_time(G, Items) ->
    {Taken, _, _} = lists:foldl(
        fun(Item, {Acc, Acked, J}) ->
            {ok, J1} = chryso_journal:publish(Item, Acked, true, J),
            {ok, _Seq, Got} = chryso_journal:take(G, Acked, J1),
            {[Got | Acc], Acked + 1, J1}
        end,
        {[], 0, chryso_journal:new(G, ?CAP, ?RESERVE)},
        Items
    ),
    lists:reverse(Taken).

%% An ack ahead of the head, or more than capacity behind it, is
%% corrupt on both sides and changes nothing.
prop_bad_acks_are_corrupt() ->
    ?FORALL(
        {G, Fill, Off},
        {generation(), integer(0, 40), oneof([ahead, behind])},
        begin
            J = advance(G, Fill),
            Head = chryso_journal:head(J),
            Bad =
                case Off of
                    ahead -> Head + 1;
                    behind when Head > ?CAP -> Head - ?CAP - 1;
                    behind -> Head + 2
                end,
            {Put, After} = chryso_journal:publish(item(1), Bad, true, J),
            aggregate(
                [Off], equal({corrupt, corrupt, J}, {chryso_journal:take(G, Bad, J), Put, After})
            )
        end
    ).

%% At 2^64 - 1 the journal publishes no more, whatever the credit.
prop_exhausted_for_good() ->
    ?FORALL(
        {G, Tries},
        {generation(), integer(1, 5)},
        begin
            J0 = chryso_journal:resume(G, ?CAP, ?RESERVE, ?U64 - 1),
            {Last, J1} = chryso_journal:publish(item(1), ?U64 - 1, true, J0),
            Results = [
                element(1, chryso_journal:publish(item(N), ?U64, true, J1))
             || N <- lists:seq(1, Tries)
            ],
            equal({ok, lists:duplicate(Tries, exhausted)}, {Last, Results})
        end
    ).

%% With nothing taken, work fills to capacity - reserve, control to
%% capacity.
prop_work_keeps_the_reserve() ->
    ?FORALL(
        {G, Control},
        {generation(), boolean()},
        begin
            {Accepted, _} = fill(G, Control),
            Want =
                case Control of
                    true -> ?CAP;
                    false -> ?CAP - ?RESERVE
                end,
            aggregate([Control], equal(Want, Accepted))
        end
    ).

%% A consumer of another generation reads stale when anything is
%% pending, empty otherwise.
prop_other_generation_is_stale() ->
    ?FORALL(
        {G, Fill},
        {generation(), integer(0, 10)},
        begin
            J = advance(G, Fill),
            Other = (G rem ?U64) + 1,
            Want =
                case Fill of
                    0 -> empty;
                    _ -> stale
                end,
            equal(Want, chryso_journal:take(Other, 0, J))
        end
    ).

%% A journal resumed at a head holds none of the entries behind it, and
%% a consumer still owed them reads lost, never a crash.
prop_unheld_entries_are_lost() ->
    ?FORALL(
        {G, Head, Behind},
        {generation(), integer(1, 1000), integer(1, ?CAP)},
        begin
            J = chryso_journal:resume(G, ?CAP, ?RESERVE, Head),
            Acked = max(0, Head - Behind),
            equal(lost, chryso_journal:take(G, Acked, J))
        end
    ).

%% A payload past the entry's size is refused and changes nothing; one
%% that fits is published.
prop_oversized_payload_is_invalid() ->
    ?FORALL(
        {G, Size},
        {generation(), oneof([0, 1, 191, 192, 193, 194, 4096])},
        begin
            J = chryso_journal:new(G, ?CAP, ?RESERVE),
            Item = #{id => 1, control => true, payload => binary:copy(<<7>>, Size)},
            {Got, After} = chryso_journal:publish(Item, 0, true, J),
            Fits = Size =< chryso_journal:payload_size(),
            Want =
                case Fits of
                    true -> {ok, 1};
                    false -> {invalid, 0}
                end,
            aggregate([Fits], equal(Want, {Got, chryso_journal:head(After)}))
        end
    ).

%% Over any schedule of publishes, takes and restarts, after every step
%% published = taken + in_flight + dropped, where a restart drops what the
%% consumer had not taken, and nothing published before a restart is taken
%% after it.
prop_conservation_across_restarts() ->
    ?FORALL(
        {G, Ops},
        {generation(), list(restart_op())},
        begin
            {Ok, Restarts, Dropped} = conserve(G, Ops),
            aggregate([{restarts, min(Restarts, 3)}, {dropped, Dropped > 0}], Ok)
        end
    ).

%% After a restart to G2, a consumer still on G with its old ack never
%% takes an entry: corrupt when its ack is past the new head or too far
%% behind it, else empty or stale. A producer publishing against an ack
%% past the new head reads corrupt and leaves the journal as it was.
prop_restart_is_stale_identity() ->
    ?FORALL(
        {G, Before, G2, After},
        ?LET(
            G0,
            generation(),
            {G0, integer(0, 2 * ?CAP), ?SUCHTHAT(X, generation(), X =/= G0), integer(0, 2 * ?CAP)}
        ),
        begin
            OldAcked = Before,
            J = advance(G2, After),
            Head = chryso_journal:head(J),
            Want =
                if
                    OldAcked > Head; Head - OldAcked > ?CAP -> corrupt;
                    Head =:= OldAcked -> empty;
                    true -> stale
                end,
            Took = chryso_journal:take(G, OldAcked, J),
            Put =
                case OldAcked > Head of
                    true -> chryso_journal:publish(item(1), OldAcked, true, J);
                    false -> {corrupt, J}
                end,
            aggregate([Want], equal({Want, {corrupt, J}}, {Took, Put}))
        end
    ).

conserve(G, Ops) ->
    conserve(Ops, chryso_journal:new(G, ?CAP, ?RESERVE), 0, 1, 0, #{p => 0, t => 0, d => 0, r => 0}).

conserve([], _J, _Acked, _Next, _OldMax, #{r := R, d := D}) ->
    {true, R, D};
conserve([Op | Ops], J, Acked, Next, OldMax, C) ->
    {J1, Acked1, Next1, OldMax1, C1, Fine} = conserve_step(Op, J, Acked, Next, OldMax, C),
    InFlight = chryso_journal:head(J1) - Acked1,
    case Fine andalso balanced(C1, InFlight) of
        true -> conserve(Ops, J1, Acked1, Next1, OldMax1, C1);
        false -> {false, maps:get(r, C1), maps:get(d, C1)}
    end.

conserve_step({publish, Control}, J, Acked, Next, OldMax, #{p := P} = C) ->
    Item = (item(Next))#{control := Control},
    case chryso_journal:publish(Item, Acked, Control, J) of
        {ok, J1} -> {J1, Acked, Next + 1, OldMax, C#{p := P + 1}, true};
        {_, J1} -> {J1, Acked, Next, OldMax, C, true}
    end;
conserve_step(take, J, Acked, Next, OldMax, #{t := T} = C) ->
    case chryso_journal:take(chryso_journal:generation(J), Acked, J) of
        {ok, _Seq, #{id := Id}} -> {J, Acked + 1, Next, OldMax, C#{t := T + 1}, Id > OldMax};
        _ -> {J, Acked, Next, OldMax, C, true}
    end;
conserve_step({restart, G2}, J, Acked, Next, _OldMax, #{d := D, r := R} = C) ->
    G = chryso_journal:generation(J),
    New =
        case G2 of
            G -> (G rem ?U64) + 1;
            _ -> G2
        end,
    Lost = chryso_journal:head(J) - Acked,
    {
        chryso_journal:new(New, ?CAP, ?RESERVE),
        0,
        Next,
        Next - 1,
        C#{d := D + Lost, r := R + 1},
        true
    }.

balanced(#{p := P, t := T, d := D}, InFlight) -> P =:= T + InFlight + D.

%% --- helpers --------------------------------------------------------------

equal(Want, Got) ->
    ?WHENFAIL(?LOG_ERROR("want ~p~ngot  ~p", [Want, Got]), Want =:= Got).

item(N) -> #{id => N, control => false, payload => <<N:8>>}.

%% Runs ops with the consumer acking as it takes: the published list and
%% the taken list.
run(G, Ops) ->
    run(Ops, chryso_journal:new(G, ?CAP, ?RESERVE), 0, 1, [], [], G).

run([], _J, _Acked, _Next, Published, Taken, _G) ->
    {lists:reverse(Published), lists:reverse(Taken)};
run([{publish, Control} | Ops], J, Acked, Next, Published, Taken, G) ->
    Item = (item(Next))#{control := Control},
    case chryso_journal:publish(Item, Acked, Control, J) of
        {ok, J1} -> run(Ops, J1, Acked, Next + 1, [Item | Published], Taken, G);
        {_, J1} -> run(Ops, J1, Acked, Next, Published, Taken, G)
    end;
run([take | Ops], J, Acked, Next, Published, Taken, G) ->
    case chryso_journal:take(G, Acked, J) of
        {ok, _Seq, Item} -> run(Ops, J, Acked + 1, Next, Published, [Item | Taken], G);
        _ -> run(Ops, J, Acked, Next, Published, Taken, G)
    end.

%% Publishes every item as control with the consumer at Acked.
publish_all(Items, Acked, J) ->
    lists:foldl(
        fun(Item, Acc) ->
            {ok, Acc1} = chryso_journal:publish(Item, Acked, true, Acc),
            Acc1
        end,
        J,
        Items
    ).

%% Takes everything past Acked, acking as it goes.
drain(G, J, Acked) -> drain(G, J, Acked, []).
drain(G, J, Acked, Acc) ->
    case chryso_journal:take(G, Acked, J) of
        {ok, _Seq, Item} -> drain(G, J, Acked + 1, [Item | Acc]);
        _ -> lists:reverse(Acc)
    end.

%% Publishes Fill items, acking every one, so the head is Fill.
advance(G, Fill) ->
    lists:foldl(
        fun(N, J) ->
            {ok, J1} = chryso_journal:publish(item(N), N - 1, false, J),
            J1
        end,
        chryso_journal:new(G, ?CAP, ?RESERVE),
        lists:seq(1, Fill)
    ).

fill(G, Control) ->
    J0 = chryso_journal:new(G, ?CAP, ?RESERVE),
    lists:foldl(
        fun(N, {Count, J}) ->
            case chryso_journal:publish(item(N), 0, Control, J) of
                {ok, J1} -> {Count + 1, J1};
                {full, J1} -> {Count, J1}
            end
        end,
        {0, J0},
        lists:seq(1, 2 * ?CAP)
    ).

%% --- generators -----------------------------------------------------------

generation() -> oneof([1, 2, ?U64 - 1, ?U64, integer(1, ?U64)]).

op() -> frequency([{5, {publish, boolean()}}, {4, take}]).

restart_op() -> frequency([{5, {publish, boolean()}}, {4, take}, {1, {restart, generation()}}]).

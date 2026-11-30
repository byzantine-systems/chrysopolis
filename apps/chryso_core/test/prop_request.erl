-module(prop_request).
-moduledoc """
Laws of `chryso_request`, over histories generated as plans and resolved
against the ledger as they run (pick the n-th held, queued or in-flight id,
the current, previous or next generation, the next sequence or a repeated
one), so every event can matter in any state. The bounds come from menus:
`max_pending` 1, 2, 3 and 15, `keep` 0, 1, 4 and 64, generations 1, 2 and
near 2^64.

| Planted defect | Caught by |
|---|---|
| a second completion overwrites the first | prop_terminal_absorbs |
| the CANCEL asked for again | prop_cancel_is_idempotent |
| any answer after a cancel read as cancelled | prop_completion_beats_cancel |
| the generation check skipped | prop_stray_completions_change_nothing |
| a published request not yet acked left in flight | prop_loss_settles_in_flight |
| a forgotten id taken as fresh | prop_an_id_names_one_request |
| a retry counted as a second submission | prop_identical_retry_answers_state |
| a loss not counted | prop_tallies_add_up |
| settled requests never forgotten | prop_tallies_add_up |
| `busy` one past `max_pending` | prop_busy_only_when_full |
| a worker's unasked `cancelled` accepted | prop_completion_beats_cancel |
| an ack that moves back stored | prop_active_follows_the_ack |
| a request published under the ack left published | prop_active_follows_the_ack |
| one too many settled requests forgotten | prop_keeps_the_newest_settled |
| the oldest kept instead of the newest | prop_keeps_the_newest_settled |
| the status check dropped | prop_untrusted_completion_is_invalid |
| the result length check dropped | prop_untrusted_completion_is_invalid |
| an expiry not counted | prop_tallies_add_up |
| a late completion counted as completed in `buckets/1` | prop_buckets_are_a_homomorphism |
| an expiry of an in-flight request settled as expired | prop_moves_follow_the_table |
| a cancel of an in-flight request settled at once | prop_moves_follow_the_table |
| an active request withdrawn | prop_withdraw_settles_past_the_ack |
| a withdrawal that skips the ack | prop_withdraw_settles_past_the_ack |

`prop_every_state_and_reply_is_reached` is the reachability claim behind
the safety laws: each state, reply and table row occurs in the generated
histories.

An undeclared status reaches the ledger as its wire integer, so replacing
the status check with `not is_atom(Status)` is an equivalent mutant over
the declared domain and is not in the table.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    prop_terminal_absorbs/0,
    prop_cancel_is_idempotent/0,
    prop_completion_beats_cancel/0,
    prop_stray_completions_change_nothing/0,
    prop_loss_settles_in_flight/0,
    prop_an_id_names_one_request/0,
    prop_identical_retry_answers_state/0,
    prop_tallies_add_up/0,
    prop_busy_only_when_full/0,
    prop_active_follows_the_ack/0,
    prop_keeps_the_newest_settled/0,
    prop_untrusted_completion_is_invalid/0,
    prop_buckets_are_a_homomorphism/0,
    prop_moves_follow_the_table/0,
    prop_withdraw_settles_past_the_ack/0,
    prop_every_state_and_reply_is_reached/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(U64, 16#FFFFFFFFFFFFFFFF).
-define(STATUSES, [
    ok,
    bad_request,
    stale_generation,
    unsupported,
    deadline_expired,
    draining,
    internal_error,
    cancelled
]).

%% A terminal request keeps its state through every later event, or is
%% forgotten past `keep`.
prop_terminal_absorbs() ->
    ?FORALL(
        Case,
        history(),
        begin
            Trace = run(Case),
            Moved = [
                {E, Id, S, maps:get(Id, After, forgotten)}
             || #{event := E, before := #{requests := Before}, 'after' := #{requests := After}} <-
                    Trace,
                Id := S <- Before,
                terminal(S),
                maps:get(Id, After, S) =/= S
            ],
            verdict(Moved, Trace)
        end
    ).

%% Cancelling twice is cancelling once, and the second never asks for
%% a CANCEL entry or settles anything.
prop_cancel_is_idempotent() ->
    ?FORALL(
        {Case, Pick},
        {history(), non_neg_integer()},
        begin
            {L, _} = final(Case),
            %% A held id when there is one, so the absent case stays rare.
            Id =
                case held(L) of
                    [] -> fresh_id(L);
                    Held -> pick(Held, Pick)
                end,
            {First, L1} = chryso_request:cancel(Id, L),
            {Second, L2} = chryso_request:cancel(Id, L1),
            aggregate(
                [kind(First)],
                equal(
                    {chryso_request:view(L1), true},
                    {chryso_request:view(L2), not lists:member(Second, [cancelled, publish_cancel])}
                )
            )
        end
    ).

%% An accepted completion other than `cancelled` settles the request as
%% that completion, cancel or not, and a request reads `cancelled` only
%% after a cancel of it was issued.
prop_completion_beats_cancel() ->
    ?FORALL(
        Case,
        history(),
        begin
            Trace = run(Case),
            Issued = issued_cancels(Trace),
            Wrong =
                [
                    {settled_as, E, maps:get(Id, After, forgotten)}
                 || #{
                        event := {complete, _, Id, St, R} = E,
                        reply := ok,
                        'after' := #{requests := After}
                    } <-
                        Trace,
                    St =/= cancelled,
                    maps:get(Id, After, {completed, St, R}) =/= {completed, St, R}
                ] ++
                    [
                        {unasked, Id}
                     || #{
                            n := N,
                            event := E,
                            'after' := #{requests := After},
                            before := #{requests := Before}
                        } <-
                            Trace,
                        Id := cancelled <- After,
                        maps:get(Id, Before, none) =/= cancelled,
                        not lists:member({Id, true}, [{I, M =< N} || {I, M} <- Issued]),
                        %% A withdrawal settles a published request it never ran.
                        not withdrawn(E, maps:get(Id, Before, none))
                    ],
            verdict(Wrong, Trace)
        end
    ).

%% A completion from another generation, or for a request that is not
%% in flight, changes no request and adds one to `stale` or `spurious`.
prop_stray_completions_change_nothing() ->
    ?FORALL(
        Case,
        history(),
        begin
            Trace = run(Case),
            Stray = [
                S
             || #{event := {complete, G, Id, _, _}} = S <- Trace,
                stray(G, Id, maps:get(before, S))
            ],
            Wrong = [
                maps:get(event, S)
             || #{before := B, 'after' := A} = S <- Stray,
                maps:get(requests, B) =/= maps:get(requests, A) orelse
                    noise(A) =/= noise(B) + 1
            ],
            aggregate([length(Stray) > 0], verdict(Wrong, Trace))
        end
    ).

%% Losing the slot turns every in-flight request unknown (or forgotten
%% past `keep`), leaves queued ones queued and settled ones as they were. A
%% loss to an older generation changes nothing.
prop_loss_settles_in_flight() ->
    ?FORALL(
        Case,
        history(),
        begin
            Trace = run(Case),
            Wrong = [
                {E, Id, S, maps:get(Id, After, forgotten)}
             || #{
                    event := {lose, _} = E,
                    reply := ok,
                    before := #{requests := Before},
                    'after' := #{
                        requests := After
                    }
                } <- Trace,
                Id := S <- Before,
                not lists:member(maps:get(Id, After, forgotten), lost_as(S))
            ],
            Stale = [
                E
             || #{event := {lose, _} = E, reply := stale, before := B, 'after' := A} <- Trace,
                A =/= B
            ],
            aggregate(
                [L || #{event := {lose, _}, reply := L} <- Trace], verdict(Wrong ++ Stale, Trace)
            )
        end
    ).

%% Once an id is queued it names that request for good: a fresh id is
%% above every id seen, and a different request under a used id is
%% `conflict` or `stale`, whatever was forgotten in between.
prop_an_id_names_one_request() ->
    ?FORALL(
        Case,
        history(),
        begin
            Trace = run(Case),
            {Wrong, _} = lists:foldl(
                fun
                    (#{event := {submit, Id, R}, reply := Reply}, {Bad, Named}) ->
                        High = lists:max([0 | maps:keys(Named)]),
                        case {Reply, Named} of
                            {queued, #{Id := _}} ->
                                {[{reused, Id} | Bad], Named};
                            {queued, _} when Id =< High -> {[{below, Id, High} | Bad], Named};
                            {queued, _} ->
                                {Bad, Named#{Id => R}};
                            {_, #{Id := Other}} when
                                Other =/= R, Reply =/= conflict, Reply =/= stale
                            ->
                                {[{renamed, Id, Reply} | Bad], Named};
                            _ ->
                                {Bad, Named}
                        end;
                    (_, Acc) ->
                        Acc
                end,
                {[], #{}},
                Trace
            ),
            verdict(Wrong, Trace)
        end
    ).

%% Submitting a held id's own request again answers its state and
%% changes nothing. A forgotten id answers `stale`.
prop_identical_retry_answers_state() ->
    ?FORALL(
        {Case, Pick},
        {history(), non_neg_integer()},
        begin
            {L, Requests} = final(Case),
            case maps:keys(Requests) of
                [] ->
                    aggregate([none], true);
                Ids ->
                    Id = pick(lists:sort(Ids), Pick),
                    {Reply, L1} = chryso_request:submit(Id, maps:get(Id, Requests), L),
                    Want =
                        case chryso_request:state(Id, L) of
                            forgotten -> stale;
                            S -> {already_done, S}
                        end,
                    aggregate(
                        [kind(Reply)],
                        equal({Want, chryso_request:view(L)}, {Reply, chryso_request:view(L1)})
                    )
            end
        end
    ).

%% After every event, submitted = completed + cancelled + expired +
%% unknown + pending, pending counts the requests not settled and stays within
%% `max_pending`, and the ledger holds at most `max_pending + keep`.
prop_tallies_add_up() ->
    ?FORALL(
        Case,
        history(),
        begin
            #{config := #{max_pending := Max, keep := Keep}} = Case,
            Trace = run(Case),
            Wrong = [
                {E, C, map_size(Rs)}
             || #{event := E, 'after' := #{requests := Rs, counts := C}} <- Trace,
                not balanced(C, Rs, Max, Keep)
            ],
            verdict(Wrong, Trace)
        end
    ).

%% `busy` changes nothing and comes only with `max_pending` outstanding,
%% so a fresh id below that bound is always queued.
prop_busy_only_when_full() ->
    ?FORALL(
        Case,
        history(),
        begin
            #{config := #{max_pending := Max}} = Case,
            Trace = run(Case),
            Wrong = [
                E
             || #{event := {submit, _, _} = E, reply := busy, before := B, 'after' := A} <- Trace,
                A =/= B orelse pending(B) =/= Max
            ],
            aggregate(
                [lists:member(busy, [R || #{reply := R} <- Trace])], verdict(Wrong, Trace)
            )
        end
    ).

%% A request in flight is active exactly when its sequence is at or below
%% the highest ack seen since its generation began. The sequences and acks
%% come from the events, not from the ledger. Acks run ahead of the last
%% sequence and fall back, so a request published under the ack and an
%% ack that moves back both occur.
prop_active_follows_the_ack() ->
    ?FORALL(
        Case,
        history(),
        begin
            Trace = run(Case),
            {Wrong, _} = lists:foldl(
                fun(#{event := E, reply := R, 'after' := #{requests := After}}, {Bad, Seen}) ->
                    #{seqs := Seqs, ack := Ack} = Seen1 = observe_seq(E, R, Seen),
                    Off = [
                        {E, Id, S, maps:get(Id, Seqs), Ack}
                     || Id := S <- After,
                        S =:= published orelse S =:= active,
                        (S =:= active) =/= (maps:get(Id, Seqs) =< Ack)
                    ],
                    {Off ++ Bad, Seen1}
                end,
                {[], #{seqs => #{}, ack => 0}},
                Trace
            ),
            aggregate(
                [lists:member(active, [S || #{'after' := #{requests := A}} <- Trace, _ := S <- A])],
                verdict(Wrong, Trace)
            )
        end
    ).

observe_seq({published, Id, Seq}, ok, #{seqs := Seqs} = Seen) -> Seen#{seqs := Seqs#{Id => Seq}};
observe_seq({acked, A}, _, #{ack := Ack} = Seen) -> Seen#{ack := max(A, Ack)};
observe_seq({lose, _}, ok, Seen) -> Seen#{ack := 0};
observe_seq({withdraw, A}, _, #{ack := Ack} = Seen) -> Seen#{ack := max(A, Ack)};
observe_seq(_, _, Seen) -> Seen.

%% After every event the ledger holds the newest `min(keep, settled)`
%% settled requests by id, where settled counts every request that ever
%% reached a terminal state, read from the transitions.
prop_keeps_the_newest_settled() ->
    ?FORALL(
        Case,
        history(),
        begin
            #{config := #{keep := Keep}} = Case,
            Trace = run(Case),
            {Wrong, _} = lists:foldl(
                fun(
                    #{event := E, before := #{requests := Before}, 'after' := #{requests := After}},
                    {Bad, Ever}
                ) ->
                    %% Settled in this step: open before, then terminal or
                    %% already forgotten (only settled requests are), so one
                    %% forgotten in the step it settled still counts.
                    Now = [
                        Id
                     || Id := S <- Before,
                        not terminal(S),
                        terminal(maps:get(Id, After, forgotten)) orelse not is_map_key(Id, After)
                    ],
                    Ever1 = lists:usort(Ever ++ Now),
                    Held = lists:sort([Id || Id := S <- After, terminal(S)]),
                    Want = lists:nthtail(max(0, length(Ever1) - Keep), Ever1),
                    case Held =:= Want of
                        true -> {Bad, Ever1};
                        false -> {[{E, Held, Want} | Bad], Ever1}
                    end
                end,
                {[], []},
                Trace
            ),
            aggregate([Keep], verdict(Wrong, Trace))
        end
    ).

%% A completion naming a status outside the set (the integer of an
%% undeclared wire value), or carrying a result longer than an entry's
%% payload, is `invalid` in every state, adds one to `invalid` and changes
%% no request.
prop_untrusted_completion_is_invalid() ->
    ?FORALL(
        {Case, Pick, Gen, {Status, Result}},
        {history(), non_neg_integer(), oneof([current, previous, next]), untrusted_completion()},
        begin
            {L, _} = final(Case),
            Id =
                case held(L) of
                    [] -> fresh_id(L);
                    Held -> pick(Held, Pick)
                end,
            {Reply, L1} = chryso_request:complete(gen(Gen, L), Id, Status, Result, L),
            #{requests := Before, counts := C0} = chryso_request:view(L),
            #{requests := After, counts := C1} = chryso_request:view(L1),
            aggregate(
                [kind(chryso_request:state(Id, L))],
                equal(
                    {invalid, Before, C0#{invalid := maps:get(invalid, C0) + 1}},
                    {Reply, After, C1}
                )
            )
        end
    ).

%% An undeclared status with any result, or a declared one with a result one
%% byte or more past the payload.
untrusted_completion() ->
    oneof([
        {oneof([8, 9, 255, 16#FFFFFFFF]), result()},
        {status(), ?LET(N, oneof([193, 194, 4096]), binary:copy(<<1>>, N))}
    ]).

%% Every state and every reply kind occurs across the histories.
prop_every_state_and_reply_is_reached() ->
    Want =
        [
            {state, S}
         || S <- [queued, published, active, completed, cancelled, expired, unknown]
        ] ++
            [{submit, R} || R <- [queued, busy, stale, conflict, already_done]] ++
            [{cancel, R} || R <- [cancelled, publish_cancel, requested, final, absent]] ++
            [{expire, R} || R <- [expired, publish_cancel, requested, final, absent]] ++
            [{row, Row} || Row <- chryso_request:transitions()] ++
            [{complete, R} || R <- [ok, stale, spurious]] ++
            [{published, R} || R <- [ok, not_next, out_of_order]] ++
            [{lose, R} || R <- [ok, stale]] ++
            [worker_cancelled],
    %% A claim about the generator, not each batch: one run over a large
    %% batch, which a numtests option cannot multiply.
    proper:numtests(
        1,
        ?FORALL(
            Cases,
            vector(300, long_history()),
            begin
                Seen = lists:usort(lists:flatmap(fun(C) -> reached(run(C)) end, Cases)),
                Missing = Want -- Seen,
                ?WHENFAIL(?LOG_ERROR("never reached: ~p", [Missing]), Missing =:= [])
            end
        )
    ).

reached(Trace) ->
    lists:flatmap(
        fun(#{event := E, reply := R, before := #{requests := B}, 'after' := #{requests := A}}) ->
            [{state, kind(S)} || _ := S <- A] ++
                [{element(1, E), kind(R)} || element(1, E) =/= acked] ++
                [{row, Row} || Row <- moves(E, B, A)] ++
                [
                    worker_cancelled
                 || {complete, _, Id, cancelled, _} <- [E],
                    R =:= ok,
                    maps:get(Id, B, none) =/= cancelled
                ] ++
                [
                    {state, kind(S)}
                 || _ := S <- B
                ]
        end,
        Trace
    ).

%% The buckets are a function of the tallies alone, and after every event
%% admitted = completed + failed + expired + in_flight. A completion counts
%% in `completed` only with status `ok`, in `expired` with
%% `deadline_expired`, and in `failed` otherwise.
prop_buckets_are_a_homomorphism() ->
    ?FORALL(
        Case,
        history(),
        begin
            Trace = run(Case),
            Wrong =
                [
                    {E, B}
                 || #{event := E, 'after' := #{counts := C}} <- Trace,
                    B <- [chryso_request:buckets(C)],
                    not bucketed(B, C)
                ] ++
                    [
                        {E, R}
                     || #{event := E, reply := ok, before := V0, 'after' := V1} <- Trace,
                        R <- [moved_bucket(E, V0, V1)],
                        R =/= fine
                    ],
            verdict(Wrong, Trace)
        end
    ).

bucketed(#{admitted := A, completed := Ok, failed := F, expired := X, in_flight := P}, C) ->
    A =:= Ok + F + X + P andalso A =:= maps:get(submitted, C) andalso Ok >= 0 andalso
        P =:= maps:get(pending, C).

%% An accepted completion moves exactly the bucket its status names.
moved_bucket({complete, _, _, Status, _}, #{counts := C0}, #{counts := C1}) ->
    B0 = chryso_request:buckets(C0),
    B1 = chryso_request:buckets(C1),
    Grew = [K || K <- [completed, failed, expired], maps:get(K, B1) =:= maps:get(K, B0) + 1],
    Want =
        case Status of
            ok -> [completed];
            deadline_expired -> [expired];
            _ -> [failed]
        end,
    case Grew of
        Want -> fine;
        _ -> {status, Status, grew, Grew}
    end;
moved_bucket(_, _, _) ->
    fine.

%% Every change of a held request's state is a row of `transitions/0`
%% under the event that caused it, and a request appears only as queued.
prop_moves_follow_the_table() ->
    ?FORALL(
        Case,
        history(),
        begin
            Trace = run(Case),
            Rows = chryso_request:transitions(),
            Wrong = [
                {E, Move}
             || #{event := E, before := #{requests := B}, 'after' := #{requests := A}} <- Trace,
                Move <- moves(E, B, A) ++ appeared(B, A),
                not lists:member(Move, Rows)
            ],
            verdict(Wrong, Trace)
        end
    ).

%% A withdrawal at the final ack settles exactly the requests the ack leaves
%% published, as `cancelled`, and leaves every other request as `acked/2`
%% alone would (or forgotten past `keep`, if settled); its answer lists the
%% withdrawn ids.
prop_withdraw_settles_past_the_ack() ->
    ?FORALL(
        {Case, Back},
        {history(), oneof([0, 0, 1, 2, 5])},
        begin
            {L, _} = final(Case),
            Ack = max(0, last_seq(L) - Back),
            {Ids, LW} = chryso_request:withdraw(Ack, L),
            Acked = maps:get(requests, chryso_request:view(chryso_request:acked(Ack, L))),
            After = maps:get(requests, chryso_request:view(LW)),
            Published = lists:sort([Id || Id := published <- Acked]),
            Wrong =
                [{answer, Ids, Published} || Ids =/= Published] ++
                    [{new, Id} || Id := _ <- After, not is_map_key(Id, Acked)] ++
                    [
                        {Id, S, maps:get(Id, After, forgotten)}
                     || Id := S <- Acked,
                        not withdrawn_ok(S, maps:get(Id, After, forgotten))
                    ],
            aggregate([length(Published) > 0], verdict(Wrong, [Case]))
        end
    ).

withdrawn_ok(published, cancelled) -> true;
withdrawn_ok(published, forgotten) -> true;
withdrawn_ok(published, _) -> false;
withdrawn_ok(S, S) -> true;
withdrawn_ok(S, forgotten) -> terminal(S);
withdrawn_ok(_, _) -> false.

withdrawn({withdraw, _}, published) -> true;
withdrawn(_, _) -> false.

%% The moves of one step as {From, Event, To}, for ids held on both sides.
moves(E, Before, After) ->
    [
        {kind(S0), event_of(E, kind(S0), kind(S1)), kind(S1)}
     || Id := S0 <- Before,
        S1 <- [maps:get(Id, After, forgotten)],
        S1 =/= forgotten,
        kind(S1) =/= kind(S0)
    ].

%% A request the step added must enter as queued.
appeared(Before, After) ->
    [{absent, submit, kind(S)} || Id := S <- After, not is_map_key(Id, Before), S =/= queued].

event_of({published, _, _}, queued, active) -> publish_taken;
event_of({published, _, _}, _, _) -> publish;
event_of({acked, _}, _, _) -> ack;
%% A withdrawal applies the ack first: what the ack takes is an ack move.
event_of({withdraw, _}, published, active) -> ack;
event_of({complete, _, _, cancelled, _}, _, _) -> complete_cancelled;
event_of({complete, _, _, _, _}, _, _) -> complete;
event_of({K, _}, _, _) -> K.

%% --- running histories ----------------------------------------------------

%% Runs a case's plans, resolving each against the ledger, and returns one
%% step per event: its number, the event, the reply and the views around it.
run(#{config := Config, generation := G, plans := Plans}) ->
    {_, _, Steps} = lists:foldl(
        fun(Plan, {L, Requests, Acc}) ->
            Event = resolve(Plan, L),
            {Reply, L1} = apply_event(Event, L),
            Step = #{
                n => length(Acc) + 1,
                event => Event,
                reply => Reply,
                before => chryso_request:view(L),
                'after' => chryso_request:view(L1)
            },
            {L1, remember(Event, Reply, Requests), [Step | Acc]}
        end,
        {chryso_request:new(G, Config), #{}, []},
        Plans
    ),
    lists:reverse(Steps).

%% The ledger after a case's plans, and every request queued on the way.
final(#{config := Config, generation := G, plans := Plans}) ->
    lists:foldl(
        fun(Plan, {L, Requests}) ->
            Event = resolve(Plan, L),
            {Reply, L1} = apply_event(Event, L),
            {L1, remember(Event, Reply, Requests)}
        end,
        {chryso_request:new(G, Config), #{}},
        Plans
    ).

remember({submit, Id, R}, queued, Requests) -> Requests#{Id => R};
remember(_, _, Requests) -> Requests.

apply_event({submit, Id, R}, L) -> chryso_request:submit(Id, R, L);
apply_event({published, Id, Seq}, L) -> chryso_request:published(Id, Seq, L);
apply_event({acked, Ack}, L) -> {ok, chryso_request:acked(Ack, L)};
apply_event({complete, G, Id, St, R}, L) -> chryso_request:complete(G, Id, St, R, L);
apply_event({cancel, Id}, L) -> chryso_request:cancel(Id, L);
apply_event({expire, Id}, L) -> chryso_request:expire(Id, L);
apply_event({lose, G}, L) -> chryso_request:lose(G, L);
apply_event({withdraw, Ack}, L) -> chryso_request:withdraw(Ack, L).

%% A plan names an event relative to the ledger it meets.
resolve({submit, fresh, R}, L) ->
    {submit, fresh_id(L), R};
resolve({submit, {held, N}, R}, L) ->
    {submit, pick(held(L) ++ [fresh_id(L)], N), R};
resolve({submit, {below, N}, R}, L) ->
    {submit, max(1, fresh_id(L) - 1 - N), R};
resolve({publish, next, Gap}, L) ->
    case chryso_request:next(L) of
        none -> {published, fresh_id(L), seq(L, Gap)};
        {Id, _} -> {published, Id, seq(L, Gap)}
    end;
resolve({publish, {any, N}, Gap}, L) ->
    {published, pick(held(L) ++ [fresh_id(L)], N), seq(L, Gap)};
resolve({ack, Back}, L) ->
    {acked, max(0, last_seq(L) - Back)};
%% The worker's ack also covers CANCEL entries, which take sequences the
%% ledger never records, so it can run ahead of the last one it knows.
resolve({ack_ahead, Ahead}, L) ->
    {acked, last_seq(L) + Ahead};
resolve({complete, Gen, {in_flight, N}, St, R}, L) ->
    {complete, gen(Gen, L), pick(in_flight(L) ++ held(L) ++ [fresh_id(L)], N), St, R};
resolve({complete, Gen, {active, N}, St, R}, L) ->
    {complete, gen(Gen, L), pick(active(L) ++ held(L) ++ [fresh_id(L)], N), St, R};
resolve({complete, Gen, {published, N}, St, R}, L) ->
    {complete, gen(Gen, L), pick(published(L) ++ held(L) ++ [fresh_id(L)], N), St, R};
resolve({complete, Gen, {any, N}, St, R}, L) ->
    {complete, gen(Gen, L), pick(held(L) ++ [fresh_id(L)], N), St, R};
resolve({cancel, {active, N}}, L) ->
    {cancel, pick(active(L) ++ held(L) ++ [fresh_id(L)], N)};
resolve({cancel, {published, N}}, L) ->
    {cancel, pick(published(L) ++ held(L) ++ [fresh_id(L)], N)};
resolve({cancel, {in_flight, N}}, L) ->
    {cancel, pick(in_flight(L) ++ held(L) ++ [fresh_id(L)], N)};
resolve({cancel, N}, L) ->
    {cancel, pick(held(L) ++ [fresh_id(L)], N)};
resolve({expire, {in_flight, N}}, L) ->
    {expire, pick(in_flight(L) ++ held(L) ++ [fresh_id(L)], N)};
resolve({expire, N}, L) ->
    {expire, pick(held(L) ++ [fresh_id(L)], N)};
resolve({lose, Gen}, L) ->
    {lose, gen(Gen, L)};
resolve({withdraw, Back}, L) ->
    {withdraw, max(0, last_seq(L) - Back)}.

held(L) -> lists:sort(maps:keys(maps:get(requests, chryso_request:view(L)))).

in_flight(L) ->
    lists:sort([
        Id
     || Id := S <- maps:get(requests, chryso_request:view(L)), S =:= published orelse S =:= active
    ]).

%% Requests published but not yet taken by the worker's ack.
published(L) ->
    lists:sort([Id || Id := published <- maps:get(requests, chryso_request:view(L))]).

%% Requests the worker's ack has taken.
active(L) ->
    lists:sort([Id || Id := active <- maps:get(requests, chryso_request:view(L))]).

%% The id one past the highest the ledger has seen, found from its
%% observation alone.
fresh_id(L) -> fresh_id(L, 1).
fresh_id(L, Id) ->
    case chryso_request:state(Id, L) of
        absent -> Id;
        _ -> fresh_id(L, Id + 1)
    end.

pick(Ids, N) -> lists:nth(N rem length(Ids) + 1, Ids).

%% The last sequence a published request carries in this generation, read
%% from the ledger's own refusals: the smallest sequence it accepts minus
%% one. The test keeps no shadow counter.
last_seq(L) -> last_seq(L, 0).
last_seq(L, S) ->
    case chryso_request:published(fresh_id(L), S + 1, L) of
        {out_of_order, _} -> last_seq(L, S + 1);
        _ -> S
    end.

%% The next sequence, or the last one again (refused as out of order), or
%% one skipping ahead (control entries take sequences too).
seq(L, repeat) -> max(1, last_seq(L));
seq(L, skip) -> last_seq(L) + 2;
seq(L, next) -> last_seq(L) + 1.

gen(current, L) -> chryso_request:generation(L);
gen(previous, L) -> max(1, chryso_request:generation(L) - 1);
gen(next, L) -> min(?U64, chryso_request:generation(L) + 1).

%% --- judging --------------------------------------------------------------

terminal({completed, _, _}) -> true;
terminal(cancelled) -> true;
terminal(expired) -> true;
terminal(unknown) -> true;
terminal(_) -> false.

stray(G, Id, #{generation := Current, requests := Rs}) ->
    G =/= Current orelse not lists:member(maps:get(Id, Rs, none), [published, active]).

noise(#{counts := #{stale := S, spurious := P}}) -> S + P.

pending(#{counts := #{pending := P}}) -> P.

lost_as(published) -> [unknown, forgotten];
lost_as(active) -> [unknown, forgotten];
lost_as(queued) -> [queued];
%% A settled request stays settled, or is forgotten past `keep` as the newly
%% unknown ones join the settled.
lost_as(S) -> [S, forgotten].

%% An expiry of a request in flight issues a cancel too.
issued_cancels(Trace) ->
    [{Id, N} || #{n := N, event := {K, Id}} <- Trace, K =:= cancel orelse K =:= expire].

balanced(C, Rs, Max, Keep) ->
    #{
        submitted := Sub,
        completed := Done,
        cancelled := Can,
        expired := Exp,
        unknown := Unk,
        pending := P
    } = C,
    Open = length([S || _ := S <- Rs, not terminal(S)]),
    Sub =:= Done + Can + Exp + Unk + P andalso P =:= Open andalso P =< Max andalso
        map_size(Rs) =< Max + Keep.

kind({completed, _, _}) -> completed;
kind({already_done, _}) -> already_done;
kind({final, _}) -> final;
kind(K) -> K.

equal(Want, Got) ->
    ?WHENFAIL(?LOG_ERROR("want ~p~ngot  ~p", [Want, Got]), Want =:= Got).

verdict(Wrong, Trace) ->
    ?WHENFAIL(
        ?LOG_ERROR("violations: ~p~nevents: ~p", [Wrong, [maps:get(event, S) || S <- Trace]]),
        Wrong =:= []
    ).

%% --- generators -----------------------------------------------------------

history() ->
    ?LET(
        {Config, G, Plans},
        {config(), generation(), list(plan())},
        #{config => Config, generation => G, plans => expand(Plans)}
    ).

%% A pair is two plans run one after the other.
expand(Plans) ->
    lists:flatmap(
        fun
            ({pair, A, B}) -> [A, B];
            (P) -> [P]
        end,
        Plans
    ).

%% A history long enough to pass every bound, for the reachability claim.
long_history() ->
    ?LET(
        {Config, G, Plans},
        {config(), generation(), ?LET(N, integer(20, 80), vector(N, plan()))},
        #{config => Config, generation => G, plans => expand(Plans)}
    ).

config() ->
    ?LET(
        {Max, Keep},
        {oneof([1, 2, 3, 15]), oneof([0, 1, 4, 64])},
        #{max_pending => Max, keep => Keep}
    ).

generation() -> oneof([1, 2, ?U64 - 1, ?U64, integer(1, ?U64)]).

plan() ->
    frequency([
        {6, {submit, fresh, request()}},
        {1, {submit, {held, non_neg_integer()}, request()}},
        {1, {submit, {below, non_neg_integer()}, request()}},
        {5, {publish, next, frequency([{8, next}, {1, repeat}, {1, skip}])}},
        {1, {publish, {any, non_neg_integer()}, next}},
        {3, {ack, oneof([0, 0, 1, 2])}},
        {1, {ack_ahead, oneof([1, 2])}},
        {5,
            {complete, frequency([{8, current}, {1, previous}, {1, next}]),
                {in_flight, non_neg_integer()}, status(), result()}},
        {1, {complete, current, {any, non_neg_integer()}, status(), result()}},
        {2, {cancel, non_neg_integer()}},
        {2, {cancel, {in_flight, oneof([0, 0, 1])}}},
        {1, {expire, non_neg_integer()}},
        %% A cancel and the worker's cancelled answer to it, back to back, on a
        %% request still published or already taken: the two table rows that
        %% need both events aimed at one request.
        {2,
            ?LET(
                {Which, N},
                {oneof([published, active]), oneof([0, 0, 1])},
                {pair, {cancel, {Which, N}}, {complete, current, {Which, N}, cancelled, <<>>}}
            )},
        {1, {expire, {in_flight, oneof([0, 0, 1])}}},
        {1, {lose, frequency([{4, next}, {1, current}, {1, previous}])}},
        {1, {withdraw, oneof([0, 1, 3])}}
    ]).

request() -> oneof([a, b]).

status() -> frequency([{4, ok}, {3, cancelled}, {2, oneof(?STATUSES)}]).

result() -> oneof([<<>>, ?LET(N, integer(0, 192), binary(N)), <<0:192/unit:8>>]).

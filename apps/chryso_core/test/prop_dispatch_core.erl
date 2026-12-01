-module(prop_dispatch_core).
-moduledoc """
Laws of `chryso_dispatch_core`, run against a simulated pool: four slots
(classes 0, 0, 1, 1), each with a device that keeps the request journal's
real credit (15 entries, reserve 2), a worker that takes entries and
publishes completions (bounded by its own credit against the BEAM's ack),
and a port that answers each effect the core asked for. Histories are plans
resolved as they run: answer the n-th outstanding effect (ok, full by
credit, lost after applying, lost before applying, not sent, refused), let
a slot's worker take entries, read a slot's window (sometimes torn), move a
slot to a new generation, change which slots are routed, fire an armed
deadline, or tick. Completions stay in the window until acked, so
duplicates are the normal case.

Every law is checked after every step:

| Law | Planted defect | Caught by |
|---|---|---|
| D1 accounting | an expired submit counted as admitted | prop_dispatch_laws (d1) |
| D2 routing | a publish after a move sent to the new generation | prop_dispatch_laws (d2) |
| D3 reply follows its transition | a completion answered before the ledger settles it | prop_dispatch_laws (d3) |
| D3 once | a duplicate completion answered again | prop_dispatch_laws (once) |
| waiting is exactly not terminal | a request settled by a move left unanswered | prop_dispatch_laws (waiting) |
| waiting is exactly not terminal | a request kept waiting after its reply | prop_dispatch_laws (waiting) |
| one command out per slot | a second publish before the first is answered | prop_dispatch_laws (one_out) |
| never published after its deadline | the deadline check before publishing dropped | prop_dispatch_laws (deadline) |
| replay | an effect computed from state outside the input (a counter in the process dictionary) | prop_dispatch_laws (replay) |
| G1 gate | the ledger fact left out of the gate | prop_dispatch_laws (g4) |
| G1 gate | drained reported on the fence alone | prop_dispatch_laws (g1) |
| G3 fence | work published after the DRAIN | prop_dispatch_laws (g3) |
| G3 admission | a draining slot still chosen for new work | prop_dispatch_laws (g3b) |
| G5 drain never dropped | a drain at a generation the ledger has not reached ignored (the code before S38) | prop_dispatch_laws (g5) |
| F2 terminality | a request the worker took answered `{retry, moved}` (the withdrawal at the head, not the final ack) | prop_dispatch_laws (f2) |
| F2 terminality | a lost publish answered `{retry, moved}` (`pin_lost/1` skipped) | prop_dispatch_laws (f2) |
| F2 every answer | a settle that leaves a request of the slot waiting | prop_dispatch_laws (f2) |
| F3 old effects inert | the generation not compared on a window | prop_an_old_page_answers_nothing |

A fault stops a slot's worker, whose last ack is then final, and tells the
core to settle the slot; the core's `settle_read` is answered with that
worker's window (sometimes lost or torn). A read now and then reports the
previous generation's worker, which must answer nothing.

`prop_every_answer_is_reached` guards against vacuity: each answer kind and
each effect kind occurs across the generated histories.
""".
-include_lib("proper/include/proper.hrl").

-export([prop_dispatch_laws/0, prop_every_answer_is_reached/0, prop_an_old_page_answers_nothing/0]).
%% The simulated pool, for laws over dispatcher histories elsewhere
%% (`prop_pool_metrics` M6): `run/2`'s world keeps every step's model,
%% newest first, under `models`.
-export([config/0, plan/0, run/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(CLASSES, #{0 => 0, 1 => 0, 2 => 1, 3 => 1}).
-define(CAPACITY, 15).
-define(RESERVE, 2).

%% --- generators -------------------------------------------------------------------

config() ->
    ?LET(
        {Max, Keep, Burst, Window},
        {oneof([1, 2, 13]), oneof([0, 1, 8]), oneof([1, 3, 64]), oneof([10, 1000])},
        #{slot_max => Max, keep => Keep, burst => Burst, window => Window}
    ).

action() ->
    frequency([
        {6, {submit, range(0, 2), range(0, 3), binary(2)}},
        {7, {answer, range(0, 7), range(0, 9)}},
        {5, {work, range(0, 3), range(1, 4), range(0, 9)}},
        {5, {read, range(0, 3), range(0, 9)}},
        {2, {routes, range(0, 15)}},
        {1, {move, range(0, 3)}},
        {1, {move_quiet, range(0, 3)}},
        {2, {deadline, range(0, 7)}},
        {2, {cancel, range(0, 7)}},
        {2, {tick, oneof([0, 3, 40, 2000])}},
        {2, {drain, range(0, 3)}},
        {2, drain_queued},
        {1, {abandon, range(0, 3)}},
        {1, {fault, range(0, 3)}},
        {1, fault_busy},
        {1, fault_lost},
        {1, {read_old, range(0, 3)}}
    ]).

%% Mostly single actions; now and then the aimed run a lost publish needs:
%% the publish answered lost after it applied, the worker taking it, then a
%% fault of that slot.
step_or_run() ->
    frequency([
        {12, ?LET(A, action(), [A])},
        {1, exactly([lost_applied, {work_all, 4}, fault_lost])},
        %% Aimed: a slot with a ledger moves to a new incarnation and is
        %% drained before any routes say so (G5), as the fleet releases a
        %% slot the moment it is ready.
        {1,
            exactly([
                {routes, 15}, {submit, 1, 3, <<5, 5>>}, {answer, 0, 0}, {move_quiet, 2}, {drain, 2}
            ])},
        %% Aimed: a request that fails on the worker and is read back, so a
        %% failing completion's answer is met in every batch.
        {1,
            exactly([
                {routes, 15},
                {submit, 0, 3, <<9, 9>>},
                {answer, 0, 0},
                {work, 0, 4, 8},
                {work, 1, 4, 8},
                {read, 0, 5},
                {read, 1, 5}
            ])}
    ]).

%% After a reset, request ids start over: a new request is published to
%% slot 0 and the old workers' pages are read, whose completions carry the
%% same ids (law F3).
reset_tail(false) ->
    [];
reset_tail(true) ->
    [reset_beam, {submit, 0, 3, <<1, 2>>}, {answer, 0, 0}, {read_old, 0}, {read_old, 1}].

%% A quarter of the histories have one BEAM reset somewhere in them.
plan() ->
    ?SIZED(
        S,
        ?LET(
            {Before, After, Reset},
            {
                resize(S * 2, list(step_or_run())),
                resize(S, list(step_or_run())),
                frequency([{3, false}, {1, true}])
            },
            lists:append(Before) ++ reset_tail(Reset) ++ lists:append(After)
        )
    ).

%% --- the simulated pool -----------------------------------------------------------

world(Config) ->
    Now = 1000,
    #{
        model => chryso_dispatch_core:new(Config, Now),
        base => chryso_dispatch_core:new(Config, Now),
        config => Config,
        now => Now,
        next_id => 1,
        routed => [],
        %% The generation each slot's routes last named to the model: what
        %% the dispatcher was told, which a quiet move runs ahead of (D2).
        told => #{},
        gens => #{K => 1 || K := _ <- ?CLASSES},
        devices => #{K => device(1) || K := _ <- ?CLASSES},
        %% Each slot's device before its last move.
        old => #{},
        out => [],
        armed => [],
        replied => #{},
        drained_pub => #{},
        inputs => [],
        effects => [],
        seen => #{}
    }.

device(G) ->
    #{
        g => G,
        head => 0,
        entries => [],
        taken => 0,
        comps => [],
        cack => 0,
        done => #{},
        draining => false,
        owed => none,
        %% Work taken but not finished: answered on a later turn, as the
        %% worker runs a job after its acceptance (W1).
        queue => [],
        %% Root holds the worker stopped: it takes and publishes nothing more.
        stopped => false
    }.

routes(#{routed := Routed, gens := Gens}) ->
    [#{slot => K, class => maps:get(K, ?CLASSES), generation => maps:get(K, Gens)} || K <- Routed].

%% Resolves one action against the world into an input, or nothing.
input({submit, Class, DL, P}, #{now := Now, next_id := Id} = W) ->
    Deadline =
        case DL of
            0 -> Now;
            1 -> Now + 5;
            2 -> Now + 50;
            3 -> Now + 100000
        end,
    {{submit, Id, Class, #{workload => 1, payload => P}, Deadline, Now}, W#{next_id := Id + 1}};
input({answer, _, _}, #{out := []}) ->
    none;
input({answer, Pick, Var}, #{out := Out} = W) ->
    Effect = lists:nth(Pick rem length(Out) + 1, Out),
    W1 = W#{out := lists:delete(Effect, Out)},
    answer(Effect, Var, W1);
input({work, K, N, Var}, W) ->
    {none, work(K, N, Var, W)};
input({read, K, Var}, #{devices := Ds, gens := Gens} = W) ->
    #{K := D} = Ds,
    Window =
        case Var of
            0 -> torn;
            9 -> corrupt_first(window(D));
            _ -> window(D)
        end,
    {
        {window, K, #{
            window => Window,
            request_ack => maps:get(taken, D),
            worker_generation => maps:get(K, Gens)
        }},
        W
    };
input({read_old, K}, #{old := Old} = W) ->
    %% The previous generation's worker and its completions, as a page read
    %% across a move or a BEAM reset shows them (law F3).
    case Old of
        #{K := #{g := OG} = D} ->
            {
                {window, K, #{
                    window => window(D),
                    request_ack => maps:get(taken, D),
                    worker_generation => OG
                }},
                W
            };
        #{} ->
            none
    end;
input(fault_busy, #{model := M} = W) ->
    %% Aimed: fault a slot holding work the worker may have taken.
    #{slots := Slots} = chryso_dispatch_core:view(M),
    case
        lists:sort([
            K
         || K := #{ledger := #{requests := Rs}} <- Slots,
            lists:any(fun(S) -> S =:= published orelse S =:= active end, maps:values(Rs))
        ])
    of
        [] -> none;
        [K | _] -> input({fault, K}, W)
    end;
input(fault_lost, #{model := M} = W) ->
    %% Aimed: fault a slot whose last work publish is unanswered or lost.
    #{slots := Slots} = chryso_dispatch_core:view(M),
    case
        lists:sort([
            K
         || K := #{out := {Phase, work, _}} <- Slots,
            Phase =:= publish orelse Phase =:= probe orelse Phase =:= retry
        ])
    of
        [] -> none;
        [K | _] -> input({fault, K}, W)
    end;
input(lost_applied, #{out := Out} = W) ->
    case [E || {publish, _, _, #{kind := work}} = E <- Out] of
        [] -> none;
        [Effect | _] -> answer(Effect, 6, W#{out := lists:delete(Effect, Out)})
    end;
input({work_all, N}, W) ->
    {none, lists:foldl(fun(K, Acc) -> work(K, N, 5, Acc) end, W, lists:seq(0, 3))};
input(reset_beam, #{config := Config, now := Now, gens := Gens, devices := Ds, old := Old} = W) ->
    %% A BEAM reset: a fresh dispatcher whose ids start over, every slot
    %% committed again at a newer generation, the old workers' pages (and
    %% their completions) still readable (law F3).
    Moved = #{K => G + 1 || K := G <- Gens},
    Fresh = chryso_dispatch_core:new(Config, Now),
    W1 = W#{
        model := Fresh,
        base := Fresh,
        next_id := 1,
        out := [],
        armed := [],
        replied := #{},
        drained_pub := #{},
        inputs := [],
        effects := [],
        gens := Moved,
        devices := #{K => device(G) || K := G <- Moved},
        old := maps:merge(Old, Ds),
        routed := lists:seq(0, 3)
    },
    %% The restarted fleet brings every slot back at its new generation.
    {{routes, routes(W1)}, W1};
input({fault, K}, #{devices := Ds, gens := Gens} = W) ->
    #{K := D} = Ds,
    {{settle, K, maps:get(K, Gens)}, W#{devices := Ds#{K := D#{stopped := true}}}};
input({routes, Mask}, W) ->
    Routed = [K || K <- lists:seq(0, 3), Mask band (1 bsl K) =/= 0],
    W1 = W#{routed := Routed},
    {{routes, routes(W1)}, W1};
input({move, K}, #{gens := Gens, devices := Ds, routed := Routed, old := Old} = W) ->
    G = maps:get(K, Gens) + 1,
    W1 = W#{
        gens := Gens#{K := G},
        devices := Ds#{K := device(G)},
        old := Old#{K => maps:get(K, Ds)},
        routed := lists:usort([K | Routed])
    },
    {{routes, routes(W1)}, W1};
%% A new incarnation of slot K whose routes have not reached the dispatcher
%% yet: the world moves, the model hears nothing until the next routes.
input({move_quiet, K}, #{gens := Gens, devices := Ds, routed := Routed, old := Old} = W) ->
    G = maps:get(K, Gens) + 1,
    {none, W#{
        gens := Gens#{K := G},
        devices := Ds#{K := device(G)},
        old := Old#{K => maps:get(K, Ds)},
        routed := lists:usort([K | Routed])
    }};
input({deadline, _}, #{armed := []}) ->
    none;
input({deadline, Pick}, #{armed := Armed, now := Now} = W) ->
    {Id, At} = lists:nth(Pick rem length(Armed) + 1, Armed),
    Now1 = max(Now, At),
    {{deadline, Id, Now1}, W#{armed := lists:keydelete(Id, 1, Armed), now := Now1}};
input({cancel, Pick}, #{next_id := Next} = W) ->
    case Next of
        1 -> none;
        _ -> {{cancel, Pick rem (Next - 1) + 1}, W}
    end;
input(drain_queued, #{model := M} = W) ->
    %% Aimed: drain a slot that holds a queued request now, the case the
    %% fence's work rule is about.
    #{slots := Slots} = chryso_dispatch_core:view(M),
    case
        lists:sort([
            {K, G}
         || K := #{ledger := #{requests := Rs, generation := G}} <- Slots,
            lists:member(queued, maps:values(Rs))
        ])
    of
        [] -> none;
        [{K, G} | _] -> {{drain, K, G}, W}
    end;
input({drain, K}, #{gens := Gens} = W) ->
    {{drain, K, maps:get(K, Gens)}, W};
input({abandon, K}, #{gens := Gens} = W) ->
    {{abandon, K, maps:get(K, Gens)}, W};
input({tick, D}, #{now := Now} = W) ->
    {{tick, Now + D}, W#{now := Now + D}}.

%% The port and device answering one effect.
answer({publish, K, G, Entry}, Var, #{devices := Ds} = W) ->
    #{K := #{g := DG, head := H, taken := T, entries := Es} = D} = Ds,
    #{id := Id, kind := Kind} = Entry,
    Apply = fun() -> Ds#{K := D#{head := H + 1, entries := Es ++ [{H + 1, Kind, Id}]}} end,
    if
        DG =/= G ->
            {{published, K, G, Id, {refused, stale, 0}}, W};
        H - T + ?RESERVE >= ?CAPACITY ->
            {{published, K, G, Id, {full, T}}, W};
        Var =< 5 ->
            {{published, K, G, Id, {ok, H + 1}}, W#{devices := Apply()}};
        Var =:= 6 ->
            {{published, K, G, Id, lost}, W#{devices := Apply()}};
        Var =:= 7 ->
            {{published, K, G, Id, lost}, W};
        Var =:= 8 ->
            {{published, K, G, Id, {not_sent, closed}}, W};
        true ->
            {{published, K, G, Id, {refused, not_stopped, T}}, W}
    end;
answer({settle_read, K, G}, Var, #{devices := Ds, gens := Gens} = W) ->
    #{K := D} = Ds,
    case Var of
        9 ->
            {none, W};
        _ ->
            Window =
                case Var of
                    0 -> torn;
                    _ -> window(D)
                end,
            {
                {settle_window, K, G, #{
                    window => Window,
                    request_ack => maps:get(taken, D),
                    worker_generation => maps:get(K, Gens)
                }},
                W
            }
    end;
answer({hint, K, G}, Var, #{devices := Ds} = W) ->
    #{K := #{g := DG, head := H}} = Ds,
    if
        DG =/= G -> {{probed, K, G, {refused, stale}}, W};
        Var =:= 9 -> {{probed, K, G, lost}, W};
        Var rem 2 =:= 0 -> {{probed, K, G, {ok, H}}, W};
        true -> {{probed, K, G, {idle, H}}, W}
    end;
answer({ack, K, G, Seq}, Var, #{devices := Ds} = W) ->
    #{K := #{g := DG, comps := Cs, cack := CA} = D} = Ds,
    CHead = length(Cs),
    if
        DG =/= G ->
            {{acked, K, G, {refused, stale}}, W};
        Var =:= 9 ->
            {{acked, K, G, lost}, W};
        Seq > CA, Seq =< CHead ->
            {{acked, K, G, {ok, Seq}}, W#{devices := Ds#{K := D#{cack := Seq}}}};
        true ->
            {{acked, K, G, {refused, corrupt}}, W}
    end.

%% The worker takes up to N entries past its ack, publishing a completion
%% for each work entry it has not cancelled, while its completion journal
%% has room.
work(K, N, Var, #{devices := Ds} = W) ->
    #{K := D} = Ds,
    W#{devices := Ds#{K := take(N, Var, D)}}.

take(_N, _Var, #{stopped := true} = D) ->
    D;
take(N, Var, #{queue := [Id | Rest], comps := Cs, cack := CA, done := Done} = D) when
    N > 0, length(Cs) - CA < ?CAPACITY
->
    %% A job taken on an earlier turn finishes first.
    C = {Id, work, ok, <<Id:32>>},
    take(N - 1, Var, D#{queue := Rest, comps := Cs ++ [C], done := Done#{Id => true}});
take(N, Var, #{owed := Id, comps := Cs, cack := CA} = D) when
    Id =/= none, length(Cs) - CA < ?CAPACITY
->
    take(N, Var, D#{owed := none, comps := Cs ++ [{Id, drained, ok, <<>>}]});
take(0, _Var, D) ->
    D;
take(N, Var, #{entries := Es, taken := T, comps := Cs, cack := CA, done := Done} = D) ->
    case lists:keyfind(T + 1, 1, Es) of
        false ->
            D;
        _ when length(Cs) - CA >= ?CAPACITY ->
            D;
        {Seq, work, Id} when map_get(draining, D) ->
            %% After a DRAIN, work is answered draining (exec.c).
            C = {Id, work, draining, <<>>},
            take(N - 1, Var, D#{taken := Seq, comps := Cs ++ [C], done := Done#{Id => true}});
        {Seq, drain, _Id} when map_get(draining, D) ->
            take(N - 1, Var, D#{taken := Seq});
        {Seq, drain, Id} ->
            %% The drained completion is owed, published on the worker's next
            %% turn, as exec.c publishes it after its owed answers: the fence
            %% (the take) and drained arrive apart.
            D#{taken := Seq, draining := true, owed := Id};
        {Seq, work, Id} ->
            case Done of
                #{Id := _} ->
                    take(N - 1, Var, D#{taken := Seq});
                #{} when Var =:= 7 ->
                    %% Accepted now, run later: the ack covers it, no
                    %% completion yet.
                    take(N - 1, Var, D#{
                        taken := Seq,
                        queue := maps:get(queue, D) ++ [Id],
                        done := Done#{Id => true}
                    });
                #{} ->
                    Status =
                        case Var of
                            V when V =:= 6; V =:= 8 -> bad_request;
                            9 -> internal_error;
                            _ -> ok
                        end,
                    C = {Id, work, Status, <<Id:32>>},
                    take(N - 1, Var, D#{taken := Seq, comps := Cs ++ [C], done := Done#{Id => true}})
            end;
        {Seq, cancel, Id} ->
            case Done of
                #{Id := _} ->
                    take(N - 1, Var, D#{taken := Seq});
                #{} ->
                    C = {Id, work, cancelled, <<>>},
                    take(N - 1, Var, D#{taken := Seq, comps := Cs ++ [C], done := Done#{Id => true}})
            end
    end.

%% One completion entry read as corrupt: the dispatcher skips it, so its
%% request stays waiting.
corrupt_first(#{entries := [{Seq, #{kind := work}} | Rest]} = W) ->
    W#{entries := [{Seq, {corrupt, checksum}} | Rest]};
corrupt_first(W) ->
    W.

window(#{g := G, comps := Cs, cack := CA}) ->
    Entries = [
        {Seq, #{request_id => Id, workload_id => 1, kind => Kind, status => St, payload => P}}
     || {Seq, {Id, Kind, St, P}} <- lists:enumerate(Cs), Seq > CA
    ],
    #{generation => G, head => length(Cs), entries => Entries}.

%% --- running and checking ---------------------------------------------------------

run(Config, Plan) ->
    lists:foldl(
        fun
            (_A, {error, _} = E) ->
                E;
            (A, W) ->
                case input(A, W) of
                    none -> W;
                    {none, W1} -> W1;
                    {Input, W1} -> step(Input, W1)
                end
        end,
        world(Config),
        Plan
    ).

step(Input, #{model := M, out := Out, armed := Armed, inputs := Ins, effects := Efs} = W) ->
    Before = chryso_dispatch_core:view(M),
    {Effects, M1} = chryso_dispatch_core:step(Input, M),
    After = chryso_dispatch_core:view(M1),
    New = [
        E
     || E <- Effects,
        not lists:member(element(1, E), [reply, deadline, drained, settled])
    ],
    W1 = W#{
        model := M1,
        told := maps:merge(
            maps:get(told, W),
            case Input of
                {routes, Rs} -> #{K => G || #{slot := K, generation := G} <- Rs};
                _ -> #{}
            end
        ),
        models => [M1 | maps:get(models, W, [])],
        out := Out ++ New,
        armed := Armed ++ [{Id, At} || {deadline, Id, At} <- Effects],
        inputs := Ins ++ [Input],
        effects := Efs ++ [Effects],
        replied := maps:merge(maps:get(replied, W), #{Id => true || {reply, Id, _} <- Effects}),
        drained_pub := maps:merge(
            maps:get(drained_pub, W),
            #{{K, G} => true || {publish, K, G, #{kind := drain}} <- Effects}
        )
    },
    case check(Input, Effects, Before, After, W, W1) of
        ok -> tally(Effects, W1);
        {error, _} = E -> E
    end.

tally(Effects, #{seen := Seen} = W) ->
    Kinds = [kind(E) || E <- Effects],
    W#{seen := lists:foldl(fun(K, Acc) -> Acc#{K => true} end, Seen, Kinds)}.

kind({reply, _, A}) when is_tuple(A) -> {reply, element(1, A), element(2, A)};
kind({reply, _, A}) -> {reply, A};
kind({publish, _, _, #{kind := K}}) -> {publish, K};
kind(E) -> element(1, E).

check(Input, Effects, Before, After, W0, W1) ->
    Checks = [
        {d1, fun() -> d1(After) end},
        {d2, fun() -> d2(Input, Effects, Before, After, W0) end},
        {d3, fun() -> d3(Input, Effects, Before, After) end},
        {once, fun() -> once(Effects, W0) end},
        {waiting, fun() -> waiting(After) end},
        {one_out, fun() -> one_out(W1) end},
        {deadline, fun() -> deadline(Effects, Before, After, W0) end},
        {g1, fun() -> g1(Effects, W1) end},
        {g3, fun() -> g3(Effects, W0) end},
        {g3b, fun() -> g3b(Input, Before, After) end},
        {g4, fun() -> g4(Effects, After) end},
        {g5, fun() -> g5(Input, Before, After) end},
        {f2, fun() -> f2(Input, Effects, Before, After, W0) end},
        {f3, fun() -> f3(Input, Effects, Before) end}
    ],
    case [Law || {Law, F} <- Checks, not F()] of
        [] -> ok;
        Broken -> {error, {Broken, Input, Effects}}
    end.

d1(#{tallies := T, slots := Slots}) ->
    #{offered := O, admitted := A, rate := R, noslot := N, full := F, expired := E} = T,
    Taken = lists:sum([maps:get(submitted, maps:get(counts, L)) || _ := #{ledger := L} <- Slots]),
    O =:= A + R + N + F + E andalso A =:= Taken.

%% Every work publish goes to the slot and generation its request was
%% placed at; a placement went to a routed slot of the request's class, at
%% the generation the routes last told the dispatcher (a quiet move runs
%% the world ahead of what the dispatcher knows).
d2(Input, Effects, Before, After, #{told := Told, routed := Routed}) ->
    Waiting = maps:merge(maps:get(waiting, Before), maps:get(waiting, After)),
    Publishes = lists:all(
        fun
            ({publish, K, G, #{kind := work, id := Id}}) ->
                case Waiting of
                    #{Id := #{slot := K, generation := G}} -> true;
                    _ -> false
                end;
            (_) ->
                true
        end,
        Effects
    ),
    Placed =
        case Input of
            {submit, Id, Class, _, _, _} ->
                case maps:get(waiting, After) of
                    #{Id := #{slot := K, generation := G}} ->
                        maps:get(K, ?CLASSES) =:= Class andalso lists:member(K, Routed) andalso
                            maps:get(K, Told, none) =:= G;
                    #{} ->
                        true
                end;
            _ ->
                true
        end,
    Publishes andalso Placed.

%% A reply to a request that was waiting names the terminal state its
%% ledger holds after the step.
d3(Input, Effects, Before, #{slots := Slots}) ->
    Waiting = maps:get(waiting, Before),
    lists:all(
        fun
            ({reply, Id, Answer}) ->
                case Waiting of
                    #{Id := #{slot := K, cause := Cause0}} ->
                        #{K := #{ledger := #{requests := Rs, generation := G1}}} = Slots,
                        #{K := #{ledger := #{generation := G0}}} = maps:get(slots, Before),
                        %% A move in this step settles the slot's queued work
                        %% under the cause `moved`.
                        Cause =
                            case {G1 > G0, Input} of
                                {true, _} -> moved;
                                {false, {drain, K, _}} -> draining;
                                {false, {abandon, K, _}} -> draining;
                                {false, {settle_window, K, _, _}} -> moved;
                                _ -> Cause0
                            end,
                        case Rs of
                            #{Id := State} -> expected(State, Cause) =:= {answer, Answer};
                            %% Forgotten past `keep` in the same step: only
                            %% when it settled, which a reply implies.
                            #{} -> true
                        end;
                    #{} ->
                        true
                end;
            (_) ->
                true
        end,
        Effects
    ).

expected({completed, ok, R}, _) -> {answer, {ok, R}};
expected({completed, S, R}, _) -> {answer, {failed, S, R}};
expected(expired, Cause) when Cause =/= moved, Cause =/= draining -> {answer, expired};
expected(cancelled, moved) -> {answer, {retry, moved}};
expected(cancelled, deadline) -> {answer, expired};
expected(cancelled, _) -> {answer, cancelled};
expected(unknown, _) -> {answer, unknown};
expected(expired, moved) -> {answer, {retry, moved}};
expected(expired, draining) -> {answer, {retry, draining}};
expected(_, _) -> not_terminal.

once(Effects, #{replied := Replied}) ->
    Ids = [Id || {reply, Id, _} <- Effects],
    length(Ids) =:= length(lists:usort(Ids)) andalso
        not lists:any(fun(Id) -> is_map_key(Id, Replied) end, Ids).

%% A request a ledger holds is waiting exactly when it is not terminal.
waiting(#{slots := Slots, waiting := Waiting}) ->
    %% Ids are the shell's, unique across slots.
    Held = maps:from_list([{Id, S} || _ := #{ledger := #{requests := Rs}} <- Slots, Id := S <- Rs]),
    NotTerminal = lists:sort([Id || Id := S <- Held, not terminal(S)]),
    lists:sort(maps:keys(Waiting)) =:= NotTerminal.

terminal({completed, _, _}) -> true;
terminal(S) -> S =:= expired orelse S =:= cancelled orelse S =:= unknown.

%% Per slot and generation: an answer still out for an old generation is
%% ignored, so the new one may have its own.
one_out(#{out := Out}) ->
    Publishing = [
        {K, G}
     || {Kind, K, G, _} <- [pad(E) || E <- Out], Kind =:= publish orelse Kind =:= hint
    ],
    Acking = [{K, G} || {ack, K, G, _} <- Out],
    length(Publishing) =:= length(lists:usort(Publishing)) andalso
        length(Acking) =:= length(lists:usort(Acking)).

pad({hint, K, G}) -> {hint, K, G, none};
pad(E) -> E.

deadline(Effects, Before, After, #{now := Now}) ->
    Waiting = maps:merge(maps:get(waiting, Before), maps:get(waiting, After)),
    lists:all(
        fun
            ({publish, _, _, #{kind := work, id := Id}}) ->
                case Waiting of
                    #{Id := #{deadline := D}} -> D > Now;
                    #{} -> false
                end;
            (_) ->
                true
        end,
        Effects
    ).

%% G1: the fleet is told a slot drained only when its worker took the DRAIN
%% and published the drained completion naming it, at that generation.
g1(Effects, #{devices := Ds, old := Old}) ->
    lists:all(
        fun
            ({drained, K, G}) ->
                %% The device of generation G, current or the one a quiet
                %% move filed as old: a dispatcher not yet told of the newer
                %% generation still reads, and is told of, the older one.
                case
                    [
                        D
                     || D <- [maps:get(K, Ds, none), maps:get(K, Old, none)],
                        is_map(D),
                        map_get(g, D) =:= G
                    ]
                of
                    [#{entries := Es, taken := T, comps := Cs} | _] ->
                        Drains = [{Seq, Id} || {Seq, drain, Id} <- Es],
                        lists:any(
                            fun({Seq, Id}) ->
                                Seq =< T andalso
                                    lists:keymember(Id, 1, [{I, x} || {I, drained, _, _} <- Cs])
                            end,
                            Drains
                        );
                    [] ->
                        false
                end;
            (_) ->
                true
        end,
        Effects
    ).

%% G3: no work is published to a slot and generation after its DRAIN.
g3(Effects, #{drained_pub := Pub}) ->
    lists:all(
        fun
            ({publish, K, G, #{kind := work}}) -> not maps:is_key({K, G}, Pub);
            (_) -> true
        end,
        Effects
    ).

%% G3b: admission closes with the drain: a submit is never placed on a slot
%% that was draining before the step.
g3b({submit, Id, _, _, _, _}, #{slots := Before}, #{waiting := Waiting}) ->
    case Waiting of
        #{Id := #{slot := K}} ->
            case Before of
                #{K := #{drain := none}} -> true;
                #{K := #{drain := _}} -> false;
                #{} -> true
            end;
        #{} ->
            true
    end;
g3b(_Input, _Before, _After) ->
    true.

%% G5: a drain is never dropped. Told to drain slot K at G newer than its
%% ledger (or with no ledger yet), the dispatcher moves the slot to G, as
%% routes would, and its drain is pending there: the fleet releases a slot
%% the moment it is ready, before the next routes reach the dispatcher.
g5({drain, K, G}, #{slots := Before}, #{slots := After}) ->
    Older =
        case Before of
            #{K := #{ledger := #{generation := BG}}} -> BG < G;
            #{} -> true
        end,
    case {Older, After} of
        {false, _} -> true;
        {true, #{K := #{ledger := #{generation := G}, drain := D}}} -> D =/= none;
        {true, _} -> false
    end;
g5(_Input, _Before, _After) ->
    true.

%% G4: when the fleet is told, no request of that slot and generation waits.
g4(Effects, #{waiting := Waiting}) ->
    lists:all(
        fun
            ({drained, K, G}) ->
                [x || _ := #{slot := S, generation := Gen} <- Waiting, S =:= K, Gen =:= G] =:= [];
            (_) ->
                true
        end,
        Effects
    ).

%% F2: a settle answers every request of the slot at its generation, by
%% where it stood in the stopped worker's journal: success only with a
%% completion, `{retry, moved}` only for one the final ack never reached.
f2({settle_window, K, G, _}, Effects, #{waiting := Before}, #{waiting := After}, #{devices := Ds}) ->
    case lists:member({settled, K, G}, Effects) of
        false ->
            true;
        true ->
            #{K := #{entries := Es, taken := T, comps := Cs, g := DG}} = Ds,
            Ours = [Id || Id := #{slot := S, generation := Gen} <- Before, S =:= K, Gen =:= G],
            Answered = lists:all(
                fun
                    ({reply, Id, Answer}) ->
                        case lists:member(Id, Ours) of
                            false -> true;
                            true -> f2_answer(Answer, Id, Es, T, Cs, DG =:= G)
                        end;
                    (_) ->
                        true
                end,
                Effects
            ),
            Left = [Id || Id := #{slot := S, generation := Gen} <- After, S =:= K, Gen =:= G],
            Answered andalso Left =:= []
    end;
f2(_Input, _Effects, _Before, _After, _W) ->
    true.

f2_answer({ok, _}, Id, _Es, _T, Cs, _Same) ->
    lists:keymember(Id, 1, Cs);
f2_answer({failed, _, _}, Id, _Es, _T, Cs, _Same) ->
    lists:keymember(Id, 1, Cs);
f2_answer({retry, moved}, Id, Es, T, _Cs, true) ->
    %% Never taken: not in the journal, or past the worker's final ack.
    case [Seq || {Seq, work, I} <- Es, I =:= Id] of
        [] -> true;
        Seqs -> lists:min(Seqs) > T
    end;
f2_answer(_Answer, _Id, _Es, _T, _Cs, _Same) ->
    true.

%% F3: a window from a worker at a generation the slot's ledger does not
%% follow, with that worker's completions, answers nothing.
f3({window, K, #{worker_generation := WG}}, Effects, #{slots := Slots}) ->
    case Slots of
        #{K := #{ledger := #{generation := G}}} when WG =/= G ->
            [x || {reply, _, _} <- Effects] =:= [];
        #{} ->
            true
    end;
f3(_Input, _Effects, _Before) ->
    true.

%% --- properties -------------------------------------------------------------------

prop_dispatch_laws() ->
    ?FORALL(
        {Config, Plan},
        {config(), plan()},
        case run(Config, Plan) of
            {error, Why} ->
                ?WHENFAIL(io:format("~p~n", [Why]), false);
            #{base := Base, inputs := Ins, effects := Efs, seen := Seen} ->
                {Replayed, _} = chryso_dispatch_core:replay(Base, Ins),
                aggregate(
                    [length(Ins) div 20],
                    ?WHENFAIL(
                        io:format("replay diverged~n"),
                        Replayed =:= Efs andalso map_size(Seen) >= 0
                    )
                )
        end
    ).

%% F3, directed: after a BEAM reset request ids start over, so a page from
%% the previous generation's worker can carry a completion whose id names a
%% request now in flight at the new generation. It answers nothing; the same
%% completion at the request's own generation answers it, so the case is
%% live.
prop_an_old_page_answers_nothing() ->
    ?FORALL(
        {Payload, Status, Old},
        {binary(4), oneof([ok, bad_request, internal_error]), range(1, 3)},
        begin
            New = Old + 1,
            Config = #{slot_max => 13, keep => 8, burst => 64, window => 1000},
            M0 = chryso_dispatch_core:new(Config, 1000),
            Route = [#{slot => 0, class => 0, generation => New}],
            {_, M1} = chryso_dispatch_core:step({routes, Route}, M0),
            Request = #{workload => 1, payload => <<1, 2>>},
            {_, M2} = chryso_dispatch_core:step({submit, 1, 0, Request, 100000, 1000}, M1),
            {_, M3} = chryso_dispatch_core:step({published, 0, New, 1, {ok, 1}}, M2),
            Window = fun(G) ->
                {window, 0, #{
                    window => #{
                        generation => G,
                        head => 1,
                        entries => [
                            {1, #{
                                request_id => 1,
                                workload_id => 1,
                                kind => work,
                                status => Status,
                                payload => Payload
                            }}
                        ]
                    },
                    request_ack => 1,
                    worker_generation => G
                }}
            end,
            {Stale, _} = chryso_dispatch_core:step(Window(Old), M3),
            {Own, _} = chryso_dispatch_core:step(Window(New), M3),
            ?WHENFAIL(
                io:format("old page ~p~nown page ~p~n", [Stale, Own]),
                [x || {reply, _, _} <- Stale] =:= [] andalso
                    [x || {reply, 1, _} <- Own] =:= [x]
            )
        end
    ).

-define(WANTED, [
    {reply, ok},
    {reply, failed},
    {reply, expired},
    {reply, cancelled},
    {reply, unknown},
    {reply, busy, rate},
    {reply, busy, full},
    {reply, rejected, noslot},
    {reply, rejected, expired},
    {reply, retry, moved},
    {reply, retry, draining},
    {publish, drain},
    drained,
    settle_read,
    settled,
    {publish, work},
    {publish, cancel},
    hint,
    ack,
    deadline
]).

%% Across a batch of histories, every answer and effect kind occurs.
prop_every_answer_is_reached() ->
    proper:numtests(
        1,
        ?FORALL(
            Batch,
            vector(300, {config(), resize(40, plan())}),
            begin
                Seen = lists:foldl(
                    fun({C, P}, Acc) ->
                        case run(C, P) of
                            #{seen := S} -> maps:merge(Acc, S);
                            _ -> Acc
                        end
                    end,
                    #{},
                    Batch
                ),
                Missing = [K || K <- ?WANTED, not is_map_key(norm(K), norm_keys(Seen))],
                ?WHENFAIL(io:format("never reached: ~p~n", [Missing]), Missing =:= [])
            end
        )
    ).

norm({reply, ok}) -> {reply, ok};
norm(K) -> K.

norm_keys(Seen) ->
    maps:from_list([{reduce(K), true} || K := _ <- Seen]).

reduce({reply, ok, _}) -> {reply, ok};
reduce({reply, failed, _}) -> {reply, failed};
reduce(K) -> K.

-module(prop_slot_life).
-moduledoc """
Laws of `chryso_slot_life`, run against a simulated slot: Root's row (which
moves only on an accepted START, STOP or RECLAIM, a worker fault, Root
quarantining or giving up, or an incarnation nobody owns appearing),
the device's committed identity (a commit is refused unless Root's row is
stopped and the generation is above both the page's and Root's), and the
worker's page (booting after a START, then ready or failed at its
generation, under the CRC the device sealed or a wrong one). Each command
the life sends is answered by plan: accepted, retry, refused, lost after it
acted, or lost before it did. Stray answers naming old references are fed
too. Every law is checked after every step.

| Law | Planted defect | Caught by |
|---|---|---|
| L1 rows | backoff to starting without `retry` (a retry taken on any tick) | prop_life_laws (l1, l3) |
| L3 backoff | the retry taken at the failure | prop_life_laws (l3) |
| L4 absorbing | reclaim accepted from backoff | prop_life_laws (l4, r3) |
| L4 owners | a gone slot keeping its owner | prop_life_laws (l4) |
| L5 readiness | ready on a START acted | prop_life_laws (l5) |
| L5 readiness | the CRC comparison dropped (a wrong identity read as ready) | prop_life_laws (l5) |
| L6 fencing | a commit at the same generation after a lost one | prop_life_laws (l6) |
| L6 fencing | an old reference's answer accepted | prop_life_laws (l6) |
| L7 one out | a second command before the first is answered | prop_life_laws (l7) |
| L9 paced | the wait for a new snapshot after an answer dropped | prop_life_laws (l9) |
| G5 timeout | a timed-out drain going STOP first, never telling the dispatcher | prop_life_laws (g5) |
| G5 owner | the owner kept when the slot returns to unassigned | prop_life_laws (g5, l4) |
| F1 settle | the retry not waiting for the settle (a commit planned at once) | prop_life_laws (f1) |
| F1 settle | a fault of a ready slot not asking the dispatcher to settle | prop_life_laws (f1) |
| R1 fence | the stop of an incarnation nobody owns skipped | prop_life_laws (r1) |
| R3 Root decides | the backoff's own quarantine kept (budget not forced to infinity) | prop_life_laws (r3, l3) |
| H1 hang | a hang report taken as a fault at once, before the worker stops | prop_life_laws (h1) |
| H1 hang | a report for another generation accepted | prop_life_laws (h1) |
| R3 Root decides | leaving quarantine on the intent, before Root's row moves | prop_life_laws (r3) |

`prop_every_move_is_reached` guards against vacuity: each row of
`transitions/0` and each effect kind occurs across a large batch.
""".
-include_lib("proper/include/proper.hrl").

-export([prop_life_laws/0, prop_every_move_is_reached/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(K, 3).

config() ->
    ?LET(
        {Deadline, Budget, First, Drain, Settle},
        {
            oneof([50, 400]),
            oneof([1, 2, 3, infinity]),
            oneof([10, 100]),
            oneof([50, 400, 30000]),
            oneof([30, 400])
        },
        #{
            start_deadline_ms => Deadline,
            drain_deadline_ms => Drain,
            settle_deadline_ms => Settle,
            command_ms => 30,
            backoff => #{
                first_ms => First,
                cap_ms => 1000,
                jitter => equal,
                clear_ms => infinity,
                budget => Budget,
                window_ms => 100000,
                reset_on_success => false,
                seed => 7
            }
        }
    ).

action() ->
    frequency([
        {6, {answer, range(0, 9)}},
        {5, observe},
        {1, observe_unknown},
        {3, {worker, oneof([ready, ready, wrong_crc, failed])}},
        {2, fault},
        {1, root_quarantine},
        {1, foreign},
        {1, oneof([gone, observe, observe, observe])},
        {2, {intent, oneof([assign, release, release, reclaim, reclaim, adopt])}},
        {2, drain_complete},
        {2, {hung, oneof([0, 0, 0, 1])}},
        {1, {stray, range(1, 5)}},
        {4, {tick, oneof([1, 20, 60, 500, 2000])}}
    ]).

%% A third of the plans first walk to `ready`: assign, commit, START, the
%% worker ready, each seen by a snapshot. The rest is random either way.
plan() ->
    ?SIZED(
        S,
        frequency([
            {2, resize(S * 3, list(action()))},
            {1, ?LET(Tail, resize(S * 3, list(action())), to_ready() ++ Tail)},
            {1, ?LET(Tail, resize(S * 3, list(action())), to_ready() ++ [{hung, 0}] ++ Tail)}
        ])
    ).

to_ready() ->
    [
        {intent, assign},
        observe,
        {answer, 0},
        observe,
        {answer, 0},
        {worker, ready},
        observe
    ].

%% --- the simulated slot -----------------------------------------------------------

world(Config) ->
    %% The life paces retries only; quarantine is Root's (law R3).
    {ok, B} = chryso_backoff:new((maps:get(backoff, Config))#{budget => infinity}),
    #{
        life => chryso_slot_life:new(?K, Config, 0),
        reference => B,
        now => 0,
        root => #{state => unset, slot_generation => 0},
        identity => none,
        worker => dormant,
        seq => 1,
        out => none,
        seen_gens => 0,
        commits => [],
        effects => [],
        moves => [],
        steps => 0
    }.

crc(G) -> 1000 + G.

snapshot(#{root := Root, worker := Worker, seq := Seq}) ->
    {observed, #{root => Root, worker => Worker, fence => #{root_generation => 1, seq => Seq}}}.

%% The action, resolved against the world: an input to feed, or a world
%% change with no input.
resolve({answer, _}, #{out := none}) ->
    skip;
resolve({answer, V}, #{out := Effect} = W) ->
    answer(Effect, V, W#{out := none});
resolve(observe, W) ->
    {snapshot(W), W};
resolve(observe_unknown, W) ->
    {{observed, #{root => unknown, worker => torn, fence => none}}, W};
resolve({worker, What}, #{root := #{state := live, slot_generation := G}, identity := Id} = W) ->
    Crc =
        case {What, Id} of
            {wrong_crc, _} -> 1;
            {_, {G, C}} -> C;
            _ -> 2
        end,
    Phase =
        case What of
            failed -> failed;
            _ -> ready
        end,
    {none, W#{worker := worker(G, Phase, Crc)}};
resolve({worker, _}, _W) ->
    skip;
resolve(fault, #{root := #{state := live, slot_generation := G}} = W) ->
    {none, bump(W#{root := #{state => stopped, slot_generation => G}})};
resolve(fault, _W) ->
    skip;
resolve(root_quarantine, #{root := #{state := S, slot_generation := G}} = W) when
    S =:= live; S =:= stopped
->
    %% Root's window filled: the slot is held quarantined at its generation.
    {none, bump(W#{root := #{state => quarantined, slot_generation => G}})};
resolve(root_quarantine, _W) ->
    skip;
resolve(foreign, #{root := #{state := S}} = W) when S =:= stopped; S =:= unset ->
    %% An incarnation nobody here started (a BEAM before a restart): live
    %% above every generation the life has seen.
    G = maps:get(seen_gens, W) + 5,
    {none,
        bump(W#{
            root := #{state => live, slot_generation => G}, worker := worker(G, ready, 7)
        })};
resolve(foreign, _W) ->
    skip;
resolve(gone, #{root := #{slot_generation := G}} = W) ->
    {none, bump(W#{root := #{state => gone, slot_generation => G}})};
resolve({intent, assign}, W) ->
    {{assign, workload_a}, W};
resolve({intent, adopt}, W) ->
    {{adopt, workload_a}, W};
resolve({intent, Other}, W) ->
    {Other, W};
resolve(drain_complete, #{life := L} = W) ->
    %% The dispatcher's word that the drain's gate opened, for the slot's
    %% generation (or a stale one, now and then, which changes nothing).
    {{drain_complete, chryso_slot_life:generation(L)}, W};
resolve({hung, Back}, #{life := L} = W) ->
    {{hung, chryso_slot_life:generation(L) - Back}, W};
resolve({stray, N}, W) ->
    {{root_reply, {?K, -N}, acted}, W};
resolve({tick, D}, #{now := Now} = W) ->
    {{tick, Now + D}, W#{now := Now + D}}.

worker(G, Phase, Crc) ->
    #{
        generation => G,
        phase => Phase,
        identity_crc => Crc,
        reason =>
            case Phase of
                failed -> journal;
                _ -> none
            end,
        progress => 0,
        heartbeat_ticks => 0,
        round_echo => 0
    }.

bump(#{seq := S} = W) -> W#{seq := S + 2}.

%% The device and Root answering one command. V 0..5 accepts, 6 asks for a
%% retry, 7 refuses, 8 is lost after acting, 9 lost before acting.
answer({commit, _, Ref, G, _}, V, #{root := Root, worker := Worker} = W) ->
    Above = G > maps:get(slot_generation, Root) andalso G > page_gen(Worker),
    Stopped = lists:member(maps:get(state, Root), [stopped, unset]),
    if
        V >= 7, V =/= 8 -> {{commit_refused, Ref, stale}, W};
        V =:= 8, Above, Stopped -> {{deadline, Ref}, W#{identity := {G, crc(G)}}};
        V =:= 8 -> {{deadline, Ref}, W};
        Above, Stopped -> {{committed, Ref, crc(G)}, W#{identity := {G, crc(G)}}};
        true -> {{commit_refused, Ref, not_stopped}, W}
    end;
answer({start, _, Ref, G, _}, V, #{root := Root, identity := Id} = W) ->
    Can =
        lists:member(maps:get(state, Root), [stopped, unset]) andalso
            G > maps:get(slot_generation, Root) andalso Id =:= {G, crc(G)},
    Started = bump(W#{
        root := #{state => live, slot_generation => G}, worker := worker(G, booting, crc(G))
    }),
    if
        V =:= 6 -> {{root_reply, Ref, retry}, W};
        V =:= 7 -> {{root_reply, Ref, {refused, not_stopped}}, W};
        V =:= 8, Can -> {{deadline, Ref}, Started};
        V >= 8 -> {{deadline, Ref}, W};
        Can -> {{root_reply, Ref, acted}, Started};
        true -> {{root_reply, Ref, acted}, W}
    end;
answer({reclaim, _, Ref, G, _}, V, #{root := Root} = W) ->
    Held = Root =:= #{state => quarantined, slot_generation => G},
    Back = bump(W#{root := #{state => stopped, slot_generation => G}}),
    if
        V =:= 6 -> {{root_reply, Ref, retry}, W};
        V =:= 8, Held -> {{deadline, Ref}, Back};
        V >= 8 -> {{deadline, Ref}, W};
        Held -> {{root_reply, Ref, acted}, Back};
        true -> {{root_reply, Ref, {refused, refused}}, W}
    end;
answer({Kind, _, Ref, _G}, V, W) when Kind =:= drain; Kind =:= abandon; Kind =:= settle ->
    case V of
        9 -> {{deadline, Ref}, W};
        _ -> {{answered, Ref}, W}
    end;
answer({stop, _, Ref, G, _}, V, #{root := Root} = W) ->
    Stopped = bump(W#{root := #{state => stopped, slot_generation => G}}),
    Live = maps:get(state, Root) =:= live andalso maps:get(slot_generation, Root) =:= G,
    if
        V =:= 6 -> {{root_reply, Ref, retry}, W};
        V >= 8, V =:= 8, Live -> {{deadline, Ref}, Stopped};
        V >= 8 -> {{deadline, Ref}, W};
        Live -> {{root_reply, Ref, acted}, Stopped};
        true -> {{root_reply, Ref, acted}, W}
    end.

page_gen(#{generation := G}) -> G;
page_gen(_) -> 0.

%% --- running and checking ---------------------------------------------------------

run(Config, Plan) ->
    lists:foldl(
        fun
            (_A, {error, _} = E) -> E;
            (A, W) -> act(A, W)
        end,
        world(Config),
        Plan
    ).

act(A, W) ->
    case resolve(A, W) of
        skip -> W;
        {none, W1} -> W1;
        {Input, W1} -> step(Input, W1)
    end.

step(Input, #{life := L0, effects := All, moves := Ms, steps := N} = W) ->
    {Effects, L1} = chryso_slot_life:step(Input, L0),
    Commands = [E || E <- Effects, element(1, E) =/= arm],
    Out =
        case Commands of
            [C] -> C;
            [] -> maps:get(out, W)
        end,
    %% Generations the life has read: only a snapshot shows it the world.
    Seen =
        case Input of
            {observed, _} ->
                lists:max([maps:get(seen_gens, W), root_g(W), page_gen(maps:get(worker, W))]);
            _ ->
                maps:get(seen_gens, W)
        end,
    W1 = W#{
        life := L1,
        out := Out,
        effects := All ++ [kind(E) || E <- Effects] ++
            [stop_hung || {stop, _, _, _, _} <- Effects, chryso_slot_life:phase(L1) =:= ready],
        moves := Ms ++ chryso_slot_life:moves(L1),
        steps := N + 1,
        seen_gens := Seen
    },
    {B1, Decision} = reference(chryso_slot_life:moves(L1), W),
    case check(Input, Effects, L0, L1, W, W1) ++ l3_window(L1, Decision) of
        [] ->
            W1#{seen_gens := max(Seen, max_commit(Effects)), reference := B1};
        Broken ->
            {error, {Broken, Input, Effects, chryso_slot_life:view(L0), chryso_slot_life:view(L1)}}
    end.

root_g(#{root := #{slot_generation := G}}) -> G.

%% An independent backoff fed the same failures (a fault or a timeout into
%% backoff) at the same clock, and a reclaim's reset: the retry time it
%% gives, `quarantined`, or `unchanged` when the step failed nothing.
reference(Moves, #{reference := B, now := Now}) ->
    lists:foldl(
        fun
            ({_, Event, backoff}, {Acc, _}) when Event =:= fault; Event =:= timeout ->
                case chryso_backoff:failed(?K, Now, Acc) of
                    {{retry_at, At}, Acc1} -> {Acc1, {retry_at, At}};
                    {quarantined, Acc1} -> {Acc1, quarantined}
                end;
            ({quarantined, reclaim, _}, {Acc, D}) ->
                {chryso_backoff:reset(?K, Acc), D};
            (_, Acc) ->
                Acc
        end,
        {B, unchanged},
        Moves
    ).

%% L3: the life holds exactly the reference's retry time.
l3_window(_L1, unchanged) ->
    [];
l3_window(L1, {retry_at, At}) ->
    case chryso_slot_life:view(L1) of
        #{phase := backoff, retry_at := At} -> [];
        %% Root quarantined it in the same step (law R3), or gave up.
        #{phase := P} when P =:= gone; P =:= quarantined -> [];
        _ -> [l3]
    end;
l3_window(L1, quarantined) ->
    case chryso_slot_life:phase(L1) of
        P when P =:= quarantined; P =:= gone -> [];
        _ -> [l3]
    end.

max_commit(Effects) -> lists:max([0 | [G || {commit, _, _, G, _} <- Effects]]).

kind({K, _, _, _, _}) -> K;
kind({K, _, _, _}) -> K;
kind({arm, _, _}) -> arm.

check(Input, Effects, L0, L1, W0, W1) ->
    Laws = [
        {l1, fun() -> l1(L0, L1) end},
        {l3, fun() -> l3(L0, L1) end},
        {l4, fun() -> l4(Input, Effects, L0, L1) end},
        {l5, fun() -> l5(L0, L1, W1) end},
        {l6, fun() -> l6(Input, Effects, L0, L1, W1) end},
        {l7, fun() -> l7(Input, Effects, L0) end},
        {l9, fun() -> l9(Input, Effects, L0) end},
        {g5, fun() -> g5(Effects, L0, L1) end},
        {f1, fun() -> f1(Effects, L0, L1) end},
        {h1, fun() -> h1(Input, Effects, L0, L1) end},
        {r1, fun() -> r1(Input, Effects, L0, L1, W0) end},
        {r3, fun() -> r3(L0, L1) end}
    ],
    [Law || {Law, F} <- Laws, not F()].

%% Every move is a row, and the moves chain from the old phase to the new.
l1(L0, L1) ->
    Moves = chryso_slot_life:moves(L1),
    Rows = chryso_slot_life:transitions(),
    lists:all(fun(M) -> lists:member(M, Rows) end, Moves) andalso
        chains(chryso_slot_life:phase(L0), Moves, chryso_slot_life:phase(L1)).

chains(From, [], To) -> From =:= To;
chains(From, [{From, _, Next} | Rest], To) -> chains(Next, Rest, To);
chains(_, _, _) -> false.

%% A retry is taken only once the backoff's retry time has come.
l3(L0, L1) ->
    case lists:keymember(retry, 2, chryso_slot_life:moves(L1)) of
        false ->
            true;
        true ->
            #{retry_at := At} = chryso_slot_life:view(L0),
            Now = clock(L1),
            is_integer(At) andalso Now >= At
    end.

clock(L) ->
    %% The life's clock is its own; the view does not show it, so the
    %% started_at of a retry (set to the clock) is the clock.
    maps:get(started_at, chryso_slot_life:view(L)).

l4(Input, Effects, L0, L1) ->
    P0 = chryso_slot_life:phase(L0),
    P1 = chryso_slot_life:phase(L1),
    Gone =
        P0 =/= gone orelse
            (Effects =:= [] andalso chryso_slot_life:view(L0) =:= chryso_slot_life:view(L1)),
    %% Out of quarantine only by the reclaim row (r3 holds when it may move).
    Quarantine =
        P0 =/= quarantined orelse P1 =:= quarantined orelse P1 =:= gone orelse
            (P1 =:= unassigned andalso
                lists:member({quarantined, reclaim, unassigned}, chryso_slot_life:moves(L1))),
    _ = Input,
    Owner =
        (P1 =/= gone andalso P1 =/= unassigned) orelse chryso_slot_life:owner(L1) =:= none,
    Gone andalso Quarantine andalso Owner.

%% Newly ready only on the join, as the world shows it now.
l5(L0, L1, #{root := Root, worker := Worker, identity := Id}) ->
    case {chryso_slot_life:phase(L0), chryso_slot_life:phase(L1)} of
        {starting, ready} ->
            G = chryso_slot_life:generation(L1),
            Root =:= #{state => live, slot_generation => G} andalso
                Id =:= {G, crc(G)} andalso
                maps:get(generation, Worker, none) =:= G andalso
                maps:get(phase, Worker, none) =:= ready andalso
                maps:get(identity_crc, Worker, none) =:= crc(G);
        _ ->
            true
    end.

%% A commit only above every generation seen and every earlier commit; a
%% START at the generation the life holds; a stray answer changes nothing.
l6(Input, Effects, L0, L1, #{seen_gens := Seen}) ->
    Commits = lists:all(
        fun
            ({commit, _, _, G, _}) -> G > Seen;
            (_) -> true
        end,
        Effects
    ),
    Starts = lists:all(
        fun
            ({start, _, _, G, _}) -> G =:= chryso_slot_life:generation(L1);
            (_) -> true
        end,
        Effects
    ),
    Stray =
        case Input of
            {root_reply, {?K, N}, _} when N < 0 ->
                Effects =:= [] andalso chryso_slot_life:view(L0) =:= chryso_slot_life:view(L1);
            _ ->
                true
        end,
    Commits andalso Starts andalso Stray.

%% No command goes out while one is out, unless this step's input answered
%% the one out (then the next may follow at once).
l7(Input, Effects, L0) ->
    Commands = [E || E <- Effects, element(1, E) =/= arm],
    length(Commands) =< 1 andalso
        case chryso_slot_life:out(L0) of
            none -> true;
            {_, Ref, _} -> Commands =:= [] orelse answers(Input, Ref)
        end.

%% G5: a drain completes only before its deadline; one past it moves to
%% stopping by timeout and tells the dispatcher to abandon before any STOP;
%% a slot back in unassigned has no owner.
g5(Effects, L0, L1) ->
    Moves = chryso_slot_life:moves(L1),
    #{drain_at := At} = chryso_slot_life:view(L0),
    #{now := Now} = chryso_slot_life:view(L1),
    Complete =
        not lists:member({draining, drain_complete, stopping}, Moves) orelse
            (is_integer(At) andalso Now < At),
    TimedOut =
        case lists:member({draining, timeout, stopping}, Moves) of
            true ->
                Commands = [E || E <- Effects, element(1, E) =/= arm],
                lists:all(fun(E) -> element(1, E) =/= stop end, Commands) andalso
                    maps:get(notify, chryso_slot_life:view(L1)) =/= drain;
            false ->
                true
        end,
    Owner =
        not lists:member({stopping, root_stopped, unassigned}, Moves) orelse
            chryso_slot_life:owner(L1) =:= none,
    Complete andalso TimedOut andalso Owner.

%% F1: a slot that faulted while serving asks the dispatcher to settle, and
%% commits or starts nothing while the settle is unanswered.
f1(Effects, L0, L1) ->
    Moves = chryso_slot_life:moves(L1),
    Served = [x || {From, fault, backoff} <- Moves, From =:= ready orelse From =:= draining],
    Asked =
        Served =:= [] orelse chryso_slot_life:phase(L1) =:= gone orelse
            maps:get(notify, chryso_slot_life:view(L1)) =:= settle orelse
            lists:keymember(settle, 1, Effects),
    Waiting =
        maps:get(notify, chryso_slot_life:view(L0)) =:= settle andalso
            maps:get(notify, chryso_slot_life:view(L1)) =:= settle,
    Quiet =
        not Waiting orelse
            [x || {K, _, _, _, _} <- Effects, K =:= commit orelse K =:= start] =:= [],
    Asked andalso Quiet.

%% H1: a hang report at a ready slot's generation may only send its STOP, and
%% any other report does exactly what an answer to nothing does. A slot that
%% served is faulted while its row is still live only when its page failed.
h1(Input, Effects, L0, L1) ->
    Report =
        case Input of
            {hung, G} ->
                {E2, L2} = chryso_slot_life:step({answered, stray}, L0),
                case {chryso_slot_life:phase(L0), chryso_slot_life:generation(L0)} of
                    {ready, G} ->
                        chryso_slot_life:moves(L1) =:= chryso_slot_life:moves(L2) andalso
                            [E || E <- Effects -- E2, element(1, E) =/= arm, not stops(E, G)] =:=
                                [];
                    _ ->
                        {Effects, chryso_slot_life:view(L1)} =:= {E2, chryso_slot_life:view(L2)}
                end;
            _ ->
                true
        end,
    #{root := Root, worker := Worker, gen := Gen} = chryso_slot_life:view(L1),
    Served = [x || {From, fault, backoff} <- chryso_slot_life:moves(L1), From =:= ready],
    Stopped =
        Served =:= [] orelse Root =/= #{state => live, slot_generation => Gen} orelse
            maps:get(phase, Worker, none) =:= failed,
    Report andalso Stopped.

stops({stop, _, _, G, _}, G) -> true;
stops(_, _) -> false.

%% R1: nothing is committed or started while the row the life last read
%% shows another incarnation live, and an unassigned slot that sees one live
%% stops it. Judged on the life's own read: a commit planned from an older
%% read is refused by the device unless Root holds the slot stopped.
r1(Input, Effects, L0, L1, _W0) ->
    Root = maps:get(root, chryso_slot_life:view(L1)),
    G = chryso_slot_life:generation(L1),
    Other =
        case Root of
            #{state := live, slot_generation := RG} -> RG =/= G;
            _ -> false
        end,
    Blind =
        not Other orelse [x || {K, _, _, _, _} <- Effects, K =:= commit orelse K =:= start] =:= [],
    Stops =
        case {Input, chryso_slot_life:phase(L1), chryso_slot_life:out(L0), Root} of
            {{observed, #{fence := F}}, unassigned, none, #{state := live, slot_generation := RG2}} when
                F =/= none
            ->
                [x || {stop, _, _, SG, _} <- Effects, SG =:= RG2] =/= [];
            _ ->
                true
        end,
    Blind andalso Stops.

%% R3: into quarantined only with Root's row quarantined, out only once it
%% is not, both as the life last read the row.
r3(L0, L1) ->
    Moves = chryso_slot_life:moves(L1),
    RowNow = maps:get(root, chryso_slot_life:view(L1)),
    Held =
        case RowNow of
            #{state := quarantined} -> true;
            _ -> false
        end,
    In = not lists:keymember(quarantined, 3, Moves) orelse Held,
    Out =
        chryso_slot_life:phase(L0) =/= quarantined orelse
            not lists:member({quarantined, reclaim, unassigned}, Moves) orelse not Held,
    In andalso Out.

%% L9: a step whose input answered the command out plans no command.
l9(Input, Effects, L0) ->
    case chryso_slot_life:out(L0) of
        {_, Ref, _} ->
            not answers(Input, Ref) orelse [E || E <- Effects, element(1, E) =/= arm] =:= [];
        none ->
            true
    end.

answers({committed, Ref, _}, Ref) -> true;
answers({commit_refused, Ref, _}, Ref) -> true;
answers({root_reply, Ref, _}, Ref) -> true;
answers({deadline, Ref}, Ref) -> true;
answers({answered, Ref}, Ref) -> true;
answers(_, _) -> false.

%% --- properties -------------------------------------------------------------------

prop_life_laws() ->
    ?FORALL(
        {Config, Plan},
        {config(), plan()},
        case run(Config, Plan) of
            {error, Why} ->
                ?WHENFAIL(io:format("~p~n", [Why]), false);
            #{life := L} ->
                aggregate([chryso_slot_life:phase(L)], true)
        end
    ).

prop_every_move_is_reached() ->
    proper:numtests(
        1,
        ?FORALL(
            Batch,
            vector(400, {config(), resize(60, plan())}),
            begin
                {Moves, Kinds} = lists:foldl(
                    fun({C, P}, {Ms, Ks}) ->
                        case run(C, P) of
                            #{effects := E, moves := M} -> {Ms ++ M, Ks ++ E};
                            _ -> {Ms, Ks}
                        end
                    end,
                    {[], []},
                    Batch
                ),
                Missing =
                    (chryso_slot_life:transitions() -- Moves) ++
                        ([commit, start, stop, stop_hung, reclaim, settle, arm] -- Kinds),
                ?WHENFAIL(io:format("never reached: ~p~n", [lists:usort(Missing)]), Missing =:= [])
            end
        )
    ).

-module(chryso_slot_life).
-moduledoc """
One pool slot's lifecycle as a value (B6.8): which workload owns the slot,
which generation it runs, and which phase of the ABI's `SlotPhase` it is
in. It is a Mealy machine. `step/2` takes one input and answers the
effects to perform and the new value. `chryso_slot_fleet` holds one per
slot, so a slot never reads a sibling.

| Input | From |
|---|---|
| `{tick, Now}` | the engine's clock (milliseconds) |
| `{observed, #{root, worker, fence}}` | one pool snapshot: Root's row for the slot, the worker's page facts, Root's fence |
| `{assign, Workload}`, `release`, `reclaim` | admitted intents |
| `{adopt, Workload}` | a restarted fleet's first snapshot: the workload the slot was running |
| `{committed, Ref, Crc}`, `{commit_refused, Ref, Why}` | the port's answer to a commit, with the identity's CRC |
| `{root_reply, Ref, acted \\| retry \\| {refused, Why}}` | Root's answer to a START or STOP |
| `{deadline, Ref}` | a command's deadline passed with no answer |
| `{hung, G}` | the pool operator's word that the worker at generation `G` hangs |

Effects: `{commit, K, Ref, G, Workload}`, `{start, K, Ref, G, Fence}`,
`{stop, K, Ref, G, Fence}`, `{reclaim, K, Ref, G, Fence}`, `{drain | abandon
| settle, K, Ref, G}` and `{arm, Ref, At}`.

Planning is level-triggered, as a Kubernetes controller reconciles: every
step derives the next command from what the latest snapshot shows, so a
lost reply needs no special case. In `starting`, an incarnation still live
at an older generation is stopped first, then the identity is committed at
the slot's new generation, then Root is asked to `START_SLOT` it while its
row is still stopped below that generation. A commit whose outcome is
unknown (lost, or refused) is redone at a fresh generation, since the
device may have taken it; a lost START or STOP is planned again from the
next snapshot, and Root refuses a duplicate. A START refused for good is a
fault.

The slot is `ready` only on the join (law L5): Root's row live at the
slot's generation and the worker's page `initialized` there under the CRC
the BEAM committed (`chryso_slot_observe`). Root's acceptance of START is
never readiness. A fault is Root's row leaving `live` at the generation
(the worker faulted and Root holds it stopped), or the page `failed`; it
backs off through `chryso_backoff`, which only paces retries here. A fault of
a slot that served work (ready or draining) first tells the dispatcher to
settle what it holds at the faulted generation, and no newer generation is
committed until it answers or `settle_deadline_ms` passes (law F1); past the
deadline the dispatcher's own move to the newer generation answers what is
left, `unknown` in flight. Root decides quarantine (law R3): the slot is
`quarantined` once Root's row is, never from a count of its own, so a
quarantine survives a BEAM restart. `reclaim` sends RECLAIM_SLOT at the
quarantined generation, fenced like a START, and the slot is `unassigned`
once Root's row shows it stopped again. Root's row `gone` ends it.

A restarted fleet builds its slots from nothing, so each slot is told the
workload its last commit named (`{adopt, Workload}`, from the identity
page) when Root's row shows that commit live or quarantined. It then starts
as an assignment does: the live old incarnation is STOPped before anything
is committed, and the new generation is above every one seen (law R1). An
unassigned slot whose row is live runs an incarnation nobody owns, and is
STOPped too. A ready slot whose worker hangs is STOPped at its generation, and
nothing else changes until Root's row shows it stopped: that is the fault, so
its requests are settled only once its worker can act on none of them (law
H1). A draining slot that hangs has its drain deadline. A release moves a ready slot to
`draining` and tells the dispatcher to drain it (B6.9). The dispatcher
answers `{drain_complete, G}` only once its gate opens (`chryso_drain`),
and the slot moves to `stopping`. A drain past its deadline moves to
`stopping` too, by timeout, after telling the dispatcher to abandon what it
still holds (every such request answers `unknown`, never success). In
`stopping` the slot STOPs its generation until Root's row shows it stopped
there, then returns to `unassigned` with no owner. `staging` is a row of the
table this module does not take yet.

Laws (`prop_slot_life`), each with the planted defect that breaks it:

- L1: every phase move is a row of the ABI's `slot_transitions` under the
  event that caused it (backoff to starting without `retry`)
- L3: a retry waits exactly until `chryso_backoff` says, never earlier
  (the retry taken at the failure)
- L4: `gone` absorbs every input, `quarantined` leaves only by `reclaim`,
  and a gone or reclaimed slot has no owner (reclaim accepted from
  backoff)
- L5: the slot reads `ready` only when Root's row is live at its generation
  and the page is initialized there under its CRC (ready on START acted)
- L6: a commit goes out only at a generation above every one the slot has
  seen, a START names the committed generation, and an answer naming any
  other reference changes nothing (an old START's reply accepted)
- L7: at most one command is out at a time (a second command before the
  first is answered)
- L9: after any answer the slot waits for a new snapshot before its next
  command, so commands are paced by reads and a refusal never loops (the
  wait dropped)
- F1: a slot faulted while ready or draining commits no newer generation
  before the dispatcher answered its settle or the settle deadline passed
  (the commit planned at once)
- R1: no commit or START goes to a slot while Root's row shows an
  incarnation other than the committed one live (the stop of an unowned
  incarnation skipped)
- H1: a hang report stops a ready slot at the reported generation and does
  nothing else: no phase moves and nothing is settled while the worker may
  still run, and a report for another generation or phase changes nothing
  (the report taken as a fault at once)
- R3: the slot moves to `quarantined` only when Root's row is quarantined,
  and leaves only once it is not (the backoff's own quarantine kept)
""".

-export([
    new/3, step/2, absorb/2, plan/1, phase/1, owner/1, generation/1, out/1, wake/1, view/1, moves/1
]).
-export([transitions/0]).
-export_type([life/0, input/0, effect/0, config/0, phase/0, fence/0, out/0]).

-doc "The phases this module can be in: `SlotPhase` but for `staging`.".
-type phase() :: unassigned | starting | ready | draining | stopping | backoff | quarantined | gone.

-doc "Root's fence for a command: the generation and status sequence it was planned from.".
-type fence() :: #{root_generation := non_neg_integer(), seq := non_neg_integer()}.

-doc "A slot's settings: how long a start may take, a command's deadline, its backoff.".
-type config() :: #{
    start_deadline_ms := pos_integer(),
    command_ms := pos_integer(),
    backoff := chryso_backoff:config(),
    %% How long a drain may take before the slot is fenced (default 30 s).
    drain_deadline_ms => pos_integer(),
    %% How long a faulted slot waits for the dispatcher's settle (default 5 s).
    settle_deadline_ms => pos_integer()
}.

-doc "One input.".
-type input() ::
    {tick, non_neg_integer()}
    | {observed, #{root := term(), worker := term(), fence := none | fence()}}
    | {assign, term()}
    | {adopt, term()}
    | release
    | reclaim
    | {committed, term(), non_neg_integer()}
    | {commit_refused, term(), atom()}
    | {root_reply, term(), acted | retry | {refused, atom()}}
    | {answered, term()}
    | {drain_complete, pos_integer()}
    | {hung, pos_integer()}
    | {deadline, term()}.

-doc "One effect.".
-type effect() ::
    {commit, non_neg_integer(), term(), pos_integer(), term()}
    | {start, non_neg_integer(), term(), pos_integer(), fence()}
    | {stop, non_neg_integer(), term(), pos_integer(), fence()}
    | {reclaim, non_neg_integer(), term(), pos_integer(), fence()}
    | {drain | abandon | settle, non_neg_integer(), term(), pos_integer()}
    | {arm, term(), integer()}.

-doc "The command out: its kind, reference and generation, or `none`.".
-type out() ::
    none | {commit | start | stop | reclaim | drain | abandon | settle, term(), pos_integer()}.

-doc "One slot's lifecycle.".
-opaque life() :: #{
    slot := non_neg_integer(),
    config := config(),
    now := non_neg_integer(),
    phase := phase(),
    owner := none | term(),
    gen := non_neg_integer(),
    crc := none | non_neg_integer(),
    out := out(),
    refs := non_neg_integer(),
    root := term(),
    worker := term(),
    fence := none | fence(),
    started_at := non_neg_integer(),
    await := boolean(),
    drain_at := none | integer(),
    notify := none | drain | abandon | settle,
    settle_at := none | integer(),
    reclaim := boolean(),
    %% The worker at `gen` hangs, so the slot is to be stopped.
    hung := boolean(),
    %% When the slot last became ready; `started_at` is when that start began.
    ready_at := none | non_neg_integer(),
    retry_at := none | integer(),
    backoff := chryso_backoff:backoff(),
    moves := [{phase(), atom(), phase()}]
}.

-doc "An unassigned slot `K` with `Config`.".
-spec new(non_neg_integer(), config(), non_neg_integer()) -> life().
new(K, #{start_deadline_ms := D, command_ms := C, backoff := BC} = Config, Now) when
    is_integer(K), K >= 0, is_integer(D), D > 0, is_integer(C), C > 0
->
    %% The backoff paces retries only: quarantine is Root's (law R3).
    {ok, B} = chryso_backoff:new(BC#{budget => infinity}),
    #{
        slot => K,
        config => Config,
        now => Now,
        phase => unassigned,
        owner => none,
        gen => 0,
        crc => none,
        out => none,
        refs => 0,
        root => unknown,
        worker => unknown,
        fence => none,
        started_at => Now,
        await => false,
        drain_at => none,
        notify => none,
        settle_at => none,
        reclaim => false,
        hung => false,
        ready_at => none,
        retry_at => none,
        backoff => B,
        moves => []
    }.

-doc """
Absorb one input, then plan. The effects to perform, in order, and the new
value. A `gone` slot absorbs everything.
""".
-spec step(input(), life()) -> {[effect()], life()}.
step(Input, L) ->
    plan(absorb(Input, L)).

-doc """
Absorb one input and judge the snapshot and the clock, with no effects:
the phase moves, `plan/1` then sends what they call for. `step/2` is the
two in order.
""".
-spec absorb(input(), life()) -> life().
absorb(_Input, #{phase := gone} = L) ->
    L#{moves := []};
absorb(Input, L0) ->
    judge(take(Input, L0#{moves := []})).

-doc "The phase.".
-spec phase(life()) -> phase().
phase(#{phase := P}) -> P.

-doc "The workload that owns the slot, or `none`.".
-spec owner(life()) -> none | term().
owner(#{owner := O}) -> O.

-doc "The generation the slot runs or is starting, 0 before its first.".
-spec generation(life()) -> non_neg_integer().
generation(#{gen := G}) -> G.

-doc "The command out, or `none`.".
-spec out(life()) -> out().
out(#{out := O}) -> O.

-doc "The phase moves the last step took, in order.".
-spec moves(life()) -> [{phase(), atom(), phase()}].
moves(#{moves := Ms}) -> lists:reverse(Ms).

-doc "When the slot next needs a tick: its retry or its start deadline, or none.".
-spec wake(life()) -> none | integer().
wake(#{phase := backoff, notify := settle, settle_at := S}) when is_integer(S) ->
    S;
wake(#{phase := backoff, retry_at := At}) when is_integer(At) ->
    At;
wake(#{phase := starting, started_at := S, config := #{start_deadline_ms := D}}) ->
    S + D;
wake(#{phase := draining, drain_at := At}) when is_integer(At) ->
    At;
wake(_) ->
    none.

-doc "The one observation of a slot, for laws and status.".
-spec view(life()) -> map().
view(L) ->
    maps:with(
        [
            slot,
            phase,
            owner,
            gen,
            crc,
            out,
            root,
            worker,
            retry_at,
            started_at,
            drain_at,
            notify,
            settle_at,
            reclaim,
            hung,
            ready_at,
            now
        ],
        L
    ).

-doc """
The `SlotPhase` rows this module takes, as `{From, Event, To}`: the ABI's
`slot_transitions` but for the rows through `staging`.
""".
-spec transitions() -> [{atom(), atom(), atom()}].
transitions() ->
    [
        {unassigned, assign, starting},
        {starting, matching_readiness, ready},
        {ready, scale_down, draining},
        {starting, timeout, backoff},
        {starting, fault, backoff},
        {ready, fault, backoff},
        {draining, fault, backoff},
        {draining, drain_complete, stopping},
        {draining, timeout, stopping},
        {stopping, root_stopped, unassigned},
        {backoff, retry, starting},
        {backoff, window_exhausted, quarantined},
        {quarantined, reclaim, unassigned},
        {backoff, lifetime_exhausted, gone},
        {quarantined, lifetime_exhausted, gone}
    ].

%% --- absorbing ------------------------------------------------------------------

take({tick, Now}, #{now := Then} = L) ->
    L#{now := max(Now, Then)};
take({observed, #{root := Root, worker := Worker, fence := Fence}}, L) ->
    L#{root := Root, worker := Worker, fence := Fence, await := false};
take({assign, Workload}, #{phase := unassigned} = L) ->
    begin_start(move(assign, starting, L#{owner := Workload}));
take({adopt, Workload}, #{phase := unassigned} = L) ->
    %% A restarted fleet's slot: started as an assignment is, so the live
    %% old incarnation is stopped before any commit (law R1).
    begin_start(move(assign, starting, L#{owner := Workload}));
take(release, #{phase := ready, now := Now, config := C} = L) ->
    D = maps:get(drain_deadline_ms, C, 30000),
    move(scale_down, draining, L#{drain_at := Now + D, notify := drain});
take({drain_complete, G}, #{phase := draining, gen := G} = L) ->
    move(drain_complete, stopping, L#{drain_at := none});
take({hung, G}, #{phase := ready, gen := G} = L) ->
    L#{hung := true};
take(reclaim, #{phase := quarantined} = L) ->
    %% RECLAIM_SLOT goes to Root; the slot leaves quarantine when Root's
    %% row does (law R3).
    L#{reclaim := true};
take({committed, Ref, Crc}, #{out := {commit, Ref, G}, gen := G} = L) ->
    L#{out := none, crc := Crc, await := true};
take({commit_refused, Ref, not_stopped}, #{out := {commit, Ref, _}} = L) ->
    %% Nothing was committed: the same generation once Root holds it stopped.
    L#{out := none, await := true};
take({commit_refused, Ref, _Why}, #{out := {commit, Ref, _}} = L) ->
    fresh_generation(L#{out := none, await := true});
take({root_reply, Ref, {refused, _Why}}, #{out := {start, Ref, _}, phase := starting} = L) ->
    %% Refused for good while starting: a fault. A start still out after
    %% its slot backed off is only answered.
    fault(L#{out := none, await := true});
take({answered, Ref}, #{out := {Kind, Ref, _}, notify := Kind} = L) ->
    L#{out := none, notify := none, settle_at := none, await := true};
take({answered, Ref}, #{out := {_, Ref, _}} = L) ->
    %% The answer to a notice another one has since replaced.
    L#{out := none, await := true};
take({root_reply, Ref, _Class}, #{out := {_, Ref, _}} = L) ->
    L#{out := none, await := true};
take({deadline, Ref}, #{out := {commit, Ref, _}} = L) ->
    fresh_generation(L#{out := none, await := true});
take({deadline, Ref}, #{out := {_, Ref, _}} = L) ->
    L#{out := none, await := true};
take(_Input, L) ->
    %% An intent the phase does not take, or an answer naming another
    %% reference: nothing changes.
    L.

%% A fresh attempt: a generation above every one seen, nothing committed.
begin_start(#{now := Now} = L) ->
    fresh_generation(L#{started_at := Now}).

fresh_generation(#{gen := G, root := Root, worker := Worker} = L) ->
    Seen = lists:max([G, root_gen(Root), worker_gen(Worker)]),
    L#{gen := Seen + 1, crc := none}.

root_gen(#{slot_generation := G}) -> G;
root_gen(_) -> 0.

worker_gen(#{generation := G}) when is_integer(G) -> G;
worker_gen(_) -> 0.

move(Event, unassigned, #{phase := From, moves := Ms} = L) ->
    %% Nothing is left to tell the dispatcher about: a notice still pending
    %% names a generation that no longer runs, and would hold back the next
    %% command (the stop of an incarnation nobody owns, law R1).
    L#{
        phase := unassigned,
        moves := [{From, Event, unassigned} | Ms],
        hung := false,
        notify := none,
        settle_at := none,
        drain_at := none
    };
move(Event, To, #{phase := From, moves := Ms} = L) ->
    L#{phase := To, moves := [{From, Event, To} | Ms], hung := false}.

%% --- judging the latest snapshot and the clock -----------------------------------

judge(#{phase := P, root := #{state := gone}} = L) when
    P =:= starting; P =:= ready; P =:= draining
->
    judge(fault(L));
judge(#{phase := P, root := #{state := gone}} = L) when P =:= backoff; P =:= quarantined ->
    move(lifetime_exhausted, gone, L#{owner := none, retry_at := none});
judge(#{phase := P, root := #{state := quarantined}} = L) when
    P =:= starting; P =:= ready; P =:= draining
->
    %% Root quarantined the slot: a fault, which back_off/2 carries on to
    %% quarantined.
    fault(L);
judge(#{phase := backoff, root := #{state := quarantined}} = L) ->
    quarantine(L);
judge(#{phase := quarantined, root := #{state := State}, slot := K, backoff := B} = L) when
    State =:= stopped; State =:= unset
->
    %% Root no longer holds the quarantine: reclaimed, by this slot's
    %% command or another's.
    move(reclaim, unassigned, L#{
        owner := none,
        crc := none,
        reclaim := false,
        backoff := chryso_backoff:reset(K, B),
        retry_at := none
    });
judge(#{phase := starting} = L) ->
    judge_starting(lift(L));
judge(#{phase := draining, drain_at := At, now := Now} = L) when is_integer(At), Now >= At ->
    %% Past its deadline: not drained. Fence the generation (law G5).
    move(timeout, stopping, L#{drain_at := none, notify := abandon});
judge(#{phase := stopping, root := #{state := State, slot_generation := G}, gen := G} = L) when
    State =:= stopped; State =:= gone
->
    move(root_stopped, unassigned, L#{owner := none, crc := none});
judge(#{phase := P} = L) when P =:= ready; P =:= draining ->
    case serving(L) of
        true -> L;
        false -> fault(L)
    end;
judge(#{phase := backoff, notify := settle, settle_at := At, now := Now} = L) when
    is_integer(At), Now >= At
->
    %% No settle answer in time: the slot goes on, and the dispatcher's move
    %% to the newer generation answers what it still holds (law F1).
    judge(L#{notify := none, settle_at := none});
judge(#{phase := backoff, notify := settle} = L) ->
    %% A retry waits for the settle, so no newer generation is committed
    %% while the dispatcher still answers the faulted one.
    L;
judge(#{phase := backoff, retry_at := At, now := Now} = L) when is_integer(At), Now >= At ->
    begin_start(move(retry, starting, L#{retry_at := none}));
judge(L) ->
    L.

%% Nothing committed yet, and a read shows a generation at or above the one
%% chosen (it was chosen before that read): choose above it, so a commit
%% always goes out above every generation seen (law L6).
lift(#{crc := none, out := none, gen := G, root := Root, worker := Worker} = L) ->
    case G =< max(root_gen(Root), worker_gen(Worker)) of
        true -> fresh_generation(L);
        false -> L
    end;
lift(L) ->
    L.

judge_starting(L) ->
    case conditions(L) of
        #{initialized := true} ->
            %% The start-to-ready time is the measurement B6.11 records.
            #{now := Now} = L,
            move(matching_readiness, ready, L#{ready_at := Now});
        #{failed := true} ->
            fault(L);
        _ ->
            starting_clock(L)
    end.

%% Started at the slot's generation and then lost it: Root holds the slot
%% stopped at that generation (the worker faulted). A row still below the
%% generation is a start not yet made, and waits for its deadline.
starting_clock(#{now := Now, started_at := S, config := #{start_deadline_ms := D}} = L) ->
    case {L, Now >= S + D} of
        {#{root := #{state := stopped, slot_generation := G}, gen := G, crc := C}, _} when
            C =/= none
        ->
            fault(L);
        {_, true} ->
            back_off(timeout, L);
        _ ->
            L
    end.

%% Root's row live at the generation, and the page not failed there.
serving(#{root := #{state := live, slot_generation := G}, gen := G} = L) ->
    maps:get(failed, conditions(L)) =/= true;
serving(#{root := unknown}) ->
    %% Unknown is never read as a fault: it waits for a readable snapshot.
    true;
serving(_) ->
    false.

conditions(#{root := Root, worker := Worker, gen := G, crc := Crc}) ->
    Want =
        case Crc of
            none -> none;
            _ -> #{generation => G, identity_crc => Crc}
        end,
    Conds = chryso_slot_observe:conditions(#{root => Root, worker => Worker, want => Want}),
    #{initialized => truth(maps:get(initialized, Conds)), failed => truth(maps:get(failed, Conds))}.

%% A condition is its truth and the generation it describes.
truth({S, _Generation}) -> S.

fault(L) ->
    back_off(fault, L).

back_off(Event, #{slot := K, now := Now, backoff := B, phase := From} = L0) ->
    L1 = move(Event, backoff, L0),
    %% A slot that served work tells the dispatcher to settle it first.
    L =
        case Event =:= fault andalso (From =:= ready orelse From =:= draining) of
            true ->
                #{config := C} = L1,
                D = maps:get(settle_deadline_ms, C, 5000),
                L1#{notify := settle, settle_at := Now + D, drain_at := none};
            false ->
                L1
        end,
    L2 =
        case chryso_backoff:failed(K, Now, B) of
            {{retry_at, At}, B1} -> L#{backoff := B1, retry_at := At};
            %% Not reached: the budget is infinity (new/3).
            {quarantined, B1} -> L#{backoff := B1, retry_at := Now}
        end,
    case L2 of
        #{root := #{state := quarantined}} -> quarantine(L2);
        _ -> L2
    end.

quarantine(L) ->
    move(window_exhausted, quarantined, L#{retry_at := none, reclaim := false}).

%% --- planning -------------------------------------------------------------------

-doc """
The one command the latest snapshot calls for, with its deadline, or
nothing while a command is out.
""".
-spec plan(life()) -> {[effect()], life()}.
plan(#{phase := gone} = L) ->
    {[], L};
plan(#{await := true} = L) ->
    %% An answer came in since the last snapshot: the next command is
    %% planned from what the next snapshot shows.
    {[], L};
plan(#{out := none} = L) ->
    case want(L) of
        none -> {[], L};
        Command -> send(Command, L)
    end;
plan(L) ->
    {[], L}.

%% The one command the snapshot calls for, or none. Only a known row and
%% fence plan a command: nothing is decided blind.
want(#{notify := Kind, gen := G}) when Kind =/= none ->
    %% The dispatcher is told first: to drain, or to abandon what it holds.
    {Kind, G};
want(#{fence := none}) ->
    none;
want(#{phase := quarantined, reclaim := true, root := #{state := quarantined, slot_generation := G}}) ->
    {reclaim, G};
want(#{phase := unassigned, root := #{state := live, slot_generation := Old}}) ->
    %% An incarnation nobody owns: stopped before the slot is used (law R1).
    {stop, Old};
want(#{root := #{state := live, slot_generation := Old}, gen := G} = L) when Old =/= G ->
    %% An older incarnation still runs: stop it before anything else.
    case phase(L) of
        P when P =:= starting; P =:= backoff; P =:= quarantined -> {stop, Old};
        _ -> none
    end;
want(#{phase := P, root := #{state := live, slot_generation := G}, gen := G}) when
    P =:= backoff; P =:= stopping
->
    {stop, G};
want(#{phase := ready, hung := true, root := #{state := live, slot_generation := G}, gen := G}) ->
    {stop, G};
want(#{phase := quarantined, root := #{state := live, slot_generation := G}, gen := G}) ->
    {stop, G};
want(#{phase := starting, crc := none, root := #{state := State}, gen := G}) when
    State =:= stopped; State =:= unset
->
    {commit, G};
want(#{phase := starting, crc := Crc, root := #{state := State, slot_generation := Old}, gen := G}) when
    Crc =/= none, State =:= stopped orelse State =:= unset, Old < G
->
    {start, G};
want(_) ->
    none.

send({Kind, G}, #{slot := K, refs := N, now := Now, owner := Owner, fence := Fence} = L) ->
    #{config := #{command_ms := Ms}} = L,
    Ref = {K, N + 1},
    Effect =
        case Kind of
            commit -> {commit, K, Ref, G, Owner};
            start -> {start, K, Ref, G, Fence};
            stop -> {stop, K, Ref, G, Fence};
            reclaim -> {reclaim, K, Ref, G, Fence};
            drain -> {drain, K, Ref, G};
            abandon -> {abandon, K, Ref, G};
            settle -> {settle, K, Ref, G}
        end,
    {[Effect, {arm, Ref, Now + Ms}], L#{refs := N + 1, out := {Kind, Ref, G}}}.

-module(chryso_dispatch_core).
-moduledoc """
The pool dispatcher as a value (B6.6 and B6.7): the one owner of every
slot's `chryso_request` ledger, the admission gate (`chryso_admit`) and the
routing choice (`chryso_route`). It is a Mealy machine: `step/2` takes one
input and answers the effects to perform, in order, and the new model. The
OTP shell (`chryso_dispatch`) performs them and feeds the answers back, so
no process, clock or device is reached from here, and a log of inputs
replays to the same effects (`replay/2`).

Inputs carry the caller's clock (`Now`, monotonic milliseconds):

| Input | From |
|---|---|
| `{submit, Id, Class, Request, Deadline, Now}` | a caller; `Id` is the shell's, strictly increasing |
| `{cancel, Id}` | a caller |
| `{routes, Routes}` | the pool's readiness (`chryso_route:route()` per deployed slot) |
| `{published, K, G, Id, Answer}` | the port's answer to a `publish` effect |
| `{probed, K, G, Answer}` | the port's answer to a `hint` effect |
| `{acked, K, G, Answer}` | the port's answer to an `ack` effect |
| `{window, K, Window}` | slot `K`'s completion window from one port read |
| `{deadline, Id, Now}` | a deadline the shell armed for `Id` passed |
| `{tick, Now}` | the shell's tick: retries a held slot |
| `{drain, K, G}`, `{abandon, K, G}` | the slot lifecycle: drain slot `K`, or fence what it holds |
| `{settle, K, G}` | the slot lifecycle: slot `K` faulted at `G` and Root holds it stopped |
| `{settle_window, K, G, Window}` | slot `K`'s window from the read a settle asked for |

Effects: `{reply, Id, Answer}`, `{publish, K, G, Entry}`, `{hint, K, G}`,
`{ack, K, G, Seq}`, `{deadline, Id, At}`, `{drained, K, G}`,
`{settle_read, K, G}` (a completions read issued now, answered as
`settle_window`) and `{settled, K, G}`.

**Fault recovery (B6.10).** A settle is decided from one completions read
issued after the fault was known, so the worker it reads is stopped and its
`request_ack` final. The worker publishes its ack before any effect of an
entry (W1), so each request of the slot at `G` answers by where it stood
(law F2): a completion in the read gives its result; one taken by the final
ack and not completed may have run, `unknown`; one published past the ack
never ran (`chryso_request:withdraw/2`), and one still queued never left,
both `{retry, moved}`. A publish whose answer the port lost may or may not
be in the journal, so it is taken as published at the next sequence, and
the ack decides it the same way. Nothing is success without a completion
at `G`. The slot then stays closed until the routes move it.

A slot has at most one port command of each kind out (a publish or a hint
probing a lost publish, and an ack), so journal sequences are known exactly.
A publish the port reports `lost` may or may not have happened; the core
asks for a HINT, whose answer carries the request head, and the head tells
which: one past the last known sequence means it was published there. A
journal answered `full` is not published to again until the worker's
`request_ack` moves past the ack the device judged. Work is published with
no worker deadline (the worker's counter is not this clock): the core
enforces the deadline itself, settling a queued request `expired` and
asking a CANCEL for one in flight.

A route records the generation a request was placed at. When the routes
show a slot at a newer generation, the slot's new occupant may run other
work, so the queued requests settle as `{retry, moved}` (known unpublished,
safe to resubmit) and those in flight as `unknown` (`chryso_request:lose/2`);
answers still out for the old generation are ignored. A slot that only
drops out of the routes keeps its ledger: absence is not loss.

Answers to a caller: `{ok, Result}`, `{failed, Status, Result}`, `expired`,
`cancelled`, `unknown`, `{busy, rate | full}`, `{rejected, noslot | expired
| stale}` and `{retry, moved}`.

Laws (`prop_dispatch_core`), each with the planted defect that breaks it:

- D1 accounting: the gate's `offered = admitted + rate + noslot + full +
  expired`, and `admitted` equals the requests the ledgers took (an
  expired submit counted as admitted)
- D2 routing: a request is published only to the slot and generation it was
  routed to, which had a route of its class (a publish after a move going
  to the new generation)
- D3 a reply follows its ledger transition: a reply to an admitted request
  names the terminal state its ledger holds after the same step, and comes
  once (a duplicate completion answered again)
- every request a ledger holds is waiting exactly when it is not terminal
  (a request settled by a move left unanswered; a request kept waiting
  after its reply)
- at most one publish or hint, and one ack, out per slot (a second
  publish before the first answered)
- a request is never published after its deadline (the deadline check
  before publishing dropped)
- replay: folding `step/2` over the logged inputs gives the logged effects
  (an effect taken from the shell's state instead of the input)
- F2 terminality: after a settle, a request answers success only with a
  completion at its generation, `{retry, moved}` only if the worker's final
  ack never reached it, and every request of the slot is answered (an
  accepted request answered `{retry, moved}`; a lost publish answered
  `{retry, moved}`)
- F3 old effects inert: a window at a generation no ledger follows answers
  nothing (the generation not compared on a window)
- R2 no route before fence: work is published to a slot only at the
  generation its route names (the D2 law, across resets)
""".

-export([new/2, step/2, replay/2, view/1, pending/1, in_flight/1, stats/2]).
-export_type([model/0, input/0, effect/0, answer/0, config/0, request/0]).

-doc "The dispatcher's bounds and rate.".
-type config() :: #{
    slot_max := pos_integer(),
    keep := non_neg_integer(),
    burst := non_neg_integer(),
    window := non_neg_integer()
}.

-doc "What a caller asks a worker to run.".
-type request() :: #{workload := non_neg_integer(), payload := binary()}.

-doc "What a caller is answered, once.".
-type answer() ::
    {ok, binary()}
    | {failed, atom() | non_neg_integer(), binary()}
    | expired
    | cancelled
    | unknown
    | {busy, rate | full}
    | {rejected, noslot | expired | stale}
    | {retry, moved | draining}.

-doc "One input.".
-type input() ::
    {submit, pos_integer(), chryso_route:class(), request(), non_neg_integer(), non_neg_integer()}
    | {cancel, pos_integer()}
    | {routes, [chryso_route:route()]}
    | {drain, non_neg_integer(), pos_integer()}
    | {abandon, non_neg_integer(), pos_integer()}
    | {published, non_neg_integer(), pos_integer(), pos_integer(), term()}
    | {probed, non_neg_integer(), pos_integer(), term()}
    | {acked, non_neg_integer(), pos_integer(), term()}
    | {window, non_neg_integer(), term()}
    | {settle, non_neg_integer(), pos_integer()}
    | {settle_window, non_neg_integer(), pos_integer(), term()}
    | {deadline, pos_integer(), non_neg_integer()}
    | {tick, non_neg_integer()}.

-doc "One effect.".
-type effect() ::
    {reply, pos_integer(), answer()}
    | {publish, non_neg_integer(), pos_integer(), map()}
    | {hint, non_neg_integer(), pos_integer()}
    | {ack, non_neg_integer(), pos_integer(), pos_integer()}
    | {deadline, pos_integer(), non_neg_integer()}
    | {drained, non_neg_integer(), pos_integer()}
    | {settle_read, non_neg_integer(), pos_integer()}
    | {settled, non_neg_integer(), pos_integer()}.

%% A slot's port command out: a publish of work or a cancel, or a hint
%% probing one the port lost (`retry` once a probe itself failed).
-type out() ::
    none
    | {publish, work | cancel, pos_integer()}
    | {probe, work | cancel, pos_integer()}
    | {retry, work | cancel, pos_integer()}
    %% Refused at this generation: nothing more is published until the
    %% routes move the slot.
    | {held, work | cancel, pos_integer()}.

-type slot() :: #{
    ledger := chryso_request:ledger(),
    head := non_neg_integer(),
    out := out(),
    acking := boolean(),
    full := none | non_neg_integer(),
    cancels := [pos_integer()],
    seen := non_neg_integer(),
    cack := non_neg_integer(),
    drain := drain_state(),
    %% The generation a settle waits on a read for, or none.
    settle := none | pos_integer()
}.

%% A slot's drain: none, a DRAIN entry to publish under its id, published
%% (its knowledge in chryso_drain), reported to the fleet once the gate
%% opened, or abandoned by the timeout path.
-type drain_state() ::
    none | {pending, pos_integer()} | {published, chryso_drain:drain()} | reported | abandoned.

-doc "The dispatcher.".
-opaque model() :: #{
    config := config(),
    gate := chryso_admit:gate(),
    now := non_neg_integer(),
    high := non_neg_integer(),
    routes := [chryso_route:route()],
    slots := #{non_neg_integer() => slot()},
    requests := #{
        pos_integer() => #{
            slot := non_neg_integer(),
            generation := pos_integer(),
            deadline := non_neg_integer(),
            cause := none | deadline | cancel | moved | draining,
            %% When the caller submitted it, for the oldest pending age.
            submitted := non_neg_integer()
        }
    },
    corrupt := non_neg_integer(),
    %% Every reply sent, by answer kind (`ok`, `failed`, `retry`, ...).
    answers := #{atom() => non_neg_integer()}
}.

-doc "A dispatcher with no routes at `Now`.".
-spec new(config(), non_neg_integer()) -> model().
new(#{slot_max := Max, keep := Keep, burst := Burst, window := Window} = Config, Now) when
    is_integer(Max), Max > 0, is_integer(Keep), Keep >= 0
->
    #{
        config => Config,
        gate => chryso_admit:new(Burst, Window, Now),
        now => Now,
        high => 0,
        routes => [],
        slots => #{},
        requests => #{},
        corrupt => 0,
        answers => #{}
    }.

-doc "Absorb one input; the effects to perform, in order, and the new model.".
-spec step(input(), model()) -> {[effect()], model()}.
step(Input, M0) ->
    {Effects, M1} = absorb(Input, M0),
    {Planned, M2} = plan(M1),
    All = Effects ++ Planned,
    {All, tally_answers(All, M2)}.

%% Every reply counted once, by the kind of its answer.
tally_answers(Effects, #{answers := Answers} = M) ->
    M#{
        answers := lists:foldl(
            fun(Kind, Acc) -> Acc#{Kind => maps:get(Kind, Acc, 0) + 1} end,
            Answers,
            [answer_kind(A) || {reply, _, A} <- Effects]
        )
    }.

answer_kind(A) when is_atom(A) -> A;
answer_kind(A) when is_tuple(A) -> element(1, A).

-doc "Fold `step/2` over `Inputs` from `Model`: every step's effects, and the last model.".
-spec replay(model(), [input()]) -> {[[effect()]], model()}.
replay(Model, Inputs) ->
    {Rev, Final} = lists:foldl(
        fun(I, {Acc, M}) ->
            {E, M1} = step(I, M),
            {[E | Acc], M1}
        end,
        {[], Model},
        Inputs
    ),
    {lists:reverse(Rev), Final}.

-doc """
The one observation: the tallies, each slot's ledger view and port state,
and the requests waiting for an answer.
""".
-spec view(model()) -> map().
view(#{
    gate := Gate, slots := Slots, requests := Reqs, routes := Routes, corrupt := C, answers := As
}) ->
    #{
        tallies => chryso_admit:tallies(Gate),
        routes => Routes,
        waiting => Reqs,
        corrupt => C,
        answers => As,
        slots =>
            #{
                K => #{
                    ledger => chryso_request:view(L),
                    head => H,
                    out => Out,
                    acking => A,
                    full => F,
                    cancels => Cs,
                    seen => S,
                    cack => CA,
                    drain => drain_view(Dr),
                    settle => St
                }
             || K := #{
                    ledger := L,
                    head := H,
                    out := Out,
                    acking := A,
                    full := F,
                    cancels := Cs,
                    seen := S,
                    cack := CA,
                    drain := Dr,
                    settle := St
                } <- Slots
            }
    }.

drain_view({published, D}) -> {published, chryso_drain:view(D)};
drain_view(Other) -> Other.

-doc """
The figures a metrics reader takes at `Now`: the gate's tallies (`core`),
each slot's requests not yet terminal (`per_slot`) and those published or
taken (`in_flight`), every reply counted by its kind (`answers`), and the
age of the oldest request still waiting (`oldest_pending_ms`, `none` with
none waiting). One read of one model, so the counts agree with each other.
""".
-spec stats(model(), Now :: integer()) -> map().
stats(#{gate := Gate, requests := Reqs, answers := As} = M, Now) ->
    #{
        core => chryso_admit:tallies(Gate),
        per_slot => pending(M),
        in_flight => in_flight(M),
        answers => As,
        oldest_pending_ms =>
            case [Now - At || _ := #{submitted := At} <- Reqs] of
                [] -> none;
                Ages -> lists:max(Ages)
            end
    }.

-doc "Requests published or taken by the worker, per slot.".
-spec in_flight(model()) -> #{non_neg_integer() => non_neg_integer()}.
in_flight(#{slots := Slots}) ->
    #{
        K => length([
            x
         || _ := S <- maps:get(requests, chryso_request:view(L)),
            S =:= published orelse S =:= active
        ])
     || K := #{ledger := L} <- Slots
    }.

-doc "Requests not yet terminal, per slot.".
-spec pending(model()) -> #{non_neg_integer() => non_neg_integer()}.
pending(#{slots := Slots}) ->
    #{K => maps:get(pending, chryso_request:counts(L)) || K := #{ledger := L} <- Slots}.

%% --- absorbing one input ------------------------------------------------------

absorb({submit, Id, Class, Request, Deadline, Now}, M) ->
    submit(Id, Class, Request, Deadline, M#{now := max(Now, maps:get(now, M))});
absorb({cancel, Id}, M) ->
    cancel(Id, cancel, M);
absorb({routes, Routes}, M) ->
    routes(Routes, M);
absorb({drain, K, G}, M) ->
    drain(K, G, M);
absorb({abandon, K, G}, M) ->
    abandon(K, G, M);
absorb({settle, K, G}, M) ->
    settle_slot(K, G, M);
absorb({settle_window, K, G, Window}, M) ->
    settle_window(K, G, Window, M);
absorb({published, K, G, Id, Answer}, M) ->
    with_slot(K, G, M, fun(S) -> published(K, Id, Answer, S, M) end);
absorb({probed, K, G, Answer}, M) ->
    with_slot(K, G, M, fun(S) -> probed(K, Answer, S, M) end);
absorb({acked, K, G, Answer}, M) ->
    with_slot(K, G, M, fun(S) -> acked(K, Answer, S, M) end);
absorb({window, K, Window}, M) ->
    window(K, Window, M);
absorb({deadline, Id, Now}, M) ->
    cancel(Id, deadline, M#{now := max(Now, maps:get(now, M))});
absorb({tick, Now}, #{slots := Slots} = M) ->
    %% A probe that failed is sent again on the next tick, never in a loop.
    Retried =
        #{
            K =>
                case S of
                    #{out := {retry, Kind, Id}} -> S#{out := {probe, Kind, Id}};
                    _ -> S
                end
         || K := S <- Slots
        },
    Probes = [
        {hint, K, generation(S)}
     || K := #{out := {retry, _, _}} = S <- Slots
    ],
    {lists:sort(Probes), M#{now := max(Now, maps:get(now, M)), slots := Retried}}.

%% An answer for slot K at generation G, applied only while the slot's
%% ledger still follows G: answers for an old generation are ignored.
with_slot(K, G, #{slots := Slots} = M, Fun) ->
    case Slots of
        #{K := S} ->
            case generation(S) of
                G -> Fun(S);
                _ -> {[], M}
            end;
        #{} ->
            {[], M}
    end.

generation(#{ledger := L}) -> chryso_request:generation(L).

%% --- submit and cancel ----------------------------------------------------------

submit(Id, _Class, _Request, _Deadline, #{high := High} = M) when Id =< High ->
    %% Not offered: an id the shell reused is its bug, not demand.
    {[{reply, Id, {rejected, stale}}], M};
submit(Id, Class, Request, Deadline, #{gate := Gate, now := Now} = M0) ->
    M = M0#{high := Id},
    case chryso_admit:offer(Now, Gate) of
        {rate, Gate1} ->
            {[{reply, Id, {busy, rate}}], M#{gate := Gate1}};
        {admitted, Gate1} when Deadline =< Now ->
            refuse(Id, expired, {rejected, expired}, M#{gate := Gate1});
        {admitted, Gate1} ->
            place(Id, Class, Request, Deadline, M#{gate := Gate1})
    end.

place(
    Id, Class, Request, Deadline, #{routes := Routes0, config := #{slot_max := Max}, now := Now} = M
) ->
    %% A slot being drained takes no new work, whatever the routes still say
    %% (law G3: admission closes with the drain, not with the next routes).
    Routes = [R || #{slot := K} = R <- Routes0, not draining(K, M)],
    case chryso_route:pick(Class, Routes, pending(M), Max) of
        none ->
            case [x || #{class := C} <- Routes, C =:= Class] of
                [] -> refuse(Id, noslot, {rejected, noslot}, M);
                _ -> refuse(Id, full, {busy, full}, M)
            end;
        {ok, K, G} ->
            #{slots := Slots, requests := Reqs} = M1 = ensure_slot(K, G, M),
            #{K := #{ledger := L} = S} = Slots,
            {queued, L1} = chryso_request:submit(Id, Request, L),
            Info = #{
                slot => K, generation => G, deadline => Deadline, cause => none, submitted => Now
            },
            {[{deadline, Id, Deadline}], M1#{
                slots := Slots#{K := S#{ledger := L1}},
                requests := Reqs#{Id => Info}
            }}
    end.

refuse(Id, Reason, Answer, #{gate := Gate} = M) ->
    {ok, Gate1} = chryso_admit:reject(Reason, Gate),
    {[{reply, Id, Answer}], M#{gate := Gate1}}.

%% A slot's ledger at G, created on first use. A ledger at another
%% generation is replaced only by `routes/2`, so it is G here.
ensure_slot(K, G, #{slots := Slots, config := #{slot_max := Max, keep := Keep}} = M) ->
    case Slots of
        #{K := _} ->
            M;
        #{} ->
            S = #{
                ledger => chryso_request:new(G, #{max_pending => Max, keep => Keep}),
                head => 0,
                out => none,
                acking => false,
                full => none,
                cancels => [],
                seen => 0,
                cack => 0,
                drain => none,
                settle => none
            },
            M#{slots := Slots#{K => S}}
    end.

cancel(Id, Cause, #{requests := Reqs} = M) ->
    case Reqs of
        #{Id := #{slot := K} = Info} ->
            #{slots := #{K := #{ledger := L} = S} = Slots} = M,
            Reqs1 = Reqs#{Id := Info#{cause := Cause}},
            case settle_cause(Cause, Id, L) of
                {Settled, L1} when Settled =:= expired; Settled =:= cancelled ->
                    M1 = M#{slots := Slots#{K := S#{ledger := L1}}, requests := Reqs1},
                    settle([{Id, Settled}], M1);
                {publish_cancel, L1} ->
                    S1 = S#{ledger := L1, cancels := maps:get(cancels, S) ++ [Id]},
                    {[], M#{slots := Slots#{K := S1}, requests := Reqs1}};
                {_, _} ->
                    {[], M}
            end;
        #{} ->
            {[], M}
    end.

settle_cause(deadline, Id, L) -> chryso_request:expire(Id, L);
settle_cause(cancel, Id, L) -> chryso_request:cancel(Id, L).

%% --- routes ---------------------------------------------------------------------

routes(Routes, #{slots := Slots} = M0) ->
    Moved = lists:sort([
        {K, G}
     || #{slot := K, generation := G} <- Routes,
        #{ledger := L} <- [maps:get(K, Slots, #{})],
        G > chryso_request:generation(L)
    ]),
    lists:foldl(
        fun({K, G}, {Acc, M}) ->
            {E, M1} = move(K, G, M),
            {Acc ++ E, M1}
        end,
        {[], M0#{routes := Routes}},
        Moved
    ).

%% Slot K now serves generation G: queued work settles as moved, work in
%% flight as unknown, and the slot starts the new journal from nothing.
move(K, G, M) ->
    fence_slot(K, G, moved, new_journal, M).

%% The queued requests of slot K settle with `Cause` (never published, safe
%% to resubmit) and those in flight as unknown. A move (`new_journal`, a
%% newer generation) also starts the slot's journal positions from zero; an
%% abandoned drain (`same_journal`) keeps them, since the journal is the same
%% and a command may still be out on it.
fence_slot(K, G, Cause, Journal, #{slots := Slots0, requests := Reqs} = M) ->
    %% A publish the port lost may be in the journal: never queued again.
    #{K := S0} = Slots0,
    S = pin_lost(S0),
    Slots = Slots0#{K := S},
    #{ledger := L0} = S,
    Queued = lists:sort([
        Id
     || Id := #{slot := Slot} <- Reqs, Slot =:= K, chryso_request:state(Id, L0) =:= queued
    ]),
    L1 = lists:foldl(
        fun(Id, L) ->
            {expired, L2} = chryso_request:expire(Id, L),
            L2
        end,
        L0,
        Queued
    ),
    %% Read before the loss: a small `keep` forgets what settles.
    Lost = lists:sort([
        Id
     || Id := #{slot := Slot} <- Reqs,
        Slot =:= K,
        lists:member(chryso_request:state(Id, L1), [published, active])
    ]),
    {ok, L2} = chryso_request:lose(G, L1),
    Reqs1 = maps:map(
        fun(Id, Info) ->
            case lists:member(Id, Queued) of
                true -> Info#{cause := Cause};
                false -> Info
            end
        end,
        Reqs
    ),
    S1 =
        case Journal of
            %% A newer generation: a new journal, every position from zero.
            new_journal ->
                S#{
                    ledger := L2,
                    head := 0,
                    out := none,
                    acking := false,
                    full := none,
                    cancels := [],
                    seen := 0,
                    cack := 0,
                    drain := none,
                    settle := none
                };
            %% The same journal (an abandoned drain): its positions and any
            %% command still out stay as they are.
            same_journal ->
                S#{ledger := L2, cancels := []}
        end,
    Settled = lists:sort([{Id, expired} || Id <- Queued] ++ [{Id, unknown} || Id <- Lost]),
    settle(Settled, M#{slots := Slots#{K := S1}, requests := Reqs1}).

%% A work publish whose answer is still out or was lost may have reached the
%% journal at the next sequence. Taken as published there, it settles as a
%% request in flight would: never as never-sent.
pin_lost(#{out := {Phase, work, Id}, head := Head, ledger := L} = S) when
    Phase =:= publish; Phase =:= probe; Phase =:= retry
->
    case chryso_request:published(Id, Head + 1, L) of
        {ok, L1} -> S#{ledger := L1, head := Head + 1, out := none};
        {_, _} -> S
    end;
pin_lost(S) ->
    S.

%% --- fault recovery -------------------------------------------------------------

%% Slot K faulted at G. A slot with no ledger at G holds nothing there, and
%% is settled at once; otherwise a completions read is asked for, issued now,
%% after the fault was known (law F2).
settle_slot(K, G, #{slots := Slots} = M) ->
    case Slots of
        #{K := #{ledger := L} = S} ->
            case chryso_request:generation(L) of
                G -> {[{settle_read, K, G}], slots_put(K, S#{settle := G}, M)};
                _ -> {[{settled, K, G}], M}
            end;
        #{} ->
            {[{settled, K, G}], M}
    end.

%% The read a settle asked for. Its completions are applied as any window's,
%% then the worker's ack, final now, decides every request still held. A
%% window that does not show the worker at G leaves no final ack: every
%% request in flight is then unknown.
settle_window(K, G, Window, #{slots := Slots} = M0) ->
    case Slots of
        #{K := #{settle := G, ledger := L}} ->
            case chryso_request:generation(L) of
                G ->
                    {E1, M1} = window(K, Window, M0),
                    {E2, M2} = finish_settle(K, G, final_ack(G, Window), M1),
                    {E1 ++ E2 ++ [{settled, K, G}], M2};
                _ ->
                    {[{settled, K, G}], M0}
            end;
        #{} ->
            {[], M0}
    end.

final_ack(G, #{window := W, request_ack := RAck, worker_generation := G}) when is_map(W) ->
    case maps:get(generation, W) of
        G -> RAck;
        _ -> none
    end;
final_ack(_G, _Window) ->
    none.

finish_settle(K, G, Ack, #{slots := Slots, requests := Reqs} = M) ->
    #{K := S0} = Slots,
    #{ledger := L0, head := Head} = S = pin_lost(S0),
    {Withdrawn, L1} =
        case Ack of
            none -> {[], L0};
            _ -> chryso_request:withdraw(min(Ack, Head), L0)
        end,
    Reqs1 = maps:map(
        fun(Id, Info) ->
            case lists:member(Id, Withdrawn) of
                true -> Info#{cause := moved};
                false -> Info
            end
        end,
        Reqs
    ),
    {E1, M1} = settle(
        [{Id, cancelled} || Id <- Withdrawn],
        slots_put(K, S#{ledger := L1, settle := none}, M#{requests := Reqs1})
    ),
    {E2, #{slots := #{K := S2}} = M2} = fence_slot(K, G, moved, same_journal, M1),
    {E1 ++ E2, slots_put(K, S2#{drain := abandoned}, M2)}.

%% --- drains ---------------------------------------------------------------------

%% A DRAIN entry's request id: its own id space (the top bit set), apart
%% from every caller's id, and one per slot and generation.
drain_id(K, G) -> (1 bsl 63) + (K bsl 40) + (G band ((1 bsl 40) - 1)).

draining(K, #{slots := Slots}) ->
    case Slots of
        #{K := #{drain := D}} -> D =/= none;
        #{} -> false
    end.

%% Drain slot K at generation G: admission closes now, the slot's queued
%% requests settle `{retry, draining}` (never published), and a DRAIN entry
%% is planned after any CANCEL still to go. A second drain of the same slot
%% and generation changes nothing; a drain of a generation the slot does not
%% follow is ignored.
drain(K, G, M0) ->
    %% A drain at a generation newer than the slot's ledger first moves the
    %% slot there, as routes would: the fleet releases a slot the moment it
    %% is ready, before the next routes reach the dispatcher, and a drain
    %% left at the old generation would never be published (S38, law G5).
    case M0 of
        #{slots := #{K := #{ledger := L0}}} ->
            case chryso_request:generation(L0) < G of
                true ->
                    {Moved, M1} = move(K, G, M0),
                    {Drained, M2} = drain(K, G, M1),
                    {Moved ++ Drained, M2};
                false ->
                    drain_at(K, G, M0)
            end;
        #{} ->
            drain_at(K, G, M0)
    end.

drain_at(K, G, M0) ->
    M = ensure_slot(K, G, M0),
    #{slots := #{K := #{drain := D, ledger := L} = S}, requests := Reqs} = M,
    case {chryso_request:generation(L), D} of
        {G, none} ->
            Queued = lists:sort([
                Id
             || Id := #{slot := Slot} <- Reqs, Slot =:= K, chryso_request:state(Id, L) =:= queued
            ]),
            L1 = lists:foldl(
                fun(Id, Acc) ->
                    {expired, Acc1} = chryso_request:expire(Id, Acc),
                    Acc1
                end,
                L,
                Queued
            ),
            Reqs1 = maps:map(
                fun(Id, Info) ->
                    case lists:member(Id, Queued) of
                        true -> Info#{cause := draining};
                        false -> Info
                    end
                end,
                Reqs
            ),
            S1 = S#{ledger := L1, drain := {pending, drain_id(K, G)}},
            settle([{Id, expired} || Id <- Queued], slots_put(K, S1, M#{requests := Reqs1}));
        _ ->
            {[], M}
    end.

%% The drain of slot K at G timed out: every request still held settles
%% (queued as `{retry, draining}`, in flight as unknown, never success), and
%% the slot stays closed until a newer generation moves it.
abandon(K, G, #{slots := Slots} = M) ->
    case Slots of
        #{K := #{ledger := L}} ->
            case chryso_request:generation(L) of
                G ->
                    {E, #{slots := #{K := S}} = M1} = fence_slot(K, G, draining, same_journal, M),
                    {E, slots_put(K, S#{drain := abandoned}, M1)};
                _ ->
                    {[], M}
            end;
        #{} ->
            {[], M}
    end.

%% --- port answers ---------------------------------------------------------------

published(K, Id, Answer, #{out := {publish, Kind, Id}} = S, M) ->
    case Answer of
        {ok, Seq} when is_integer(Seq) -> sent(K, Kind, Id, Seq, S, M);
        {full, Ack} when is_integer(Ack) -> put_slot(K, S#{out := none, full := Ack}, M);
        {not_sent, _} -> put_slot(K, S#{out := none}, M);
        lost -> {[{hint, K, generation(S)}], slots_put(K, S#{out := {probe, Kind, Id}}, M)};
        %% A refusal (stale, dormant, corrupt, ...): the slot cannot take
        %% work at this generation. Hold it until the routes move it.
        _ -> put_slot(K, S#{out := {held, Kind, Id}}, M)
    end;
published(_K, _Id, _Answer, _S, M) ->
    {[], M}.

probed(K, Answer, #{out := {probe, Kind, Id}, head := Head} = S, M) ->
    case Answer of
        {Result, H} when (Result =:= ok orelse Result =:= idle), H =:= Head + 1 ->
            sent(K, Kind, Id, H, S, M);
        {Result, Head} when Result =:= ok; Result =:= idle ->
            put_slot(K, S#{out := none}, M);
        _ ->
            put_slot(K, S#{out := {retry, Kind, Id}}, M)
    end;
probed(_K, _Answer, _S, M) ->
    {[], M}.

%% The entry for Id took journal sequence Seq.
sent(K, work, Id, Seq, #{ledger := L} = S, M) ->
    case chryso_request:published(Id, Seq, L) of
        {ok, L1} -> put_slot(K, S#{ledger := L1, head := Seq, out := none}, M);
        {_, _} -> put_slot(K, S#{head := Seq, out := none}, M)
    end;
sent(K, cancel, Id, Seq, #{cancels := Cs} = S, M) ->
    put_slot(K, S#{head := Seq, out := none, cancels := lists:delete(Id, Cs)}, M);
sent(K, drain, Id, Seq, #{ledger := L, drain := {pending, Id}} = S, M) ->
    Drain = chryso_drain:new(chryso_request:generation(L), Id, Seq),
    put_slot(K, S#{head := Seq, out := none, drain := {published, Drain}}, M);
sent(K, drain, _Id, Seq, S, M) ->
    put_slot(K, S#{head := Seq, out := none}, M).

acked(K, Answer, #{acking := true} = S, M) ->
    case Answer of
        {ok, Ack} when is_integer(Ack) -> put_slot(K, S#{acking := false, cack := Ack}, M);
        _ -> put_slot(K, S#{acking := false}, M)
    end;
acked(_K, _Answer, _S, M) ->
    {[], M}.

put_slot(K, S, M) -> {[], slots_put(K, S, M)}.

slots_put(K, S, #{slots := Slots} = M) -> M#{slots := Slots#{K := S}}.

%% --- completions ----------------------------------------------------------------

window(K, #{window := W, request_ack := RAck, worker_generation := WG}, #{slots := Slots} = M) ->
    case Slots of
        #{K := #{ledger := L, head := Head, full := Full} = S} when is_map(W) ->
            G = chryso_request:generation(L),
            case WG =:= G andalso maps:get(generation, W) =:= G of
                true ->
                    Ack = min(RAck, Head),
                    L1 = chryso_request:acked(Ack, L),
                    Full1 =
                        case Full of
                            F when is_integer(F), Ack > F -> none;
                            F -> F
                        end,
                    S1 = drain_ack(Ack, S#{ledger := L1, full := Full1}),
                    complete(K, G, maps:get(entries, W), S1, M);
                false ->
                    {[], M}
            end;
        #{} ->
            {[], M}
    end;
window(_K, _Window, M) ->
    {[], M}.

complete(K, G, Entries, S0, M0) ->
    {E, S, M} = lists:foldl(
        fun
            ({Seq, _}, {Acc, S, M}) when Seq =< map_get(seen, S) ->
                {Acc, S, M};
            ({Seq, {corrupt, _}}, {Acc, S, #{corrupt := C} = M}) ->
                {Acc, S#{seen := Seq}, M#{corrupt := C + 1}};
            ({Seq, #{kind := Kind} = C}, {Acc, #{ledger := L} = S, M}) when
                Kind =:= work; Kind =:= rejected
            ->
                #{request_id := Id, status := Status, payload := P} = C,
                case Id > 0 andalso chryso_request:complete(G, Id, Status, P, L) of
                    {ok, L1} ->
                        State =
                            case Status of
                                cancelled -> cancelled;
                                _ -> {completed, Status, P}
                            end,
                        {E, M1} = settle(
                            [{Id, State}], slots_put(K, S#{ledger := L1, seen := Seq}, M)
                        ),
                        #{slots := #{K := S1}} = M1,
                        {Acc ++ E, S1, M1};
                    {_, L1} ->
                        {Acc, S#{ledger := L1, seen := Seq}, M};
                    false ->
                        {Acc, S#{seen := Seq}, M}
                end;
            ({Seq, #{kind := drained, request_id := Id}}, {Acc, S, M}) ->
                {Acc, drain_completion(G, Id, S#{seen := Seq}), M};
            ({Seq, _}, {Acc, S, M}) ->
                {Acc, S#{seen := Seq}, M}
        end,
        {[], S0, M0},
        Entries
    ),
    {E, slots_put(K, S, M)}.

drain_ack(Ack, #{drain := {published, D}} = S) ->
    S#{drain := {published, chryso_drain:ack(Ack, D)}};
drain_ack(_Ack, S) ->
    S.

drain_completion(G, Id, #{drain := {published, D}} = S) ->
    S#{drain := {published, chryso_drain:completion(G, Id, drained, D)}};
drain_completion(_G, _Id, S) ->
    S.

%% Answers each request with the terminal state its transition produced, and
%% stops waiting for it. The state comes from the transition, never from a
%% read of the ledger, which may already have forgotten it.
settle(Pairs, M0) ->
    lists:foldl(
        fun({Id, State}, {Acc, #{requests := R} = M}) ->
            case R of
                #{Id := #{cause := Cause}} ->
                    case answer(State, Cause) of
                        none -> {Acc, M};
                        Answer -> {Acc ++ [{reply, Id, Answer}], M#{requests := maps:remove(Id, R)}}
                    end;
                #{} ->
                    {Acc, M}
            end
        end,
        {[], M0},
        Pairs
    ).

answer({completed, ok, Result}, _) -> {ok, Result};
answer({completed, Status, Result}, _) -> {failed, Status, Result};
answer(expired, moved) -> {retry, moved};
answer(expired, draining) -> {retry, draining};
answer(expired, _) -> expired;
%% Withdrawn by a settle: the worker never ran it.
answer(cancelled, moved) -> {retry, moved};
answer(cancelled, deadline) -> expired;
answer(cancelled, _) -> cancelled;
answer(unknown, _) -> unknown;
answer(_, _) -> none.

%% --- planning -------------------------------------------------------------------

%% Each slot, lowest id first: one publish if none is out (a CANCEL first,
%% then the oldest queued request still within its deadline), and one ack
%% if the completions seen are past the one stored.
plan(#{slots := Slots} = M0) ->
    lists:foldl(
        fun(K, {Acc, M}) ->
            {E, M1} = plan_slot(K, M),
            {Acc ++ E, M1}
        end,
        {[], M0},
        lists:sort(maps:keys(Slots))
    ).

plan_slot(K, M0) ->
    {E1, M1} = plan_publish(K, M0),
    {E2, M2} = plan_ack(K, M1),
    {E3, M3} = plan_drained(K, M2),
    {E1 ++ E2 ++ E3, M3}.

%% The gate (law G1): the slot's pending count is the ledger fact, and the
%% fleet is told once, when every fact is known.
plan_drained(K, #{slots := Slots} = M) ->
    case Slots of
        #{K := #{drain := {published, D}, ledger := L} = S} ->
            D1 = chryso_drain:ledger(maps:get(pending, chryso_request:counts(L)), D),
            case chryso_drain:gate(D1) of
                open ->
                    {
                        [{drained, K, chryso_drain:generation(D1)}],
                        slots_put(K, S#{drain := reported}, M)
                    };
                {closed, _} ->
                    {[], slots_put(K, S#{drain := {published, D1}}, M)}
            end;
        #{} ->
            {[], M}
    end.

plan_publish(K, #{slots := Slots, requests := Reqs, now := Now} = M) ->
    #{K := #{out := Out, full := Full, cancels := Cs, ledger := L, drain := Drain} = S} = Slots,
    G = chryso_request:generation(L),
    case {Out, Cs, Full} of
        {none, [Id | _], _} ->
            Entry = #{id => Id, workload => 0, deadline => 0, kind => cancel, payload => <<>>},
            {[{publish, K, G, Entry}], slots_put(K, S#{out := {publish, cancel, Id}}, M)};
        {none, [], none} when Drain =/= none ->
            %% Draining: the DRAIN entry, once, and never work after it.
            case Drain of
                {pending, Id} ->
                    Entry = #{
                        id => Id, workload => 0, deadline => 0, kind => drain, payload => <<>>
                    },
                    {[{publish, K, G, Entry}], slots_put(K, S#{out := {publish, drain, Id}}, M)};
                _ ->
                    {[], M}
            end;
        {none, [], none} ->
            case chryso_request:next(L) of
                none ->
                    {[], M};
                {Id, #{workload := W, payload := P}} ->
                    case Reqs of
                        #{Id := #{deadline := D}} when D =< Now ->
                            %% Its deadline passed while it waited: never published.
                            {E, M1} = cancel(Id, deadline, M),
                            {E2, M2} = plan_publish(K, M1),
                            {E ++ E2, M2};
                        #{} ->
                            Entry = #{
                                id => Id, workload => W, deadline => 0, kind => work, payload => P
                            },
                            {
                                [{publish, K, G, Entry}],
                                slots_put(K, S#{out := {publish, work, Id}}, M)
                            }
                    end
            end;
        _ ->
            {[], M}
    end.

plan_ack(K, #{slots := Slots} = M) ->
    #{K := #{acking := A, seen := Seen, cack := CAck, ledger := L} = S} = Slots,
    case not A andalso Seen > CAck of
        true ->
            {[{ack, K, chryso_request:generation(L), Seen}], slots_put(K, S#{acking := true}, M)};
        false ->
            {[], M}
    end.

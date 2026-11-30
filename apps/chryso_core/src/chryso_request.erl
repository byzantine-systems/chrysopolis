-module(chryso_request).
-moduledoc """
One slot's request ledger: what the BEAM has asked of the slot's worker and
what became of each request, as a value. The worker port drives it from
three sources. The caller submits and cancels. The port publishes queued
requests into the request journal. The worker's page answers with its
`request_ack` and its completion journal.

A request moves through

```
queued -> published -> active -> {completed, Status, Result}
   |  \       |  \        |  \-> cancelled  (the worker answered cancelled)
   |   \      |   \-------+----> unknown    (the slot was lost)
   |    \     \-> cancelled  (withdrawn: the worker stopped below it)
   |     \-> cancelled  (cancelled before the worker could see it)
   \-> expired  (its deadline passed before it was published)
```

`completed`, `cancelled`, `expired` and `unknown` are terminal. The edges
are exactly the rows of `RequestTransition` in `orchestrator_abi.zig`,
which `transitions/0` restates and a test in `chryso_orchestrator` holds to
the generated `chryso_abi_codec:request_transitions/0`; the worker's side is
held to the same table in `suite_exec`. `cancelled` means the
request never ran. A cancel produces it: a cancel of a queued request
settles at once, and a cancel of a published one asks the port to publish a
CANCEL entry, after which the worker's answer decides. So does `withdraw/2`:
once a slot's worker is stopped, its last `request_ack` is final, and the
worker publishes its ack before any effect of an entry (W1, `exec.h`), so a
request published past that ack never ran. A worker
that answers `cancelled` unasked breaks the protocol, so that completion is
counted as spurious and the request waits for its real answer or the loss
of the slot.

Deadlines are the caller's clock: the OTP owner calls `expire/2` when a
request's deadline passes. A queued request then settles `expired`; one in
flight is treated as a cancel (a CANCEL entry is asked for once), because
the worker may already be running it. A completion other than `cancelled`
still settles it as completed, so a completion and an expiry on the same
tick resolve as the completion (a resolution order, not a temporal one).

Ids are the caller's and only grow: a fresh id must exceed every id seen,
so an id the ledger has forgotten reads `stale` and can never name a second
request. Queued requests are therefore published in id order. The ledger
keeps at most `max_pending` requests that are not terminal and the newest
`keep` terminal ones, so it is bounded whatever the caller does.

Terminal states absorb, and `view/1` is the one observation. Laws
(`prop_request`), each with the planted defect that breaks it:

- a terminal request absorbs every later event (a second completion
  overwrites the first)
- cancel is idempotent: twice is once, with one CANCEL entry (the
  CANCEL asked for again)
- a completion other than `cancelled` settles the request as completed
  even after a cancel, and `cancelled` implies a cancel was issued (any
  answer after a cancel read as cancelled)
- a completion from another generation, or for a request not in flight,
  changes no request and is counted (the generation check skipped)
- losing the slot turns every in-flight request `unknown` and leaves the
  queued ones queued (a published request not yet acked left in flight)
- an id names one request for good (a forgotten id taken as fresh)
- an identical retry answers `{already_done, State}` and changes nothing
  (a retry counted as a second submission)
- `submitted = completed + cancelled + expired + unknown + pending` after
  every event, and the ledger holds at most `max_pending + keep` requests
  (a loss not counted, an expiry not counted)
- `buckets/1` is a homomorphism onto the WBS buckets: `admitted =
  completed + failed + expired + in_flight` after every event (a late
  completion counted as completed). It is not injective: `failed` merges
  failing completions, cancellations and losses
- every state change is a row of `transitions/0` under the event that
  caused it (an expiry of an in-flight request settled as expired)
- `busy` changes nothing, and comes only at `max_pending` (the bound off
  by one)
- a request in flight is `active` exactly when its sequence is at or
  below the highest ack of its generation (an ack that moves back stored)
- a withdrawal at the final ack settles exactly the requests published
  past it, as `cancelled`, and leaves every other request as the ack alone
  would (an active request withdrawn)
- the ledger holds `min(keep, settled)` settled requests, the newest by
  id (one too many forgotten)
- a completion whose status is outside `CompletionStatus`, or whose
  result is longer than an entry's payload, is `invalid` in every state:
  counted, no request changed (the status check dropped, the result length
  check dropped). The worker writes both, so they are untrusted input and
  get a typed refusal, never a crash
""".

-export([
    new/2,
    submit/3,
    expire/2,
    transitions/0,
    buckets/1,
    next/1,
    published/3,
    acked/2,
    complete/5,
    cancel/2,
    lose/2,
    withdraw/2,
    state/2,
    view/1,
    counts/1,
    generation/1
]).
-export_type([
    ledger/0,
    view/0,
    id/0,
    status/0,
    wire_status/0,
    state/0,
    config/0,
    counts/0,
    submit_reply/0,
    cancel_reply/0,
    expire_reply/0,
    buckets/0,
    event/0,
    state_kind/0
]).

-define(U64, 16#FFFFFFFFFFFFFFFF).
%% A request the worker may have taken: published, or taken by its ack.
-define(IN_FLIGHT(S), (S =:= published orelse S =:= active)).
%% The closed status set, checked before any state is consulted, so an atom
%% outside it fails the same way whatever the ledger holds.
-define(IS_STATUS(S),
    (S =:= ok orelse S =:= bad_request orelse S =:= stale_generation orelse
        S =:= unsupported orelse S =:= deadline_expired orelse S =:= draining orelse
        S =:= internal_error orelse S =:= cancelled)
).
-define(IS_ID(Id), (is_integer(Id) andalso Id > 0)).
%% JournalEntry.payload, the most a worker can write as a result.
-define(PAYLOAD, 192).

-doc "A request id, chosen by the caller.".
-type id() :: pos_integer().

-doc "A completion's status, as `CompletionStatus` names it.".
-type status() ::
    ok
    | bad_request
    | stale_generation
    | unsupported
    | deadline_expired
    | draining
    | internal_error
    | cancelled.

-doc """
A status as it came off the completion journal: a declared one, or the
integer of a value `CompletionStatus` does not declare.
""".
-type wire_status() :: status() | non_neg_integer().

-doc "What became of a request: the ledger's one observation per id.".
-type state() ::
    queued
    | published
    | active
    | {completed, status(), binary()}
    | cancelled
    | expired
    | unknown.

-doc "A state without its payload, as `RequestState` names it.".
-type state_kind() :: queued | published | active | completed | cancelled | expired | unknown.

-doc "What moves a request, as `RequestEvent` names it.".
-type event() ::
    publish
    | publish_taken
    | ack
    | complete
    | complete_cancelled
    | cancel
    | expire
    | lose
    | withdraw.

-doc "The ledger's bounds.".
-type config() :: #{max_pending := pos_integer(), keep := non_neg_integer()}.

-doc "Cumulative tallies, plus the requests not yet terminal.".
-type counts() :: #{
    submitted := non_neg_integer(),
    completed := non_neg_integer(),
    cancelled := non_neg_integer(),
    expired := non_neg_integer(),
    unknown := non_neg_integer(),
    pending := non_neg_integer(),
    late := non_neg_integer(),
    faulted := non_neg_integer(),
    spurious := non_neg_integer(),
    stale := non_neg_integer(),
    invalid := non_neg_integer()
}.

-doc "What a submit answers.".
-type submit_reply() :: queued | busy | stale | conflict | {already_done, state()}.

-doc """
The WBS's four buckets over the tallies. `completed` counts completions
with status `ok`; `expired` counts requests that expired while queued and
completions with status `deadline_expired`; `failed` counts every other
completion, cancellations and losses; `in_flight` the requests not yet
terminal.
""".
-type buckets() :: #{
    admitted := non_neg_integer(),
    completed := non_neg_integer(),
    failed := non_neg_integer(),
    expired := non_neg_integer(),
    in_flight := non_neg_integer()
}.

-doc """
What an expiry answers: `expired` settled a queued request, and the rest
are `cancel/2`'s answers for a request the worker may already hold.
""".
-type expire_reply() :: expired | publish_cancel | requested | {final, state()} | absent.

-doc """
What a cancel answers: `cancelled` settled it, `publish_cancel` asks the
port to publish a CANCEL entry for it, `requested` means one already was,
`{final, State}` that it had already settled, `absent` that the ledger
does not hold it.
""".
-type cancel_reply() :: cancelled | publish_cancel | requested | {final, state()} | absent.

-type entry() :: #{
    request := term(),
    state := state(),
    seq := non_neg_integer(),
    cancel := boolean()
}.

-doc "The ledger as one observation: every held request's state and the tallies.".
-type view() :: #{generation := pos_integer(), requests := #{id() => state()}, counts := counts()}.

-doc "One slot's ledger.".
-opaque ledger() :: #{
    generation := pos_integer(),
    max_pending := pos_integer(),
    keep := non_neg_integer(),
    high := non_neg_integer(),
    last_seq := non_neg_integer(),
    ack := non_neg_integer(),
    entries := #{id() => entry()},
    counts := counts()
}.

-doc "An empty ledger for a slot at `Generation`.".
-spec new(pos_integer(), config()) -> ledger().
new(Generation, #{max_pending := Max, keep := Keep}) when
    is_integer(Generation),
    Generation > 0,
    Generation =< ?U64,
    is_integer(Max),
    Max > 0,
    is_integer(Keep),
    Keep >= 0
->
    #{
        generation => Generation,
        max_pending => Max,
        keep => Keep,
        high => 0,
        last_seq => 0,
        ack => 0,
        entries => #{},
        counts => #{
            submitted => 0,
            completed => 0,
            cancelled => 0,
            expired => 0,
            unknown => 0,
            pending => 0,
            late => 0,
            faulted => 0,
            spurious => 0,
            stale => 0,
            invalid => 0
        }
    }.

-doc """
Submits `Request` under `Id`. A held id answers `{already_done, State}` if
the request is identical and `conflict` otherwise. A forgotten id, or any id not above
every id seen, is `stale`. With `max_pending` requests outstanding the
answer is `busy`. Only `queued` changes the ledger.
""".
-spec submit(id(), term(), ledger()) -> {submit_reply(), ledger()}.
submit(Id, Request, #{entries := Entries} = L) when ?IS_ID(Id) ->
    case Entries of
        #{Id := #{request := Request, state := S}} ->
            {{already_done, S}, L};
        #{Id := _} ->
            {conflict, L};
        #{} ->
            fresh(Id, Request, L)
    end.

fresh(Id, _Request, #{high := High} = L) when Id =< High ->
    {stale, L};
fresh(_Id, _Request, #{max_pending := Max, counts := #{pending := Max}} = L) ->
    {busy, L};
fresh(Id, Request, #{entries := Entries, counts := Counts} = L) ->
    Entry = #{request => Request, state => queued, seq => 0, cancel => false},
    {queued, L#{
        high := Id,
        entries := Entries#{Id => Entry},
        counts := bump([submitted, pending], Counts)
    }}.

-doc "The oldest queued request, the one the port publishes next.".
-spec next(ledger()) -> none | {id(), term()}.
next(#{entries := Entries}) ->
    %% A relaxed generator: it selects the queued entries.
    case lists:sort([Id || Id := #{state := queued} <- Entries]) of
        [] -> none;
        [Id | _] -> {Id, maps:get(request, maps:get(Id, Entries))}
    end.

-doc """
Records that the port published `Id`, the oldest queued request, at journal
sequence `Seq`. Sequences only grow within a generation.
""".
-spec published(id(), pos_integer(), ledger()) -> {ok | not_next | out_of_order, ledger()}.
published(_Id, Seq, #{last_seq := Last} = L) when is_integer(Seq), Seq =< Last ->
    {out_of_order, L};
published(Id, Seq, #{entries := Entries} = L) when ?IS_ID(Id), is_integer(Seq), Seq > 0 ->
    case next(L) of
        {Id, _} ->
            #{Id := Entry} = Entries,
            Published = state_of(Entry#{seq := Seq, state := published}, Seq, L),
            {ok, L#{last_seq := Seq, entries := Entries#{Id := Published}}};
        _ ->
            {not_next, L}
    end.

%% A request published at or below an ack the worker already showed is
%% active from the start.
state_of(#{state := published} = Entry, Seq, #{ack := Ack}) when Seq =< Ack ->
    Entry#{state := active};
state_of(Entry, _Seq, _L) ->
    Entry.

-doc """
Records the worker's `request_ack`: every request published at or below it
was taken by the worker. An ack that moves back is ignored. The caller
passes an ack the journal has already held to its head (`chryso_journal`
reads one past the head as `corrupt`), so the ledger trusts its range.
""".
-spec acked(non_neg_integer(), ledger()) -> ledger().
acked(Ack, #{ack := Old} = L) when is_integer(Ack), Ack >= 0, Ack =< Old ->
    L;
acked(Ack, #{ack := Old, entries := Entries} = L) when is_integer(Ack), Ack > Old ->
    Taken = maps:map(
        fun
            (_Id, #{state := published, seq := Seq} = E) when Seq =< Ack -> E#{state := active};
            (_Id, E) -> E
        end,
        Entries
    ),
    L#{ack := Ack, entries := Taken}.

-doc """
Applies a completion the worker published at `Generation` for `Id`. A
status outside the set or an oversized result is `invalid`. One from
another generation is `stale`. One for a request not in flight, or a
`cancelled` the ledger never asked for, is `spurious`. None of the three
changes a request, and each is counted. `Result` is copied, so the ledger
never keeps the page it came from alive.
""".
-spec complete(pos_integer(), id(), wire_status(), binary(), ledger()) ->
    {ok | stale | spurious | invalid, ledger()}.
complete(_Generation, _Id, Status, Result, #{counts := Counts} = L) when
    is_binary(Result), not ?IS_STATUS(Status); byte_size(Result) > ?PAYLOAD
->
    {invalid, L#{counts := bump([invalid], Counts)}};
complete(Generation, _Id, _Status, Result, #{generation := G, counts := Counts} = L) when
    Generation =/= G, is_binary(Result)
->
    {stale, L#{counts := bump([stale], Counts)}};
complete(_Generation, Id, Status, Result, #{entries := Entries, counts := Counts} = L) when
    is_binary(Result)
->
    case {Entries, Status} of
        {#{Id := #{state := S, cancel := true} = E}, cancelled} when ?IN_FLIGHT(S) ->
            settle(Id, E#{state := cancelled}, [cancelled], L);
        {#{Id := #{state := S}}, cancelled} when ?IN_FLIGHT(S) ->
            {spurious, L#{counts := bump([spurious], Counts)}};
        {#{Id := #{state := S} = E}, _} when ?IN_FLIGHT(S) ->
            %% Held past this call, so a slice of the page read must not
            %% keep the whole read alive.
            settle(
                Id, E#{state := {completed, Status, binary:copy(Result)}}, completed(Status), L
            );
        _ ->
            {spurious, L#{counts := bump([spurious], Counts)}}
    end.

-doc """
Cancels `Id`. A queued request is cancelled at once. For a published one
the port must publish a CANCEL entry, asked for once, and the worker's
answer settles it.
""".
-spec cancel(id(), ledger()) -> {cancel_reply(), ledger()}.
cancel(Id, #{entries := Entries} = L) when ?IS_ID(Id) ->
    case Entries of
        #{Id := #{state := queued} = E} ->
            settle(Id, E#{state := cancelled}, [cancelled], L, cancelled);
        #{Id := #{state := S, cancel := false} = E} when ?IN_FLIGHT(S) ->
            {publish_cancel, L#{entries := Entries#{Id := E#{cancel := true}}}};
        #{Id := #{state := S}} when ?IN_FLIGHT(S) ->
            {requested, L};
        #{Id := #{state := S}} ->
            {{final, S}, L};
        #{} ->
            {absent, L}
    end.

-doc """
The deadline of `Id` passed. A queued request settles `expired`. One in
flight may already be running, so it is cancelled as `cancel/2` would: a
CANCEL entry is asked for once, and the worker's answer settles it.
""".
-spec expire(id(), ledger()) -> {expire_reply(), ledger()}.
expire(Id, #{entries := Entries} = L) when ?IS_ID(Id) ->
    case Entries of
        #{Id := #{state := queued} = E} ->
            settle(Id, E#{state := expired}, [expired], L, expired);
        #{} ->
            cancel(Id, L)
    end.

-doc """
Every legal edge as `{From, Event, To}`, the rows of `RequestTransition`.
""".
-spec transitions() -> [{state_kind(), event(), state_kind()}].
transitions() ->
    [
        {queued, publish, published},
        {queued, publish_taken, active},
        {queued, cancel, cancelled},
        {queued, expire, expired},
        {published, ack, active},
        {published, complete, completed},
        {published, complete_cancelled, cancelled},
        {published, lose, unknown},
        {published, withdraw, cancelled},
        {active, complete, completed},
        {active, complete_cancelled, cancelled},
        {active, lose, unknown}
    ].

-doc "The tallies projected onto the WBS's four buckets.".
-spec buckets(ledger() | counts()) -> buckets().
buckets(#{counts := Counts}) ->
    buckets(Counts);
buckets(#{
    submitted := Sub,
    completed := Done,
    cancelled := Can,
    expired := Exp,
    unknown := Unk,
    pending := P,
    late := Late,
    faulted := Faulted
}) ->
    #{
        admitted => Sub,
        completed => Done - Late - Faulted,
        failed => Faulted + Can + Unk,
        expired => Exp + Late,
        in_flight => P
    }.

-doc """
The slot was lost (stopped, faulted or restarted) and now stands at
`Generation`, never lower. Every request in flight may or may not have run,
so each becomes `unknown`. Queued requests never reached a worker and stay
queued. The new journal starts empty, so the sequence and the ack restart.
""".
-spec lose(pos_integer(), ledger()) -> {ok | stale, ledger()}.
lose(Generation, #{generation := G} = L) when is_integer(Generation), Generation < G ->
    {stale, L};
lose(Generation, #{entries := Entries} = L0) when is_integer(Generation), Generation =< ?U64 ->
    Lost = lists:sort([Id || Id := #{state := S} <:- Entries, ?IN_FLIGHT(S)]),
    L = lists:foldl(
        fun(Id, Acc) ->
            #{entries := #{Id := E}} = Acc,
            {ok, Acc1} = settle(Id, E#{state := unknown}, [unknown], Acc),
            Acc1
        end,
        L0#{generation := Generation, last_seq := 0, ack := 0},
        Lost
    ),
    {ok, L}.

-doc """
The slot's worker is stopped with `Ack` as its final `request_ack`. The ack
is applied as `acked/2` would, then every request still published (so past
the ack) never ran and settles `cancelled`; the withdrawn ids, oldest first.
Queued and active requests are left as they are: `lose/2` settles those in
flight.
""".
-spec withdraw(non_neg_integer(), ledger()) -> {[id()], ledger()}.
withdraw(Ack, L0) when is_integer(Ack), Ack >= 0 ->
    #{entries := Entries} = L1 = acked(Ack, L0),
    %% A relaxed generator: it selects the published entries.
    Withdrawn = lists:sort([Id || Id := #{state := published} <- Entries]),
    L = lists:foldl(
        fun(Id, Acc) ->
            #{entries := #{Id := E}} = Acc,
            {ok, Acc1} = settle(Id, E#{state := cancelled}, [cancelled], Acc),
            Acc1
        end,
        L1,
        Withdrawn
    ),
    {Withdrawn, L}.

-doc """
What became of `Id`: its state, `forgotten` for a settled id the ledger no
longer keeps, `absent` for one never submitted.
""".
-spec state(id(), ledger()) -> state() | forgotten | absent.
state(Id, #{entries := Entries, high := High}) when ?IS_ID(Id) ->
    case Entries of
        #{Id := #{state := S}} -> S;
        #{} when Id =< High -> forgotten;
        #{} -> absent
    end.

-doc "The whole ledger as one observation.".
-spec view(ledger()) -> view().
view(#{generation := G, entries := Entries, counts := Counts}) ->
    #{generation => G, requests => #{Id => S || Id := #{state := S} <:- Entries}, counts => Counts}.

-doc "The tallies.".
-spec counts(ledger()) -> counts().
counts(#{counts := Counts}) -> Counts.

-doc "The slot generation the ledger follows.".
-spec generation(ledger()) -> pos_integer().
generation(#{generation := G}) -> G.

%% --- internal -------------------------------------------------------------

%% The tallies a completion moves: every one counts as completed, and the
%% ones that did not succeed also count as late or faulted for `buckets/1`.
completed(ok) -> [completed];
completed(deadline_expired) -> [completed, late];
completed(_) -> [completed, faulted].

settle(Id, Entry, Tallies, L) ->
    settle(Id, Entry, Tallies, L, ok).

%% Settles a pending request, then forgets the oldest settled ones past
%% `keep`.
settle(Id, Entry, Tallies, #{entries := Entries, counts := Counts} = L, Reply) ->
    Pending = maps:get(pending, Counts) - 1,
    Settled = L#{
        entries := Entries#{Id := Entry},
        counts := (bump(Tallies, Counts))#{pending := Pending}
    },
    {Reply, forget(Settled)}.

forget(#{entries := Entries, keep := Keep} = L) ->
    Settled = lists:sort([Id || Id := #{state := S} <:- Entries, not ?IN_FLIGHT(S), S =/= queued]),
    Drop = lists:sublist(Settled, max(0, length(Settled) - Keep)),
    L#{entries := maps:without(Drop, Entries)}.

bump(Keys, Counts) ->
    lists:foldl(fun(K, Acc) -> maps:update_with(K, fun(N) -> N + 1 end, Acc) end, Counts, Keys).

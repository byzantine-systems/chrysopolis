-module(chryso_drain).
-moduledoc """
What the dispatcher knows about one slot's drain, and the gate that lets the
slot stop (B6.9, law G1). A drain is the DRAIN entry the dispatcher
published at journal sequence `Seq` under request id `Id`, for the slot's
generation `G`. Three facts decide whether the slot may stop, each `unknown`
until an observation settles it:

| Fact | Known when |
|---|---|
| `fence` | the worker's `request_ack` reached `Seq`: it took the DRAIN, so it answers every later entry `draining` |
| `drained` | a `drained` completion at `G` named `Id`: every job the worker accepted before the DRAIN is answered |
| `ledger` | the dispatcher's ledger holds no request of the slot at `G` that is not terminal |

`gate/1` is their meet: `open` only when all three are known, otherwise
`{closed, Missing}`. Facts only rise. A fence once acked stays acked, a
drained once seen stays seen, and the ledger fact is the latest the
dispatcher reports, which the gate reads as known only while it is empty.
A completion of another generation, or naming another id, settles nothing
(G6). Nothing here reads a clock: a drain that never opens is ended by its
deadline in `chryso_slot_life`, never by the gate.

Laws (`prop_drain`), each with the planted defect that breaks it:

- the gate opens exactly on the meet of the three facts (the ledger fact
  dropped from the meet)
- `ack/2` and `completion/4` are monotone: once a fact is known no later
  input unsets it (a smaller ack unsetting the fence)
- any order of the same acks and completions gives the same facts
  (the last drained completion kept instead of any)
- a completion of another generation or id changes nothing (the id not
  compared)
""".

-export([new/3, ack/2, completion/4, ledger/2, gate/1, view/1, seq/1, id/1, generation/1]).
-export_type([drain/0, fact/0]).

-doc "One fact's knowledge.".
-type fact() :: unknown | known.

-doc "One slot's drain: its DRAIN entry and what is known of it.".
-opaque drain() :: #{
    generation := pos_integer(),
    id := pos_integer(),
    seq := pos_integer(),
    fence := fact(),
    drained := fact(),
    ledger := fact()
}.

-doc "A drain whose DRAIN entry took sequence `Seq` under id `Id`, at generation `G`.".
-spec new(pos_integer(), pos_integer(), pos_integer()) -> drain().
new(G, Id, Seq) when is_integer(G), G > 0, is_integer(Id), Id > 0, is_integer(Seq), Seq > 0 ->
    #{
        generation => G,
        id => Id,
        seq => Seq,
        fence => unknown,
        drained => unknown,
        ledger => unknown
    }.

-doc "The worker's `request_ack` at the drain's generation: the fence is known once it reaches the DRAIN.".
-spec ack(non_neg_integer(), drain()) -> drain().
ack(Ack, #{seq := Seq} = D) when is_integer(Ack), Ack >= Seq ->
    D#{fence := known};
ack(Ack, D) when is_integer(Ack), Ack >= 0 ->
    D.

-doc """
A completion the worker published at generation `G` for request `Id` of
`Kind`: a `drained` one naming the drain's id at its generation settles the
drained fact; any other changes nothing.
""".
-spec completion(pos_integer(), non_neg_integer(), atom(), drain()) -> drain().
completion(G, Id, drained, #{generation := G, id := Id} = D) ->
    D#{drained := known};
completion(_G, _Id, _Kind, D) ->
    D.

-doc "The dispatcher's latest count of the slot's requests not yet terminal at the drain's generation.".
-spec ledger(non_neg_integer(), drain()) -> drain().
ledger(0, D) ->
    D#{ledger := known};
ledger(N, D) when is_integer(N), N > 0 ->
    D#{ledger := unknown}.

-doc "`open` when every fact is known, else `{closed, Missing}` naming those that are not.".
-spec gate(drain()) -> open | {closed, [fence | drained | ledger]}.
gate(D) ->
    case [F || F <- [fence, drained, ledger], maps:get(F, D) =/= known] of
        [] -> open;
        Missing -> {closed, Missing}
    end.

-doc "The facts, for laws and status.".
-spec view(drain()) -> #{fence := fact(), drained := fact(), ledger := fact()}.
view(D) -> maps:with([fence, drained, ledger], D).

-doc "The DRAIN entry's journal sequence.".
-spec seq(drain()) -> pos_integer().
seq(#{seq := S}) -> S.

-doc "The DRAIN entry's request id.".
-spec id(drain()) -> pos_integer().
id(#{id := I}) -> I.

-doc "The generation the drain was published at.".
-spec generation(drain()) -> pos_integer().
generation(#{generation := G}) -> G.

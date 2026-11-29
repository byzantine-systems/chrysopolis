-module(chryso_journal).
-moduledoc """
One slot's one-writer journal as a value: what the producer has published
and how far the consumer has taken, the algebra `src/lib/journal/journal.c`
implements over a shared page. The producer publishes only with credit
against the consumer's ack, so it never overwrites an entry not yet taken.
Work leaves `reserve` entries free, so control entries always fit behind it.

The ack is the consumer's own: it lives in the consumer's page, and the
journal only reads it. `take/3` therefore takes the ack as an argument and
leaves the journal unchanged.

The entries taken are a homomorphism of the entries published under list
append. Laws (`prop_journal`), each with the planted defect that breaks it:

- the entries taken are the entries published, in order, none lost,
  repeated or reordered (take of the entry after the one asked for)
- taking after publishing `A` then `B` equals taking after publishing
  `A ++ B` (credit counted from the head)
- an ack ahead of the head, or more than capacity behind it, is
  `corrupt` and changes nothing (the capacity bound dropped)
- a head at 2^64 - 1 is `exhausted` for good (the head allowed past it)
- work stops with `reserve` entries free, control at capacity (the
  reserve dropped)
- a consumer of another generation reads `stale` (the generation check
  skipped)
- an entry the model no longer holds (a journal resumed past it) reads
  `lost`, never a crash (the lookup made partial), and a payload past
  `payload_size()` bytes is `invalid` on publish, as the C journal refuses
  it (the length check dropped)

`prop_journal_traces` replays the traces `suite_journal --traces` writes
from the C journal, so the two implementations agree result for result.
""".

-export([new/3, resume/4, publish/4, take/3, head/1, generation/1, payload_size/0]).
-export_type([journal/0, item/0, publish_result/0, take_result/0]).

-define(U64, 16#FFFFFFFFFFFFFFFF).
%% JournalEntry.payload, as the ABI lays it out.
-define(PAYLOAD, 192).

-doc """
What a producer publishes: an id, a kind tag and its payload. Any other key
is the producer's own: the journal stores the item whole and hands it back
untouched, reading only these three.
""".
-type item() :: #{
    id := non_neg_integer(), control := boolean(), payload := binary(), atom() => term()
}.

-doc "A generation's journal: its published items by sequence and its head.".
-opaque journal() :: #{
    generation := pos_integer(),
    capacity := pos_integer(),
    reserve := non_neg_integer(),
    head := non_neg_integer(),
    items := #{pos_integer() => item()}
}.

-doc "What a publish answers.".
-type publish_result() :: ok | full | corrupt | exhausted | invalid.

-doc "What a take answers.".
-type take_result() :: {ok, pos_integer(), item()} | empty | stale | corrupt | lost.

-doc """
A new generation's empty journal of `Capacity` entries, work leaving
`Reserve` free.
""".
-spec new(pos_integer(), pos_integer(), non_neg_integer()) -> journal().
new(Generation, Capacity, Reserve) when
    is_integer(Generation),
    Generation > 0,
    Generation =< ?U64,
    is_integer(Capacity),
    is_integer(Reserve),
    Reserve >= 0,
    Reserve < Capacity
->
    #{generation => Generation, capacity => Capacity, reserve => Reserve, head => 0, items => #{}}.

-doc """
A generation's journal as found mid-life, its head at `Head` and nothing
pending: what a producer rebuilds after it restarts, from the head its page
still holds. Entries already taken are not needed, and none past the
consumer's ack can be recovered, so a resumed journal starts drained.
""".
-spec resume(pos_integer(), pos_integer(), non_neg_integer(), non_neg_integer()) -> journal().
resume(Generation, Capacity, Reserve, Head) when is_integer(Head), Head >= 0, Head =< ?U64 ->
    (new(Generation, Capacity, Reserve))#{head := Head}.

-doc "The sequence of the newest published entry, 0 before any.".
-spec head(journal()) -> non_neg_integer().
head(#{head := Head}) -> Head.

-doc "The largest payload an entry carries, in bytes.".
-spec payload_size() -> pos_integer().
payload_size() -> ?PAYLOAD.

-doc "The journal's generation.".
-spec generation(journal()) -> pos_integer().
generation(#{generation := G}) -> G.

-doc """
Publishes `Item` past the head if the consumer's `Acked` leaves credit for
it: control may use every entry, work leaves the reserve free.
""".
-spec publish(item(), non_neg_integer(), boolean(), journal()) -> {publish_result(), journal()}.
publish(_Item, Acked, _Control, #{head := Head, capacity := Cap} = J) when
    is_integer(Acked), Acked > Head; is_integer(Acked), Head - Acked > Cap
->
    {corrupt, J};
publish(_Item, _Acked, _Control, #{head := ?U64} = J) ->
    {exhausted, J};
publish(#{payload := Payload}, _Acked, _Control, J) when byte_size(Payload) > ?PAYLOAD ->
    {invalid, J};
publish(
    Item, Acked, Control, #{head := Head, capacity := Cap, reserve := Reserve, items := Items} = J
) when is_integer(Acked), Acked >= 0, is_boolean(Control) ->
    Keep =
        case Control of
            true -> 0;
            false -> Reserve
        end,
    case Head - Acked + Keep >= Cap of
        true ->
            {full, J};
        false ->
            Next = Head + 1,
            %% Only the live window is kept: entries past capacity behind the
            %% head are overwritten in the page, so the model drops them too.
            Live = maps:remove(Next - Cap, Items),
            {ok, J#{head := Next, items := Live#{Next => Item}}}
    end.

-doc """
The entry after `Acked` for a consumer of `Generation`, without changing
the journal: the consumer moves its own ack.
""".
-spec take(non_neg_integer(), non_neg_integer(), journal()) -> take_result().
take(_Generation, Acked, #{head := Head, capacity := Cap}) when
    is_integer(Acked), Acked > Head; is_integer(Acked), Head - Acked > Cap
->
    corrupt;
take(_Generation, Acked, #{head := Acked}) ->
    empty;
take(Generation, _Acked, #{generation := G}) when Generation =/= G ->
    stale;
take(_Generation, Acked, #{items := Items}) when is_integer(Acked), Acked >= 0 ->
    Sequence = Acked + 1,
    case Items of
        #{Sequence := Item} -> {ok, Sequence, Item};
        #{} -> lost
    end.

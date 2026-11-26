-module(chryso_effect).
-moduledoc """
Fenced commands whose outcome may be lost, as a value: one per key (a
driver, a slot), each sent under the stamp of the observation it was
planned from. A command ends in one of three ways: a reply, a deadline, or
an observation that settles what the reply or the deadline left open. No
I/O and no clock: the controller sends, and feeds back replies, deadlines
and the stamps it reads (`chryso_stamp`).

A reply is classed by the caller:

- `acted`: the other side answered and its state moved (Root's `ok`,
  `already_done` or `stale`). The key waits for an observation newer than
  the stamp it was planned from, so it is never planned again from the
  page that planned it.
- `retry`: nothing changed and the command may be sent again (Root's
  `rate_limited`). The caller owns any backoff.
- `{refused, Reason}`: refused for good. The key stays failed until the
  caller `reset`s it, for a new want.

A deadline leaves the outcome unknown. The other side publishes after every
command it completes, so the next observation settles it: an equal stamp
proves nothing was done, and a newer one leaves either possible. That is a
relation, not a function:

| Truly | The settling observation reports |
|---|---|
| done | `either` |
| not done | `not_done` or `either` |

so a lost command is never reported `not_done` when it was done. That holds
only for an observation taken after the command could act, so reads are
numbered in the order the controller requests them, a command records the
number reached when it was sent (its mark), and only a read requested
later can settle it. The port serves its requests in order, so such a read
is answered after the command. An observation is judged at the time it was
taken. An earlier read is the event `early`, which changes nothing.

Each key moves through one transition table, listed by `transitions/0`
(`phase/2` is the state, and the event is the input as this key sees it):

| Phase | send | acted | retry | refused | deadline | newer | same | older | early | reset |
|---|---|---|---|---|---|---|---|---|---|---|
| idle | in_flight | | | | | | idle | | | idle |
| in_flight | in_flight | awaiting_newer | idle | failed | awaiting_any | in_flight | in_flight | in_flight | in_flight | in_flight |
| awaiting_newer | awaiting_newer | | | | | idle | awaiting_newer | awaiting_newer | awaiting_newer | awaiting_newer |
| awaiting_any | awaiting_any | | | | | idle | idle | awaiting_any | awaiting_any | awaiting_any |
| failed | failed | | | | | | failed | | | idle |

An idle or failed key holds no stamp, so every observation is `same` to it:
there is nothing to be newer or older than. A send to a key that is not
idle is refused and changes nothing. A reply or
deadline names its command's reference, so one for a command no longer in
flight (late, or never sent) changes nothing.

Laws (`prop_effect`), each killed by the planted defect beside it on a copy:

- at most one command is in flight per key, and references name one
  command each (a second send accepted while one is in flight)
- a late reply or deadline changes nothing (a reply matched by key, not
  by reference)
- an awaiting key settles exactly when the observation allows: a read
  requested after the command, with a newer stamp after `acted` and an
  equal or newer one after a deadline (`acted` released by an equal stamp,
  a read requested before the command settling it)
- a lost command's report is sound: never `not_done` when it was done
  (a newer stamp reported `not_done`)
- failure absorbs everything but `reset` (a send after a refusal
  accepted)
- every step follows a row of the table, the table is deterministic, and
  every row is reached
- a mark learnt with the outcome (`reply/4`, `deadline/3`) leaves what a
  send at that mark would (the provisional mark kept)
""".

-export([
    new/0,
    event/3,
    send/5,
    reply/3,
    reply/4,
    deadline/2,
    deadline/3,
    observe/3,
    reset/2,
    phase/2,
    in_flight/1,
    transitions/0
]).
-export_type([effects/0, phase/0, event/0, class/0, settled/0, input/0, mark/0]).

-doc "Where one key stands.".
-type phase() :: idle | in_flight | awaiting_newer | awaiting_any | failed.

-doc "What an input is to one key, the columns of the transition table.".
-type event() ::
    send | acted | retry | refused | deadline | newer | same | older | early | reset.

-doc "How many reads the controller had requested: a read's number, or a command's.".
-type mark() :: non_neg_integer().

-doc """
An input as the table sees it, for `event/3`. `reset` names its key in the
call, so it carries none.
""".
-type input() ::
    {send, term(), term(), chryso_stamp:stamp(), mark()}
    | {reply, term(), class()}
    | {deadline, term()}
    | {observe, chryso_stamp:stamp(), mark()}
    | reset.

-doc "How the caller classes a reply.".
-type class() :: acted | retry | {refused, atom()}.

-doc """
What an observation proved about a key it released: `caught_up` after an
acted reply, and for a lost command `not_done` or `either`.
""".
-type settled() :: caught_up | not_done | either.

-type entry() ::
    {in_flight, Ref :: term(), Stamp :: chryso_stamp:stamp(), mark()}
    | {awaiting, newer | any, chryso_stamp:stamp(), mark()}
    | {failed, atom()}.

-doc "Every key's command. A key with no entry is idle.".
-opaque effects() :: #{keys := #{term() => entry()}, refs := #{term() => term()}}.

-doc "No command anywhere.".
-spec new() -> effects().
new() ->
    #{keys => #{}, refs => #{}}.

-doc """
Send a command for `Key` under `Ref`, planned from the observation stamped
`Stamp`, when the controller had requested `Mark` reads. Refused, with
nothing changed, unless the key is idle and the reference unused.
""".
-spec send(
    Key :: term(),
    Ref :: term(),
    Stamp :: chryso_stamp:stamp(),
    Mark :: mark(),
    Effects :: effects()
) ->
    {ok, effects()} | {error, phase() | ref_in_use}.
send(Key, Ref, Stamp, Mark, #{keys := Keys, refs := Refs} = E) when
    is_tuple(Stamp), is_integer(Mark), Mark >= 0
->
    maybe
        idle ?= phase(Key, E),
        false ?= is_map_key(Ref, Refs),
        Entry = {in_flight, Ref, Stamp, Mark},
        {ok, E#{keys := Keys#{Key => Entry}, refs := Refs#{Ref => Key}}}
    else
        true -> {error, ref_in_use};
        Phase -> {error, Phase}
    end.

-doc """
The reply to the command sent under `Ref`. A reference with no command in
flight is late: nothing changes.
""".
-spec reply(Ref :: term(), Class :: class(), Effects :: effects()) ->
    {ok, term(), effects()} | {late, effects()}.
reply(Ref, Class, E) ->
    case flight(Ref, E) of
        {ok, Key, Stamp, Mark} -> {ok, Key, answered(Key, Ref, {Stamp, Mark}, Class, E)};
        late -> {late, E}
    end.

-doc """
`reply/3` for a controller that learns a command's mark only with its
outcome: `Mark`, the number of reads requested when the command was sent,
replaces the mark given to `send/5`. Equal to a `send/5` at `Mark` followed
by `reply/3`.
""".
-spec reply(Ref :: term(), Class :: class(), Mark :: mark(), Effects :: effects()) ->
    {ok, term(), effects()} | {late, effects()}.
reply(Ref, Class, Mark, E) when is_integer(Mark), Mark >= 0 ->
    case flight(Ref, E) of
        {ok, Key, Stamp, _Provisional} -> {ok, Key, answered(Key, Ref, {Stamp, Mark}, Class, E)};
        late -> {late, E}
    end.

-doc """
The deadline of the command sent under `Ref` passed: its outcome is unknown
until an observation settles it. Late, as for `reply/3`, when the command is
no longer in flight.
""".
-spec deadline(Ref :: term(), Effects :: effects()) -> {ok, term(), effects()} | {late, effects()}.
deadline(Ref, E) ->
    case flight(Ref, E) of
        {ok, Key, Stamp, Mark} -> {ok, Key, park(Key, Ref, {awaiting, any, Stamp, Mark}, E)};
        late -> {late, E}
    end.

-doc """
`deadline/2` with the command's mark learnt at the deadline, as for
`reply/4`. Equal to a `send/5` at `Mark` followed by `deadline/2`.
""".
-spec deadline(Ref :: term(), Mark :: mark(), Effects :: effects()) ->
    {ok, term(), effects()} | {late, effects()}.
deadline(Ref, Mark, E) when is_integer(Mark), Mark >= 0 ->
    case flight(Ref, E) of
        {ok, Key, Stamp, _Provisional} ->
            {ok, Key, park(Key, Ref, {awaiting, any, Stamp, Mark}, E)};
        late ->
            {late, E}
    end.

-doc """
An observation stamped `Stamp` from the read numbered `Mark`: every awaiting
key it allows is released to idle, with what the observation proved about
it.
""".
-spec observe(Stamp :: chryso_stamp:stamp(), Mark :: mark(), Effects :: effects()) ->
    {[{term(), settled()}], effects()}.
observe(Stamp, Mark, #{keys := Keys} = E) when is_tuple(Stamp), is_integer(Mark), Mark >= 0 ->
    Released = lists:sort([
        {Key, Settled}
     || Key := {awaiting, _, _, _} = Entry <- Keys,
        Settled <- settles(Entry, Stamp, Mark)
    ]),
    {Released, E#{keys := maps:without([K || {K, _} <- Released], Keys)}}.

-doc "Lift a refusal for `Key`, for a new want. Any other phase is kept.".
-spec reset(Key :: term(), Effects :: effects()) -> effects().
reset(Key, #{keys := Keys} = E) ->
    case Keys of
        #{Key := {failed, _}} -> E#{keys := maps:remove(Key, Keys)};
        #{} -> E
    end.

-doc "Where `Key` stands.".
-spec phase(Key :: term(), Effects :: effects()) -> phase().
phase(Key, #{keys := Keys}) ->
    case Keys of
        #{Key := {in_flight, _, _, _}} -> in_flight;
        #{Key := {awaiting, newer, _, _}} -> awaiting_newer;
        #{Key := {awaiting, any, _, _}} -> awaiting_any;
        #{Key := {failed, _}} -> failed;
        #{} -> idle
    end.

-doc """
What `Input` is to `Key`, the column of the table it takes: `none` when it
does not address the key (another key's command, or a reply or deadline
under a reference no longer in flight). An observation is `newer`, `same`
or `older` than the stamp the key holds, and `same` to a key holding none.
""".
-spec event(Key :: term(), Input :: input(), Effects :: effects()) -> event() | none.
event(Key, {send, Key, _Ref, _Stamp, _Mark}, _E) ->
    send;
event(_Key, reset, _E) ->
    reset;
event(Key, {reply, Ref, Class}, E) ->
    case flight(Ref, E) of
        {ok, Key, _, _} -> class_event(Class);
        _ -> none
    end;
event(Key, {deadline, Ref}, E) ->
    case flight(Ref, E) of
        {ok, Key, _, _} -> deadline;
        _ -> none
    end;
event(Key, {observe, Seen, Read}, #{keys := Keys}) ->
    case Keys of
        #{Key := {in_flight, _, _, Sent}} when Read =< Sent -> early;
        #{Key := {awaiting, _, _, Sent}} when Read =< Sent -> early;
        #{Key := {in_flight, _, Stamp, _}} -> compare(Seen, Stamp);
        #{Key := {awaiting, _, Stamp, _}} -> compare(Seen, Stamp);
        #{} -> same
    end;
event(_Key, _Input, _E) ->
    none.

-spec class_event(class()) -> acted | retry | refused.
class_event(acted) -> acted;
class_event(retry) -> retry;
class_event({refused, _}) -> refused.

-spec compare(chryso_stamp:stamp(), chryso_stamp:stamp()) -> newer | same | older.
compare(Seen, Stamp) when Seen > Stamp -> newer;
compare(Stamp, Stamp) -> same;
compare(_Seen, _Stamp) -> older.

-doc "The commands in flight, as `{Key, Ref}`, by key.".
-spec in_flight(Effects :: effects()) -> [{term(), term()}].
in_flight(#{keys := Keys}) ->
    lists:sort([{Key, Ref} || Key := {in_flight, Ref, _, _} <- Keys]).

-doc """
Every transition one key can take, as `{Phase, Event, Next}`. A pair the
table does not list cannot occur: `acted`, `retry`, `refused` and
`deadline` reach a key only while its command is in flight.
""".
-spec transitions() -> [{phase(), event(), phase()}].
transitions() ->
    Observe = [newer, same, older, early],
    [{idle, send, in_flight}, {idle, same, idle}, {idle, reset, idle}] ++
        [
            {in_flight, send, in_flight},
            {in_flight, acted, awaiting_newer},
            {in_flight, retry, idle},
            {in_flight, refused, failed},
            {in_flight, deadline, awaiting_any},
            {in_flight, reset, in_flight}
        ] ++
        [{in_flight, O, in_flight} || O <- Observe] ++
        [
            {awaiting_newer, send, awaiting_newer},
            {awaiting_newer, newer, idle},
            {awaiting_newer, same, awaiting_newer},
            {awaiting_newer, older, awaiting_newer},
            {awaiting_newer, early, awaiting_newer},
            {awaiting_newer, reset, awaiting_newer},
            {awaiting_any, send, awaiting_any},
            {awaiting_any, newer, idle},
            {awaiting_any, same, idle},
            {awaiting_any, older, awaiting_any},
            {awaiting_any, early, awaiting_any},
            {awaiting_any, reset, awaiting_any},
            {failed, send, failed},
            {failed, same, failed},
            {failed, reset, idle}
        ].

%% --- internals ------------------------------------------------------------------

-spec flight(term(), effects()) -> {ok, term(), chryso_stamp:stamp(), mark()} | late.
flight(Ref, #{keys := Keys, refs := Refs}) ->
    maybe
        #{Ref := Key} ?= Refs,
        #{Key := {in_flight, Ref, Stamp, Mark}} ?= Keys,
        {ok, Key, Stamp, Mark}
    else
        _ -> late
    end.

-spec answered(term(), term(), {chryso_stamp:stamp(), mark()}, class(), effects()) -> effects().
answered(Key, Ref, {Stamp, Mark}, acted, E) ->
    park(Key, Ref, {awaiting, newer, Stamp, Mark}, E);
answered(Key, Ref, _Sent, retry, #{keys := Keys, refs := Refs} = E) ->
    E#{keys := maps:remove(Key, Keys), refs := maps:remove(Ref, Refs)};
answered(Key, Ref, _Sent, {refused, Reason}, E) when is_atom(Reason) ->
    park(Key, Ref, {failed, Reason}, E).

%% The command is no longer in flight: its reference is forgotten, so a
%% later reply or deadline under it is late.
-spec park(term(), term(), entry(), effects()) -> effects().
park(Key, Ref, Entry, #{keys := Keys, refs := Refs} = E) ->
    E#{keys := Keys#{Key := Entry}, refs := maps:remove(Ref, Refs)}.

%% What an observation stamped Seen, from the read numbered Read, proves
%% about an awaiting key, if it releases it. Only a read requested after
%% the command was sent can.
-spec settles(entry(), chryso_stamp:stamp(), mark()) -> [settled()].
settles({awaiting, _, _, Sent}, _Seen, Read) when Read =< Sent -> [];
settles({awaiting, newer, Stamp, _}, Seen, _Read) when Seen > Stamp -> [caught_up];
settles({awaiting, any, Stamp, _}, Seen, _Read) when Seen > Stamp -> [either];
settles({awaiting, any, Stamp, _}, Stamp, _Read) -> [not_done];
settles(_Entry, _Seen, _Read) -> [].

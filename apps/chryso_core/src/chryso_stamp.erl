-module(chryso_stamp).
-moduledoc """
A newest-wins register: what is known of something read more than once, as
a value. Each read is `known(Stamp, Value)`, a read that told nothing is
`unknown()`, and `merge/2` keeps the newest. Root's status page is one
instance (`chryso_observe`, stamped `{root_generation, seq}`), a worker's
status page another (`{generation, status_seq}`).

A stamp is a tuple of non-negative integers, compared in tuple order, so the
first field outranks the rest: a page from an older generation never wins,
whatever its sequence. Every stamp one register sees has the same arity.

| Operation | `view` | `stamp` | `newer(R, Than)` |
|---|---|---|---|
| `unknown()` | `unknown` | `unknown` | `false` |
| `known(S, V)` | `{S, V}` | `S` | `S > Than` |
| `merge(A, B)` | the pair with the greater stamp | the greater | of the merged stamp |
| `map(F, R)` | `{S, F(V)}` | unchanged | unchanged |

`merge` makes registers a semilattice. Laws (`prop_stamp`), held at every
instance, each with the planted defect that breaks it:

- `merge` is associative, commutative and idempotent, with `unknown()` its
  identity, so folding reads in any order, repeated or not, gives one
  answer (the first argument kept on a tie)
- for distinct stamps the greater one's pair wins (the older kept)
- for equal stamps the result is one of the two pairs, the same whichever
  comes first: a tie is a relation, not a choice of side (a third value
  made up on a tie)
- the merged stamp is at least each one merged (stamps compared by their
  first field alone)
- `newer(R, Than)` holds exactly when R's stamp is above `Than`, and `unknown()`
  is never newer (an equal stamp counted as newer)
- `map(F)` commutes with `merge` when the stamps differ (`map` applied after
  choosing by value). On a tie it does not for every `F`: the tie is broken
  by value, so an `F` that reverses the value order, negation for one,
  changes which pair wins. The suite pins that counterexample.

Non-law: two reads with one stamp and different values are a writer fault
(Root's `root_status_observe` treats them so). `merge` still picks one, by
term order, so it stays total and commutative, but neither pick is a claim.
""".

-export([unknown/0, known/2, merge/2, view/1, stamp/1, newer/2, map/2]).
-export_type([register/2, stamp/0]).

-doc "A tuple of non-negative integers, compared in tuple order.".
-type stamp() :: tuple().

-doc "Nothing known, or the newest read with its stamp.".
-opaque register(S, V) :: unknown | {known, S, V}.

-doc "Knowing nothing: the merge identity.".
-spec unknown() -> register(_, _).
unknown() ->
    unknown.

-doc """
Knowledge of one read stamped `Stamp`. A stamp that is not a non-empty tuple
of non-negative integers fails: stamps come from decoded pages, so a bad
one is a caller bug, not input to refuse.
""".
-spec known(Stamp :: S, Value :: V) -> register(S, V) when S :: stamp().
known(Stamp, Value) when is_tuple(Stamp), tuple_size(Stamp) > 0 ->
    case lists:all(fun(N) -> is_integer(N) andalso N >= 0 end, tuple_to_list(Stamp)) of
        true -> {known, Stamp, Value};
        false -> error({bad_stamp, Stamp})
    end.

-doc "The newer of two registers.".
-spec merge(A :: register(S, V), B :: register(S, V)) -> register(S, V).
merge(unknown, R) ->
    R;
merge(R, unknown) ->
    R;
merge({known, _, _} = A, {known, _, _} = B) ->
    max(A, B).

-doc "The newest read, or `unknown`.".
-spec view(Register :: register(S, V)) -> unknown | {S, V}.
view(unknown) ->
    unknown;
view({known, Stamp, Value}) ->
    {Stamp, Value}.

-doc "The newest stamp, or `unknown`.".
-spec stamp(Register :: register(S, _)) -> unknown | S.
stamp(unknown) ->
    unknown;
stamp({known, Stamp, _}) ->
    Stamp.

-doc "Whether the register holds a read stamped above `Than`.".
-spec newer(Register :: register(S, _), Than :: S) -> boolean().
newer(unknown, _Than) ->
    false;
newer({known, Stamp, _}, Than) ->
    Stamp > Than.

-doc "The same register with `F` applied to its value.".
-spec map(F :: fun((V) -> W), Register :: register(S, V)) -> register(S, W).
map(_F, unknown) ->
    unknown;
map(F, {known, Stamp, Value}) ->
    {known, Stamp, F(Value)}.

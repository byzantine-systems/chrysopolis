-module(chryso_cond).
-moduledoc """
A controller's published conditions, as a value, shaped like Kubernetes
conditions: one per type, each with a status, a reason, the generation it was observed at
and the time of its last status transition. Drivers and slots both publish
through it, so a reader judges either the same way.

| Operation | `get(T)` | reported as | `since` |
|---|---|---|---|
| `new()` | `absent` | | |
| `set(T, S, R, G, Now)` | `{S, R, G}` | `changed` exactly when status, reason or generation differ | `Now` when the status changed, otherwise kept |
| the same with G below the stored generation | unchanged | `stale` | kept |

`absent` (never set) is not `unknown` (set, and not knowable): a reader can
tell a condition nobody published from one its writer could not decide.
`healthy/3` holds only when every named type is `true` and was observed at
the generation asked about, so an old answer cannot make a new generation
ready, and `unknown` is never healthy.

Each type's status moves through one transition table, `transitions/0`
(`status/2` is the state, the event is the status set, or `stale`):

| Status | true | false | unknown | stale |
|---|---|---|---|---|
| absent | true | false | unknown | |
| true | true | false | unknown | true |
| false | true | false | unknown | false |
| unknown | true | false | unknown | unknown |

Laws (`prop_cond`), each killed by the planted defect beside it on a copy:

- `set` is idempotent: the second of two identical sets is `same` and
  changes nothing (`since` restamped on every set)
- `since` moves exactly when the status changes, not on a reason or
  generation change alone (`since` restamped on a reason change)
- a set observed at a generation below the stored one is `stale` and
  changes nothing (a stale write accepted)
- sets of different types commute, so writers owning disjoint types never
  fight (a set that clears the other types)
- `changed` is reported exactly when the condition other than `since`
  differs, so a controller publishes only on change (`changed` reported on
  every set)
- `healthy` is true exactly when every type named is `true` at the
  generation asked (`unknown` counted healthy, the generation not compared)
- every set follows a row of the table, which is deterministic and fully
  reached
""".

-export([new/0, set/6, get/2, status/2, healthy/3, list/1, transitions/0]).
-export_type([conds/0, status/0, condition/0, outcome/0]).

-doc "A condition's status.".
-type status() :: true | false | unknown.

-doc "One published condition.".
-type condition() :: #{
    status := status(),
    reason := atom(),
    observed_generation := non_neg_integer(),
    since := integer()
}.

-doc "What a set did.".
-type outcome() :: changed | same | stale.

-doc "Conditions by type.".
-opaque conds() :: #{atom() => condition()}.

-define(IS_STATUS(S), (S =:= true orelse S =:= false orelse S =:= unknown)).

-doc "No condition published.".
-spec new() -> conds().
new() ->
    #{}.

-doc """
Publish condition `Type` as `Status` for `Reason`, observed at generation
`Gen`, at time `Now`. An observation older than the stored one is refused
as `stale`.
""".
-spec set(
    Type :: atom(),
    Status :: status(),
    Reason :: atom(),
    Gen :: non_neg_integer(),
    Now :: integer(),
    Conds :: conds()
) -> {outcome(), conds()}.
set(Type, Status, Reason, Gen, Now, Conds) when
    is_atom(Type), ?IS_STATUS(Status), is_atom(Reason), is_integer(Gen), Gen >= 0, is_integer(Now)
->
    case Conds of
        #{Type := #{observed_generation := Old}} when Gen < Old ->
            {stale, Conds};
        #{Type := #{status := Status, reason := Reason, observed_generation := Gen}} ->
            {same, Conds};
        #{Type := #{status := Status, since := Since}} ->
            {changed, Conds#{Type := condition(Status, Reason, Gen, Since)}};
        #{} ->
            {changed, Conds#{Type => condition(Status, Reason, Gen, Now)}}
    end.

-spec condition(status(), atom(), non_neg_integer(), integer()) -> condition().
condition(Status, Reason, Gen, Since) ->
    #{status => Status, reason => Reason, observed_generation => Gen, since => Since}.

-doc "Condition `Type`, or `absent` when it was never published.".
-spec get(Type :: atom(), Conds :: conds()) -> absent | condition().
get(Type, Conds) ->
    maps:get(Type, Conds, absent).

-doc "The status of condition `Type`, or `absent`, the state of its table.".
-spec status(Type :: atom(), Conds :: conds()) -> absent | status().
status(Type, Conds) ->
    case Conds of
        #{Type := #{status := S}} -> S;
        #{} -> absent
    end.

-doc """
Whether every type in `Types` is `true` and was observed at generation
`Gen`. An empty `Types` is not healthy: nothing was asked.
""".
-spec healthy(Types :: [atom()], Gen :: non_neg_integer(), Conds :: conds()) -> boolean().
healthy([], _Gen, _Conds) ->
    false;
healthy(Types, Gen, Conds) ->
    lists:all(
        fun(T) ->
            case Conds of
                #{T := #{status := true, observed_generation := Gen}} -> true;
                #{} -> false
            end
        end,
        Types
    ).

-doc "Every published condition, by type.".
-spec list(Conds :: conds()) -> [{atom(), condition()}].
list(Conds) ->
    lists:sort(maps:to_list(Conds)).

-doc """
Every transition one type's status can take, as `{Status, Event, Next}`: the
event is the status set, or `stale` for a refused set.
""".
-spec transitions() -> [{absent | status(), status() | stale, absent | status()}].
transitions() ->
    Set = [true, false, unknown],
    [{absent, S, S} || S <- Set] ++
        [{From, S, S} || From <- Set, S <- Set] ++
        [{From, stale, From} || From <- Set].

-module(chryso_slot_observe).
-moduledoc """
One worker slot's conditions, like Kubernetes status conditions, derived
from one view: Root's row for the slot, the slot's status page and the
want the BEAM itself wrote (the generation and identity CRC it committed).

The view is the only observation. Every condition is computed from it on
demand and never stored, so a condition cannot outlive the facts behind it.

Each condition is `true`, `false` or `unknown` and carries the generation
it describes, as Kubernetes conditions carry `observedGeneration`:

| Condition | True when |
|---|---|
| `launched` | Root's row holds the wanted generation |
| `registered` | launched, and Root's row is `live` |
| `initialized` | registered, and the page is `ready` at that generation with the CRC the BEAM wrote |
| `failed` | launched (or unknown), and the page is `failed` at the wanted generation; `reason` then names why |
| `superseded` | Root's row holds a newer generation than the wanted one: the want is stale, and the next generation must come from Root's row |

`unknown` stands for a fact that could not be read (no Root row, a torn
page) and is never read as healthy. An `invalid` page (a stable copy the
codec rejects) is a fact: the worker wrote garbage, so a registered slot
with one is not initialized, rather than unknown.

Laws (`prop_slot_observe`), each killed by the planted defect beside it on
a copy:

- unknown or torn is never initialized (a torn page read as ready)
- a page ready at a generation other than the wanted one is not
  initialized (the generation comparison dropped)
- initialized implies registered implies launched (initialized taken from
  the page alone)
- progress, the round echo and the heartbeat ticks never decide a
  condition: they are liveness evidence, not readiness (initialized also
  requiring progress, or a heartbeat)
- with no want, a dormant page under a `stopped` row is not launched and
  never failed
- superseded and launched are never both true (superseded at an equal
  generation)
- failed implies launched is not false: Root never started a generation
  it does not hold, so a page claiming to have failed at it is not believed
  (failed taken from the page alone)
""".

-export([conditions/1]).
-export_type([
    view/0, root_row/0, worker/0, want/0, conditions/0, truth/0, phase/0, fail_reason/0
]).

-doc "Root's row for the slot, or `unknown` when no page could be read.".
-type root_row() ::
    unknown
    | #{state := live | stopped | gone | quarantined | unset, slot_generation := non_neg_integer()}.

-doc "A worker's phase, as `WorkerPhase` names it.".
-type phase() :: unset | booting | scrubbing | reconciling | ready | failed | draining | drained.

-doc "Why a worker failed, as `WorkerFailReason` names it.".
-type fail_reason() ::
    none
    | identity_magic
    | identity_version
    | identity_slot
    | identity_class
    | identity_generation
    | identity_reserved
    | identity_checksum
    | identity_desired
    | journal.

-doc """
The slot's status page as read: `dormant` (never written), `torn` (no
stable copy), `invalid` (a stable copy the codec rejects), or its fields.
""".
-type worker() ::
    dormant
    | torn
    | invalid
    | #{
        generation := non_neg_integer(),
        phase := phase(),
        reason := fail_reason(),
        progress := non_neg_integer(),
        round_echo := non_neg_integer(),
        heartbeat_ticks := non_neg_integer(),
        identity_crc := non_neg_integer()
    }.

-doc "What the BEAM committed for the slot, or `none` before any assignment.".
-type want() :: none | #{generation := pos_integer(), identity_crc := non_neg_integer()}.

-doc "One slot's view: the only thing the conditions read.".
-type view() :: #{root := root_row(), worker := worker(), want := want()}.

-doc "A condition's value.".
-type truth() :: true | false | unknown.

-doc """
Each condition with the generation it describes (0 with no want), and the
worker's reason while `failed` is true, `none` otherwise.
""".
-type conditions() :: #{
    launched := {truth(), non_neg_integer()},
    registered := {truth(), non_neg_integer()},
    initialized := {truth(), non_neg_integer()},
    failed := {truth(), non_neg_integer()},
    superseded := {truth(), non_neg_integer()},
    reason := fail_reason()
}.

-doc "The slot's conditions, computed from its view alone.".
-spec conditions(view()) -> conditions().
conditions(#{root := Root, worker := Worker, want := Want}) ->
    G = wanted(Want),
    Launched = launched(Root, G),
    Registered = registered(Launched, Root),
    {Failed, Reason} = failed(Launched, Worker, G),
    #{
        launched => {Launched, G},
        registered => {Registered, G},
        initialized => {initialized(Registered, Worker, Want), G},
        failed => {Failed, G},
        superseded => {superseded(Root, G), G},
        reason => Reason
    }.

-spec wanted(want()) -> non_neg_integer().
wanted(none) -> 0;
wanted(#{generation := G}) -> G.

-spec launched(root_row(), non_neg_integer()) -> truth().
launched(unknown, _G) -> unknown;
launched(_Row, 0) -> false;
launched(#{slot_generation := G}, G) -> true;
launched(_Row, _G) -> false.

-spec registered(truth(), root_row()) -> truth().
registered(true, #{state := live}) -> true;
registered(true, _Row) -> false;
registered(Launched, _Row) -> Launched.

%% Only a registered slot can be initialized, so this one implies the other
%% two by construction. A torn page under a registered slot is unknown.
-spec initialized(truth(), worker(), want()) -> truth().
initialized(true, torn, _Want) ->
    unknown;
initialized(
    true,
    #{generation := G, phase := ready, identity_crc := Crc},
    #{generation := G, identity_crc := Crc}
) ->
    true;
initialized(true, _Worker, _Want) ->
    false;
initialized(Registered, _Worker, _Want) ->
    Registered.

%% A failure is believed only for a generation Root may have started, so a
%% failed slot is never one Root reports as not launched.
-spec failed(truth(), worker(), non_neg_integer()) -> {truth(), fail_reason()}.
failed(false, _Worker, _G) -> {false, none};
failed(_Launched, _Worker, 0) -> {false, none};
failed(_Launched, torn, _G) -> {unknown, none};
failed(_Launched, #{generation := G, phase := failed, reason := Reason}, G) -> {true, Reason};
failed(_Launched, _Worker, _G) -> {false, none}.

%% Root runs a newer incarnation than the one wanted: a stale want, as after a
%% BEAM reset lost what it had committed.
-spec superseded(root_row(), non_neg_integer()) -> truth().
superseded(unknown, _G) -> unknown;
superseded(#{slot_generation := Current}, G) when Current > G -> true;
superseded(_Row, _G) -> false.

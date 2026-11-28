-module(chryso_reconciler).
-moduledoc """
The controller behaviour. A callback module is a pure reconciler, a Mealy
machine: `step/3` is its transition, `report/1` its one output. An engine
(a gen_statem) runs it and performs its effects.

| Callback | Role |
|---|---|
| `init/1` | build a model from validated params |
| `observe/2` | absorb a read: no effects, idempotent |
| `event/2` | absorb a tick, a reply, a deadline or admitted intent: no effects |
| `plan/1` | the only source of effects |
| `report/1` | conditions per key (`chryso_cond`) and when to run next (`chryso_wake`) |
| `phase/1` | `idle` or `in_flight`: the engine's state |
| `kind/1` | the table column an input belongs to |
| `transitions/0` | every allowed `{Phase, Kind, Phase}` move |
| `admit/2` | validate intent: events to feed, or a refusal that changes nothing |
| `ready/1` (optional) | readiness of a composite, from its parts |

`step/3` is the one composition: `{observed, Obs}` goes to `observe/2`, any
other input to `event/2`, then `plan/1`. Its wake is read from `report/1` of
the new model, so the wake an engine arms and the wake a reader sees cannot
differ. An engine checks every step with `allowed/4`. `forbidden/1` lists
the moves a table rules out, for negative tests.

`ready/2` is what a gate or a count reads: a module's own `ready/1` when it
exports one (a fleet, a waves), else at least one key and each key's
`ready` condition true. A composite's report flattens its parts' keys, so a
part with no keys yet would vanish from it; its own `ready/1` keeps it.

Effects are values the engine performs. Their shapes are the callback
module's own. Models must be plain data (no pid, reference or fun), so
steps replay and compare on any node.
""".

-export([step/3, allowed/4, forbidden/1, phases/0, ready/2, counts/2]).
-export_type([phase/0, input/0, model/0, effect/0, intent/0, kind/0]).

-doc "Where a controller stands: no command out, or one in flight.".
-type phase() :: idle | in_flight.

-doc "A callback module's state: plain data.".
-type model() :: term().

-doc "An action for the engine to perform, in the callback module's own shape.".
-type effect() :: term().

-doc "What a caller asks for, before `admit/2` validates it.".
-type intent() :: term().

-doc "A column of the transition table.".
-type kind() :: atom().

-doc "An input: a read, or anything else the controller absorbs.".
-type input() :: {observed, term()} | term().

-doc "Build a model from validated params.".
-callback init(Params :: term()) -> {ok, model()} | {error, {bad_config, atom()}}.
-doc "Absorb a read. No effects, and idempotent.".
-callback observe(Observation :: term(), model()) -> model().
-doc "Absorb a tick, a reply, a deadline or admitted intent. No effects.".
-callback event(Event :: term(), model()) -> model().
-doc "The effects the model calls for now: the only source of effects.".
-callback plan(model()) -> {[effect()], model()}.
-doc "Conditions per key, and when to run next: the one observation.".
-callback report(model()) ->
    #{conditions := #{term() => chryso_cond:conds()}, wake := chryso_wake:wake()}.
-doc "Whether a command is in flight: the engine's state.".
-callback phase(model()) -> phase().
-doc "The transition table column an input belongs to.".
-callback kind(input()) -> kind().
-doc "Every allowed `{Phase, Kind, Phase}` move.".
-callback transitions() -> [{phase(), kind(), phase()}].
-doc "Validate intent: the events to feed, or a refusal that changes nothing.".
-callback admit(intent(), model()) -> {ok, Reply :: term(), Events :: [term()]} | {error, atom()}.
-doc "Whether a composite is ready, from its parts. Leaves leave it out.".
-callback ready(model()) -> boolean().
-optional_callbacks([ready/1]).

-doc "Absorb one input, plan, and read when to run next from the report.".
-spec step(Mod :: module(), Input :: input(), Model :: model()) ->
    {chryso_wake:wake(), [effect()], model()}.
step(Mod, Input, Model) ->
    Absorbed =
        case Input of
            {observed, Obs} -> Mod:observe(Obs, Model);
            _ -> Mod:event(Input, Model)
        end,
    {Effects, Planned} = Mod:plan(Absorbed),
    #{wake := Wake} = Mod:report(Planned),
    {Wake, Effects, Planned}.

-doc """
Whether `Model` is ready: its module's `ready/1`, or each of its keys ready.
`Mod` is loaded, since `Model` was built by its `init/1`, so asking whether
it exports `ready/1` is sound.
""".
-spec ready(Mod :: module(), Model :: model()) -> boolean().
ready(Mod, Model) ->
    case erlang:function_exported(Mod, ready, 1) of
        true ->
            Mod:ready(Model);
        false ->
            #{conditions := Cs} = Mod:report(Model),
            map_size(Cs) > 0 andalso
                lists:all(fun(C) -> chryso_cond:status(ready, C) =:= true end, maps:values(Cs))
    end.

-doc """
A model's keys counted by their `ready` condition, after Kubernetes'
ReadyReplicas: true is ready, false not ready, unknown or absent unknown.
""".
-spec counts(Mod :: module(), Model :: model()) ->
    #{
        total := non_neg_integer(),
        ready := non_neg_integer(),
        not_ready := non_neg_integer(),
        unknown := non_neg_integer()
    }.
counts(Mod, Model) ->
    #{conditions := Cs} = Mod:report(Model),
    Statuses = [chryso_cond:status(ready, C) || _ := C <- Cs],
    #{
        total => length(Statuses),
        ready => length([x || true <- Statuses]),
        not_ready => length([x || false <- Statuses]),
        unknown => length([x || S <- Statuses, S =/= true, S =/= false])
    }.

-doc "Whether `Mod`'s table allows moving from `From` to `To` on `Kind`.".
-spec allowed(Mod :: module(), From :: phase(), Kind :: kind(), To :: phase()) -> boolean().
allowed(Mod, From, Kind, To) ->
    lists:member({From, Kind, To}, Mod:transitions()).

-doc "Every phase.".
-spec phases() -> [phase()].
phases() ->
    [idle, in_flight].

-doc """
The moves `Mod`'s table rules out: every phase pair for each kind the table
names, minus the allowed ones.
""".
-spec forbidden(Mod :: module()) -> [{phase(), kind(), phase()}].
forbidden(Mod) ->
    Table = Mod:transitions(),
    Kinds = lists:usort([K || {_, K, _} <- Table]),
    [
        {From, K, To}
     || From <- phases(), K <- Kinds, To <- phases(), not lists:member({From, K, To}, Table)
    ].

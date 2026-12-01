-module(chryso_slots).
-moduledoc """
The pool's API, and the specs its controllers run from. Each slot has one
liveness controller (`chryso_slot_live` on `chryso_controller`, through
`chryso_slot_adapter`) registered as `name(K)`, started by
`chryso_slot_keeper` under `chryso_slot_sup`. The pool operator
(`chryso_pool_set` through `chryso_operator_adapter`) is registered as
`chryso_pool_operator` and keeps one controller running per slot.

`deployed(K, G)` is the one readiness predicate: slot `K` is deployed at
generation `G` when its `ready` condition is true at `G` (initialized at `G`
and live). Everything that routes work to a slot asks this, never a phase.

Calls time out after 5 seconds. A slot whose controller is down answers
`unknown` to `status/0` and `describe/1`, and `false` to `deployed/2`.
""".

-export([start_slot/2, slot_spec/2, operator_spec/1, fleet_spec/1, name/1, slots/1]).
-export([status/0, describe/1, want/3, revive/1, deployed/2]).
-export([assign/2, release/1, reclaim/1, pardon/1, fleet/0, fleet_replay/0, ready_routes/1]).
-export_type([config/0, fleet_config/0]).

-define(OPERATOR, chryso_pool_operator).
-define(FLEET, chryso_pool_fleet).
%% How long one START, STOP or commit may take before its outcome is
%% settled by the next snapshot.
-define(COMMAND_MS, 2000).
-define(TIMEOUT, 5000).
-define(READ_DEADLINE_MS, 2000).
-define(RING, 64).

-doc """
The pool's config: its device and layout, the liveness rounds (period, bump
deadline, rounds to hang, grace), how often each controller re-reads, how
long a start may take, the operator's backoff, and the hung share that marks
the pool degraded.
""".
-type config() :: #{
    device := module(),
    layout := chryso_pool_page:layout(),
    round_ms := pos_integer(),
    round_deadline_ms := pos_integer(),
    hang_rounds := pos_integer(),
    grace_rounds := non_neg_integer(),
    resync_ms := pos_integer(),
    %% The pool port's scan tick (chryso_pool_port), 0 or absent for none.
    scan_ms => non_neg_integer(),
    %% Overrides of the dispatcher's defaults (chryso_pool_sup).
    dispatch => map(),
    %% The metrics sampler's period and ring (chryso_metrics).
    metrics => #{period_ms => non_neg_integer(), ring => pos_integer()},
    %% The slot lifecycle's disruption budgets (chryso_budget), default one
    %% release at a time.
    disruption => [map()],
    %% How long a release's drain may take before the slot is fenced.
    drain_deadline_ms => pos_integer(),
    %% How long a faulted slot waits for the dispatcher's settle.
    settle_deadline_ms => pos_integer(),
    %% Quarantines of one workload's slots before it is refused.
    poison_budget => pos_integer() | infinity,
    start_deadline_ms := pos_integer(),
    backoff := chryso_backoff:config(),
    degraded_percent := 0..100
}.

-doc "The part of the pool's config the slot lifecycle reads.".
-type fleet_config() :: #{
    layout := chryso_pool_page:layout(),
    start_deadline_ms := pos_integer(),
    backoff := chryso_backoff:config(),
    resync_ms := pos_integer(),
    disruption => [map()],
    drain_deadline_ms => pos_integer(),
    settle_deadline_ms => pos_integer(),
    poison_budget => pos_integer() | infinity,
    atom() => term()
}.

-doc "Slot `K`'s controller, for the slot supervisor.".
-spec start_slot(Config :: config(), K :: non_neg_integer()) -> gen_statem:start_ret().
start_slot(Config, K) ->
    chryso_controller:start_link(name(K), slot_spec(Config, K)).

-doc "The engine spec of slot `K`'s controller. Its want is kept per slot.".
-spec slot_spec(Config :: config(), K :: non_neg_integer()) -> chryso_controller:spec().
slot_spec(Config, K) ->
    #{round_ms := Round, round_deadline_ms := D, resync_ms := Resync} = Config,
    #{
        mod => chryso_slot_live,
        params => #{
            slot => K,
            round_ms => Round,
            deadline_ms => D,
            hang_rounds => maps:get(hang_rounds, Config),
            grace_rounds => maps:get(grace_rounds, Config)
        },
        adapter => chryso_slot_adapter,
        adapter_params => #{slot => K},
        resync_ms => Resync,
        read_deadline_ms => ?READ_DEADLINE_MS,
        ring => ?RING,
        intent_key => {?MODULE, want, K}
    }.

-doc "The engine spec of the pool operator.".
-spec operator_spec(Config :: config()) -> chryso_controller:spec().
operator_spec(Config) ->
    #{
        mod => chryso_pool_set,
        params => #{
            slots => slots(Config),
            backoff => maps:get(backoff, Config),
            start_deadline_ms => maps:get(start_deadline_ms, Config),
            degraded_percent => maps:get(degraded_percent, Config)
        },
        adapter => chryso_operator_adapter,
        adapter_params => #{},
        resync_ms => maps:get(resync_ms, Config),
        read_deadline_ms => ?READ_DEADLINE_MS,
        ring => ?RING,
        intent_key => none
    }.

-doc """
The engine spec of the slot lifecycle (`chryso_slot_fleet`), registered as
`chryso_pool_fleet`: the layout's classes, the start deadline and the
backoff the operator uses, and the disruption budgets.
""".
-spec fleet_spec(Config :: fleet_config()) -> chryso_controller:spec().
fleet_spec(#{layout := #{classes := Classes, child_base := Base}} = Config) ->
    #{
        mod => chryso_slot_fleet,
        params => #{
            classes => Classes,
            life => #{
                start_deadline_ms => maps:get(start_deadline_ms, Config),
                drain_deadline_ms => maps:get(drain_deadline_ms, Config, 30000),
                settle_deadline_ms => maps:get(settle_deadline_ms, Config, 5000),
                command_ms => ?COMMAND_MS,
                backoff => maps:get(backoff, Config)
            },
            budgets => maps:get(disruption, Config, [#{limit => {count, 1}, window => always}]),
            poison_budget => maps:get(poison_budget, Config, 2)
        },
        adapter => chryso_slot_fleet_adapter,
        adapter_params => #{classes => Classes, child_base => Base},
        resync_ms => maps:get(resync_ms, Config),
        read_deadline_ms => ?READ_DEADLINE_MS,
        ring => ?RING,
        intent_key => none
    }.

-doc """
Place workload `Ref` (a 64-bit reference the worker sees) on the lowest
unassigned slot of `Class`: `{assigned, K}`, or `{error, no_slot | conflict
| poisoned}`, the last once `Ref`'s slots were quarantined the poison
budget's times (`pardon/1` lifts it).
The slot is ready only once Root runs it and its worker reports the
identity committed for it (`fleet/0` shows when).
""".
-spec assign(Ref :: non_neg_integer(), Class :: non_neg_integer()) ->
    {assigned, non_neg_integer()} | {error, atom()}.
assign(Ref, Class) ->
    chryso_controller:intent(?FLEET, {assign, Ref, Class}, ?TIMEOUT).

-doc "Release workload `Ref`'s slot to draining, within the disruption budget.".
-spec release(Ref :: non_neg_integer()) -> {released, non_neg_integer()} | {error, atom()}.
release(Ref) ->
    chryso_controller:intent(?FLEET, {release, Ref}, ?TIMEOUT).

-doc """
Return quarantined slot `K` to unassigned: RECLAIM_SLOT goes to Root, and
the slot is unassigned once Root's row shows it stopped.
""".
-spec reclaim(K :: non_neg_integer()) -> {reclaimed, non_neg_integer()} | {error, atom()}.
reclaim(K) ->
    chryso_controller:intent(?FLEET, {reclaim, K}, ?TIMEOUT).

-doc "Clear workload `Ref`'s quarantine tally, so it may be assigned again.".
-spec pardon(Ref :: non_neg_integer()) -> pardoned | {error, atom()}.
pardon(Ref) ->
    chryso_controller:intent(?FLEET, {pardon, Ref}, ?TIMEOUT).

-doc "Every slot's lifecycle view, or `unknown` when the fleet is down.".
-spec fleet() -> #{non_neg_integer() => map()} | unknown.
fleet() ->
    case chryso_controller:ask(?FLEET, model, ?TIMEOUT) of
        {reply, Model} -> chryso_slot_fleet:view(Model);
        unknown -> unknown
    end.

-doc "Refold the fleet's decision log through its pure step.".
-spec fleet_replay() -> term().
fleet_replay() ->
    chryso_controller:replay(?FLEET, ?TIMEOUT).

-doc """
The slots the lifecycle has ready, as `chryso_route` routes them, given
each slot's class: none when the fleet is down.
""".
-spec ready_routes(Classes :: [non_neg_integer()]) -> [chryso_route:route()].
ready_routes(Classes) ->
    case report(?FLEET) of
        #{conditions := Conds} ->
            lists:sort([
                #{slot => K, class => lists:nth(K + 1, Classes), generation => G}
             || K := C <- Conds,
                is_integer(K),
                #{status := true, observed_generation := G} <- [chryso_cond:get(ready, C)],
                G > 0
            ]);
        unknown ->
            []
    end.

-doc """
The registered name of slot `K`'s controller. Slots come from a validated
layout, so the names are bounded by the pool's size.
""".
-spec name(K :: non_neg_integer()) -> atom().
name(K) when is_integer(K), K >= 0 ->
    binary_to_atom(<<"chryso_slot_", (integer_to_binary(K))/binary>>).

-doc "The pool's slots, slot 0 first.".
-spec slots(Config :: config()) -> [non_neg_integer()].
slots(#{layout := #{classes := Classes}}) ->
    lists:seq(0, length(Classes) - 1).

-doc "Each slot's report (`unknown` when its controller is down), and the operator's.".
-spec status() -> #{slots := #{non_neg_integer() => map() | unknown}, operator := map() | unknown}.
status() ->
    Operator = report(?OPERATOR),
    Slots =
        case Operator of
            #{conditions := Conds} -> [K || K <- maps:keys(Conds), is_integer(K)];
            unknown -> []
        end,
    #{slots => #{K => describe(K) || K <- lists:sort(Slots)}, operator => Operator}.

-doc "Slot `K`'s report: its conditions and its wake, or `unknown`.".
-spec describe(K :: non_neg_integer()) -> map() | unknown.
describe(K) ->
    report(name(K)).

-doc """
Want slot `K` to serve generation `G` with identity CRC `Crc`: the
controller's reply, or its refusal (`stale`, `conflict`, `bad_intent`).
""".
-spec want(K :: non_neg_integer(), G :: pos_integer(), Crc :: non_neg_integer()) ->
    ok | {error, atom()}.
want(K, G, Crc) ->
    chryso_controller:intent(name(K), {want, #{generation => G, identity_crc => Crc}}, ?TIMEOUT).

-doc "Lift slot `K`'s quarantine and backoff.".
-spec revive(K :: non_neg_integer()) -> ok | {error, atom()}.
revive(K) ->
    chryso_controller:intent(?OPERATOR, {revive, K}, ?TIMEOUT).

-doc "Whether slot `K` is deployed at generation `G`.".
-spec deployed(K :: non_neg_integer(), G :: pos_integer()) -> boolean().
deployed(K, G) ->
    case describe(K) of
        #{conditions := #{K := Conds}} ->
            case chryso_cond:get(ready, Conds) of
                #{status := true, observed_generation := G} -> true;
                _ -> false
            end;
        _ ->
            false
    end.

-spec report(atom()) -> map() | unknown.
report(Name) ->
    case chryso_controller:ask(Name, report, ?TIMEOUT) of
        {reply, Report} -> Report;
        unknown -> unknown
    end.

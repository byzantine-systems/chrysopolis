-module(chryso_lifecycle_ctl).
-moduledoc """
The driver controller: `chryso_lifecycle` run by `chryso_controller` through
`chryso_driver_adapter`, registered under this module's name. This module
is its API and derives the driver views (status, wants, conditions) from the
engine's model. Wants are kept in `persistent_term`, so a controller restart
keeps them.
""".

-export([
    start_link/1,
    spec/1,
    status/1,
    want/3,
    wanted/1,
    decisions/1,
    replay/1,
    audit/1,
    accounting/1,
    counts/1,
    snapshot/1,
    scan/1
]).
-export_type([config/0, status/0]).

-define(NAME, ?MODULE).
-define(WANTS, {chryso_orchestrator, wants}).
-define(READ_DEADLINE_MS, 2000).
-define(RING, 64).

-doc "The lifecycle parameters plus the scan period.".
-type config() :: #{
    drivers := [non_neg_integer()],
    deadline_ms := pos_integer(),
    backoff_ms := {pos_integer(), pos_integer()},
    settle_ms := non_neg_integer(),
    floor := non_neg_integer(),
    scan_ms := pos_integer()
}.

-doc "The conditions, each want's status, and the stamp of the page they come from.".
-type status() :: #{
    conditions := chryso_lifecycle:conditions(),
    wants := #{non_neg_integer() => chryso_lifecycle:want_status()},
    observed :=
        unknown
        | #{
            root_generation := non_neg_integer(),
            beam_incarnation := non_neg_integer(),
            seq := non_neg_integer()
        }
}.

-doc "Start the controller.".
-spec start_link(Config :: config()) -> gen_statem:start_ret().
start_link(Config) ->
    chryso_controller:start_link(?NAME, spec(Config)).

-doc "The engine spec for `Config`.".
-spec spec(Config :: config()) -> chryso_controller:spec().
spec(#{drivers := Drivers, scan_ms := Period} = Config) ->
    #{
        mod => chryso_lifecycle,
        params => maps:with([drivers, deadline_ms, backoff_ms, settle_ms, floor], Config),
        adapter => chryso_driver_adapter,
        adapter_params => #{drivers => Drivers},
        resync_ms => Period,
        read_deadline_ms => ?READ_DEADLINE_MS,
        ring => ?RING,
        intent_key => ?WANTS
    }.

-doc "The conditions, each want's status, and the page they come from.".
-spec status(Timeout :: non_neg_integer()) -> status().
status(Timeout) ->
    Ctl = chryso_controller:model(?NAME, Timeout),
    Observed =
        case chryso_observe:view(chryso_lifecycle:known(Ctl)) of
            unknown ->
                unknown;
            #{root_generation := G, beam_incarnation := I, seq := S} ->
                #{root_generation => G, beam_incarnation => I, seq => S}
        end,
    #{
        conditions => chryso_lifecycle:conditions(Ctl),
        wants => chryso_lifecycle:wants_status(Ctl),
        observed => Observed
    }.

-doc """
Want `Child` restarted at or after Root tick `T`, or, with `next`, after the
newest page known. Returns the tick used.
""".
-spec want(Child :: non_neg_integer(), T :: non_neg_integer() | next, Timeout :: non_neg_integer()) ->
    {ok, non_neg_integer()} | {error, no_observation | not_watched | bad_tick | bad_intent}.
want(Child, T, Timeout) ->
    chryso_controller:intent(?NAME, {want, Child, T}, Timeout).

-doc "Per driver, the newest Root tick wanted.".
-spec wanted(Timeout :: non_neg_integer()) -> chryso_plan:wants().
wanted(Timeout) ->
    chryso_lifecycle:wants(chryso_controller:model(?NAME, Timeout)).

-doc "The decision log, oldest first, and how many entries it dropped.".
-spec decisions(Timeout :: non_neg_integer()) -> {[chryso_decisions:entry()], non_neg_integer()}.
decisions(Timeout) ->
    chryso_controller:decisions(?NAME, Timeout).

-doc "Replay the decision log through the pure step.".
-spec replay(Timeout :: non_neg_integer()) -> match | {mismatch, pos_integer()}.
replay(Timeout) ->
    chryso_controller:replay(?NAME, Timeout).

-doc "Check the decision log's moves against the controller's table.".
-spec audit(Timeout :: non_neg_integer()) ->
    {non_neg_integer(), [{pos_integer(), {atom(), atom(), atom()}}]}.
audit(Timeout) ->
    chryso_controller:audit(?NAME, Timeout).

-doc """
The commands this controller decided and the commands the root port
handled from it. Equal unless the engine sent something it never decided.
""".
-spec accounting(Timeout :: non_neg_integer()) ->
    #{decided := non_neg_integer(), sent := non_neg_integer() | unknown}.
accounting(Timeout) ->
    maps:with([decided, sent], chryso_controller:snapshot(?NAME, Timeout)).

-doc "The watched drivers counted by their `ready` condition.".
-spec counts(Timeout :: non_neg_integer()) ->
    #{
        total := non_neg_integer(),
        ready := non_neg_integer(),
        not_ready := non_neg_integer(),
        unknown := non_neg_integer()
    }.
counts(Timeout) ->
    chryso_reconciler:counts(chryso_lifecycle, chryso_controller:model(?NAME, Timeout)).

-doc """
The decision log, its replay and audit, the send accounting, the ready
counts and the served conditions, all read from one controller state.
""".
-spec snapshot(Timeout :: non_neg_integer()) -> chryso_orchestrator:snapshot().
snapshot(Timeout) ->
    #{model := Ctl} = Snap = chryso_controller:snapshot(?NAME, Timeout),
    (maps:remove(model, Snap))#{conditions => chryso_lifecycle:conditions(Ctl)}.

-doc "Read Root now, outside the scan period.".
-spec scan(Timeout :: non_neg_integer()) -> ok.
scan(Timeout) ->
    chryso_controller:scan(?NAME, Timeout).

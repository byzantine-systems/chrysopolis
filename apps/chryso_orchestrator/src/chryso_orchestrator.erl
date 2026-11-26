-module(chryso_orchestrator).
-moduledoc """
The orchestrator's API. Every call has a finite timeout and exits the caller
when the controller does not answer in time.
""".

-export([
    status/0,
    want/1, want/2,
    wanted/0,
    decisions/0,
    replay/0,
    audit/0,
    accounting/0,
    counts/0,
    snapshot/0,
    scan/0
]).
-export_type([snapshot/0]).

-define(TIMEOUT, 5000).

-doc "One controller state's views, for checks that compare them.".
-type snapshot() :: #{
    entries := [chryso_decisions:entry()],
    dropped := non_neg_integer(),
    replay := match | {mismatch, pos_integer()},
    audit := {non_neg_integer(), [{pos_integer(), {atom(), atom(), atom()}}]},
    decided := non_neg_integer(),
    sent := non_neg_integer() | unknown,
    counts := #{
        total := non_neg_integer(),
        ready := non_neg_integer(),
        not_ready := non_neg_integer(),
        unknown := non_neg_integer()
    },
    conditions := chryso_lifecycle:conditions()
}.

-doc """
Each watched driver's `{Condition, Reason}` under `conditions`, each want's
`held`, `open` or `failed` under `wants`, and the page they come from under
`observed` (`root_generation`, `beam_incarnation`, `seq`), or `unknown`.
""".
-spec status() -> chryso_lifecycle_ctl:status().
status() ->
    chryso_lifecycle_ctl:status(?TIMEOUT).

-doc "Want `Child` restarted after the newest page known. Returns the Root tick used.".
-spec want(Child :: non_neg_integer()) ->
    {ok, non_neg_integer()} | {error, no_observation | not_watched}.
want(Child) ->
    chryso_lifecycle_ctl:want(Child, next, ?TIMEOUT).

-doc "Want `Child` restarted at or after Root tick `T`. Repeating a want is a no-op.".
-spec want(Child :: non_neg_integer(), T :: non_neg_integer()) ->
    {ok, non_neg_integer()} | {error, no_observation | not_watched}.
want(Child, T) ->
    chryso_lifecycle_ctl:want(Child, T, ?TIMEOUT).

-doc "Per driver, the newest Root tick wanted. Applying one again with `want/2` is a no-op.".
-spec wanted() -> chryso_plan:wants().
wanted() ->
    chryso_lifecycle_ctl:wanted(?TIMEOUT).

-doc "The decision log, oldest first, and how many entries the bound dropped.".
-spec decisions() -> {[chryso_decisions:entry()], non_neg_integer()}.
decisions() ->
    chryso_lifecycle_ctl:decisions(?TIMEOUT).

-doc "`match` when the decision log replays through the pure step.".
-spec replay() -> match | {mismatch, pos_integer()}.
replay() ->
    chryso_lifecycle_ctl:replay(?TIMEOUT).

-doc """
How many logged moves were checked against the controller's transition
table, and the index and move of each one the table does not allow.
""".
-spec audit() -> {non_neg_integer(), [{pos_integer(), {atom(), atom(), atom()}}]}.
audit() ->
    chryso_lifecycle_ctl:audit(?TIMEOUT).

-doc """
The commands the controller decided and the commands it sent through the
root port, since it started. Every command sent was decided exactly once.
""".
-spec accounting() -> #{decided := non_neg_integer(), sent := non_neg_integer() | unknown}.
accounting() ->
    chryso_lifecycle_ctl:accounting(?TIMEOUT).

-doc """
The watched drivers counted by their published `ready` condition: ready,
not ready, and unknown (no page yet), after Kubernetes' ReadyReplicas.
""".
-spec counts() ->
    #{
        total := non_neg_integer(),
        ready := non_neg_integer(),
        not_ready := non_neg_integer(),
        unknown := non_neg_integer()
    }.
counts() ->
    chryso_lifecycle_ctl:counts(?TIMEOUT).

-doc """
The decision log, its replay and audit, the send accounting, the ready
counts and the served conditions, from one controller state. Separate calls
can each see a different state, since replies and scans keep arriving.
""".
-spec snapshot() -> snapshot().
snapshot() ->
    chryso_lifecycle_ctl:snapshot(?TIMEOUT).

-doc "Read Root now.".
-spec scan() -> ok.
scan() ->
    chryso_lifecycle_ctl:scan(?TIMEOUT).

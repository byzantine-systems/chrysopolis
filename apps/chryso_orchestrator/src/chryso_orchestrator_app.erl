-module(chryso_orchestrator_app).
-moduledoc """
Reads the application environment, validates it, and starts the tree. A bad
value fails startup with `{bad_config, Key, Value}` instead of crashing the
controller later.

The pool starts only with `pool = on`. Its keys are validated either way, so
a typo is caught before the pool is switched on. `pool_layout` is
`{Small, Large, ChildBase}`: the counts of each class and Root's child id of
slot 0 (`interfaces/system_abi.zig`). One rule spans keys: with the pool on,
`round_ms * hang_rounds` must exceed twice the largest class period
(`class_period_us`), so a worker that only waits for its next period is
never judged hung. It fails naming `round_ms`.

Laws (`prop_config`): the defaults validate, a config with exactly one bad
key fails naming that key, a key the defaults do not name fails as
`{unknown_config, Key}` (W28), and a pool whose rounds are too short for its
class period fails naming `round_ms`. A config document from Nix is decoded
by `chryso_orch_config` and checked here at build time (`orch-release.escript`).
""".
-behaviour(application).

-export([start/2, stop/1, config/0, validate/1]).
-export_type([settings/0]).

-define(IS_POS(V), (is_integer(V) andalso V > 0)).
-define(IS_NON_NEG(V), (is_integer(V) andalso V >= 0)).

-define(DEFAULTS, #{
    device => chryso_root_files,
    drivers => [0, 1, 2, 3],
    scan_ms => 250,
    deadline_ms => 1000,
    backoff_ms => {100, 1600},
    settle_ms => 500,
    floor => 1,
    pool => none,
    pool_device => chryso_pool_files,
    pool_layout => {12, 4, 6},
    %% A worker is hung after three silent rounds, about 30 s: a busy one on a
    %% throttled host was seen silent for 22 s (FINDINGS W26).
    round_ms => 10000,
    round_deadline_ms => 500,
    hang_rounds => 3,
    grace_rounds => 1,
    pool_resync_ms => 1000,
    pool_scan_ms => 250,
    start_deadline_ms => 2000,
    pool_drain_deadline_ms => 30000,
    pool_settle_deadline_ms => 5000,
    pool_poison_budget => 2,
    %% How often the dispatcher reads completion windows (chryso_dispatch).
    pool_completions_ms => 20,
    %% The metrics sampler's period (0 for off) and ring (chryso_metrics).
    pool_metrics_ms => 1000,
    pool_metrics_ring => 256,
    slot_backoff_ms => {100, 5000},
    slot_budget => 5,
    slot_window_ms => 60000,
    degraded_percent => 25,
    class_period_us => 4000
}).
-define(DRIVER_KEYS, [device, drivers, scan_ms, deadline_ms, backoff_ms, settle_ms, floor]).
%% Root's child ids end below 63 (Microkit's channel and child id limit).
-define(CHILD_LIMIT, 63).

-doc "A validated configuration: Root's device module, the drivers' config and the pool's.".
-type settings() :: #{
    device := module(),
    controller := chryso_lifecycle_ctl:config(),
    pool := none | chryso_slots:config()
}.

-doc false.
-spec start(application:start_type(), term()) -> supervisor:startlink_ret().
start(_Type, _Args) ->
    case validate(config()) of
        {ok, #{device := Device, controller := Config, pool := Pool}} ->
            chryso_orchestrator_sup:start_link(Device, Config, Pool);
        {error, _} = Error ->
            Error
    end.

-doc false.
-spec stop(term()) -> ok.
stop(_State) ->
    _ = persistent_term:erase({chryso_orchestrator, wants}),
    ok.

-doc """
The defaults, overridden by the whole application environment, so a key the
defaults do not name reaches `validate/1` and is refused there (W28). Not yet
validated.
""".
-spec config() -> #{atom() => term()}.
config() ->
    maps:merge(?DEFAULTS, maps:from_list(application:get_all_env(chryso_orchestrator))).

-doc """
Check every key, in a fixed order, and report the first bad one. A key the
defaults do not name is refused first, as `{unknown_config, Key}`: a
misspelled key would otherwise boot on its default.
""".
-spec validate(#{atom() => term()}) ->
    {ok, settings()} | {error, {bad_config, atom(), term()} | {unknown_config, term()}}.
validate(Config) ->
    case lists:sort(maps:keys(maps:without(maps:keys(?DEFAULTS), Config))) of
        [] -> validate_known(Config);
        [Unknown | _] -> {error, {unknown_config, Unknown}}
    end.

-spec validate_known(#{atom() => term()}) ->
    {ok, settings()} | {error, {bad_config, atom(), term()}}.
validate_known(Config) ->
    Bad = [
        {K, V}
     || K <:- lists:sort(maps:keys(?DEFAULTS)),
        V <- [maps:get(K, Config, missing)],
        not valid(K, V)
    ],
    case Bad of
        [] ->
            {Device, Controller} = maps:take(device, maps:with(?DRIVER_KEYS, Config)),
            case pool(Config) of
                {ok, Pool} -> {ok, #{device => Device, controller => Controller, pool => Pool}};
                {error, _} = Error -> Error
            end;
        [{K, V} | _] ->
            {error, {bad_config, K, V}}
    end.

%% The pool's config from keys already valid one by one, or the cross-key
%% rule's failure.
-spec pool(#{atom() => term()}) -> {ok, none | chryso_slots:config()} | {error, term()}.
pool(#{pool := none}) ->
    {ok, none};
pool(#{pool := on} = C) ->
    #{round_ms := Round, hang_rounds := Hang, class_period_us := Period} = C,
    case Round * Hang * 1000 > 2 * Period of
        false ->
            {error, {bad_config, round_ms, Round}};
        true ->
            {Small, Large, Base} = maps:get(pool_layout, C),
            {First, Cap} = maps:get(slot_backoff_ms, C),
            {ok, #{
                device => maps:get(pool_device, C),
                layout => #{
                    classes => lists:duplicate(Small, 0) ++ lists:duplicate(Large, 1),
                    child_base => Base
                },
                round_ms => Round,
                round_deadline_ms => maps:get(round_deadline_ms, C),
                hang_rounds => Hang,
                grace_rounds => maps:get(grace_rounds, C),
                resync_ms => maps:get(pool_resync_ms, C),
                scan_ms => maps:get(pool_scan_ms, C),
                start_deadline_ms => maps:get(start_deadline_ms, C),
                drain_deadline_ms => maps:get(pool_drain_deadline_ms, C),
                settle_deadline_ms => maps:get(pool_settle_deadline_ms, C),
                poison_budget => maps:get(pool_poison_budget, C),
                dispatch => #{drain_ms => maps:get(pool_completions_ms, C)},
                metrics => #{
                    period_ms => maps:get(pool_metrics_ms, C),
                    ring => maps:get(pool_metrics_ring, C)
                },
                backoff => #{
                    first_ms => First,
                    cap_ms => Cap,
                    jitter => full,
                    clear_ms => maps:get(slot_window_ms, C),
                    budget => maps:get(slot_budget, C),
                    window_ms => maps:get(slot_window_ms, C),
                    reset_on_success => false,
                    seed => 0
                },
                degraded_percent => maps:get(degraded_percent, C)
            }}
    end.

-spec valid(atom(), term()) -> boolean().
valid(device, V) when is_atom(V) ->
    V =/= missing;
valid(drivers, [_ | _] = V) ->
    lists:all(fun(D) -> ?IS_NON_NEG(D) end, V) andalso length(V) =:= length(lists:usort(V));
%% The largest wait is a chryso_backoff cap, at most 2^32 - 1 ms.
valid(backoff_ms, {First, Largest}) when ?IS_POS(First), ?IS_POS(Largest) ->
    First =< Largest andalso Largest =< 16#FFFFFFFF;
valid(K, V) when (K =:= scan_ms orelse K =:= deadline_ms), ?IS_POS(V) ->
    true;
valid(K, V) when (K =:= settle_ms orelse K =:= floor), ?IS_NON_NEG(V) ->
    true;
valid(pool, V) ->
    V =:= none orelse V =:= on;
valid(pool_device, V) when is_atom(V) ->
    V =/= missing;
valid(pool_layout, {Small, Large, Base}) when
    ?IS_NON_NEG(Small), ?IS_NON_NEG(Large), ?IS_NON_NEG(Base)
->
    Small + Large > 0 andalso Base + Small + Large =< ?CHILD_LIMIT;
valid(slot_backoff_ms, {First, Cap}) when ?IS_POS(First), ?IS_POS(Cap) ->
    First =< Cap andalso Cap =< 16#FFFFFFFF;
valid(slot_budget, V) ->
    V =:= infinity orelse ?IS_POS(V);
valid(pool_poison_budget, V) ->
    V =:= infinity orelse ?IS_POS(V);
valid(hang_rounds, V) when is_integer(V) ->
    V >= 2;
valid(grace_rounds, V) when ?IS_NON_NEG(V) ->
    true;
%% The port's scan tick: 0 for none, else no faster than 10 ms.
valid(pool_scan_ms, V) when is_integer(V) ->
    V =:= 0 orelse (V >= 10 andalso V =< 60000);
%% The sampler's period: 0 for off, else no faster than 10 ms. The ring
%% holds at most 65536 reads.
valid(pool_metrics_ms, V) when is_integer(V) ->
    V =:= 0 orelse (V >= 10 andalso V =< 60000);
valid(pool_metrics_ring, V) when is_integer(V) ->
    V >= 1 andalso V =< 65536;
valid(degraded_percent, V) when is_integer(V) ->
    V >= 0 andalso V =< 100;
valid(K, V) when
    (K =:= round_ms orelse K =:= round_deadline_ms orelse K =:= pool_resync_ms orelse
        K =:= start_deadline_ms orelse K =:= slot_window_ms orelse K =:= class_period_us orelse
        K =:= pool_drain_deadline_ms orelse K =:= pool_settle_deadline_ms orelse
        K =:= pool_completions_ms),
    ?IS_POS(V)
->
    true;
valid(_Key, _Value) ->
    false.

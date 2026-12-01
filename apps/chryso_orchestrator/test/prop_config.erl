-module(prop_config).
-moduledoc """
Laws of `chryso_orchestrator_app:validate/1`: the defaults validate (with
the pool off and on), a config with exactly one bad key fails naming that
key, and with the pool on, rounds too short for the class period fail
naming `round_ms` while rounds just long enough pass.

| Planted defect | Caught by |
|---|---|
| `backoff_ms` accepted with `First > Largest` | prop_one_bad_key_is_named |
| `backoff_ms` accepted with a largest wait past 2^32 - 1 | prop_one_bad_key_is_named |
| a pool layout whose last child passes Microkit's id limit accepted | prop_one_bad_key_is_named |
| the cross-key rule with `>=` for `>` | prop_rounds_outlast_the_class_period |
| `validate/1` ignoring a key the defaults do not name (W28) | prop_unknown_key_refused |
| `config/0` reading only the defaults' keys from the environment (W28) | unknown_env_key_fails_startup_validation |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_defaults_validate/0,
    prop_one_bad_key_is_named/0,
    prop_rounds_outlast_the_class_period/0,
    prop_unknown_key_refused/0
]).
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

prop_defaults_validate() ->
    ?FORALL(
        _,
        integer(),
        begin
            Config = chryso_orchestrator_app:config(),
            {ok, #{pool := none}} = chryso_orchestrator_app:validate(Config),
            {ok, #{pool := #{layout := #{classes := Classes}}}} =
                chryso_orchestrator_app:validate(Config#{pool := on}),
            length(Classes) =:= 16
        end
    ).

%% With the pool on: Round * Hang * 1000 against twice the class period, at
%% the boundary and on either side of it.
prop_rounds_outlast_the_class_period() ->
    ?FORALL(
        {Round, Hang, Delta},
        {integer(1, 50), integer(2, 6), integer(-1, 1)},
        begin
            %% The period that puts Round * Hang * 1000 exactly at 2 * Period
            %% plus Delta * 2 microseconds.
            Period = (Round * Hang * 1000 - Delta * 2) div 2,
            Config = (chryso_orchestrator_app:config())#{
                pool := on, round_ms := Round, hang_rounds := Hang, class_period_us := Period
            },
            Want = Round * Hang * 1000 > 2 * Period,
            Got = chryso_orchestrator_app:validate(Config),
            collect(
                Want,
                case Want of
                    true -> element(1, Got) =:= ok;
                    false -> Got =:= {error, {bad_config, round_ms, Round}}
                end
            )
        end
    ).

prop_one_bad_key_is_named() ->
    ?FORALL(
        {Key, Bad},
        ?LET(K, elements(keys()), {K, bad(K)}),
        begin
            Config = (chryso_orchestrator_app:config())#{Key := Bad},
            aggregate(
                [Key],
                chryso_orchestrator_app:validate(Config) =:= {error, {bad_config, Key, Bad}}
            )
        end
    ).

%% W28: a key the defaults do not name is refused before any value is
%% checked, even beside a bad value, so a misspelled key never boots on its
%% default. The unknown keys are a fixed list of plausible typos: a law must
%% not mint atoms from generated text.
prop_unknown_key_refused() ->
    ?FORALL(
        {Unknown, Value, Bad},
        {elements(typos()), oneof([integer(), atom(), list(integer())]), elements([none | keys()])},
        begin
            Base = chryso_orchestrator_app:config(),
            Config =
                case Bad of
                    none -> Base#{Unknown => Value};
                    K -> Base#{Unknown => Value, K := not_a_valid_value}
                end,
            equals(chryso_orchestrator_app:validate(Config), {error, {unknown_config, Unknown}})
        end
    ).

typos() ->
    [pool_scan_msec, scanms, poolscan_ms, drivers_list, pool_layouts, slot_budgets, deadline].

%% W28 end to end: a key set in the application environment reaches the
%% validation the application's start runs.
unknown_env_key_fails_startup_validation_test() ->
    ok = application:set_env(chryso_orchestrator, pool_scan_msec, 100),
    Got = chryso_orchestrator_app:validate(chryso_orchestrator_app:config()),
    ok = application:unset_env(chryso_orchestrator, pool_scan_msec),
    ?assertEqual({error, {unknown_config, pool_scan_msec}}, Got).

known_env_key_overrides_its_default_test() ->
    ok = application:set_env(chryso_orchestrator, pool_scan_ms, 100),
    Config = chryso_orchestrator_app:config(),
    ok = application:unset_env(chryso_orchestrator, pool_scan_ms),
    ?assertMatch(#{pool_scan_ms := 100}, Config).

keys() ->
    [
        device,
        drivers,
        scan_ms,
        deadline_ms,
        backoff_ms,
        settle_ms,
        floor,
        pool,
        pool_device,
        pool_layout,
        round_ms,
        round_deadline_ms,
        hang_rounds,
        grace_rounds,
        pool_resync_ms,
        pool_scan_ms,
        start_deadline_ms,
        pool_drain_deadline_ms,
        pool_settle_deadline_ms,
        pool_poison_budget,
        pool_completions_ms,
        pool_metrics_ms,
        pool_metrics_ring,
        slot_backoff_ms,
        slot_budget,
        slot_window_ms,
        degraded_percent,
        class_period_us
    ].

%% A value outside the key's domain, at a boundary where one exists.
bad(device) ->
    elements([missing, 42, "chryso_root_files"]);
bad(drivers) ->
    elements([[], [1, 1], [-1], not_a_list]);
bad(backoff_ms) ->
    ?LET(
        {A, B},
        {integer(2, 10), integer(1, 1)},
        elements([{A, B}, {0, 5}, 100, {1, 16#100000000}])
    );
bad(K) when K =:= scan_ms; K =:= deadline_ms -> elements([0, -1, ten]);
bad(K) when K =:= settle_ms; K =:= floor -> elements([-1, half]);
bad(pool) ->
    elements([off, true, "on"]);
bad(pool_device) ->
    elements([missing, 7, "chryso_pool_files"]);
bad(pool_layout) ->
    elements([{0, 0, 6}, {-1, 4, 6}, {12, 4, 48}, {12, 4}, layout]);
bad(slot_backoff_ms) ->
    elements([{5, 4}, {0, 5}, {1, 16#100000000}, 100]);
bad(slot_budget) ->
    elements([0, -1, many]);
bad(pool_poison_budget) ->
    elements([0, -1, many]);
bad(hang_rounds) ->
    elements([1, 0, three]);
bad(grace_rounds) ->
    elements([-1, none]);
%% 0 is the tick off; anything else below 10 ms or past a minute is out.
bad(pool_scan_ms) ->
    elements([-1, 1, 9, 60001, quick]);
%% The sampler: 0 is off, else 10 ms to a minute; the ring 1 to 65536.
bad(pool_metrics_ms) ->
    elements([-1, 1, 9, 60001, often]);
bad(pool_metrics_ring) ->
    elements([0, -1, 65537, big]);
bad(degraded_percent) ->
    elements([-1, 101, half]);
bad(K) when
    K =:= round_ms;
    K =:= round_deadline_ms;
    K =:= pool_resync_ms;
    K =:= start_deadline_ms;
    K =:= pool_drain_deadline_ms;
    K =:= pool_settle_deadline_ms;
    K =:= pool_completions_ms;
    K =:= slot_window_ms;
    K =:= class_period_us
->
    elements([0, -1, ten]).

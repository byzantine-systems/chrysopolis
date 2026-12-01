-module(prop_orch_config).
-moduledoc """
Laws of `chryso_orch_config`, the config document a Nix attrset becomes,
against the real `chryso_orchestrator_app:validate/1`:

- the schema names exactly the defaults' keys;
- C0 every generated config validates (the generator's own check);
- C1 round trip: any overrides, printed by `to_doc/1` and through OTP's JSON,
  decode back to themselves; and a hand-worked document decodes to its
  hand-worked meaning, so printer and decoder cannot be wrong together
  (algebra-driven-design, "parser and rewrite contracts");
- C2 a value of the wrong shape is refused by the decoder naming its key, and
  a shape-correct value out of range by `validate/1` naming the same key;
- C3 a name outside the schema is refused;
- the empty document decodes to no overrides, so the defaults stand.

| Planted defect | Caught by |
|---|---|
| a tuple decoded as a list | prop_round_trip |
| a float accepted for an integer key, truncated | prop_wrong_shape_named |
| an unknown name skipped, not refused | prop_unknown_name_refused |
| a schema key dropped (`class_period_us`) | prop_schema_is_the_defaults |
""".
-include_lib("proper/include/proper.hrl").
-include_lib("eunit/include/eunit.hrl").

-export([
    prop_schema_is_the_defaults/0,
    prop_generated_valid/0,
    prop_round_trip/0,
    prop_wrong_shape_named/0,
    prop_unknown_name_refused/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% --- generators ----------------------------------------------------------------

pos() -> integer(1, 1 bsl 40).
non_neg() -> integer(0, 1 bsl 40).
u32() -> integer(1, 16#FFFFFFFF).

good(device) ->
    chryso_root_files;
good(pool_device) ->
    chryso_pool_files;
good(drivers) ->
    ?LET(L, non_empty(list(integer(0, 62))), lists:usort(L));
good(K) when K =:= backoff_ms; K =:= slot_backoff_ms ->
    ?LET({A, B}, {u32(), u32()}, {min(A, B), max(A, B)});
good(K) when K =:= settle_ms; K =:= floor; K =:= grace_rounds -> non_neg();
good(pool) ->
    elements([none, on]);
good(pool_layout) ->
    %% Constructed, not filtered: the base takes what the classes leave.
    ?LET(
        {S, L},
        ?SUCHTHAT({S0, L0}, {integer(0, 63), integer(0, 63)}, S0 + L0 > 0 andalso S0 + L0 =< 63),
        ?LET(B, integer(0, 63 - S - L), {S, L, B})
    );
good(K) when K =:= slot_budget; K =:= pool_poison_budget -> oneof([infinity, pos()]);
good(hang_rounds) ->
    integer(2, 100);
good(K) when K =:= pool_scan_ms; K =:= pool_metrics_ms -> oneof([0, integer(10, 60000)]);
good(pool_metrics_ring) ->
    integer(1, 65536);
good(degraded_percent) ->
    integer(0, 100);
good(_PositiveMs) ->
    pos().

keys() -> lists:sort(maps:keys(chryso_orch_config:shapes())).

%% A whole valid config: every key drawn, then the class period derived from
%% the rounds when the pool is on (the cross-key rule), by construction.
config() ->
    ?LET(Values, [good(K) || K <- keys()], fix_period(maps:from_list(lists:zip(keys(), Values)))).

fix_period(#{pool := on, round_ms := R, hang_rounds := H, class_period_us := P} = C) when
    R * H * 1000 =< 2 * P
->
    C#{class_period_us := max(1, (R * H * 1000 - 1) div 2)};
fix_period(C) ->
    C.

%% Any subset of a valid config, as a document would name it.
overrides() ->
    ?LET({C, Keep}, {config(), list(elements(keys()))}, maps:with(Keep, C)).

%% A document value of the wrong shape for the key.
wrong_shape(K) ->
    case maps:get(K, chryso_orch_config:shapes()) of
        int ->
            elements([2.5, <<"ten">>, true, null, [1, 2]]);
        int_or_infinity ->
            elements([2.5, <<"many">>, false, null]);
        int_list ->
            elements([<<"x">>, [1.5], [0, <<"a">>], 3]);
        {tuple, N} ->
            elements([lists:seq(1, N + 1), lists:seq(1, N - 1), [1.5 | lists:seq(2, N)], <<"x">>]);
        {one_of, _} ->
            elements([<<"no_such_thing">>, 1, true])
    end.

%% A shape-correct document value outside the key's range, where one exists.
out_of_range(K) ->
    case maps:get(K, chryso_orch_config:shapes()) of
        int when K =:= settle_ms; K =:= floor; K =:= grace_rounds -> [-1];
        int when K =:= hang_rounds -> [1];
        int when K =:= degraded_percent -> [101];
        int when K =:= pool_metrics_ring -> [0, 65537];
        int when K =:= pool_scan_ms; K =:= pool_metrics_ms -> [-1, 9, 60001];
        int -> [0];
        int_or_infinity -> [0];
        int_list -> [[1, 1], []];
        {tuple, 2} -> [[5, 4], [0, 5]];
        {tuple, 3} -> [[0, 0, 6], [12, 4, 48]];
        {one_of, _} -> []
    end.

%% A document's JSON, decoded as the escript decodes it.
through_json(Doc) ->
    chryso_orch_config:decode(json:decode(iolist_to_binary(json:encode(Doc)))).

%% --- laws ---------------------------------------------------------------------

prop_schema_is_the_defaults() ->
    ?FORALL(
        _,
        integer(),
        equals(keys(), lists:sort(maps:keys(chryso_orchestrator_app:config())))
    ).

prop_generated_valid() ->
    ?FORALL(C, config(), element(1, chryso_orchestrator_app:validate(C)) =:= ok).

prop_round_trip() ->
    ?FORALL(
        O,
        overrides(),
        collect(
            {size, map_size(O)},
            equals(through_json(chryso_orch_config:to_doc(O)), {ok, O})
        )
    ).

prop_wrong_shape_named() ->
    ?FORALL(
        {K, Raw},
        ?LET(
            K,
            elements(keys()),
            {K, oneof([wrong_shape(K) | [elements(R) || R <- [out_of_range(K)], R =/= []]])}
        ),
        begin
            Got =
                case through_json(#{atom_to_binary(K) => Raw}) of
                    {ok, O} ->
                        chryso_orchestrator_app:validate(
                            maps:merge(chryso_orchestrator_app:config(), O)
                        );
                    {error, _} = E ->
                        E
                end,
            aggregate([K], named(K, Got))
        end
    ).

named(K, {error, {bad_config, K, _}}) -> true;
named(_K, _Got) -> false.

prop_unknown_name_refused() ->
    ?FORALL(
        Name,
        ?SUCHTHAT(N, utf8(), not lists:member(N, [atom_to_binary(K) || K <- keys()])),
        equals(through_json(#{Name => 1}), {error, {unknown_config, Name}})
    ).

%% --- anchors ------------------------------------------------------------------

%% A document as Nix would write it, and its meaning worked out by hand.
anchor_test() ->
    Doc =
        <<"{\"drivers\":[0,1,2,3],\"pool\":\"on\",\"pool_layout\":[12,4,6],",
            "\"slot_budget\":\"infinity\",\"backoff_ms\":[100,1600],\"device\":\"chryso_root_files\"}">>,
    ?assertEqual(
        {ok, #{
            drivers => [0, 1, 2, 3],
            pool => on,
            pool_layout => {12, 4, 6},
            slot_budget => infinity,
            backoff_ms => {100, 1600},
            device => chryso_root_files
        }},
        chryso_orch_config:decode(json:decode(Doc))
    ).

empty_document_is_no_overrides_test() ->
    ?assertEqual({ok, #{}}, chryso_orch_config:decode(json:decode(<<"{}">>))).

not_a_document_test() ->
    ?assertEqual({error, {not_a_document, [1]}}, chryso_orch_config:decode(json:decode(<<"[1]">>))).

-module(prop_backoff).
-moduledoc """
Laws of `chryso_backoff`, over histories of failures, successes, resets and
spent counts on three keys, with settings drawn per case: `first_ms` and
`cap_ms` from menus up to the 2^32 bound, every jitter mode, finite and
infinite `clear_ms` and `budget`, both `reset_on_success` values. Gaps
between events come from the neighbourhood of `clear_ms` and `window_ms`
(one less, equal, one more), so both boundaries are exercised exactly.

The reference does not replay the module's state: it derives each
failure's attempt from the history (failures since the last reset, the
last success when `reset_on_success`, or the last quiet gap), and the
quarantine from the failures inside each window since the last reset.
Sleeps are judged by their jitter range, and exact repetition by its own
law, so the test never copies the random draw.

| Planted defect | Caught by |
|---|---|
| a failure reported before the last one shortening the hold | prop_a_late_failure_never_shortens_a_hold |
| a failure reported at the last one's time shortening the hold (`<` for `=<`) | prop_a_late_failure_never_shortens_a_hold |
| a quarantine lifted by a later failure | prop_agrees_with_the_history |
| linear growth | prop_sleeps_double_within_their_jitter |
| the retry time set at the failure | prop_sleeps_double_within_their_jitter |
| held through the retry time itself | prop_held_exactly_until_the_retry |
| a success resetting regardless | prop_agrees_with_the_history |
| a spent key read as fresh | prop_spent_quarantines_until_reset |
| jitter ignoring the seed | prop_seeds_decorrelate_keys |
| a looser budget accepted by `tighten` | prop_tighten_never_loosens |
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    prop_agrees_with_the_history/0,
    prop_sleeps_double_within_their_jitter/0,
    prop_held_exactly_until_the_retry/0,
    prop_spent_quarantines_until_reset/0,
    prop_one_history_one_sequence/0,
    prop_seeds_decorrelate_keys/0,
    prop_tighten_never_loosens/0,
    prop_bad_settings_are_refused/0,
    prop_every_step_follows_the_table/0,
    prop_every_transition_is_reached/0,

    prop_a_late_failure_never_shortens_a_hold/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(KEYS, [a, b, c]).
-define(CAP, 16#FFFFFFFF).

%% --- laws -----------------------------------------------------------------

%% After every event each key's attempts and phase are what the history
%% says, and each failure's decision is a retry exactly when the history
%% has no quarantine for it.
prop_agrees_with_the_history() ->
    ?FORALL(
        {Config, Events},
        case_(),
        begin
            {_, Trace} = run(Config, Events),
            Wrong = [
                {N, Event, Want, Got}
             || {N, #{prefix := Prefix, 'after' := B}} <- number(Trace),
                Event <- [lists:last(Prefix)],
                K <- ?KEYS,
                Want <- [model(K, Config, Prefix)],
                Got <- [{chryso_backoff:attempts(K, B), chryso_backoff:phase(K, B)}],
                Want =/= Got
            ],
            verdict(Wrong, Trace)
        end
    ).

%% The Nth failure's base is `min(cap, first * 2^(N-1))`, and its sleep lies
%% in its jitter's range: exactly the base, `[0, base]`, or
%% `[base div 2, base]`.
prop_sleeps_double_within_their_jitter() ->
    ?FORALL(
        {Config, Events},
        case_(),
        begin
            {_, Trace} = run(Config, Events),
            Wrong = [
                {N, Event, Sleep, {Lo, Hi}}
             || {N, #{prefix := Prefix, decision := {retry_at, At}, 'after' := B}} <- number(Trace),
                {failed, K, Now} = Event <- [lists:last(Prefix)],
                Sleep <- [At - Now],
                {Lo, Hi} <- [sleep_range(Config, base(Config, chryso_backoff:attempts(K, B)))],
                Sleep < Lo orelse Sleep > Hi
            ],
            aggregate([maps:get(jitter, Config)], verdict(Wrong, Trace))
        end
    ).

%% A key that is not quarantined is held exactly before its retry time.
prop_held_exactly_until_the_retry() ->
    ?FORALL(
        {{Config, Events}, Offset},
        {case_(), oneof([-1, 0, 1])},
        begin
            {B, _} = run(Config, Events),
            Checks = [
                {K, At + Offset, chryso_backoff:held(K, At + Offset, B), Offset < 0}
             || K <- ?KEYS,
                chryso_backoff:phase(K, B) =:= backing_off,
                At <- [chryso_backoff:next_at(K, B)]
            ],
            Wrong = [C || {_, _, Held, Want} = C <- Checks, Held =/= Want],
            aggregate([Offset], ?WHENFAIL(?LOG_ERROR("wrong: ~p", [Wrong]), Wrong =:= []))
        end
    ).

%% A spent key is quarantined, held at every time, until reset.
prop_spent_quarantines_until_reset() ->
    ?FORALL(
        {{Config, Events}, K, Later},
        {case_(), oneof(?KEYS), list({failed, oneof(?KEYS), nat()})},
        begin
            {B0, _} = run(Config, Events),
            B1 = chryso_backoff:spent(K, B0),
            Base = last_time(Events),
            {B2, Decisions} = lists:foldl(
                fun({failed, K1, Dt}, {B, Acc}) ->
                    {D, B3} = chryso_backoff:failed(K1, Base + 1 + Dt, B),
                    {B3, [{K1, D} | Acc]}
                end,
                {B1, []},
                Later
            ),
            conjunction([
                {quarantined, chryso_backoff:phase(K, B2) =:= quarantined},
                {held, chryso_backoff:held(K, Base + 1 bsl 40, B2)},
                {refused,
                    lists:all(fun(D) -> D =:= quarantined end, [D || {K1, D} <- Decisions, K1 =:= K])},
                {reset, chryso_backoff:phase(K, chryso_backoff:reset(K, B2)) =:= clear}
            ])
        end
    ).

%% The same settings and history give the same decisions, and the value is
%% plain data, so replaying a log reproduces it on any node.
prop_one_history_one_sequence() ->
    ?FORALL(
        {Config, Events},
        case_(),
        begin
            {B1, T1} = run(Config, Events),
            {B2, T2} = run(Config, Events),
            conjunction([
                {same,
                    equal([maps:get(decision, S) || S <- T1], [maps:get(decision, S) || S <- T2])},
                {state, B1 =:= B2},
                {plain, plain(B1)}
            ])
        end
    ).

%% With jitter, the seed matters: some seed draws a different sleep for the
%% same key and attempt, so the draw does not ignore it.
prop_seeds_decorrelate_keys() ->
    ?FORALL(
        {Config, K, Seeds},
        {
            ?LET(C, config(), C#{jitter := full, first_ms := 1000, cap_ms := 1000 * 64}),
            oneof(?KEYS),
            vector(8, nat())
        },
        begin
            Sleeps = lists:usort([
                begin
                    {ok, B} = chryso_backoff:new(Config#{seed := S}),
                    {{retry_at, At}, _} = chryso_backoff:failed(K, 0, B),
                    At
                end
             || S <- lists:usort(Seeds)
            ]),
            length(lists:usort(Seeds)) =< 1 orelse length(Sleeps) > 1
        end
    ).

%% `tighten` keeps each limit at its stricter value: with no jitter, every
%% sleep is at least as long, and a key is quarantined no later.
prop_tighten_never_loosens() ->
    ?FORALL(
        {Old0, New0, Events},
        {config(), config(), events()},
        begin
            Old = Old0#{jitter := none},
            New = New0#{jitter := none},
            {ok, B} = chryso_backoff:new(Old),
            {ok, T} = chryso_backoff:tighten(New, B),
            Pairs = lists:zip(decisions(B, Events), decisions(T, Events)),
            Wrong = [{D, E} || {D, E} <- Pairs, not stricter(D, E)],
            ?WHENFAIL(?LOG_ERROR("loosened: ~p", [Wrong]), Wrong =:= [])
        end
    ).

prop_bad_settings_are_refused() ->
    ?FORALL(
        {Config, {Key, Bad}},
        {config(), oneof(bad_settings())},
        equal({error, {bad_config, Key}}, chryso_backoff:new(maps:put(Key, Bad, Config)))
    ).

prop_every_step_follows_the_table() ->
    ?FORALL(
        {Config, Events},
        case_(),
        begin
            {_, Trace} = run(Config, Events),
            Table = chryso_backoff:transitions(),
            Wrong = [Row || #{rows := Rows} <- Trace, Row <- Rows, not lists:member(Row, Table)],
            verdict(Wrong, Trace)
        end
    ).

prop_every_transition_is_reached() ->
    %% A claim about the generator, not each batch: one run over a large
    %% batch, which a numtests option cannot multiply.
    proper:numtests(
        1,
        ?FORALL(
            Cases,
            ?LET(
                {Random, Quiet, Loop},
                {vector(200, case_()), quiet_quarantine(), crash_loop()},
                [Quiet, Loop | Random]
            ),
            begin
                Seen = lists:usort([
                    R
                 || {C, E} <- Cases, #{rows := Rows} <- element(2, run(C, E)), R <- Rows
                ]),
                Missing = chryso_backoff:transitions() -- Seen,
                ?WHENFAIL(?LOG_ERROR("never taken: ~p", [Missing]), Missing =:= [])
            end
        )
    ).

%% --- running ----------------------------------------------------------------

run(Config, Events) ->
    {ok, B0} = chryso_backoff:new(Config),
    {B, _, Steps} = lists:foldl(
        fun(Event, {B, Prefix, Acc}) ->
            {Decision, B1} = apply_event(Event, B),
            Prefix1 = Prefix ++ [Event],
            Step = #{
                prefix => Prefix1,
                decision => Decision,
                before => B,
                'after' => B1,
                rows => rows(Event, B, B1)
            },
            {B1, Prefix1, [Step | Acc]}
        end,
        {B0, [], []},
        Events
    ),
    {B, lists:reverse(Steps)}.

apply_event({failed, K, Now}, B) -> chryso_backoff:failed(K, Now, B);
apply_event({succeeded, K}, B) -> {none, chryso_backoff:succeeded(K, B)};
apply_event({reset, K}, B) -> {none, chryso_backoff:reset(K, B)};
apply_event({spent, K}, B) -> {none, chryso_backoff:spent(K, B)}.

decisions(B, Events) ->
    {_, Ds} = lists:foldl(
        fun(Event, {Bn, Acc}) ->
            {D, B1} = apply_event(Event, Bn),
            {B1, [D | Acc]}
        end,
        {B, []},
        Events
    ),
    lists:reverse(Ds).

%% A tightened decision is at least as strict: quarantined whenever the
%% original is, and otherwise a retry no earlier.
stricter(quarantined, quarantined) -> true;
stricter(quarantined, {retry_at, _}) -> false;
stricter({retry_at, _}, quarantined) -> true;
stricter({retry_at, A}, {retry_at, B}) -> B >= A;
stricter(D, D) -> true;
stricter(_, _) -> false.

%% The row a step takes for the key it addresses. A failure that clears the
%% count is `quiet_failed`.
rows({failed, K, _}, B, B1) ->
    Before = chryso_backoff:phase(K, B),
    Event =
        case Before =:= backing_off andalso chryso_backoff:attempts(K, B1) =:= 1 of
            true -> quiet_failed;
            false -> failed
        end,
    [{Before, Event, chryso_backoff:phase(K, B1)}];
rows({Kind, K}, B, B1) ->
    [{chryso_backoff:phase(K, B), Kind, chryso_backoff:phase(K, B1)}].

%% A failure reported before the last one, after a history, never moves the
%% key's hold earlier: crash times read back after a restart arrive late.
prop_a_late_failure_never_shortens_a_hold() ->
    ?FORALL(
        {{Config, Events}, Back},
        %% 0 is a duplicate report of the last failure itself.
        {case_(), integer(0, 100000)},
        begin
            {B, _} = run(Config, Events),
            Wrong = [
                {K, Before, After}
             || K <- ?KEYS,
                chryso_backoff:phase(K, B) =:= backing_off,
                %% Before this key's own last failure.
                Last <- [lists:max([0 | [T || {failed, K1, T} <- Events, K1 =:= K]])],
                Before <- [chryso_backoff:next_at(K, B)],
                After <- [
                    chryso_backoff:next_at(K, element(2, chryso_backoff:failed(K, Last - Back, B)))
                ],
                is_integer(Before),
                is_integer(After),
                After < Before
            ],
            collect(Wrong =:= [], ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= []))
        end
    ).

%% --- the reference ----------------------------------------------------------

%% Key's attempts and phase after a history, as a fold over its events
%% that keeps every failure time since the last clear, rather than the
%% module's bounded list.
model(K, Config, Events) ->
    #{reset_on_success := ROS, clear_ms := Clear} = Config,
    Init = #{attempt => 0, last => none, quarantined => false, times => []},
    Final = lists:foldl(
        fun
            ({failed, _, _}, #{quarantined := true} = M) ->
                M;
            ({failed, _, Now}, #{attempt := A, last := Last, times := Times} = M) ->
                Attempt =
                    case Last of
                        none -> 1;
                        _ when Clear =/= infinity, Now - Last >= Clear -> 1;
                        _ -> A + 1
                    end,
                Times1 = Times ++ [Now],
                M#{
                    attempt := Attempt,
                    last := Now,
                    times := Times1,
                    quarantined := over_budget(Config, Now, Times1)
                };
            ({succeeded, _}, #{quarantined := false}) when ROS ->
                Init;
            ({reset, _}, _) ->
                Init;
            ({spent, _}, #{attempt := A} = M) ->
                M#{attempt := max(1, A), quarantined := true};
            (_, M) ->
                M
        end,
        Init,
        [E || E <- Events, element(2, E) =:= K]
    ),
    case Final of
        #{quarantined := true, attempt := A} -> {A, quarantined};
        #{attempt := 0} -> {0, clear};
        #{attempt := A} -> {A, backing_off}
    end.

%% More than budget failures inside the window ending at Now.
over_budget(#{budget := infinity}, _Now, _Times) ->
    false;
over_budget(#{budget := Budget, window_ms := Window}, Now, Times) ->
    length([T || T <- Times, Now - T < Window]) > Budget.

base(#{first_ms := First, cap_ms := Cap}, N) ->
    min(Cap, First * (1 bsl (N - 1))).

sleep_range(#{jitter := none}, Base) -> {Base, Base};
sleep_range(#{jitter := full}, Base) -> {0, Base};
sleep_range(#{jitter := equal}, Base) -> {Base div 2, Base}.

%% --- generators -------------------------------------------------------------

case_() ->
    ?LET(Config, config(), {Config, events(Config)}).

config() ->
    ?LET(
        {First, CapMul, Jitter, Clear, Budget, Window, ROS, Seed},
        {
            oneof([1, 10, 100, 1000]),
            oneof([1, 8, 1 bsl 20, max]),
            oneof([none, full, equal]),
            oneof([infinity, integer(5, 200)]),
            oneof([infinity, integer(1, 5)]),
            integer(10, 500),
            boolean(),
            nat()
        },
        #{
            first_ms => First,
            cap_ms =>
                case CapMul of
                    max -> ?CAP;
                    _ -> min(?CAP, First * CapMul)
                end,
            jitter => Jitter,
            clear_ms => Clear,
            budget => Budget,
            window_ms => Window,
            reset_on_success => ROS,
            seed => Seed
        }
    ).

%% A quiet failure that still exceeds the budget: past a 10 ms clearing run,
%% inside a 100 ms window, with a budget of 1. Carried by the reach claim,
%% since drawing it needs several settings to line up.
quiet_quarantine() ->
    ?LET(
        Config,
        config(),
        {Config#{budget := 1, clear_ms := 10, window_ms := 100}, [{failed, a, 0}, {failed, a, 50}]}
    ).

%% A crash loop past its budget: three fast failures of one key with a
%% budget of 2, inside the window. Carried by the reach claim beside the
%% random cases, which need a finite budget and an unbroken run to hit it.
crash_loop() ->
    ?LET(
        Config,
        config(),
        {Config#{budget := 2, clear_ms := infinity, window_ms := 1000}, [
            {failed, a, 0}, {failed, a, 1}, {failed, a, 2}
        ]}
    ).

events() ->
    ?LET(Config, config(), events(Config)).

%% Events with a clock that only moves forward, its steps drawn around the
%% clearing run and the window so both boundaries are hit exactly.
events(Config) ->
    ?LET(
        Raw,
        ?LET(N, integer(4, 30), vector(N, {event_kind(), oneof(?KEYS), gap(Config)})),
        begin
            {Events, _} = lists:mapfoldl(
                fun
                    ({failed, K, Dt}, Now) -> {{failed, K, Now + Dt}, Now + Dt};
                    ({Kind, K, _}, Now) -> {{Kind, K}, Now}
                end,
                0,
                Raw
            ),
            Events
        end
    ).

event_kind() ->
    frequency([{8, failed}, {2, succeeded}, {1, reset}, {1, spent}]).

gap(#{clear_ms := Clear, window_ms := Window}) ->
    Near = fun(X) -> oneof([X - 1, X, X + 1]) end,
    %% Past the clearing run but inside the window: a quiet failure that
    %% still counts toward the budget.
    Between = [integer(Clear, Window - 1) || Clear =/= infinity, Clear < Window],
    %% Short gaps dominate, so crash loops reach the budget. The boundary
    %% neighbourhoods stay a steady minority.
    frequency(
        [{6, integer(0, 3)}, {1, Near(Window)}] ++
            [{1, Near(Clear)} || Clear =/= infinity] ++ [{1, G} || G <- Between]
    ).

bad_settings() ->
    [
        {first_ms, 0},
        {cap_ms, ?CAP + 1},
        {jitter, decorrelated},
        {clear_ms, 0},
        {budget, 0},
        {window_ms, -1},
        {reset_on_success, sometimes},
        {seed, -1}
    ].

%% --- helpers ----------------------------------------------------------------

last_time(Events) ->
    lists:max([0 | [T || {failed, _, T} <- Events]]).

%% No pid, port, reference or fun anywhere in the term.
plain(T) when is_pid(T); is_port(T); is_reference(T); is_function(T) -> false;
plain(T) when is_tuple(T) -> plain(tuple_to_list(T));
plain(T) when is_map(T) -> plain(maps:to_list(T));
plain([H | Rest]) -> plain(H) andalso plain(Rest);
plain(_) -> true.

number(List) ->
    lists:zip(lists:seq(1, length(List)), List).

equal(Want, Got) ->
    ?WHENFAIL(?LOG_ERROR("want ~p~ngot  ~p", [Want, Got]), Want =:= Got).

verdict(Wrong, Trace) ->
    ?WHENFAIL(
        ?LOG_ERROR("violations: ~p~nevents: ~p", [
            Wrong, lists:last([[]] ++ [maps:get(prefix, S) || S <- Trace])
        ]),
        Wrong =:= []
    ).

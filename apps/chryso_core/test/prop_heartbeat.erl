-module(prop_heartbeat).
-moduledoc """
Laws of `chryso_heartbeat`, over histories drawn as plans and resolved
against the window as they run: a round is an issue, some answers and a
close, and each answer is one kind (the current round, an older one, a
later one, another generation, stamped before its bump, progress only,
silent, or unreadable). Each history draws its own mix: one worker mode per
round (responsive, spinning, stalled, flaky), loose inputs between rounds,
and lost, refused and restarted generations, with weights drawn per
history, so the policy varies per run and not only the values.
`hang_rounds` comes from 2 and 2 to 8, `grace_rounds` from 0
and 0 to 4, generations from 1, the next one and 2^64 - 1.

The first law holds the window to a reference that keeps every input, cuts
it into rounds and judges the list of rounds from scratch.

| Planted defect | Caught by |
|---|---|
| `missed` reset on an unknown round | prop_window_agrees_with_rounds |
| a lost round not counted | prop_window_agrees_with_rounds |
| a refused round not counted | prop_window_agrees_with_rounds |
| answered only when the echo equals the round | prop_answering_worker_never_hangs |
| progress ignored | prop_spinning_worker_never_hangs |
| hung only past `hang_rounds` | prop_stalled_worker_hangs_on_time |
| grace ignored | prop_stalled_worker_hangs_on_time |
| `hang_rounds` = 1 accepted | prop_config_refuses_one_round |
| any echo counted | prop_older_echo_counts_nothing |
| sticky hung | prop_an_answer_reads_healthy |
| generation ignored | prop_foreign_answers_count_nothing |
| initial verdict healthy | prop_unknown_until_a_round_is_judged |
| an unknown round counted as a miss | prop_unknown_rounds_judge_nothing |
| tick comparison dropped | prop_early_answer_counts_nothing |
| a lower round accepted | prop_rounds_never_go_backwards |
| reason `unreadable` never set | prop_unknown_runs_read_unreadable |
| an earlier answer overwritten by a later one | prop_answers_commute |
| a new generation's start inside a round keeps the round open | prop_every_step_follows_the_table |
| a pair with two next phases | prop_the_table_is_deterministic |
| a foreign answer moves the progress baseline | prop_foreign_answers_count_nothing |
| ticks compared in 32 bits | prop_ticks_shift_together |
| generations compared in 32 bits | prop_generations_are_names |

Laws that equate two histories compare them in context: a continuation
is resolved once against the first window, and both windows must report
alike after each of its inputs, since the final report alone hides the
progress baseline, grace and unknown run a later round reads. Hand-worked
anchors hold a few short histories to reports derived from the moduledoc,
not from the reference, so a mistake both share still fails. Generation
renaming and tick shifting are transport laws (naturality): the window
only compares generations for equality and ticks by order, so neither
32-bit truncation survives.

Each plant is cover-compiled on its copy, and its function must have run,
so a survivor is never an unreached mutant. A silent answer echoes 0, as a
worker that never answered does: with an older echo instead, the "any echo
counted" plant made both sides of the older-echo law answer alike.

`prop_every_verdict_and_reason_is_reached` and
`prop_every_transition_is_reached` are the reach claims behind the safety
laws: every verdict, every reason, a hang after grace and every row of the
transition table occur. Each claim always carries a few fixed-shape cases
(a stalled worker with grace, every input before a start, a walk through
the table) beside its random ones, so it fires on every run of a correct
window rather than on a lucky draw.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    prop_window_agrees_with_rounds/0,
    prop_answering_worker_never_hangs/0,
    prop_spinning_worker_never_hangs/0,
    prop_stalled_worker_hangs_on_time/0,
    prop_flaky_worker_never_hangs/0,
    prop_config_refuses_one_round/0,
    prop_older_echo_counts_nothing/0,
    prop_an_answer_reads_healthy/0,
    prop_foreign_answers_count_nothing/0,
    prop_new_generation_starts_fresh/0,
    prop_unknown_until_a_round_is_judged/0,
    prop_unknown_rounds_judge_nothing/0,
    prop_early_answer_counts_nothing/0,
    prop_rounds_never_go_backwards/0,
    prop_unknown_runs_read_unreadable/0,
    prop_answers_commute/0,
    prop_every_verdict_and_reason_is_reached/0,
    prop_every_step_follows_the_table/0,
    prop_the_table_is_deterministic/0,
    prop_every_transition_is_reached/0,
    prop_hand_worked_anchors/0,
    prop_generations_are_names/0,
    prop_ticks_shift_together/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(U64, 16#FFFFFFFFFFFFFFFF).
-define(REFUSALS, [bad_slot, dormant, invalid_identity, stale, exhausted, closed]).
-define(UNKNOWN_KINDS, [nothing, lost, refused]).

%% --- laws -----------------------------------------------------------------

%% After every input the window reports what the list-of-rounds
%% reference computes from the whole history.
prop_window_agrees_with_rounds() ->
    ?FORALL(
        {Config, Plan},
        mixed(),
        begin
            {_, Trace} = run(Config, Plan),
            Wrong = [
                {N, Input, Want, Got}
             || {N, #{input := Input, report := Got, prefix := Prefix}} <- number(Trace),
                Want <- [model(Config, Prefix)],
                Want =/= Got
            ],
            aggregate(
                [maps:get(verdict, R) || #{report := R} <- lists:sublist(lists:reverse(Trace), 1)],
                verdict(Wrong, Trace)
            )
        end
    ).

%% A worker that answers every round, among any noise, is never hung.
prop_answering_worker_never_hangs() ->
    never_hung(responsive).

%% A worker whose progress moves every round is never hung.
prop_spinning_worker_never_hangs() ->
    never_hung(spinning).

%% One silent round between answered ones is never a hang.
prop_flaky_worker_never_hangs() ->
    never_hung(flaky).

never_hung(Mode) ->
    ?FORALL(
        {Config, Plan},
        worker(Mode),
        begin
            {_, Trace} = run(Config, Plan),
            Hung = [N || {N, #{report := #{verdict := hung}}} <- number(Trace)],
            verdict(Hung, Trace)
        end
    ).

%% A worker that neither answers nor moves reads hung exactly from the
%% close that ends its `grace_rounds + hang_rounds`-th judged round on, and
%% never before.
prop_stalled_worker_hangs_on_time() ->
    ?FORALL(
        {Config, Plan},
        worker(stalled),
        begin
            #{hang_rounds := K, grace_rounds := Grace} = Config,
            {_, Trace} = run(Config, Plan),
            {_, Wrong} = lists:foldl(
                fun({N, #{input := Input, report := R, judged := J}}, {Count, Acc}) ->
                    Count1 = Count + J,
                    Hung = maps:get(verdict, R) =:= hung,
                    Due = Count1 >= Grace + K,
                    Bad =
                        (Input =:= close andalso J =:= 1 andalso Hung =/= Due) orelse
                            (Hung andalso not Due),
                    {Count1, [N || Bad] ++ Acc}
                end,
                {0, []},
                number(Trace)
            ),
            aggregate([K], verdict(Wrong, Trace))
        end
    ).

%% A config whose `hang_rounds` is below 2 is refused, naming the key.
prop_config_refuses_one_round() ->
    ?FORALL(
        {K, Grace},
        {oneof([integer(-3, 1), atom(), 2.0]), oneof([0, integer(0, 4)])},
        equal(
            {error, {bad_config, hang_rounds}},
            chryso_heartbeat:new(#{hang_rounds => K, grace_rounds => Grace})
        )
    ).

%% An answer echoing an older round is a silent answer, one that never
%% echoed anything.
prop_older_echo_counts_nothing() ->
    same_as_silent(old).

%% An answer stamped before its bump is a silent answer.
prop_early_answer_counts_nothing() ->
    same_as_silent(early).

same_as_silent(Kind) ->
    ?FORALL(
        {Config, Plan, Cont},
        {config(), plan(), continuation()},
        begin
            %% Close whatever round the plan left open, so the new issue is
            %% the round both answers are judged against.
            Head = Plan ++ [close, {start, same}, {issue, next}],
            {W1, T1} = run(Config, Head ++ [{answer, Kind}]),
            {W2, T2} = run(Config, Head ++ [{answer, silent}]),
            in_context({W2, T2}, {W1, T1}, Cont)
        end
    ).

%% Whatever came before, a round answered with its own echo reads
%% healthy, a hang included.
prop_an_answer_reads_healthy() ->
    ?FORALL(
        {Config, Plan},
        mixed(),
        begin
            {W0, _} = run(Config, Plan),
            {W, _} = run(
                Config, Plan ++ [close, {start, same}, {issue, next}, {answer, current}, close]
            ),
            aggregate(
                [chryso_heartbeat:verdict(W0)],
                equal(healthy, chryso_heartbeat:verdict(W))
            )
        end
    ).

%% Answers from another generation, anywhere, change nothing.
prop_foreign_answers_count_nothing() ->
    ?FORALL(
        {{Config, Plan}, Seeds, Cont},
        {mixed(), list(non_neg_integer()), continuation()},
        begin
            {W1, T1} = run(Config, Plan),
            {W2, T2} = run(Config, sprinkle(Plan, Seeds, {answer, foreign})),
            in_context({W1, T1}, {W2, T2}, Cont)
        end
    ).

%% A start of a new generation forgets the old window entirely.
prop_new_generation_starts_fresh() ->
    ?FORALL(
        {{Config, Plan}, Cont},
        {mixed(), continuation()},
        begin
            {W, T} = run(Config, Plan ++ [{start, next}]),
            G = chryso_heartbeat:generation(W),
            {ok, Fresh} = chryso_heartbeat:new(Config),
            in_context({chryso_heartbeat:step({start, G}, Fresh), []}, {W, T}, Cont)
        end
    ).

%% Before an issued round closes with something read, the verdict is
%% `unknown` with reason `none`, `no_answer`, `lost`, a refusal or
%% `unreadable`.
prop_unknown_until_a_round_is_judged() ->
    ?FORALL(
        {Config, Plan},
        mixed(),
        begin
            {_, Trace} = run(Config, Plan),
            Early = lists:takewhile(fun(#{judged := J}) -> J =:= 0 end, Trace),
            Wrong = [R || #{report := #{verdict := V} = R} <- Early, V =/= unknown],
            verdict(Wrong, Trace)
        end
    ).

%% A round closed with nothing read, lost or refused reads `unknown` and
%% leaves the misses as they were.
prop_unknown_rounds_judge_nothing() ->
    ?FORALL(
        {Config, Plan},
        mixed(),
        begin
            {_, Trace} = run(Config, Plan),
            Wrong = [
                {N, Before, After}
             || {N, #{closed := Kind, before := Before, report := After}} <- number(Trace),
                lists:member(Kind, ?UNKNOWN_KINDS),
                maps:get(verdict, After) =/= unknown orelse
                    maps:get(missed, After) =/= maps:get(missed, Before)
            ],
            aggregate(
                [K || #{closed := K} <- Trace, lists:member(K, ?UNKNOWN_KINDS)],
                verdict(Wrong, Trace)
            )
        end
    ).

%% Within a generation, an issued round at or below the last one, or
%% any bump outcome while a round is open, changes nothing.
prop_rounds_never_go_backwards() ->
    ?FORALL(
        {{Config, Plan}, Back, Ticks},
        {mixed(), non_neg_integer(), non_neg_integer()},
        begin
            {W, _} = run(Config, Plan ++ [{start, same}]),
            R = max(1, chryso_heartbeat:round(W) - Back),
            W1 = chryso_heartbeat:step({issued, R, Ticks}, W),
            case chryso_heartbeat:round(W) of
                0 -> true;
                _ -> equal(W, W1)
            end
        end
    ).

%% `hang_rounds` unknown rounds in a row read reason `unreadable`.
prop_unknown_runs_read_unreadable() ->
    ?FORALL(
        {{Config, Plan}, Kinds},
        {mixed(), list(unknown_round())},
        begin
            #{hang_rounds := K} = Config,
            Run = lists:append(lists:sublist(Kinds ++ lists:duplicate(K, [lost, close]), K)),
            {W, _} = run(Config, Plan ++ [close, {start, same} | Run]),
            equal(unreadable, maps:get(reason, chryso_heartbeat:report(W)))
        end
    ).

%% What a round heard is the join of its answers: their order and
%% repetition change nothing.
prop_answers_commute() ->
    ?FORALL(
        {{Config, Plan}, Answers, Seed, Cont},
        {mixed(), non_empty(list(answer())), non_neg_integer(), continuation()},
        begin
            Head = Plan ++ [close, {start, same}, {issue, next}],
            {W1, T1} = run(Config, Head ++ Answers),
            Shuffled = shuffle(Answers ++ Answers, Seed),
            {W2, T2} = run(Config, Head ++ Shuffled),
            in_context({W1, T1}, {W2, T2}, [close | Cont])
        end
    ).

%% Every verdict and reason, and a hang after grace, occur across the drawn
%% histories, so the laws above are not vacuous.
prop_every_verdict_and_reason_is_reached() ->
    ?FORALL(
        Cases,
        resize(
            40,
            ?LET(
                {Random, Graced},
                {
                    vector(
                        60,
                        oneof([mixed() | [worker(M) || M <- [stalled, flaky, spinning, dark]]])
                    ),
                    worker(stalled, graced_config())
                },
                [Graced | Random]
            )
        ),
        begin
            Seen = lists:usort(
                lists:flatmap(
                    fun({Config, Plan}) ->
                        {_, Trace} = run(Config, Plan),
                        [
                            {V, reason_kind(R)}
                         || #{report := #{verdict := V, reason := R}} <- Trace
                        ] ++
                            [
                                hung_after_grace
                             || #{grace_rounds := Gr} <- [Config],
                                Gr > 0,
                                #{report := #{verdict := hung}} <- Trace
                            ]
                    end,
                    Cases
                )
            ),
            Want = [
                {unknown, none},
                {unknown, no_answer},
                {unknown, lost},
                {unknown, refusal},
                {unknown, grace},
                {unknown, unreadable},
                {healthy, answered},
                {busy, moved},
                {hung, missed},
                hung_after_grace
            ],
            Missing = Want -- Seen,
            ?WHENFAIL(?LOG_ERROR("never reached: ~p", [Missing]), Missing =:= [])
        end
    ).

reason_kind(R) ->
    case lists:member(R, ?REFUSALS) of
        true -> refusal;
        false -> R
    end.

%% Every step moves the window along a row of its transition table: the
%% phase before, the event the input is, and the phase after.
prop_every_step_follows_the_table() ->
    ?FORALL(
        {Config, Plan},
        oneof([mixed(), worker(stalled), worker(dark)]),
        begin
            {_, Trace} = run(Config, Plan),
            Table = chryso_heartbeat:transitions(),
            Wrong = [Row || #{row := Row} <- Trace, not lists:member(Row, Table)],
            aggregate([Row || #{row := Row} <- Trace], verdict(Wrong, Trace))
        end
    ).

%% The table names one next phase for each phase and event, so the phase
%% after a step is a function of the phase before and the event.
prop_the_table_is_deterministic() ->
    ?FORALL(
        Table,
        exactly(chryso_heartbeat:transitions()),
        begin
            Keys = [{Phase, Event} || {Phase, Event, _} <- Table],
            equal(lists:usort(Keys), lists:sort(Keys))
        end
    ).

%% Every row of the table is taken in some drawn history, so the table law
%% is not vacuous for a row the generators never reach.
prop_every_transition_is_reached() ->
    ?FORALL(
        Cases,
        resize(
            40,
            ?LET(
                {Random, Early, Tour},
                {
                    vector(40, oneof([mixed(), worker(stalled), worker(dark)])),
                    before_start(),
                    tour()
                },
                [Early, Tour | Random]
            )
        ),
        begin
            Seen = lists:usort(
                lists:flatmap(
                    fun({Config, Plan}) ->
                        {_, Trace} = run(Config, Plan),
                        [Row || #{row := Row} <- Trace]
                    end,
                    Cases
                )
            ),
            Missing = chryso_heartbeat:transitions() -- Seen,
            ?WHENFAIL(?LOG_ERROR("never taken: ~p", [Missing]), Missing =:= [])
        end
    ).

%% Independent anchors: short histories whose reports are worked out by
%% hand from the moduledoc, not by the reference model, so a mistake the
%% model and the window share still fails here. They also pin the
%% inclusive tick boundary: an answer stamped at its bump's tick counts.
prop_hand_worked_anchors() ->
    ?FORALL(
        {Name, Config, Inputs, Want},
        oneof(anchors()),
        begin
            W = lists:foldl(fun chryso_heartbeat:step/2, fresh(Config), Inputs),
            ?WHENFAIL(
                ?LOG_ERROR("anchor ~p", [Name]),
                equal(Want, chryso_heartbeat:report(W))
            )
        end
    ).

anchors() ->
    K2 = #{hang_rounds => 2, grace_rounds => 0},
    Ans = fun(G, E, P, T) ->
        {answer, #{generation => G, round_echo => E, progress => P, heartbeat_ticks => T}}
    end,
    Base = #{generation => 1, missed => 0, issued => 0, lost => 0, refused => 0},
    [
        {answered_at_its_tick, K2, [{start, 1}, {issued, 1, 100}, Ans(1, 1, 0, 100), close], Base#{
            verdict => healthy, reason => answered, round => 1, issued => 1
        }},
        {stamped_one_tick_early, K2, [{start, 1}, {issued, 1, 100}, Ans(1, 1, 0, 99), close], Base#{
                verdict => unknown, reason => none, round => 1, issued => 1, missed => 1
            }},
        {stalled_two_rounds, K2,
            [
                {start, 1},
                {issued, 1, 10},
                Ans(1, 0, 0, 11),
                close,
                {issued, 2, 20},
                Ans(1, 0, 0, 21),
                close
            ],
            Base#{verdict => hung, reason => missed, round => 2, issued => 2, missed => 2}},
        {grace_then_hang, #{hang_rounds => 2, grace_rounds => 1},
            [
                {start, 1},
                {issued, 1, 10},
                Ans(1, 0, 0, 11),
                close,
                {issued, 2, 20},
                Ans(1, 0, 0, 21),
                close,
                {issued, 3, 30},
                Ans(1, 0, 0, 31),
                close
            ],
            Base#{verdict => hung, reason => missed, round => 3, issued => 3, missed => 2}},
        {progress_reads_busy, K2,
            [
                {start, 1},
                {issued, 1, 10},
                Ans(1, 0, 4, 11),
                close,
                {issued, 2, 20},
                Ans(1, 0, 9, 21),
                close
            ],
            Base#{verdict => busy, reason => moved, round => 2, issued => 2}},
        {lost_rounds_read_unreadable, K2, [{start, 1}, issue_lost, close, issue_lost, close], Base#{
                verdict => unknown, reason => unreadable, round => 0, lost => 2
            }},
        {refused_names_its_reason, K2, [{start, 1}, {issue_refused, stale}, close], Base#{
            verdict => unknown, reason => stale, round => 0, refused => 1
        }},
        {new_generation_forgets_a_hang, K2,
            [
                {start, 1},
                {issued, 1, 10},
                Ans(1, 0, 0, 11),
                close,
                {issued, 2, 20},
                Ans(1, 0, 0, 21),
                close,
                {start, 2}
            ],
            Base#{generation => 2, verdict => unknown, reason => none, round => 0}},
        {foreign_answer_is_silent, K2, [{start, 1}, {issued, 1, 10}, Ans(2, 1, 0, 11), close],
            Base#{verdict => unknown, reason => no_answer, round => 1, issued => 1}}
    ].

fresh(Config) ->
    {ok, W} = chryso_heartbeat:new(Config),
    W.

%% Generations are names: an injective renaming that keeps 0 (never
%% started) renames the report's generation and changes nothing else, after
%% every input. Renamings that agree in their low or their high 32 bits
%% are both drawn.
prop_generations_are_names() ->
    ?FORALL(
        {{Config, Plan}, Mode, Salt},
        {mixed(), oneof([low, high]), integer(1, 16#FFFFFFF)},
        begin
            {_, Trace} = run(Config, Plan),
            Inputs = [I || #{input := I} <- Trace],
            Gens = lists:usort([G || G <- lists:flatmap(fun gens/1, Inputs), G > 0]),
            Map = maps:from_list(
                [{0, 0} | [{G, rename(Mode, Salt, N)} || {N, G} <- number(Gens)]]
            ),
            Renamed = [map_gens(Map, I) || I <- Inputs],
            Want = [
                R#{generation := maps:get(G, Map)}
             || #{report := #{generation := G} = R} <- Trace
            ],
            equal(Want, reports(fresh(Config), Renamed))
        end
    ).

rename(low, Salt, N) -> (Salt bsl 32) + N;
rename(high, Salt, N) -> (N bsl 32) + Salt.

gens({start, G}) -> [G];
gens({answer, #{generation := G}}) -> [G];
gens(_) -> [].

map_gens(Map, {start, G}) -> {start, maps:get(G, Map)};
map_gens(Map, {answer, #{generation := G} = F}) -> {answer, F#{generation := maps:get(G, Map)}};
map_gens(_Map, I) -> I.

%% Moving the time origin moves nothing: the same shift of every bump's
%% tick and every answer's stamp leaves every report as it was. Besides
%% fixed shifts, one drawn bump is moved just below a multiple of 2^32, so
%% its answers straddle that boundary: the neighbourhood of a wrap, not a
%% uniform draw.
prop_ticks_shift_together() ->
    ?FORALL(
        {{Config, Plan}, Shift},
        {
            mixed(),
            oneof([
                {straddle, non_neg_integer()},
                {by, oneof([1, 1 bsl 32, integer(1, 1 bsl 62)])}
            ])
        },
        begin
            {_, Trace} = run(Config, Plan),
            Inputs = [I || #{input := I} <- Trace],
            Top = lists:max([0 | lists:flatmap(fun ticks/1, Inputs)]),
            D = min(shift_by(Shift, Inputs), ?U64 - Top),
            equal(
                [R || #{report := R} <- Trace],
                reports(fresh(Config), [shift(D, I) || I <- Inputs])
            )
        end
    ).

%% `straddle` moves one drawn bump to a tick just below the next multiple of
%% 2^32, so its answers land across that boundary.
shift_by({by, D}, _Inputs) ->
    D;
shift_by({straddle, Pick}, Inputs) ->
    case [T || {issued, _, T} <- Inputs] of
        [] ->
            1;
        Bumps ->
            At = lists:nth(1 + Pick rem length(Bumps), Bumps),
            ((At bsr 32) + 1) * (1 bsl 32) - 1 - At
    end.

ticks({issued, _, T}) -> [T];
ticks({answer, #{heartbeat_ticks := T}}) -> [T];
ticks(_) -> [].

shift(D, {issued, R, T}) -> {issued, R, T + D};
shift(D, {answer, #{heartbeat_ticks := T} = F}) -> {answer, F#{heartbeat_ticks := T + D}};
shift(_D, I) -> I.

%% --- the reference --------------------------------------------------------

%% The report a window owes after `Inputs`, from the list of rounds they
%% make: the rounds are cut first, then judged from scratch.
model(#{hang_rounds := K, grace_rounds := Grace}, Inputs) ->
    S = lists:foldl(fun cut/2, fresh_cut(0), Inputs),
    #{g := G, last := Last, rounds := Rounds, open := Open} = S,
    Opened = Rounds ++ [Open || Open =/= none],
    Outcomes = graced(Grace, [outcome(R) || R <- Rounds]),
    {Verdict, Reason} = judge(K, Outcomes),
    #{
        verdict => Verdict,
        reason => Reason,
        generation => G,
        round => Last,
        missed => missed(K, Outcomes),
        issued => length([x || {{issued, _, _}, _, _} <- Opened]),
        lost => length([x || {lost, _, _} <- Opened]),
        refused => length([x || {{refused, _}, _, _} <- Opened])
    }.

fresh_cut(G) ->
    #{g => G, last => 0, rounds => [], open => none, progress => none}.

cut({start, G}, #{g := G} = S) ->
    S;
cut({start, G}, _S) ->
    fresh_cut(G);
cut(_Input, #{g := 0} = S) ->
    S;
cut({issued, R, T}, #{open := none, last := Last, progress := P} = S) when R > Last ->
    S#{open := {{issued, R, T}, P, []}, last := R};
cut(issue_lost, #{open := none, progress := P} = S) ->
    S#{open := {lost, P, []}};
cut({issue_refused, Why}, #{open := none, progress := P} = S) ->
    S#{open := {{refused, Why}, P, []}};
cut({answer, #{generation := G, progress := P} = F}, #{g := G, progress := Q} = S) ->
    Most =
        case Q of
            none -> P;
            _ -> max(P, Q)
        end,
    Open =
        case S of
            #{open := {Issue, Base, As}} -> {Issue, Base, [F | As]};
            #{open := none} -> none
        end,
    S#{progress := Most, open := Open};
cut(close, #{open := {_, _, _} = Open, rounds := Rounds} = S) ->
    S#{rounds := Rounds ++ [Open], open := none};
cut(_Input, S) ->
    S.

outcome({lost, _, _}) ->
    lost;
outcome({{refused, Why}, _, _}) ->
    {refused, Why};
outcome({{issued, R, T}, Base, As}) ->
    Answered = [x || #{round_echo := E, heartbeat_ticks := At} <- As, E >= R, At >= T],
    Moved = [x || #{progress := P} <- As, Base =/= none, P > Base],
    if
        Answered =/= [] -> answered;
        Moved =/= [] -> moved;
        As =:= [] -> nothing;
        true -> silent
    end.

%% The first `Grace` judged rounds cannot miss.
graced(Grace, Outcomes) ->
    {Out, _} = lists:mapfoldl(
        fun
            (silent, Left) when Left > 0 -> {grace, Left - 1};
            (X, Left) when Left > 0, (X =:= answered orelse X =:= moved) -> {X, Left - 1};
            (X, Left) -> {X, Left}
        end,
        Grace,
        Outcomes
    ),
    Out.

unknown_kind(nothing) -> true;
unknown_kind(lost) -> true;
unknown_kind({refused, _}) -> true;
unknown_kind(_) -> false.

judge(_K, []) ->
    {unknown, none};
judge(K, Outcomes) ->
    Last = lists:last(Outcomes),
    case unknown_kind(Last) of
        true ->
            Run = length(lists:takewhile(fun unknown_kind/1, lists:reverse(Outcomes))),
            case min(Run, K) >= K of
                true -> {unknown, unreadable};
                false -> {unknown, why(Last)}
            end;
        false ->
            case Last of
                answered ->
                    {healthy, answered};
                moved ->
                    {busy, moved};
                grace ->
                    {unknown, grace};
                silent ->
                    case missed(K, Outcomes) >= K of
                        true -> {hung, missed};
                        false -> judge(K, lists:droplast(Outcomes))
                    end
            end
    end.

why(nothing) -> no_answer;
why(lost) -> lost;
why({refused, Why}) -> Why.

missed(K, Outcomes) ->
    Since = lists:takewhile(
        fun(X) -> X =/= answered andalso X =/= moved end, lists:reverse(Outcomes)
    ),
    min(K, length([x || silent <- Since])).

%% --- running a plan -------------------------------------------------------

%% Resolve each planned action against the window as it stands, step it,
%% and keep what the laws look at: the input, the report before and after,
%% whether a close judged an issued round (`judged`) and what kind of round
%% it closed (`closed`).
run(Config, Plan) ->
    {ok, W0} = chryso_heartbeat:new(Config),
    T0 = maps:get(t0, Config, 10),
    run_from(Config, W0, #{t => T0, p => 0, bump => T0}, Plan).

run_from(Config, W0, Env0, Plan) ->
    {W, _, Inputs, Trace} = lists:foldl(
        fun(Action, {W, Env, Inputs, Acc}) ->
            {Input, Env1} = resolve(Action, W, Env),
            W1 = chryso_heartbeat:step(Input, W),
            Prefix = Inputs ++ [Input],
            Row = {
                chryso_heartbeat:phase(W),
                chryso_heartbeat:event(Input, W),
                chryso_heartbeat:phase(W1)
            },
            Before = chryso_heartbeat:report(W),
            After = chryso_heartbeat:report(W1),
            Closed = closed(Input, Config, Inputs),
            Step = #{
                input => Input,
                before => Before,
                report => After,
                prefix => Prefix,
                closed => Closed,
                judged => judged(Closed),
                row => Row
            },
            {W1, Env1, Prefix, [Step | Acc]}
        end,
        {W0, Env0, [], []},
        Plan
    ),
    _ = Inputs,
    {W, lists:reverse(Trace)}.

%% The kind of round a close ended, read off the reference's cut.
closed(close, _Config, Inputs) ->
    case lists:foldl(fun cut/2, fresh_cut(0), Inputs) of
        #{open := none} -> none;
        #{open := Open} -> unknown_name(outcome(Open))
    end;
closed(_Input, _Config, _Inputs) ->
    none.

unknown_name({refused, _}) -> refused;
unknown_name(X) -> X.

judged(Kind) when Kind =:= answered; Kind =:= moved; Kind =:= silent -> 1;
judged(_) -> 0.

resolve({start, Which}, W, Env) ->
    G = chryso_heartbeat:generation(W),
    New =
        case Which of
            same -> max(1, G);
            next when G < ?U64 -> G + 1;
            next -> 1;
            big -> ?U64
        end,
    {{start, New}, tick(Env)};
resolve({issue, Which}, W, #{t := T} = Env) ->
    R = chryso_heartbeat:round(W),
    Round =
        case Which of
            next -> R + 1;
            same -> max(1, R);
            lower -> max(1, R - 1);
            jump -> R + 3;
            far -> max(R + 1, ?U64 - 3)
        end,
    {{issued, Round, T}, tick(Env#{bump := T})};
resolve(lost, _W, Env) ->
    {issue_lost, tick(Env)};
resolve({refused, Why}, _W, Env) ->
    {{issue_refused, Why}, tick(Env)};
resolve(close, _W, Env) ->
    {close, tick(Env)};
resolve({answer, unknown}, _W, Env) ->
    {{answer, unknown}, tick(Env)};
resolve({answer, Kind}, W, #{t := T, p := P, bump := Bump} = Env) ->
    G = chryso_heartbeat:generation(W),
    R = chryso_heartbeat:round(W),
    Old = max(0, R - 1),
    {Gen, Echo, Progress, Ticks} =
        case Kind of
            current -> {G, R, P, T};
            future -> {G, R + 1, P, T};
            old -> {G, Old, P, T};
            silent -> {G, 0, P, T};
            early -> {G, R, P, max(0, Bump - 1)};
            moving -> {G, Old, P + 1, T};
            foreign -> {G + 1, R + 1, P + 7, T}
        end,
    %% Only the slot's own answers move the progress later answers start from.
    Next =
        case Kind of
            foreign -> P;
            _ -> Progress
        end,
    Facts = #{
        generation => Gen,
        round_echo => Echo,
        progress => Progress,
        heartbeat_ticks => Ticks,
        phase => ready
    },
    {{answer, Facts}, tick(Env#{p := Next})}.

tick(#{t := T} = Env) ->
    Env#{t := T + 1}.

%% --- generators -----------------------------------------------------------

config() ->
    ?LET(
        {K, Grace, T0},
        {oneof([2, integer(2, 8)]), oneof([0, integer(0, 4)]), ticks()},
        #{hang_rounds => K, grace_rounds => Grace, t0 => T0}
    ).

%% Where the counter starts: low, mid-range, or close to wrapping.
ticks() ->
    oneof([10, 1 bsl 63, ?U64 - 10000]).

%% Every kind of input before the first start, in a drawn order, for the one
%% case the transition reach claim always carries.
before_start() ->
    ?LET(
        {Config, Refusal, Answer, Seed},
        {config(), oneof(?REFUSALS), answer(), non_neg_integer()},
        {Config,
            shuffle([{issue, next}, lost, {refused, Refusal}, Answer, close], Seed) ++
                [{start, same}]}
    ).

%% A walk through every row out of `between_rounds` and `in_round`, under a
%% drawn config and refusal, for the transition reach claim.
tour() ->
    ?LET(
        {Config, Refusal, Answer},
        {config(), oneof(?REFUSALS), answer()},
        {Config, [
            {start, same},
            {start, same},
            close,
            Answer,
            {issue, next},
            {issue, same},
            lost,
            {refused, Refusal},
            Answer,
            {start, same},
            close,
            {issue, lower},
            lost,
            {start, next},
            {refused, Refusal},
            close,
            {start, next}
        ]}
    ).

%% A config with grace, for the one case the reach claim always carries.
graced_config() ->
    ?LET(
        {K, Grace, T0},
        {oneof([2, integer(2, 8)]), integer(1, 4), ticks()},
        #{hang_rounds => K, grace_rounds => Grace, t0 => T0}
    ).

answer() ->
    {answer, oneof([unknown, current, future, old, silent, early, moving, foreign])}.

unknown_round() ->
    oneof([[lost, close], [{refused, oneof(?REFUSALS)}, close], [{issue, next}, close]]).

%% A history with a mix drawn per run: modes per round, loose inputs and
%% restarts, each with its own weight.
mixed() ->
    ?LET(
        {Config, Weights},
        {config(), vector(5, integer(0, 6))},
        %% Inputs may arrive before any generation, as a late reply to a bump
        %% from before a controller restart does.
        ?LET(
            {Early, Chunks},
            {list(loose()), list(chunk(Weights))},
            {Config, Early ++ [{start, same} | lists:append(Chunks)]}
        )
    ).

chunk([Wr, Wl, Wu, Ws, Wg]) ->
    frequency([
        {
            1 + Wr,
            ?LET(
                M,
                oneof([responsive, spinning, stalled, flaky]),
                ?LET(R, worker_round(M), unwrap(R))
            )
        },
        {Wl, ?LET(A, loose(), [A])},
        {Wu, unknown_round()},
        {Ws, [{start, oneof([same, next, big])}]},
        {Wg, [{issue, oneof([same, lower, jump, far])}]}
    ]).

loose() ->
    oneof([
        answer(),
        close,
        lost,
        {refused, oneof(?REFUSALS)},
        {issue, oneof([next, same, lower, jump, far])}
    ]).

%% Histories from one worker mode, with lost and refused rounds between.
%% Each draws at least `grace_rounds + hang_rounds` of its own rounds, so a
%% hang, or a run long enough to read unreadable, is possible in every case
%% (the bound is set where the plan is built, not by trimming the domain).
worker(Mode) ->
    worker(Mode, config()).

worker(Mode, ConfigGen) ->
    ?LET(
        Config,
        ConfigGen,
        begin
            #{hang_rounds := K, grace_rounds := Grace} = Config,
            Least = K + Grace,
            ?LET(
                Rounds,
                ?LET(
                    N,
                    %% One drawn round in seven is unknown and never counts.
                    integer(2 * Least, 3 * Least + 2),
                    vector(N, frequency([{6, worker_round(Mode)}, {1, unknown_round()}]))
                ),
                {Config, [{start, same} | flaky_rule(Mode, Rounds)]}
            )
        end
    ).

%% A flaky worker misses at most one round between answered ones: its
%% rounds alternate answered and maybe-silent.
flaky_rule(flaky, Rounds) ->
    {Out, _} = lists:mapfoldl(
        fun
            ({silent_round, R}, last_missed) -> {answered_round(R), answered};
            ({silent_round, R}, _) -> {R, last_missed};
            ({answered_round, R}, _) -> {R, answered};
            (R, Last) -> {R, Last}
        end,
        answered,
        Rounds
    ),
    lists:append([unwrap(R) || R <- Out]);
flaky_rule(_Mode, Rounds) ->
    lists:append([unwrap(R) || R <- Rounds]).

unwrap({silent_round, R}) -> R;
unwrap({answered_round, R}) -> R;
unwrap(R) -> R.

answered_round(R) ->
    [{issue, next}, {answer, current} | lists:nthtail(1, R)].

worker_round(responsive) ->
    ?LET(
        %% A worker that already saw a later bump answers with a later echo.
        {Answer, Noise, Seed},
        {
            oneof([current, future]),
            list(oneof([unknown, old, silent, early, foreign, future])),
            non_neg_integer()
        },
        [{issue, next}] ++ shuffle([{answer, K} || K <- [Answer | Noise]], Seed) ++ [close]
    );
worker_round(spinning) ->
    ?LET(
        {Noise, Seed},
        {list(oneof([unknown, old, silent, early, foreign])), non_neg_integer()},
        [{issue, next}] ++ shuffle([{answer, K} || K <- [moving | Noise]], Seed) ++ [close]
    );
worker_round(stalled) ->
    ?LET(
        {Known, Noise, Seed},
        {
            oneof([old, silent, early]),
            list(oneof([unknown, old, silent, early, foreign])),
            non_neg_integer()
        },
        [{issue, next}] ++ shuffle([{answer, K} || K <- [Known | Noise]], Seed) ++ [close]
    );
%% A page torn at every read: only unreadable answers, or bumps lost.
worker_round(dark) ->
    oneof([
        ?LET(N, integer(0, 3), [{issue, next} | lists:duplicate(N, {answer, unknown})] ++ [close]),
        [lost, close]
    ]);
worker_round(flaky) ->
    oneof([
        ?LET(R, worker_round(responsive), {answered_round, R}),
        ?LET(R, worker_round(stalled), {silent_round, R})
    ]).

%% --- helpers --------------------------------------------------------------

%% Two windows are equivalent when no continuation can tell them apart: the
%% continuation is resolved once, against the first window, and the same
%% concrete inputs then feed both, comparing the report after each one. A
%% final report alone is not a congruence.
%% Its clock starts after every tick either history used, so it continues
%% both rather than reaching back between their bumps.
in_context({W1, Trace1}, {_, Trace2} = Second, Cont) ->
    Used = [T || #{input := I} <- Trace1 ++ Trace2, T <- ticks(I)],
    Start = lists:max([0 | Used]) + 1,
    in_context(W1, Second, Cont, #{t => Start, p => 1 bsl 40, bump => Start}).

in_context(W1, {W2, _}, Cont, Env) ->
    {_, Trace} = run_from(#{}, W1, Env, Cont),
    Inputs = [I || #{input := I} <- Trace],
    equal(reports(W1, Inputs), reports(W2, Inputs)).

%% The report after each input, from window W.
reports(W, Inputs) ->
    {_, Rs} = lists:foldl(
        fun(I, {Wn, Acc}) ->
            W1 = chryso_heartbeat:step(I, Wn),
            {W1, [chryso_heartbeat:report(W1) | Acc]}
        end,
        {W, []},
        Inputs
    ),
    lists:reverse(Rs).

plan() ->
    ?LET({_, Plan}, mixed(), Plan).

%% What may follow: rounds of every worker mode and loose inputs.
continuation() ->
    ?LET(
        Weights,
        vector(5, integer(0, 6)),
        ?LET(Chunks, list(chunk(Weights)), lists:append(Chunks))
    ).

sprinkle(Plan, Seeds, Extra) ->
    lists:foldl(
        fun(Seed, Acc) ->
            At = Seed rem (length(Acc) + 1),
            {Front, Back} = lists:split(At, Acc),
            Front ++ [Extra | Back]
        end,
        Plan,
        Seeds
    ).

shuffle(List, Seed) ->
    S = rand:seed_s(exsss, Seed),
    {Keyed, _} = lists:mapfoldl(
        fun(X, St) ->
            {U, St1} = rand:uniform_s(St),
            {{U, X}, St1}
        end,
        S,
        List
    ),
    [X || {_, X} <- lists:keysort(1, Keyed)].

number(List) ->
    lists:zip(lists:seq(1, length(List)), List).

equal(Want, Got) ->
    ?WHENFAIL(?LOG_ERROR("want ~p~ngot  ~p", [Want, Got]), Want =:= Got).

verdict(Wrong, Trace) ->
    ?WHENFAIL(
        ?LOG_ERROR("violations: ~p~ninputs: ~p", [Wrong, [maps:get(input, S) || S <- Trace]]),
        Wrong =:= []
    ).

-module(prop_slot_live).
-moduledoc """
Laws of `chryso_slot_live`, run against a simulated slot: Root's row, a
worker that echoes, spins, stalls or is dormant, the identity's round word,
and the engine's numbered reads, tears and late replies.

- **no bump unless serving**: every bump goes out at the wanted generation
  while it is initialized
- **one bump at a time**: a bump only from idle, at most one per step
- **the batch rule**: every bump after a window's first follows a read
  numbered after the previous bump's mark
- **the window is a homomorphism**: the controller's window equals a
  `chryso_heartbeat` window fed by rules stated over the run's inputs and
  outputs alone, after every step
- **a stale read is the identity**: a read older in every stamp changes
  nothing
- **a future tick answers nothing**: a page stamped after Root's counter
  in the same read leaves the window as a torn read would
- **regression is a fact about the set of reads**: `synced` reads
  `regressed` exactly when the latest read is behind the highest page of
  that generation, whatever order the reads were absorbed in
- **live is the verdict**: `live` is true while healthy or busy, false only
  when hung, unknown otherwise, after every step
- **never live before an answer**: after a window starts, `live` is not
  true until a round of that generation closed answered or moved
- **refusals and losses never hang a slot**: a run whose bumps are all
  refused or lost never reads hung
- **hung means running**: a slot is named hung exactly when its wanted
  generation is initialized and its own window reads hung, so a slot since
  stopped never is
- **a committed identity is watched**: a read that carries the slot's newest
  commit is wanted with no intent, and an older commit changes no want
- **every outcome is reached**: each verdict, each reason that matters, a
  refusal, a loss, a late reply, a generation change mid-round, a
  regression and a future tick, across the drawn runs

| Planted defect | Caught by |
|---|---|
| a bump when Root's row is live, ignoring the page | prop_no_bump_unless_serving |
| a bump planned while one is out | prop_one_bump_at_a_time |
| a round closed with no read since the bump | prop_the_batch_rule |
| a read before the bump answering the round | prop_the_window_is_a_homomorphism (seen only once a silent restart resets the page: while a worker's facts only grow, an old read changes no join) |
| an older generation's bump outcome opening a round | prop_the_window_is_a_homomorphism |
| the newest-wins page register made last-wins | prop_a_stale_read_is_the_identity |
| the future-tick check dropped | prop_a_future_tick_answers_nothing |
| a regression decided by absorb order | prop_regression_is_a_fact_about_the_reads |
| unreadable mapped to `live=false` | prop_live_is_the_verdict |
| a new generation's `live` starting true | prop_never_live_before_an_answer |
| a refusal fed as a silent round | prop_refusals_and_losses_never_hang |
| a stopped slot still named hung | prop_hung_means_running |
| the want a read carries ignored | prop_a_committed_identity_is_watched |
| `hang_rounds` of 1 accepted | prop_init_accepts_exactly_the_valid |
""".
-include_lib("proper/include/proper.hrl").

-export([
    prop_no_bump_unless_serving/0,
    prop_one_bump_at_a_time/0,
    prop_the_batch_rule/0,
    prop_the_window_is_a_homomorphism/0,
    prop_a_stale_read_is_the_identity/0,
    prop_a_future_tick_answers_nothing/0,
    prop_regression_is_a_fact_about_the_reads/0,
    prop_live_is_the_verdict/0,
    prop_never_live_before_an_answer/0,
    prop_refusals_and_losses_never_hang/0,
    prop_hung_means_running/0,
    prop_a_committed_identity_is_watched/0,
    prop_every_outcome_is_reached/0,
    prop_init_accepts_exactly_the_valid/0
]).
%% Shared with prop_reconciler, which runs the generic laws at this
%% controller: its params, its actions, and resolving them against a world.
-export([params/0, actions/1, env0/0, resolve/3, remember/2, read_of/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(U64, 16#FFFFFFFFFFFFFFFF).

%% --- laws -------------------------------------------------------------------

prop_no_bump_unless_serving() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            Wrong = [
                {N, G}
             || {N, #{effects := E, after_model := M}} <- lists:enumerate(Steps),
                {bump, _, _, G} <- E,
                not (cond_status(initialized, M) =:= true andalso want_gen(M) =:= G)
            ],
            collect(bumps(Steps) > 0, ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= []))
        end
    ).

prop_one_bump_at_a_time() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            Wrong = [
                N
             || {N, #{effects := E, before_phase := Before}} <- lists:enumerate(Steps),
                Bumps <- [[x || {bump, _, _, _} <- E]],
                Bumps =/= [],
                Before =/= idle orelse length(Bumps) > 1
            ],
            ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= [])
        end
    ).

%% Within a window, each bump after the first follows a read numbered after
%% the mark the previous bump's outcome carried.
prop_the_batch_rule() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            {_, Wrong} = lists:foldl(
                fun(#{input := In, effects := E, after_model := M, before_window := WB}, {S, Acc}) ->
                    G = chryso_heartbeat:generation(chryso_slot_live:window(M)),
                    S1 =
                        case S of
                            #{gen := G} -> S;
                            _ -> #{gen => G, mark => none, read => 0}
                        end,
                    S2 =
                        case In of
                            %% Only an outcome that opened a round sets the
                            %% mark: one for another generation's bump opens
                            %% nothing, so nothing waits to close.
                            {reply, _, {ok, _, _}, Mark} -> opened(WB, M, Mark, S1);
                            {deadline, _, Mark} -> opened(WB, M, Mark, S1);
                            {observed, #{read := R}} -> S1#{read := max(R, maps:get(read, S1))};
                            _ -> S1
                        end,
                    Bumped = [x || {bump, _, _, _} <- E] =/= [],
                    case {Bumped, S2} of
                        {true, #{mark := Mark2, read := Read}} when
                            is_integer(Mark2), Read =< Mark2
                        ->
                            {S2#{mark := none}, [In | Acc]};
                        {true, _} ->
                            {S2#{mark := none}, Acc};
                        {false, _} ->
                            {S2, Acc}
                    end
                end,
                {#{}, []},
                Steps
            ),
            ?WHENFAIL(io:format("bumped with no read since: ~p~n", [Wrong]), Wrong =:= [])
        end
    ).

%% A reference window fed by rules stated over inputs and outputs only: an
%% outcome of a bump of the window's generation opens a round, and the
%% newest page then answers it if its read came after the bump; a read after
%% the outcome's mark answers it (unknown when torn or stamped after Root's
%% counter); the window starts when a generation is first served; and a bump
%% closes the open round first.
prop_the_window_is_a_homomorphism() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            {ok, W0} = chryso_heartbeat:new(maps:with([hang_rounds, grace_rounds], P)),
            {_, Wrong} = lists:foldl(
                fun(#{input := In, effects := E, after_model := M}, {R, Acc}) ->
                    R1 = reference(In, E, M, R),
                    Got = chryso_heartbeat:report(chryso_slot_live:window(M)),
                    Want = chryso_heartbeat:report(maps:get(window, R1)),
                    {R1,
                        case Got =:= Want of
                            true -> Acc;
                            false -> [{In, Got, Want} | Acc]
                        end}
                end,
                {#{window => W0, mark => 0, bump => none, newest => chryso_stamp:unknown()}, []},
                Steps
            ),
            collect(
                verdict_of(Steps),
                ?WHENFAIL(io:format("~p~n", [lists:reverse(Wrong)]), Wrong =:= [])
            )
        end
    ).

opened(Before, M, Mark, S) ->
    After = chryso_slot_live:window(M),
    Count = fun(W) ->
        maps:get(issued, chryso_heartbeat:report(W)) + maps:get(lost, chryso_heartbeat:report(W)) +
            maps:get(refused, chryso_heartbeat:report(W))
    end,
    case chryso_heartbeat:phase(After) =:= in_round andalso Count(After) > Count(Before) of
        true -> S#{mark := Mark};
        false -> S
    end.

reference(In, Effects, M, #{window := W, mark := Mark, bump := Bump} = R0) ->
    WG = chryso_heartbeat:generation(W),
    R = newest(In, R0),
    R1 =
        case {In, Bump} of
            {{reply, Ref, Outcome, NewMark}, {Ref, G}} ->
                Input =
                    case Outcome of
                        {ok, Round, Ticks} -> {issued, Round, Ticks};
                        {refused, Why} -> {issue_refused, Why}
                    end,
                W1 =
                    case G of
                        WG -> late_answer(chryso_heartbeat:step(Input, W), NewMark, R);
                        _ -> W
                    end,
                R#{window := W1, mark := NewMark, bump := none};
            {{deadline, Ref, NewMark}, {Ref, G}} ->
                W1 =
                    case G of
                        WG -> late_answer(chryso_heartbeat:step(issue_lost, W), NewMark, R);
                        _ -> W
                    end,
                R#{window := W1, mark := NewMark, bump := none};
            {{observed, #{read := N} = Read}, _} when N > Mark ->
                case chryso_heartbeat:phase(W) of
                    in_round -> R#{window := chryso_heartbeat:step({answer, facts(Read)}, W)};
                    _ -> R
                end;
            _ ->
                R
        end,
    W2 = maps:get(window, R1),
    G2 = want_gen(M),
    R2 =
        case cond_status(initialized, M) =:= true andalso chryso_heartbeat:generation(W2) =/= G2 of
            true -> R1#{window := chryso_heartbeat:step({start, G2}, W2), mark := 0};
            false -> R1
        end,
    case [{BRef, BG} || {bump, BRef, _, BG} <- Effects] of
        [Sent] ->
            W3 = maps:get(window, R2),
            W4 =
                case chryso_heartbeat:phase(W3) of
                    in_round -> chryso_heartbeat:step(close, W3);
                    _ -> W3
                end,
            R2#{window := W4, bump := Sent};
        [] ->
            R2
    end.

%% The newest page by `{generation, seq}`, with its read. Two pages can
%% share a stamp after a silent restart; the register settles the tie the
%% same way whatever order the reads came in (`prop_stamp`).
newest({observed, #{worker := Worker, seq := Seq, read := N, now := Now}}, #{newest := Old} = R) ->
    case Worker of
        #{generation := G} ->
            R#{newest := chryso_stamp:merge(Old, chryso_stamp:known({G, Seq}, {Worker, N, Now}))};
        dormant ->
            R#{newest := chryso_stamp:merge(Old, chryso_stamp:known({0, 0}, {dormant, N, Now}))};
        _ ->
            R
    end;
newest(_In, R) ->
    R.

late_answer(W, Mark, #{newest := Newest}) ->
    case {chryso_heartbeat:phase(W), chryso_stamp:view(Newest)} of
        {in_round, {_, {Worker, N, Now}}} when N > Mark ->
            chryso_heartbeat:step({answer, facts(#{worker => Worker, now => Now})}, W);
        _ ->
            W
    end.

facts(#{worker := #{heartbeat_ticks := T}, now := Now}) when T > Now -> unknown;
facts(#{worker := #{generation := _} = W}) -> W;
facts(_) -> unknown.

prop_a_stale_read_is_the_identity() ->
    ?FORALL(
        {{P, Actions}, Back},
        {case_(), integer(1, 3)},
        begin
            Steps = run(P, Actions),
            %% Read numbers start at 1, so an older read exists only once a
            %% read numbered 2 or more was absorbed.
            %% The open round's mark is the read count its bump's outcome
            %% carried. A read numbered after it is an answer to the round,
            %% late or not (prop_the_window_is_a_homomorphism), so the stale
            %% read is numbered at or below it.
            Mark = lists:last([
                0
                | [K || #{input := {reply, _, _, K}} <- Steps] ++
                    [K || #{input := {deadline, _, K}} <- Steps]
            ]),
            case [R || #{input := {observed, #{read := N} = R}} <- Steps, N > 1] of
                [] ->
                    collect(no_older_read, true);
                Reads ->
                    Read = lists:last(Reads),
                    #{after_model := M} = lists:last(Steps),
                    case older(Read, Back, Mark) of
                        none ->
                            collect(no_read_before_the_mark, true);
                        Stale ->
                            collect(older_read, equals(chryso_slot_live:observe(Stale, M), M))
                    end
            end
        end
    ).

%% Strictly older in every stamp: an earlier read number, at or below the
%% round's mark, and an earlier Root seq and page seq (each at least zero).
%% `none` when no read number from 1 to the mark is earlier.
older(#{read := N}, Back, Mark) when min(N - Back, Mark) < 1 ->
    _ = Back,
    none;
older(#{read := N, root_stamp := {RG, RI, RS}, seq := Seq} = Read, Back, Mark) ->
    Read#{
        read := min(N - Back, Mark),
        root_stamp := {RG, RI, max(0, RS - Back - 1000000)},
        seq := max(0, Seq - Back - 1000000),
        root := unknown
    }.

prop_a_future_tick_answers_nothing() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            #{after_model := M, env := Env} = lists:last([
                #{after_model => element(2, chryso_slot_live:init(P)), env => env0()} | Steps
            ]),
            %% Numbered after every read so far, so it may answer a round.
            Read = read_of(Env, #{read => maps:get(reads, Env) + 1}),
            case Read of
                #{worker := #{} = Worker, now := Now} ->
                    Future = Read#{worker := Worker#{heartbeat_ticks := Now + 1}},
                    Torn = Read#{worker := torn},
                    equals(
                        chryso_slot_live:window(chryso_slot_live:observe(Future, M)),
                        chryso_slot_live:window(chryso_slot_live:observe(Torn, M))
                    );
                _ ->
                    true
            end
        end
    ).

%% Two reads of one generation, the later-numbered one behind the other in
%% page seq: `regressed`, in either absorb order. In seq order: not.
prop_regression_is_a_fact_about_the_reads() ->
    ?FORALL(
        {P, G, Low, Gap, Swap},
        {params(), integer(1, 5), integer(1, 50), integer(1, 5), boolean()},
        begin
            {ok, M0} = chryso_slot_live:init(P),
            {_, _, M1} = chryso_reconciler:step(
                chryso_slot_live, {want, #{generation => G, identity_crc => 0}}, M0
            ),
            Env = (env0())#{root := {live, G}, gen := G, phase := ready},
            High = (read_of(Env, #{}))#{read := 1, seq := Low + Gap},
            Back = (read_of(Env, #{}))#{read := 2, seq := Low},
            Order =
                case Swap of
                    true -> [Back, High];
                    false -> [High, Back]
                end,
            Regressed = synced_reason(absorb(Order, M1)),
            InOrder = synced_reason(absorb([High#{read := 2}, Back#{read := 1}], M1)),
            equals({Regressed, InOrder}, {regressed, page})
        end
    ).

absorb(Reads, M) ->
    lists:foldl(
        fun(R, Acc) -> element(3, chryso_reconciler:step(chryso_slot_live, {observed, R}, Acc)) end,
        M,
        Reads
    ).

synced_reason(M) ->
    #{conditions := Cs} = chryso_slot_live:report(M),
    [C] = maps:values(Cs),
    maps:get(reason, chryso_cond:get(synced, C)).

prop_live_is_the_verdict() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            Wrong = [
                {V, L}
             || #{after_model := M} <- Steps,
                V <- [maps:get(verdict, chryso_heartbeat:report(chryso_slot_live:window(M)))],
                L <- [cond_status(live, M)],
                L =/= expected_live(V)
            ],
            ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= [])
        end
    ).

expected_live(healthy) -> true;
expected_live(busy) -> true;
expected_live(hung) -> false;
expected_live(unknown) -> unknown.

prop_never_live_before_an_answer() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Steps = run(P, Actions),
            {_, Wrong} = lists:foldl(
                fun(#{after_model := M}, {Seen, Acc}) ->
                    W = chryso_slot_live:window(M),
                    G = chryso_heartbeat:generation(W),
                    Heard = maps:get(G, Seen, false) orelse answered(W),
                    Live = cond_status(live, M),
                    {
                        Seen#{G => Heard},
                        case Live =:= true andalso not Heard of
                            true -> [G | Acc];
                            false -> Acc
                        end
                    }
                end,
                {#{}, []},
                Steps
            ),
            ?WHENFAIL(io:format("live before an answer at ~p~n", [Wrong]), Wrong =:= [])
        end
    ).

answered(W) ->
    case chryso_heartbeat:report(W) of
        #{verdict := V} when V =:= healthy; V =:= busy -> true;
        _ -> false
    end.

prop_refusals_and_losses_never_hang() ->
    ?FORALL(
        {P, Actions},
        ?LET(P0, params(), {P0, actions(#{answers => [refused, lost]})}),
        begin
            Steps = run(P, Actions),
            Hung = [x || #{after_model := M} <- Steps, verdict(M) =:= hung],
            collect(bumps(Steps) > 0, Hung =:= [])
        end
    ).

prop_hung_means_running() ->
    ?FORALL(
        {P, Actions},
        case_(),
        begin
            Wrong = [
                {Got, Want}
             || #{after_model := M} <- run(P, Actions),
                Want <- [running_hung(M)],
                Got <- [{chryso_slot_live:hung(M), chryso_slot_live:verdict(M) =:= hung}],
                Got =/= {Want, Want =/= none}
            ],
            ?WHENFAIL(io:format("~p~n", [Wrong]), Wrong =:= [])
        end
    ).

%% Restated over the published conditions and the window's own report.
running_hung(M) ->
    W = chryso_slot_live:window(M),
    G = want_gen(M),
    case {verdict(M), chryso_heartbeat:generation(W), cond_status(initialized, M)} of
        {hung, G, true} -> G;
        _ -> none
    end.

prop_a_committed_identity_is_watched() ->
    ?FORALL(
        {P, [First | _] = Gs},
        {params(), non_empty(list(integer(1, 5)))},
        begin
            {ok, M0} = chryso_slot_live:init(P),
            {_, Steps} = lists:foldl(
                fun({N, G}, {M, Acc}) ->
                    Env = (env0())#{root := {live, G}, root_seq := N, gen := G, phase := ready},
                    Read = read_of(Env, #{
                        read => N, want => #{generation => G, identity_crc => 0}
                    }),
                    {_, E, M1} = chryso_reconciler:step(chryso_slot_live, {observed, Read}, M),
                    {M1, Acc ++ [{E, want_gen(M1)}]}
                end,
                {M0, []},
                lists:enumerate(Gs)
            ),
            [{FirstEffects, _} | _] = Steps,
            Highest = [lists:max(lists:sublist(Gs, N)) || N <- lists:seq(1, length(Gs))],
            [G || {bump, _, _, G} <- FirstEffects] =:= [First] andalso
                [W || {_, W} <- Steps] =:= Highest
        end
    ).

%% Params are valid exactly when each key is: slot and grace non-negative,
%% periods positive, hang_rounds at least 2.
prop_init_accepts_exactly_the_valid() ->
    ?FORALL(
        Spec,
        %% Bad values are drawn before the map is built: PropEr does not
        %% expand a generator inside a map.
        oneof([
            params(),
            ?LET({P, V}, {params(), oneof([-1, x])}, P#{slot := V}),
            ?LET({P, V}, {params(), oneof([0, -1, x])}, P#{round_ms := V}),
            ?LET({P, V}, {params(), oneof([0, x])}, P#{deadline_ms := V}),
            ?LET({P, V}, {params(), oneof([0, 1, x])}, P#{hang_rounds := V}),
            ?LET({P, V}, {params(), oneof([-1, x])}, P#{grace_rounds := V}),
            ?LET(P, params(), maps:remove(round_ms, P)),
            not_a_map
        ]),
        begin
            Valid =
                case Spec of
                    #{
                        slot := S,
                        round_ms := R,
                        deadline_ms := D,
                        hang_rounds := H,
                        grace_rounds := G
                    } ->
                        is_integer(S) andalso S >= 0 andalso is_integer(R) andalso R > 0 andalso
                            is_integer(D) andalso D > 0 andalso is_integer(H) andalso H >= 2 andalso
                            is_integer(G) andalso G >= 0;
                    _ ->
                        false
                end,
            collect(Valid, equals(element(1, chryso_slot_live:init(Spec)) =:= ok, Valid))
        end
    ).

%% Reach: across 60 runs and the fixed shapes, every outcome happens.
prop_every_outcome_is_reached() ->
    %% A claim about the generator, not each batch: one run over a large
    %% batch, which a numtests option cannot multiply.
    proper:numtests(
        1,
        ?FORALL(
            Cases,
            vector(300, case_()),
            begin
                Seen = lists:usort(
                    lists:append([outcomes(run(P, A)) || {P, A} <- Cases ++ fixed()])
                ),
                Want = [
                    {verdict, healthy},
                    {verdict, busy},
                    {verdict, hung},
                    {verdict, unknown},
                    {reason, unreadable},
                    {reason, grace},
                    refused,
                    lost,
                    late,
                    regressed,
                    hung_then_stopped,
                    new_generation_in_round
                ],
                ?WHENFAIL(io:format("never reached: ~p~n", [Want -- Seen]), Want -- Seen =:= [])
            end
        )
    ).

outcomes(Steps) ->
    lists:append([
        outcome(S, maps:get(before_window, S))
     || S <- Steps
    ]).

outcome(#{input := In, after_model := M}, Before) ->
    #{verdict := V, reason := R} = chryso_heartbeat:report(chryso_slot_live:window(M)),
    WAfter = chryso_slot_live:window(M),
    [{verdict, V}, {reason, R}] ++
        [refused || {reply, _, {refused, _}, _} <- [In]] ++
        [lost || {deadline, _, _} <- [In]] ++
        [late || {reply, Ref, _, _} <- [In], Ref >= 1000000] ++
        [regressed || synced_reason(M) =:= regressed] ++
        [hung_then_stopped || V =:= hung, cond_status(initialized, M) =/= true] ++
        [
            new_generation_in_round
         || chryso_heartbeat:phase(Before) =:= in_round,
            chryso_heartbeat:generation(WAfter) =/= chryso_heartbeat:generation(Before)
        ].

%% Shapes the random runs reach only sometimes.
fixed() ->
    P = #{slot => 0, round_ms => 10, deadline_ms => 5, hang_rounds => 2, grace_rounds => 0},
    Serve = fun(G) -> [{want, G}, {serve, G}, read] end,
    Round = fun(Answer) -> [{tick, 10}, read, Answer] end,
    [
        %% Torn at every read: unreadable.
        {P, Serve(1) ++ lists:append(lists:duplicate(4, [{tick, 10}, torn, {answer, ok}, torn]))},
        %% Silent: hung.
        {P,
            Serve(1) ++ [{mode, stall}] ++
                lists:append(lists:duplicate(5, Round({answer, ok}) ++ [read]))},
        %% Hung, then another incarnation in Root's row.
        {P,
            Serve(1) ++ [{mode, stall}] ++
                lists:append(lists:duplicate(5, Round({answer, ok}) ++ [read])) ++
                [{serve_other, 9}, read]},
        %% A regression.
        {P, Serve(1) ++ [read, read, regress, read]},
        %% A refusal.
        {P, Serve(1) ++ Round({answer, refused})},
        %% Busy: progress without an echo.
        {P,
            Serve(1) ++ [{mode, spin}] ++
                lists:append(lists:duplicate(3, Round({answer, ok}) ++ [read]))},
        %% A new generation while a round is open.
        {P, Serve(1) ++ Round({answer, ok}) ++ Serve(2)},
        %% Grace on a large slot.
        {
            P#{grace_rounds => 3},
            Serve(1) ++ [{mode, stall}] ++
                lists:append(lists:duplicate(3, Round({answer, ok}) ++ [read]))
        }
    ].

%% --- the simulated slot -----------------------------------------------------

case_() ->
    ?LET(P, params(), {P, actions(#{})}).

params() ->
    ?LET(
        {Slot, Period, Deadline, Hang, Grace},
        {
            integer(0, 15),
            oneof([1, 10, 100]),
            oneof([1, 5, 50]),
            oneof([2, 3, 5]),
            oneof([0, 1, 3])
        },
        #{
            slot => Slot,
            round_ms => Period,
            deadline_ms => Deadline,
            hang_rounds => Hang,
            grace_rounds => Grace
        }
    ).

%% Actions drawn with weights drawn per run, episodes that serve a
%% generation, and answers limited to `answers` when given.
actions(Opts) ->
    Answers = maps:get(answers, Opts, [ok, ok, ok, refused, lost, late, late_deadline]),
    ?LET(
        W,
        vector(8, integer(0, 4)),
        ?LET(
            N,
            integer(3, 30),
            ?LET(
                Chunks,
                vector(N, chunk(W, Answers)),
                lists:append(Chunks)
            )
        )
    ).

chunk([Wt, Wr, Wa, Wm, Wg, Wf, Ws, Wx], Answers) ->
    frequency([
        {1 + Wt, [{tick, oneof([1, 5, 10, 100])}]},
        {2 + Wr, [read]},
        {1 + Wr, [torn]},
        {2 + Wa, [{answer, oneof(Answers)}]},
        {1 + Wm, [{mode, oneof([echo, echo, spin, stall, dead])}]},
        {1 + Wg, ?LET(G, integer(1, 4), [{want, G}, {serve, G}, read])},
        %% Root runs G before the BEAM wants it: the want alone serves.
        {Wg, ?LET(G, integer(1, 4), [{serve, G}, read, {want, G}])},
        {Wf, [future]},
        {Ws, [stale]},
        {Wx, oneof([[regress], [{want, 0}], [{serve_other, 9}]])},
        {2 + Wa, rounds(Answers)}
    ]).

%% Whole rounds under one worker mode: a tick past any round period, a
%% read that lets the bump go out, its answer, then a read after it.
rounds(Answers) ->
    ?LET(
        {Mode, Picks},
        {oneof([echo, spin, stall]), ?LET(K, integer(1, 6), vector(K, oneof(Answers)))},
        [{mode, Mode}] ++ lists:append([[{tick, 100}, read, {answer, A}, read] || A <- Picks])
    ).

env0() ->
    #{
        now => 0,
        reads => 0,
        root => {stopped, 0},
        root_seq => 2,
        gen => 0,
        phase => booting,
        mode => echo,
        echo => 0,
        progress => 0,
        ticks => 0,
        seq => 0,
        round => 0,
        bumps => []
    }.

%% One action against the world, as the controller's next input. Actions
%% that only change the world come back as a tick at the same time.
resolve({tick, Dt}, _M, #{now := Now} = Env) ->
    {{tick, Now + Dt}, Env#{now := Now + Dt}};
resolve(read, _M, Env) ->
    Env1 = work(Env),
    observed(read_of(Env1, #{}), Env1);
resolve(torn, _M, Env) ->
    Env1 = work(Env),
    observed(read_of(Env1, #{worker => torn}), Env1);
resolve(future, _M, Env) ->
    Env1 = work(Env),
    Read = read_of(Env1, #{}),
    case Read of
        #{worker := #{} = W, now := Now} ->
            observed(Read#{worker := W#{heartbeat_ticks := Now + 7}}, Env1);
        _ ->
            observed(Read, Env1)
    end;
resolve(stale, _M, #{reads := R} = Env) when R > 1 ->
    Read = read_of(Env, #{}),
    {{observed, Read#{read := R - 1, seq := max(0, maps:get(seq, Read) - 1)}}, Env};
resolve(stale, M, Env) ->
    resolve(read, M, Env);
resolve({answer, How}, _M, #{bumps := [{Ref, Mark, G} | Rest], now := Now} = Env) ->
    case How of
        ok ->
            #{round := Round, ticks := T, gen := WG} = Env,
            %% The bump moves the round of the identity it was sent at.
            Round1 =
                case G of
                    WG -> Round + 1;
                    _ -> Round
                end,
            {{reply, Ref, {ok, max(1, Round1), T}, Mark}, Env#{
                bumps := Rest, round := Round1, ticks := T + 1
            }};
        refused ->
            {{reply, Ref, {refused, stale}, Mark}, Env#{bumps := Rest}};
        lost ->
            {{deadline, Ref, Mark}, Env#{bumps := Rest}};
        late ->
            {{reply, 1000000 + Ref, {ok, 1, 0}, Mark}, Env#{now := Now}};
        late_deadline ->
            {{deadline, 1000000 + Ref, Mark}, Env#{now := Now}}
    end;
resolve({answer, late_deadline}, _M, #{now := Now} = Env) ->
    {{deadline, 1000000, 0}, Env#{now := Now}};
resolve({answer, late}, _M, #{now := Now} = Env) ->
    {{reply, 1000000, {ok, 1, 0}, 0}, Env#{now := Now}};
resolve({answer, _}, _M, #{now := Now} = Env) ->
    {{tick, Now}, Env};
resolve({mode, Mode}, _M, #{now := Now} = Env) ->
    {{tick, Now}, Env#{mode := Mode}};
resolve({want, 0}, _M, #{now := Now} = Env) ->
    {{want, junk}, Env#{now := Now}};
resolve({want, G}, _M, Env) ->
    {{want, #{generation => G, identity_crc => 0}}, Env};
resolve({serve, G}, _M, #{now := Now, root_seq := S, root := {_, Current}} = Env) when
    G > Current
->
    %% Root starts G: a new identity zeroes the round, the worker boots
    %% into ready with a fresh status seq.
    {{tick, Now}, Env#{
        root := {live, G},
        root_seq := S + 1,
        gen := G,
        phase := ready,
        round := 0,
        echo := 0,
        seq := 1
    }};
resolve({serve, _G}, _M, #{now := Now} = Env) ->
    %% Root starts only a newer generation (START_SLOT), so a page's
    %% `{generation, status_seq}` names one page.
    {{tick, Now}, Env};
resolve({serve_other, G}, _M, #{now := Now, root_seq := S} = Env) ->
    {{tick, Now}, Env#{root := {live, G}, root_seq := S + 1}};
%% A silent restart at the same generation: the worker's page starts over,
%% its status seq behind the last one published.
resolve(regress, _M, #{now := Now, seq := Seq} = Env) ->
    {{tick, Now}, Env#{seq := max(0, Seq - 2), progress := 0, echo := 0}}.

observed(Read, #{reads := R} = Env) ->
    {{observed, Read#{read := R + 1}}, Env#{reads := R + 1}}.

%% The worker acts once: an echoing worker answers a new round, a spinning
%% one moves progress, a stalled or dead one does nothing. Every action of a
%% live worker publishes, moving its status seq.
work(#{mode := dead} = Env) ->
    Env#{gen := 0, phase := booting};
work(#{mode := Mode, round := Round, echo := Echo, ticks := T, progress := P, seq := Seq} = Env) ->
    Env1 =
        case Mode of
            echo when Round > Echo -> Env#{echo := Round, ticks := T + 1};
            spin -> Env#{progress := P + 1};
            _ -> Env
        end,
    Env1#{seq := Seq + 1, ticks := maps:get(ticks, Env1) + 1}.

%% A read of the world now, with `Over` replacing fields.
read_of(#{root := {State, RG}, root_seq := RS, gen := G, phase := Phase} = Env, Over) ->
    #{echo := Echo, progress := P, ticks := T, seq := Seq, reads := R} = Env,
    Worker =
        case G of
            0 ->
                dormant;
            _ ->
                #{
                    generation => G,
                    phase => Phase,
                    reason => none,
                    progress => P,
                    round_echo => Echo,
                    heartbeat_ticks => T,
                    identity_crc => 0
                }
        end,
    maps:merge(
        #{
            read => max(1, R),
            root => #{state => State, slot_generation => RG},
            root_stamp => {1, 1, RS},
            worker => Worker,
            seq => Seq,
            now => T + 1
        },
        Over
    ).

%% Bumps the controller sent, with the engine's read count at send.
remember(Effects, #{reads := R, bumps := Bumps} = Env) ->
    Env#{bumps := Bumps ++ [{Ref, R, G} || {bump, Ref, _, G} <- Effects]}.

run(P, Actions) ->
    {ok, M0} = chryso_slot_live:init(P),
    {_, _, Steps} = lists:foldl(
        fun(A, {M, Env, Acc}) ->
            {Input, Env1} = resolve(A, M, Env),
            {_Wake, E, M1} = chryso_reconciler:step(chryso_slot_live, Input, M),
            Step = #{
                input => Input,
                effects => E,
                after_model => M1,
                before_phase => chryso_slot_live:phase(M),
                before_window => chryso_slot_live:window(M),
                env => Env1
            },
            {M1, remember(E, Env1), [Step | Acc]}
        end,
        {M0, env0(), []},
        Actions
    ),
    lists:reverse(Steps).

%% --- observations -----------------------------------------------------------

cond_status(Type, M) ->
    #{conditions := Cs} = chryso_slot_live:report(M),
    [C] = maps:values(Cs),
    chryso_cond:status(Type, C).

want_gen(M) ->
    case chryso_slot_live:want(M) of
        #{generation := G} -> G;
        none -> 0
    end.

verdict(M) ->
    maps:get(verdict, chryso_heartbeat:report(chryso_slot_live:window(M))).

verdict_of(Steps) ->
    case Steps of
        [] -> none;
        _ -> verdict(maps:get(after_model, lists:last(Steps)))
    end.

bumps(Steps) ->
    length([x || #{effects := E} <- Steps, {bump, _, _, _} <- E]).

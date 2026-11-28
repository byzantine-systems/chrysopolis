-module(prop_liveness_traces).
-moduledoc """
Differential law across C and Erlang: for every run traced from one slot's
rounds in C (`tests/host/worker/suite_liveness.c --traces`, packaged as
`.#liveness-traces`), `chryso_heartbeat` judges every closed round as the C
world says it went. The world runs the real bump decision
(`runtime_pool_round_decide`) and the real worker unit
(`worker_live_on_wake`), so the window is held to what the two C halves do.
`CHRYSO_LIVENESS_TRACES` names the corpus.

At each `close` the window's report must follow C's account of the round:

- `answered`: healthy, reason answered, no misses
- `moved`: busy, reason moved, no misses
- `silent`: one more miss (capped at hang_rounds) and hung exactly when the
  misses reach hang_rounds, the verdict otherwise kept, or, during grace,
  reason grace with the misses unchanged
- `nothing`, `refused`, `lost`: unknown with the misses unchanged, for that
  reason or `unreadable`

Besides, every read's echo, stamp and progress never go back within a
generation, and at `end` the round word equals the generation's initial
round plus every bump that was applied (ok or lost).

Every outcome must occur somewhere in the corpus, so no clause passes
unexercised.

Planted defects this replay kills (the C ones are in `suite_liveness.c`):
the world reading the counter after the wake (the wrong adapter order),
`chryso_heartbeat` counting equal progress as moved, and a catch-all that
skips unknown trace words (killed with a doctored corpus). The corpus is finite, so one case replays all of it and reports
every divergence with its file and line. Trace words go through a closed
table: an unknown word is a divergence, and nothing read from a file becomes
an atom.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([prop_window_agrees_with_c/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(OUTCOMES, [answered, moved, silent, nothing, refused, lost]).

prop_window_agrees_with_c() ->
    ?FORALL(
        Dir,
        exactly(corpus_dir()),
        begin
            Files = corpus(Dir),
            Results = [{filename:basename(F), replay(F)} || F <- Files],
            Diverged = [{Name, E} || {Name, {error, E}} <- Results],
            Seen = lists:usort(lists:append([Os || {_, {ok, Os}} <- Results])),
            Missing = ?OUTCOMES -- Seen,
            ?WHENFAIL(
                ?LOG_ERROR("~b of ~b traces diverged:~n~p~noutcomes never seen: ~p", [
                    length(Diverged), length(Files), Diverged, Missing
                ]),
                Files =/= [] andalso Diverged =:= [] andalso Missing =:= []
            )
        end
    ).

corpus_dir() ->
    case os:getenv("CHRYSO_LIVENESS_TRACES") of
        false -> error(chryso_liveness_traces_unset);
        Dir -> Dir
    end.

%% The traces the manifest promises, all of them, or an error.
corpus(Dir) ->
    {ok, Manifest} = file:read_file(filename:join(Dir, "manifest.txt")),
    [<<"liveness-traces 1">>, <<"count ", N/binary>> | _] =
        binary:split(Manifest, <<"\n">>, [global]),
    Files = lists:sort(filelib:wildcard(filename:join(Dir, "trace_*.txt"))),
    Count = binary_to_integer(N),
    Count = length(Files),
    Files.

%% Replays one trace: the outcomes it closed, or the first line where the
%% window and C part.
replay(File) ->
    {ok, Text} = file:read_file(File),
    Lines = [L || L <- binary:split(Text, <<"\n">>, [global]), L =/= <<>>],
    step(lists:enumerate(1, Lines), #{window => none, outcomes => []}).

step([], #{outcomes := Os}) ->
    {ok, Os};
step([{N, Line} | Rest], S) ->
    case apply_line(binary:split(Line, <<" ">>, [global]), S) of
        {ok, S1} -> step(Rest, S1);
        {diverged, Why} -> {error, {line, N, Why}}
    end.

%% One trace line: the next state, or why the window and C differ.
apply_line([<<"config">>, K, G], S) ->
    Config = #{hang_rounds => int(K), grace_rounds => int(G)},
    case chryso_heartbeat:new(Config) of
        {ok, W} -> {ok, S#{window := W, k => int(K)}};
        {error, Why} -> {diverged, {config, Why}}
    end;
apply_line([<<"start">>, G, R0], S) ->
    {ok, (feed({start, int(G)}, S))#{
        initial => int(R0), applied => 0, facts => none, refusal => none
    }};
apply_line([<<"bump">>, <<"ok">>, R, T], #{applied := A} = S) ->
    {ok, (feed({issued, int(R), int(T)}, S))#{applied := A + 1}};
apply_line([<<"bump">>, <<"lost">>], #{applied := A} = S) ->
    {ok, (feed(issue_lost, S))#{applied := A + 1}};
apply_line([<<"bump">>, <<"refused">>, Word], S) ->
    case refusal(Word) of
        {ok, Reason} -> {ok, (feed({issue_refused, Reason}, S))#{refusal := Reason}};
        error -> {diverged, {unknown_refusal, Word}}
    end;
apply_line([<<"wake">>, Word], S) ->
    case lists:member(Word, [<<"answer">>, <<"quiet">>, <<"dropped">>]) of
        true -> {ok, S};
        false -> {diverged, {unknown_wake, Word}}
    end;
apply_line([<<"work">>], S) ->
    {ok, S};
apply_line([<<"read">>, <<"torn">>], S) ->
    {ok, feed({answer, unknown}, S)};
apply_line([<<"read">>, G, E, P, T], #{facts := Before} = S) ->
    Facts = #{
        generation => int(G), round_echo => int(E), progress => int(P), heartbeat_ticks => int(T)
    },
    case monotone(Before, Facts) of
        true -> {ok, (feed({answer, Facts}, S))#{facts := Facts}};
        false -> {diverged, {went_back, Before, Facts}}
    end;
apply_line([<<"close">>, Word], #{window := W, k := K, outcomes := Os} = S) ->
    case outcome(Word) of
        {ok, O} ->
            Before = chryso_heartbeat:report(W),
            W1 = chryso_heartbeat:step(close, W),
            After = chryso_heartbeat:report(W1),
            case judged(O, Before, After, K, maps:get(refusal, S)) of
                true -> {ok, S#{window := W1, outcomes := [O | Os]}};
                false -> {diverged, {close, O, before, Before, 'after', After}}
            end;
        error ->
            {diverged, {unknown_outcome, Word}}
    end;
apply_line([<<"end">>, R], #{initial := R0, applied := A} = S) ->
    case int(R) =:= R0 + A of
        true -> {ok, S};
        false -> {diverged, {round, int(R), initial, R0, applied, A}}
    end;
apply_line(Words, _S) ->
    {diverged, {unknown_line, Words}}.

feed(Input, #{window := W} = S) ->
    S#{window := chryso_heartbeat:step(Input, W)}.

%% Echo, stamp and progress never go back within a generation.
monotone(none, _Facts) ->
    true;
monotone(#{generation := G} = A, #{generation := G} = B) ->
    lists:all(
        fun(Key) -> maps:get(Key, B) >= maps:get(Key, A) end,
        [round_echo, heartbeat_ticks, progress]
    );
monotone(_A, _B) ->
    false.

%% The window's report around one close, against C's account of the round.
judged(answered, _B, #{verdict := healthy, reason := answered, missed := 0}, _K, _R) ->
    true;
judged(moved, _B, #{verdict := busy, reason := moved, missed := 0}, _K, _R) ->
    true;
judged(silent, #{missed := M}, #{reason := grace, missed := M, verdict := unknown}, _K, _R) ->
    true;
judged(silent, #{missed := M, verdict := V0}, #{missed := M1, verdict := V}, K, _R) ->
    M1 =:= min(M + 1, K) andalso
        case M + 1 >= K of
            true -> V =:= hung;
            false -> V =:= V0
        end;
judged(nothing, B, A, _K, _R) ->
    unknown_kept(B, A, no_answer);
judged(refused, B, A, _K, Reason) ->
    unknown_kept(B, A, Reason);
judged(lost, B, A, _K, _R) ->
    unknown_kept(B, A, lost);
judged(_O, _B, _A, _K, _R) ->
    false.

unknown_kept(#{missed := M}, #{verdict := unknown, missed := M, reason := Why}, Reason) ->
    Why =:= Reason orelse Why =:= unreadable;
unknown_kept(_B, _A, _Reason) ->
    false.

int(Word) -> binary_to_integer(Word).

%% The closed vocabularies the C side prints.
outcome(<<"answered">>) -> {ok, answered};
outcome(<<"moved">>) -> {ok, moved};
outcome(<<"silent">>) -> {ok, silent};
outcome(<<"nothing">>) -> {ok, nothing};
outcome(<<"refused">>) -> {ok, refused};
outcome(<<"lost">>) -> {ok, lost};
outcome(_) -> error.

refusal(<<"bad_slot">>) -> {ok, bad_slot};
refusal(<<"dormant">>) -> {ok, dormant};
refusal(<<"invalid_identity">>) -> {ok, invalid_identity};
refusal(<<"stale">>) -> {ok, stale};
refusal(<<"exhausted">>) -> {ok, exhausted};
refusal(_) -> error.

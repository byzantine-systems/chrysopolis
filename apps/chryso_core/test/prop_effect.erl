-module(prop_effect).
-moduledoc """
Laws of `chryso_effect`, over histories run against a small world: a port
that serves requests in order, a page whose stamp moves when a command
truly acts or when something unrelated is published, and reads that are
snapshotted when requested and delivered later, in any order, so a read
requested before a command can arrive after its deadline. Each command's
fate (done or not) is drawn when it is sent. Each history draws its own
action weights, so the policy varies per run, over three keys, so keys
interfere.

Lost commands are judged against a relation, not a function: the pairs
`{Truly, Reported}` the module may produce are `{done, either}`,
`{not_done, not_done}` and `{not_done, either}`, and the pairs a history
produced must be a subset, checked with stdlib `sofs`: refinement is
inclusion.

| Planted defect | Caught by |
|---|---|
| a second send accepted while one is in flight | prop_one_command_per_key |
| a reply matched by key, not by reference | prop_late_answers_change_nothing |
| `acted` released by an equal stamp | prop_settles_exactly_when_allowed |
| a read requested before the command settling it | prop_lost_reports_are_sound |
| a newer stamp reported `not_done` | prop_lost_reports_are_sound |
| a send after a refusal accepted | prop_failure_absorbs |
| a pair with two next phases | prop_the_table_is_deterministic |

`prop_an_early_read_settles_nothing` pins the case that shaped the read
marks, and `prop_every_transition_is_reached` and
`prop_every_settlement_is_reached` are the reach claims.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    prop_one_command_per_key/0,
    prop_late_answers_change_nothing/0,
    prop_settles_exactly_when_allowed/0,
    prop_lost_reports_are_sound/0,
    prop_failure_absorbs/0,
    prop_every_step_follows_the_table/0,
    prop_the_table_is_deterministic/0,
    prop_every_transition_is_reached/0,
    prop_every_settlement_is_reached/0,
    prop_an_early_read_settles_nothing/0,
    prop_a_stale_snapshot_breaks_soundness/0,
    prop_a_mark_learnt_late_equals_one_sent/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(KEYS, [a, b, c]).
-define(REASONS, [refused, bad_arg, gone]).

%% --- laws -----------------------------------------------------------------

%% A send is accepted exactly when its key is idle and its reference
%% unused, and a refused send changes nothing.
prop_one_command_per_key() ->
    ?FORALL(
        Plan,
        history(),
        begin
            Trace = run(Plan),
            Wrong = [
                {N, Input, Result}
             || {N, #{
                    input := {send, K, Ref, _, _} = Input,
                    before := B,
                    'after' := A,
                    result := Result
                }} <-
                    number(Trace),
                %% A generator, not `Accept = ...`: a match used as a
                %% comprehension filter drops every case where it is false.
                Accept <- [chryso_effect:phase(K, B) =:= idle andalso not ref_used(Ref, Trace, N)],
                case Result of
                    ok -> not Accept;
                    {error, _} -> Accept orelse A =/= B
                end
            ],
            verdict(Wrong, Trace)
        end
    ).

%% A reply or deadline under a reference with no command in flight is late
%% and changes nothing.
prop_late_answers_change_nothing() ->
    ?FORALL(
        Plan,
        history(),
        begin
            Trace = run(Plan),
            Wrong = [
                {N, Input}
             || {N, #{input := Input, before := B, 'after' := A, result := Result}} <- number(
                    Trace
                ),
                answer(Input),
                Ref <- [element(2, Input)],
                not lists:keymember(Ref, 2, chryso_effect:in_flight(B)),
                Result =/= late orelse A =/= B
            ],
            aggregate([late || #{result := late} <- Trace], verdict(Wrong, Trace))
        end
    ).

%% An observation releases an awaiting key exactly when its read was
%% requested after the command was sent and its stamp allows: newer after
%% an acted reply, equal or newer after a deadline. Checked against the
%% stamps and marks the test recorded at each send.
prop_settles_exactly_when_allowed() ->
    ?FORALL(
        Plan,
        history(),
        begin
            Trace = run(Plan),
            Wrong = [
                {N, Input, Want, Got}
             || {N, #{
                    input := {observe, Seen, Read} = Input,
                    before := B,
                    released := Got,
                    sent := Sent
                }} <-
                    number(Trace),
                Want <- [expected(B, Sent, Seen, Read)],
                Want =/= Got
            ],
            aggregate(
                [S || #{released := Rs} <- Trace, {_, S} <- Rs],
                verdict(Wrong, Trace)
            )
        end
    ).

%% What a lost command is reported as is allowed by what truly happened,
%% given a port that answers every read requested after a command from a
%% snapshot taken after it (no stale snapshots: see the law after this one).
prop_lost_reports_are_sound() ->
    ?FORALL(
        Plan,
        honest_history(),
        begin
            Trace = run(Plan),
            Pairs = [P || #{lost_pairs := Ps} <- Trace, P <- Ps],
            Type = [{truly, reported}],
            Allowed = sofs:relation(
                [{done, either}, {not_done, not_done}, {not_done, either}], Type
            ),
            Got = sofs:relation(Pairs, Type),
            Bad = sofs:to_external(sofs:difference(Got, Allowed)),
            aggregate(Pairs, ?WHENFAIL(?LOG_ERROR("unsound: ~p", [Bad]), Bad =:= []))
        end
    ).

%% A refused key stays failed through everything but a reset.
prop_failure_absorbs() ->
    ?FORALL(
        Plan,
        history(),
        begin
            Trace = run(Plan),
            Wrong = [
                {N, K, Input}
             || {N, #{input := Input, before := B, 'after' := A}} <- number(Trace),
                K <- ?KEYS,
                chryso_effect:phase(K, B) =:= failed,
                not (Input =:= {reset, K}),
                chryso_effect:phase(K, A) =/= failed
            ],
            verdict(Wrong, Trace)
        end
    ).

%% Every step moves every key it addresses along a row of the table.
prop_every_step_follows_the_table() ->
    ?FORALL(
        Plan,
        history(),
        begin
            Trace = run(Plan),
            Table = chryso_effect:transitions(),
            Wrong = [Row || #{rows := Rows} <- Trace, Row <- Rows, not lists:member(Row, Table)],
            verdict(Wrong, Trace)
        end
    ).

prop_the_table_is_deterministic() ->
    ?FORALL(
        Table,
        exactly(chryso_effect:transitions()),
        begin
            Keys = [{P, E} || {P, E, _} <- Table],
            equal(lists:usort(Keys), lists:sort(Keys))
        end
    ).

prop_every_transition_is_reached() ->
    ?FORALL(
        Plans,
        resize(30, vector(60, history())),
        begin
            Seen = lists:usort([Row || P <- Plans, #{rows := Rows} <- run(P), Row <- Rows]),
            Missing = chryso_effect:transitions() -- Seen,
            ?WHENFAIL(?LOG_ERROR("never taken: ~p", [Missing]), Missing =:= [])
        end
    ).

prop_every_settlement_is_reached() ->
    ?FORALL(
        Plans,
        resize(30, vector(60, history())),
        begin
            Seen = lists:usort(
                [S || P <- Plans, #{released := Rs} <- run(P), {_, S} <- Rs] ++
                    [P2 || P <- Plans, #{lost_pairs := Ps} <- run(P), P2 <- Ps]
            ),
            Want = [
                caught_up,
                either,
                not_done,
                {done, either},
                {not_done, not_done},
                {not_done, either}
            ],
            Missing = Want -- Seen,
            ?WHENFAIL(?LOG_ERROR("never reached: ~p", [Missing]), Missing =:= [])
        end
    ).

%% Why the port must never serve a read from a snapshot older than the
%% request: a stale snapshot that happens to equal the planning stamp makes
%% a command that was done read `not_done`. Pinned, so the pool port's
%% snapshot epochs keep a stated reason.
prop_a_stale_snapshot_breaks_soundness() ->
    ?FORALL(
        Plan,
        exactly([{send, 0, done}, {deadline, 1}, stale_read, {deliver, last}]),
        equal([{done, not_done}], [P || #{lost_pairs := Ps} <- run(Plan), P <- Ps])
    ).

%% The case behind the read marks: a read requested before a command that
%% acts, delivered after the command's deadline, carries the planning stamp
%% and must settle nothing. A read requested later reports `either`.
prop_an_early_read_settles_nothing() ->
    ?FORALL(
        Plan,
        exactly([
            request_read,
            {send, 0, done},
            {deadline, 1},
            {deliver, 0},
            request_read,
            {deliver, 0}
        ]),
        begin
            Trace = run(Plan),
            equal(
                [[], [{a, either}]],
                [Rs || #{input := {observe, _, _}, released := Rs} <- Trace]
            )
        end
    ).

%% A controller that learns a command's mark only with its outcome (the
%% engine numbers reads, the model plans before it sends): reply/4 and
%% deadline/3 at mark M leave exactly the effects of a send at M followed by
%% reply/3 or deadline/2, whatever provisional mark the send carried, and
%% the reads that follow release the same keys.
prop_a_mark_learnt_late_equals_one_sent() ->
    ?FORALL(
        {Provisional, Mark, Outcome, Seen, Reads},
        {
            mark(),
            mark(),
            oneof([acted, retry, {refused, gone}, deadline]),
            oneof([{1, 1}, {1, 2}, {2, 1}]),
            list(mark())
        },
        begin
            {ok, Early} = chryso_effect:send(a, 7, {1, 1}, Provisional, chryso_effect:new()),
            {ok, Exact} = chryso_effect:send(a, 7, {1, 1}, Mark, chryso_effect:new()),
            {Late, Sent} =
                case Outcome of
                    deadline ->
                        {chryso_effect:deadline(7, Mark, Early), chryso_effect:deadline(7, Exact)};
                    Class ->
                        {
                            chryso_effect:reply(7, Class, Mark, Early),
                            chryso_effect:reply(7, Class, Exact)
                        }
                end,
            {ok, a, L} = Late,
            {ok, a, S} = Sent,
            Released = fun(E) -> [element(1, chryso_effect:observe(Seen, R, E)) || R <- Reads] end,
            ?WHENFAIL(
                ?LOG_ERROR("provisional ~p mark ~p ~p: ~p vs ~p", [Provisional, Mark, Outcome, L, S]),
                L =:= S andalso Released(L) =:= Released(S)
            )
        end
    ).

mark() ->
    oneof([0, 1, 2, 3, non_neg_integer()]).

%% --- the world ------------------------------------------------------------

%% Run planned actions against the module and the world. Each step keeps
%% the input, the effects before and after, what the call returned, the
%% rows of the table it took for each key it addressed, what an observation
%% released, and the {Truly, Reported} pairs of lost commands it settled.
run(Plan) ->
    World0 = #{
        seq => 0,
        reads => 0,
        next_ref => 1,
        pending => [],
        fates => #{},
        lost => #{},
        sent => #{},
        key_refs => #{}
    },
    {_, _, Steps} = lists:foldl(
        fun(Action, {E, World, Acc}) ->
            case resolve(Action, E, World) of
                skip ->
                    {E, World, Acc};
                {world, World1} ->
                    {E, World1, Acc};
                {Input, World1} ->
                    {Result, E1, Released} = apply_input(Input, E),
                    Step = #{
                        input => Input,
                        before => E,
                        'after' => E1,
                        result => Result,
                        released => Released,
                        sent => maps:get(sent, World1),
                        rows => rows(Input, E, E1),
                        lost_pairs => lost_pairs(Released, World1)
                    },
                    {E1, after_step(Input, Result, World1), [Step | Acc]}
            end
        end,
        {chryso_effect:new(), World0, []},
        Plan
    ),
    lists:reverse(Steps).

resolve({send, K, Fate}, _E, #{seq := Seq, reads := Reads, next_ref := Ref} = W) ->
    Key = key(K),
    {{send, Key, Ref, {1, Seq}, Reads}, W#{next_ref := Ref + 1, pending_fate => {Ref, Key, Fate}}};
resolve({reply, Pick, Class}, E, W) ->
    {{reply, pick_ref(Pick, E, W), Class}, W};
resolve({deadline, Pick}, E, W) ->
    {{deadline, pick_ref(Pick, E, W)}, W};
resolve({reset, K}, _E, W) ->
    {{reset, key(K)}, W};
resolve(request_read, _E, #{reads := Reads, seq := Seq, pending := P} = W) ->
    {world, W#{reads := Reads + 1, pending := P ++ [{Reads + 1, {1, Seq}}]}};
resolve({deliver, _Pick}, _E, #{pending := []}) ->
    skip;
resolve({deliver, Pick}, _E, #{pending := P} = W) ->
    {Read, Stamp} =
        case Pick of
            last -> lists:last(P);
            first -> hd(P);
            _ -> lists:nth(1 + Pick rem length(P), P)
        end,
    {{observe, Stamp, Read}, W#{pending := lists:keydelete(Read, 1, P)}};
%% A fault: the port answers this read from an old snapshot, as a cached
%% coalesced read would.
resolve(stale_read, _E, #{reads := Reads, seq := Seq, pending := P} = W) ->
    {world, W#{reads := Reads + 1, pending := P ++ [{Reads + 1, {1, max(0, Seq - 2)}}]}};
resolve(publish, _E, #{seq := Seq} = W) ->
    {world, W#{seq := Seq + 1}}.

apply_input({send, Key, Ref, Stamp, Mark}, E) ->
    case chryso_effect:send(Key, Ref, Stamp, Mark, E) of
        {ok, E1} -> {ok, E1, []};
        {error, _} = Error -> {Error, E, []}
    end;
apply_input({reply, Ref, Class}, E) ->
    case chryso_effect:reply(Ref, Class, E) of
        {ok, _Key, E1} -> {ok, E1, []};
        {late, E1} -> {late, E1, []}
    end;
apply_input({deadline, Ref}, E) ->
    case chryso_effect:deadline(Ref, E) of
        {ok, _Key, E1} -> {ok, E1, []};
        {late, E1} -> {late, E1, []}
    end;
apply_input({observe, Stamp, Read}, E) ->
    {Released, E1} = chryso_effect:observe(Stamp, Read, E),
    {ok, E1, Released};
apply_input({reset, Key}, E) ->
    {ok, chryso_effect:reset(Key, E), []}.

%% The world after a step: an accepted send that truly acts moves the page
%% (the port serves it now, before any read requested later), and a
%% deadline remembers the lost command's fate for the soundness law.
after_step({send, Key, Ref, Stamp, Mark}, ok, #{pending_fate := {Ref, Key, Fate}} = W) ->
    #{seq := Seq, fates := Fates, sent := Sent} = W,
    W1 = maps:remove(pending_fate, W),
    Seq1 =
        case Fate of
            done -> Seq + 1;
            not_done -> Seq
        end,
    #{key_refs := KeyRefs} = W1,
    W1#{
        seq := Seq1,
        fates := Fates#{Ref => {Key, Fate}},
        sent := Sent#{Key => {Stamp, Mark}},
        key_refs := KeyRefs#{Key => [Ref | maps:get(Key, KeyRefs, [])]}
    };
after_step({send, _, _, _, _}, _Refused, W) ->
    maps:remove(pending_fate, W);
after_step({deadline, Ref}, ok, #{fates := Fates, lost := Lost} = W) ->
    {Key, Fate} = maps:get(Ref, Fates),
    W#{lost := Lost#{Key => Fate}};
after_step(_Input, _Result, W) ->
    W.

%% A key released as `not_done` or `either` was awaiting after a deadline:
%% pair what truly happened to its command with what was reported.
lost_pairs(Released, #{lost := Lost}) ->
    [{maps:get(Key, Lost), S} || {Key, S} <- Released, S =/= caught_up].

%% The newest earlier reference of key K that is not in flight now: a late
%% answer aimed where a defect matching by key would take it.
pick_ref({old, K}, E, #{key_refs := KeyRefs} = W) ->
    Flying = [R || {_, R} <- chryso_effect:in_flight(E)],
    case [R || R <- maps:get(key(K), KeyRefs, []), not lists:member(R, Flying)] of
        [Old | _] -> Old;
        [] -> pick_ref(0, E, W)
    end;
pick_ref({key, K}, E, W) ->
    case lists:keyfind(key(K), 1, chryso_effect:in_flight(E)) of
        {_, Ref} -> Ref;
        false -> pick_ref(0, E, W)
    end;
pick_ref(Pick, E, #{next_ref := Next}) ->
    case {Pick rem 4, chryso_effect:in_flight(E)} of
        {0, _} -> Next + 100;
        {_, []} -> max(1, Next - 1 - Pick rem 3);
        {_, Flying} -> element(2, lists:nth(1 + Pick rem length(Flying), Flying))
    end.

key(K) -> lists:nth(1 + K rem length(?KEYS), ?KEYS).

%% The rows a step takes, for each key it addresses.
rows(Input, B, A) ->
    [
        {chryso_effect:phase(K, B), Ev, chryso_effect:phase(K, A)}
     || K <- ?KEYS,
        Ev <- [chryso_effect:event(K, event_input(Input, K), B)],
        Ev =/= none
    ].

event_input({reset, K}, K) -> reset;
event_input({reset, _}, _) -> none;
event_input(Input, _K) -> Input.

%% The test's own statement of what an observation releases.
expected(B, Sent, Seen, Read) ->
    lists:sort([
        {K, S}
     || K <- ?KEYS,
        Phase <- [chryso_effect:phase(K, B)],
        Phase =:= awaiting_newer orelse Phase =:= awaiting_any,
        {St, Mark} <- [maps:get(K, Sent)],
        Read > Mark,
        S <- release(Phase, Seen, St)
    ]).

release(awaiting_newer, Seen, St) when Seen > St -> [caught_up];
release(awaiting_any, Seen, St) when Seen > St -> [either];
release(awaiting_any, St, St) -> [not_done];
release(_, _, _) -> [].

answer({reply, _, _}) -> true;
answer({deadline, _}) -> true;
answer(_) -> false.

%% Whether a reference was used by an earlier accepted send.
ref_used(Ref, Trace, N) ->
    lists:any(
        fun(#{input := I, result := R}) ->
            R =:= ok andalso element(1, I) =:= send andalso element(3, I) =:= Ref
        end,
        lists:sublist(Trace, N - 1)
    ).

%% --- generators -----------------------------------------------------------

%% The same histories with the stale-snapshot fault left out.
honest_history() ->
    ?LET(Plan, history(), honest(Plan)).

%% Drop each stale read with the delivery that follows it, so the fault's
%% read never exists and no other read changes.
honest([stale_read, {deliver, last} | Rest]) -> honest(Rest);
honest([stale_read | Rest]) -> honest(Rest);
honest([A | Rest]) -> [A | honest(Rest)];
honest([]) -> [].

%% A history with its weights drawn per run: whole episodes for one key
%% (a send, maybe a read requested first, the command's reply or deadline,
%% a reset, a second send, a publication, a stale snapshot or a late answer
%% to the key's previous command while it is out, and a reset, a
%% second send, an early read, a stale snapshot or a publication before the
%% settling read, then reads delivered newest or oldest first) and loose actions between,
%% 10 to 40 chunks, so the orders that matter are built, not hoped for.
history() ->
    ?LET(
        {Weights, Lean},
        {vector(9, integer(0, 5)), integer(0, 5)},
        ?LET(
            N,
            integer(10, 40),
            ?LET(
                Chunks,
                vector(N, frequency([{1 + Lean, episode()}, {2, ?LET(A, action(Weights), [A])}])),
                lists:append(Chunks)
            )
        )
    ).

episode() ->
    ?LET(
        {K, Fate, Early, During, Answer, Between, Reads},
        {
            integer(0, 2),
            oneof([done, not_done]),
            oneof([[], [request_read]]),
            oneof([none, reset, resend, publish, stale, late]),
            oneof([reply, deadline]),
            oneof([none, reset, resend, early, stale, publish]),
            list(oneof([request_read, {deliver, last}, {deliver, first}]))
        },
        Early ++
            [{send, K, Fate} | between(During, K)] ++
            case Answer of
                reply -> [?LET(C, class(), {reply, {key, K}, C})];
                deadline -> [{deadline, {key, K}}]
            end ++ between(Between, K) ++ [request_read, {deliver, last} | Reads]
    ).

action([Ws, Wr, Wd, Wq, Wv, Wp, Wx, Wl, Wo]) ->
    frequency([
        {Wo, stale_read},
        {1 + Ws, {send, integer(0, 2), oneof([done, not_done])}},
        {1 + Wr, {reply, non_neg_integer(), class()}},
        {1 + Wd, {deadline, non_neg_integer()}},
        {1 + Wq, request_read},
        {1 + Wv, {deliver, non_neg_integer()}},
        {Wp, publish},
        {Wx, {reset, integer(0, 2)}},
        {Wl, {reply, exactly(0), class()}}
    ]).

between(none, _K) -> [];
between(reset, K) -> [{reset, K}];
between(resend, K) -> [{send, K, not_done}];
between(early, _K) -> [{deliver, first}];
between(stale, _K) -> [stale_read, {deliver, last}];
between(publish, _K) -> [publish];
between(late, K) -> [{reply, {old, K}, acted}, {deadline, {old, K}}].

class() ->
    frequency([{3, acted}, {2, retry}, {1, {refused, oneof(?REASONS)}}]).

%% --- helpers --------------------------------------------------------------

number(List) ->
    lists:zip(lists:seq(1, length(List)), List).

equal(Want, Got) ->
    ?WHENFAIL(?LOG_ERROR("want ~p~ngot  ~p", [Want, Got]), Want =:= Got).

verdict(Wrong, Trace) ->
    ?WHENFAIL(
        ?LOG_ERROR("violations: ~p~ninputs: ~p", [Wrong, [maps:get(input, S) || S <- Trace]]),
        Wrong =:= []
    ).

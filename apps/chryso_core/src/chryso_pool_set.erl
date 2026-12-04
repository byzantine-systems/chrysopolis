-module(chryso_pool_set).
-moduledoc """
The pool operator's model, a `chryso_reconciler` callback module: keep one
slot controller running for each slot of the layout, restart a crashed one
after a per-slot exponential backoff (`chryso_backoff`), and quarantine a
slot that crashes past its budget until someone revives it. It only ever
starts controllers; stopping belongs to Root and the supervisor. A worker that
hangs is reported to the slot lifecycle, which stops it.

| Input | Meaning |
|---|---|
| `{observed, #{read, children := Children \| unreadable, live := Verdicts}}` | a reading numbered by the engine: the slot supervisor's children as `[{Slot, Incarnation}]`, each slot's liveness verdict, and the generation each hung slot runs |
| `{started, Slot, Ref, Incarnation}` | a start this model asked for came up |
| `{start_failed, Slot, Ref, Why}` | it was refused: one failure for the slot's backoff |
| `{deadline, Slot, Ref}` | no answer in time: the outcome is unknown until the next readable observation |
| `{crashed, Slot, Incarnation, Now}` | a controller died: one failure, if it is the slot's newest incarnation and not counted yet |
| `{tick, Now}` | the model's milliseconds |
| `{revive, Slot}` | lift the slot's quarantine and backoff |
| `{recovered, Windows \| unreadable}` | the crash times a restarted operator reads back, per slot |

Each slot is `absent`, `{starting, Ref}`, `{unsure, Ref}` or
`{running, Incarnation}`, and a start stays out until it is answered or
times out, even when a reading finds the slot's controller first: a slot
never has two starts out. A start is planned only for an absent slot that
is neither held by its backoff nor quarantined, and only while the children
are readable: nothing is started blind, and a start whose outcome is
unknown is never repeated before the children were read again. A crash of
an older incarnation, or one already counted, changes nothing. Crash times
that cannot be read back count as every slot's budget spent.

Conditions: per slot, `controller` (true while running, unknown while a
start is out or the children are unreadable, false with reason `absent`,
`backing_off`, `quarantined`); for the pool, `degraded`, true when more
than `degraded_percent` of the slots read hung. `repair_allowed/1` is its
negation: when many slots hang at once the cause is likely shared, and
restarting them would not help, so a hung slot is reported only while it holds.
Each readable reading reports each hung slot it shows once, so a lost report is
made again from the next.
`ready/1` holds when every slot runs.

| Phase | observed, tick, crashed, revive, recovered | started, start_failed, deadline |
|---|---|---|
| idle | idle or in_flight (a start goes out), recovered only idle | idle (a late answer) |
| in_flight | in_flight, or idle once an observation settles the last unsure start | idle or in_flight |
""".
-behaviour(chryso_reconciler).

-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).
-export([ready/1, repair_allowed/1, slot/2, backoff/1]).
-export_type([model/0, slot_state/0, input/0, effect/0]).

-doc "Where one slot's controller stands.".
-type slot_state() ::
    absent | {starting, pos_integer()} | {unsure, pos_integer()} | {running, non_neg_integer()}.

-doc "Everything the operator absorbs.".
-type input() ::
    {observed, #{
        read := pos_integer(),
        children := [{non_neg_integer(), non_neg_integer()}] | unreadable,
        live := #{non_neg_integer() => atom()},
        hung => #{non_neg_integer() => pos_integer()}
    }}
    | {started, non_neg_integer(), pos_integer(), non_neg_integer()}
    | {start_failed, non_neg_integer(), pos_integer(), atom()}
    | {deadline, non_neg_integer(), pos_integer()}
    | {crashed, non_neg_integer(), non_neg_integer(), non_neg_integer()}
    | {tick, non_neg_integer()}
    | {revive, non_neg_integer()}
    | {recovered, #{non_neg_integer() => [non_neg_integer()]} | unreadable}.

-doc """
A start or a hang report (slot, reference, generation) for the engine to
perform, and its deadline.
""".
-type effect() ::
    {start_child, non_neg_integer(), pos_integer()}
    | {report_hung, non_neg_integer(), term(), pos_integer()}
    | {arm, term(), non_neg_integer()}.

-doc "The operator's state.".
-opaque model() :: #{
    params := #{
        slots := [non_neg_integer()],
        start_deadline_ms := pos_integer(),
        degraded_percent := 0..100
    },
    now := non_neg_integer(),
    slots := #{non_neg_integer() => slot_state()},
    %% The newest incarnation seen per slot, and whether its crash counted.
    incarnations := #{non_neg_integer() => {non_neg_integer(), boolean()}},
    backoff := chryso_backoff:backoff(),
    %% Starts out, per slot, until answered or timed out, whatever a reading
    %% shows meanwhile: a slot never has two.
    out := #{non_neg_integer() => pos_integer()},
    readable := boolean(),
    %% The newest reading's number: an older reading moves no slot.
    last_read := non_neg_integer(),
    live := #{non_neg_integer() => atom()},
    %% The hung slots of the last readable reading, until they are reported.
    hung := #{non_neg_integer() => pos_integer()},
    next_ref := pos_integer(),
    conds := #{non_neg_integer() | pool => chryso_cond:conds()}
}.

-doc "An operator for a validated layout and policy, or the first key refused.".
-spec init(Params :: term()) -> {ok, model()} | {error, {bad_config, atom()}}.
init(#{slots := Slots, backoff := Policy, start_deadline_ms := D, degraded_percent := Pct}) ->
    Unique =
        is_list(Slots) andalso Slots =/= [] andalso length(Slots) =:= length(lists:usort(Slots)),
    maybe
        true ?= Unique andalso lists:all(fun(K) -> is_integer(K) andalso K >= 0 end, Slots),
        true ?= is_integer(D) andalso D > 0,
        true ?= is_integer(Pct) andalso Pct >= 0 andalso Pct =< 100,
        {ok, Backoff} ?= chryso_backoff:new(Policy),
        {ok, #{
            params => #{
                slots => lists:sort(Slots), start_deadline_ms => D, degraded_percent => Pct
            },
            now => 0,
            slots => maps:from_keys(Slots, absent),
            incarnations => #{},
            backoff => Backoff,
            out => #{},
            readable => false,
            last_read => 0,
            live => #{},
            hung => #{},
            next_ref => 1,
            conds => #{}
        }}
    else
        false -> {error, {bad_config, first_bad(Slots, D, Pct)}};
        {error, {bad_config, _}} -> {error, {bad_config, backoff}}
    end;
init(_) ->
    {error, {bad_config, slots}}.

-spec first_bad(term(), term(), term()) -> atom().
first_bad(Slots, D, _Pct) ->
    SlotsOk =
        is_list(Slots) andalso Slots =/= [] andalso length(Slots) =:= length(lists:usort(Slots)) andalso
            lists:all(fun(K) -> is_integer(K) andalso K >= 0 end, Slots),
    case {SlotsOk, is_integer(D) andalso D > 0} of
        {false, _} -> slots;
        {true, false} -> start_deadline_ms;
        {true, true} -> degraded_percent
    end.

-doc """
Absorb a reading of the children and the verdicts, numbered by the engine.
The newest reading decides: a readable one moves every slot to what it
shows (running at the incarnation found, or absent), an unreadable one
changes no slot, and an older one changes no slot either. Every readable
reading still teaches the incarnations it saw, which only grow, so any order
of a set of readings gives one model.
""".
-spec observe(Observation :: map(), Model :: model()) -> model().
observe(#{read := N, children := Children}, #{last_read := Last} = M) when N < Last ->
    learn(Children, M);
observe(#{read := N, children := unreadable, live := Live}, M) ->
    M#{readable := false, live := Live, hung := #{}, last_read := N};
observe(#{read := N, children := Children, live := Live} = Reading, M) ->
    #{slots := Slots, out := Out} = M,
    Hung = maps:with(maps:keys(Slots), maps:get(hung, Reading, #{})),
    Found = maps:from_list(Children),
    Slots1 = maps:map(
        fun(K, _State) ->
            case {Found, Out} of
                {#{K := Inc}, _} -> {running, Inc};
                {_, #{K := Ref}} -> {starting, Ref};
                _ -> absent
            end
        end,
        Slots
    ),
    (learn(Children, M))#{
        slots := Slots1, readable := true, live := Live, hung := Hung, last_read := N
    }.

%% The incarnations a readable reading saw.
-spec learn([{non_neg_integer(), non_neg_integer()}] | unreadable, model()) -> model().
learn(unreadable, M) ->
    M;
learn(Children, #{slots := Slots, incarnations := Incs} = M) ->
    Found = maps:with(maps:keys(Slots), maps:from_list(Children)),
    M#{incarnations := maps:fold(fun(K, Inc, Acc) -> seen(K, Inc, Acc) end, Incs, Found)}.

%% The newest incarnation seen for a slot; a newer one starts uncounted.
-spec seen(non_neg_integer(), non_neg_integer(), map()) -> map().
seen(K, Inc, Incs) ->
    case Incs of
        #{K := {Old, _}} when Old >= Inc -> Incs;
        #{} -> Incs#{K => {Inc, false}}
    end.

-doc "Absorb an answer, a crash, a tick, a revival or recovered crash times.".
-spec event(Event :: input(), Model :: model()) -> model().
event({started, K, Ref, Inc}, #{slots := Slots, incarnations := Incs, out := Out} = M) ->
    case Out of
        #{K := Ref} ->
            Slots1 =
                case Slots of
                    #{K := {starting, Ref}} -> Slots#{K := {running, Inc}};
                    #{} -> Slots
                end,
            M#{slots := Slots1, incarnations := seen(K, Inc, Incs), out := maps:remove(K, Out)};
        #{} ->
            M
    end;
event({start_failed, K, Ref, _Why}, #{slots := Slots, backoff := B, now := Now, out := Out} = M) ->
    case {Out, Slots} of
        {#{K := Ref}, #{K := {starting, Ref}}} ->
            {_, B1} = chryso_backoff:failed(K, Now, B),
            M#{slots := Slots#{K := absent}, backoff := B1, out := maps:remove(K, Out)};
        {#{K := Ref}, _} ->
            %% A reading found the slot's controller meanwhile: nothing failed.
            M#{out := maps:remove(K, Out)};
        _ ->
            M
    end;
event({deadline, K, Ref}, #{slots := Slots, out := Out} = M) ->
    %% The start may still have brought a controller up: unless a reading
    %% shows the slot running, it is unsure until the next readable one.
    case {Out, Slots} of
        {#{K := Ref}, #{K := {running, _}}} ->
            M#{out := maps:remove(K, Out)};
        {#{K := Ref}, _} ->
            M#{slots := Slots#{K := {unsure, Ref}}, out := maps:remove(K, Out)};
        _ ->
            M
    end;
event({crashed, K, Inc, At}, #{slots := Slots, incarnations := Incs, backoff := B} = M) ->
    case Incs of
        #{K := {Inc, false}} ->
            {_, B1} = chryso_backoff:failed(K, At, B),
            Slots1 =
                case Slots of
                    #{K := {running, Inc}} -> Slots#{K := absent};
                    #{} -> Slots
                end,
            M#{slots := Slots1, incarnations := Incs#{K := {Inc, true}}, backoff := B1};
        #{} ->
            M
    end;
event({tick, Now}, #{now := Then} = M) ->
    M#{now := max(Now, Then)};
event({revive, K}, #{slots := Slots, backoff := B} = M) ->
    case Slots of
        #{K := _} -> M#{backoff := chryso_backoff:reset(K, B)};
        #{} -> M
    end;
event({recovered, unreadable}, #{slots := Slots, backoff := B} = M) ->
    M#{backoff := lists:foldl(fun chryso_backoff:spent/2, B, maps:keys(Slots))};
event({recovered, Windows}, #{slots := Slots, backoff := B} = M) when is_map(Windows) ->
    Replay = fun(K, Times, Acc) ->
        case Slots of
            #{K := _} ->
                lists:foldl(
                    fun(T, A) -> element(2, chryso_backoff:failed(K, T, A)) end,
                    Acc,
                    lists:sort(Times)
                );
            #{} ->
                Acc
        end
    end,
    M#{backoff := maps:fold(Replay, B, Windows)}.

-doc """
Start each absent slot that is free to start, report the hung slots of the
last reading unless the pool is degraded, then publish conditions.
""".
-spec plan(Model :: model()) -> {[effect()], model()}.
plan(#{readable := false} = M) ->
    {[], publish(M)};
plan(#{slots := Slots, backoff := B, now := Now} = M) ->
    #{params := #{start_deadline_ms := D}} = M,
    {Effects, M1} = lists:foldl(
        fun(K, {Acc, #{next_ref := Ref, slots := S} = Mi}) ->
            Out = maps:get(out, Mi),
            case maps:get(K, S) =:= absent andalso not is_map_key(K, Out) andalso free(K, Now, B) of
                true ->
                    {[[{start_child, K, Ref}, {arm, Ref, Now + D}] | Acc], Mi#{
                        slots := S#{K := {starting, Ref}},
                        next_ref := Ref + 1,
                        out := Out#{K => Ref}
                    }};
                false ->
                    {Acc, Mi}
            end
        end,
        {[], M},
        lists:sort(maps:keys(Slots))
    ),
    {lists:append(lists:reverse(Effects)) ++ reports(M1), publish(M1#{hung := #{}})}.

%% One report per hung slot, named after the reading that showed it.
-spec reports(model()) -> [effect()].
reports(#{hung := Hung, last_read := N, now := Now, params := #{start_deadline_ms := D}} = M) ->
    case repair_allowed(M) of
        true ->
            lists:append([
                [{report_hung, K, {hung, K, N}, G}, {arm, {hung, K, N}, Now + D}]
             || {K, G} <- lists:sort(maps:to_list(Hung))
            ]);
        false ->
            []
    end.

%% Free to start: neither quarantined nor held back.
-spec free(non_neg_integer(), non_neg_integer(), chryso_backoff:backoff()) -> boolean().
free(K, Now, B) ->
    chryso_backoff:phase(K, B) =/= quarantined andalso not chryso_backoff:held(K, Now, B).

-spec publish(model()) -> model().
publish(#{slots := Slots, now := Now, conds := Conds, backoff := B, readable := Readable} = M) ->
    Set = fun(Key, Type, Status, Reason, Acc) ->
        Old = maps:get(Key, Acc, chryso_cond:new()),
        {_, C} = chryso_cond:set(Type, Status, Reason, 0, Now, Old),
        Acc#{Key => C}
    end,
    Conds1 = maps:fold(
        fun(K, State, Acc) ->
            {Status, Reason} = controller(K, State, Readable, Now, B),
            Set(K, controller, Status, Reason, Acc)
        end,
        Conds,
        Slots
    ),
    {Degraded, Why} =
        case degraded(M) of
            true -> {true, many_hung};
            false -> {false, few_hung}
        end,
    M#{conds := Set(pool, degraded, Degraded, Why, Conds1)}.

-spec controller(
    non_neg_integer(), slot_state(), boolean(), non_neg_integer(), chryso_backoff:backoff()
) ->
    {true | false | unknown, atom()}.
controller(_K, {running, _}, _Readable, _Now, _B) ->
    {true, running};
controller(_K, {starting, _}, _Readable, _Now, _B) ->
    {unknown, starting};
controller(_K, {unsure, _}, _Readable, _Now, _B) ->
    {unknown, unsure};
controller(_K, absent, false, _Now, _B) ->
    {unknown, unreadable};
controller(K, absent, true, Now, B) ->
    case {chryso_backoff:phase(K, B), chryso_backoff:held(K, Now, B)} of
        {quarantined, _} -> {false, quarantined};
        {_, true} -> {false, backing_off};
        _ -> {false, absent}
    end.

%% More than `degraded_percent` of the slots read hung.
-spec degraded(model()) -> boolean().
degraded(#{live := Live, slots := Slots, params := #{degraded_percent := Pct}}) ->
    Hung = length([K || K := hung <- maps:with(maps:keys(Slots), Live)]),
    Hung * 100 > Pct * map_size(Slots).

-doc "Whether stopping a hung slot may help: false while the pool is degraded.".
-spec repair_allowed(Model :: model()) -> boolean().
repair_allowed(M) ->
    not degraded(M).

-doc "The slots' conditions under each slot, the pool's under `pool`, and when to run next.".
-spec report(Model :: model()) ->
    #{conditions := #{non_neg_integer() | pool => chryso_cond:conds()}, wake := chryso_wake:wake()}.
report(#{conds := Conds} = M) ->
    #{conditions => Conds, wake => wake(M)}.

%% Wait while a start is out or unsure; otherwise retry at the earliest
%% backoff an absent slot waits out.
-spec wake(model()) -> chryso_wake:wake().
wake(#{slots := Slots, backoff := B, now := Now, out := Starts}) ->
    Out =
        [chryso_wake:wait() || map_size(Starts) > 0] ++
            [chryso_wake:wait() || _ := {unsure, _} <- Slots],
    Holds = [
        chryso_wake:at(chryso_backoff:next_at(K, B), retry)
     || K := absent <- Slots,
        chryso_backoff:phase(K, B) =/= quarantined,
        chryso_backoff:held(K, Now, B)
    ],
    chryso_wake:all(Out ++ Holds).

-doc "Whether every slot's controller runs.".
-spec ready(Model :: model()) -> boolean().
ready(#{slots := Slots}) ->
    lists:all(
        fun
            ({running, _}) -> true;
            (_) -> false
        end,
        maps:values(Slots)
    ).

-doc "`in_flight` while a start is out or its outcome unknown.".
-spec phase(Model :: model()) -> chryso_reconciler:phase().
phase(#{slots := Slots, out := Out}) ->
    case map_size(Out) > 0 orelse [x || _ := {unsure, _} <- Slots] =/= [] of
        false -> idle;
        true -> in_flight
    end.

-doc "The table column of an input.".
-spec kind(Input :: chryso_reconciler:input()) -> chryso_reconciler:kind().
kind({observed, _}) -> observed;
kind({started, _, _, _}) -> started;
kind({start_failed, _, _, _}) -> start_failed;
kind({deadline, _, _}) -> deadline;
kind({crashed, _, _, _}) -> crashed;
kind({tick, _}) -> tick;
kind({revive, _}) -> revive;
kind({recovered, _}) -> recovered.

-doc "Every allowed `{Phase, Kind, Phase}` move.".
-spec transitions() ->
    [{chryso_reconciler:phase(), chryso_reconciler:kind(), chryso_reconciler:phase()}].
transitions() ->
    Absorb = [tick, crashed, revive, recovered],
    Answer = [started, start_failed, deadline],
    %% Recovered crash times only hold or quarantine slots, so they never
    %% free one to start.
    [{idle, K, To} || K <- [observed, tick, crashed, revive], To <- [idle, in_flight]] ++
        [{idle, recovered, idle}] ++
        [{in_flight, observed, To} || To <- [idle, in_flight]] ++
        [{in_flight, K, in_flight} || K <- Absorb] ++
        [{idle, K, idle} || K <- Answer] ++
        [{in_flight, K, To} || K <- Answer, To <- [idle, in_flight]].

-doc "Validate a revival: the slot is in the layout.".
-spec admit(Intent :: term(), Model :: model()) ->
    {ok, ok, [input()]} | {error, not_watched | bad_intent}.
admit({revive, K}, #{slots := Slots}) ->
    case Slots of
        #{K := _} -> {ok, ok, [{revive, K}]};
        #{} -> {error, not_watched}
    end;
admit(_Intent, _Model) ->
    {error, bad_intent}.

-doc "One slot's controller state, or `none` outside the layout.".
-spec slot(Slot :: term(), Model :: model()) -> slot_state() | none.
slot(K, #{slots := Slots}) ->
    maps:get(K, Slots, none).

-doc "The per-slot backoff, for laws and the engine's report.".
-spec backoff(Model :: model()) -> chryso_backoff:backoff().
backoff(#{backoff := B}) ->
    B.

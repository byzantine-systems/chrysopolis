-module(chryso_lifecycle).
-moduledoc """
The driver lifecycle controller, a `chryso_reconciler` callback module.
`step(Input, State) -> {Effects, State}` is the reconciler's step with the
wake dropped. No I/O, no clock: time arrives as `{tick, NowMs}`.
`chryso_orchestrator`'s `gen_statem` interprets it, one callback per step.

| Phase | observed, want, tick | reply, deadline |
|---|---|---|
| idle | idle or in_flight (a page, a want or an expired hold makes a restart due) | idle (a late answer) |
| in_flight | in_flight | idle or in_flight (the next restart goes out at once) |

`report/1` publishes, per driver, `ready`, `progressing` (its want is
open) and `synced` (a page is known) through `chryso_cond`, observed at
Root's generation. The wake retries at the earliest rate-limit hold a due
want waits for, waits while a command is out, and is converged otherwise.

Inputs: `{observed, #{read := N, knowledge := Knowledge}}`, `{want, Child,
T}`, `{reply, Ref, Result, Mark}`, `{deadline, Ref, Mark}`, `{tick, NowMs}`.
Effects: `{command, Ref, Child, Fence}`, `{arm, Ref, AtMs}`, `{publish,
Conditions}`.

The engine numbers its reads in the order it requests them (`N`), and gives
each command's outcome its mark, the number of reads it had requested when
it sent the command. A lost command is settled only by a read numbered
after its mark, and only by what that read itself saw, so a read that saw
nothing (unknown, or older than the page known) settles nothing.

One command is in flight at a time. After `ok`, `already_done` or `stale` it
waits for a newer page. After a deadline the next read settles it (an
unchanged page means Root did nothing). After `rate_limited` it backs off.

Laws (`prop_lifecycle`, against `chryso_root`): at most one accepted restart
per want, no command before a known page, none for a driver seen gone,
convergence under fair delivery, and duplicate or older reads change nothing.

Non-law: latency is unbounded, and a lost reply's outcome waits for a read.
""".

-behaviour(chryso_reconciler).

-export([new/1, step/2, conditions/1, wants/1, known/1, wants_status/1]).
-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).

%% A command's mark is learnt with its outcome (chryso_effect:reply/4,
%% deadline/3). Until then it carries this provisional one, which no
%% settlement reads, since only an answered or lost command is settled.
-define(PROVISIONAL, 0).
-export_type([params/0, state/0, input/0, read/0, effect/0, result/0, conditions/0, want_status/0]).

-doc """
`drivers` are the children the controller watches. `deadline_ms` bounds a
command, `backoff_ms` is the first and the largest wait after Root's rate
limit, and `settle_ms` and `floor` feed `chryso_condition`.
""".
-type params() :: #{
    drivers := [non_neg_integer()],
    deadline_ms := pos_integer(),
    backoff_ms := {pos_integer(), pos_integer()},
    settle_ms := non_neg_integer(),
    floor := non_neg_integer()
}.

-doc "A reply result, as `CtlResult` names it.".
-type result() ::
    ok
    | refused
    | ignored
    | rate_limited
    | bad_arg
    | bad_version
    | internal_error
    | already_done
    | stale
    | unset.

-doc "One input.".
-type input() ::
    {observed, read()}
    | {want, non_neg_integer(), non_neg_integer()}
    | {reply, pos_integer(), result(), chryso_effect:mark()}
    | {deadline, pos_integer(), chryso_effect:mark()}
    | {tick, non_neg_integer()}.

-doc "One read of Root's page, numbered by the engine in request order.".
-type read() :: #{read := pos_integer(), knowledge := chryso_observe:knowledge()}.

-doc "One effect.".
-type effect() ::
    {command, pos_integer(), non_neg_integer(), chryso_plan:fence()}
    | {arm, pos_integer(), non_neg_integer()}
    | {publish, conditions()}.

-doc """
Whether a want holds: `held` once the known page shows a restart at or after
its tick, `failed` once Root refused it for good, else `open`.
""".
-type want_status() :: held | open | failed.

-doc "Each watched driver's condition and reason.".
-type conditions() :: #{
    non_neg_integer() => {chryso_condition:condition(), chryso_condition:reason()}
}.

-doc "The controller's state. Rebuilt from Root's page after a restart.".
-opaque state() :: #{
    params := params(),
    known := chryso_observe:knowledge(),
    wants := chryso_plan:wants(),
    %% Each child's command: in flight, waiting for a page newer than the
    %% one that planned it (Root acted) or for any later page (a deadline:
    %% an unchanged page proves Root did nothing), or refused for good
    %% until a newer want (chryso_effect).
    effects := chryso_effect:effects(),
    %% Child to {held until, next backoff}, both in milliseconds.
    hold := chryso_backoff:backoff(),
    next_ref := pos_integer(),
    now := non_neg_integer(),
    published := conditions(),
    %% Per driver: ready, progressing and synced, with transition times.
    conds := #{non_neg_integer() => chryso_cond:conds()}
}.

-doc "A controller that knows nothing and wants nothing.".
-spec new(Params :: params()) -> state().
new(#{drivers := Drivers} = Params) ->
    State = #{
        params => Params,
        known => chryso_observe:unknown(),
        wants => #{},
        effects => chryso_effect:new(),
        hold => hold(Params),
        next_ref => 1,
        now => 0,
        published => #{},
        conds => #{}
    },
    State#{published := maps:from_list([{C, {unknown, no_observation}} || C <- Drivers])}.

-doc "Take one input: the reconciler's step, without the wake.".
-spec step(Input :: input(), State :: state()) -> {[effect()], state()}.
step(Input, State) ->
    {_Wake, Effects, State1} = chryso_reconciler:step(?MODULE, Input, State),
    {Effects, State1}.

-doc "A controller for validated `Params`, or the first one refused.".
-spec init(Params :: params()) -> {ok, state()} | {error, {bad_config, atom()}}.
init(Params) ->
    case [K || K <- [drivers, deadline_ms, backoff_ms, settle_ms, floor], not valid(K, Params)] of
        [] -> {ok, new(Params)};
        [K | _] -> {error, {bad_config, K}}
    end.

-spec valid(atom(), map()) -> boolean().
valid(drivers, #{drivers := [_ | _] = D}) ->
    lists:all(fun(C) -> is_integer(C) andalso C >= 0 end, D) andalso
        length(D) =:= length(lists:usort(D));
valid(deadline_ms, #{deadline_ms := D}) ->
    is_integer(D) andalso D > 0;
valid(backoff_ms, #{backoff_ms := {F, L}}) ->
    is_integer(F) andalso F > 0 andalso is_integer(L) andalso F =< L andalso L =< 16#FFFFFFFF;
valid(K, Params) when K =:= settle_ms; K =:= floor ->
    case Params of
        #{K := V} -> is_integer(V) andalso V >= 0;
        #{} -> false
    end;
valid(_K, _Params) ->
    false.

-doc """
Absorb one numbered read of Root's page: merged, newest wins, and the
commands that read settles released.
""".
-spec observe(Read :: read(), State :: state()) -> state().
observe(#{read := N, knowledge := Knowledge}, #{known := Known} = State) when
    is_integer(N), N > 0
->
    release(N, Knowledge, State#{known := chryso_observe:merge(Known, Knowledge)}).

-doc "Absorb a want, a reply, a deadline or a tick. A late answer changes nothing.".
-spec event(Event :: input(), State :: state()) -> state().
event({want, Child, T}, #{params := #{drivers := Drivers}, wants := Wants} = State) ->
    case lists:member(Child, Drivers) of
        true ->
            Old = maps:get(Child, Wants, 0),
            New = max(T, Old),
            renewed(Child, New > Old, State#{wants := Wants#{Child => New}});
        false ->
            State
    end;
event({reply, Ref, Result, Mark}, #{effects := E} = State) ->
    %% `ok`, `already_done` and `stale` mean Root's seq is past the planning
    %% page, so a newer page is coming: wait for it. Rate limited waits out
    %% the backoff, anything else is refused for good. A late reply, to a
    %% command already given up on, changes nothing: its outcome is read off
    %% the next page.
    case chryso_effect:reply(Ref, class(Result), Mark, E) of
        {ok, Child, E1} -> replied(Result, Child, State#{effects := E1});
        {late, _} -> State
    end;
event({deadline, Ref, Mark}, #{effects := E} = State) ->
    %% Unknown outcome. The next read settles it: a newer page if Root acted,
    %% the same page if not, and then an identical resend is safe because
    %% Root's fence makes it `already_done` had Root acted after all.
    case chryso_effect:deadline(Ref, Mark, E) of
        {ok, _Child, E1} -> State#{effects := E1};
        {late, _} -> State
    end;
event({tick, Now}, #{now := Then} = State) ->
    State#{now := max(Now, Then)}.

-doc "Plan the next restart while none is out, then publish conditions that changed.".
-spec plan(State :: state()) -> {[effect()], state()}.
plan(State) ->
    settle(State).

-doc "Each driver's conditions, and when to run next.".
-spec report(State :: state()) ->
    #{conditions := #{non_neg_integer() => chryso_cond:conds()}, wake := chryso_wake:wake()}.
report(#{conds := Conds} = State) ->
    #{conditions => Conds, wake => wake(State)}.

-doc "`in_flight` while a restart is out.".
-spec phase(State :: state()) -> chryso_reconciler:phase().
phase(#{effects := E}) ->
    case chryso_effect:in_flight(E) of
        [] -> idle;
        _ -> in_flight
    end.

-doc "The transition table column of an input.".
-spec kind(Input :: input()) -> chryso_reconciler:kind().
kind({observed, _}) -> observed;
kind({want, _, _}) -> want;
kind({reply, _, _, _}) -> reply;
kind({deadline, _, _}) -> deadline;
kind({tick, _}) -> tick.

-doc "Every allowed `{Phase, Kind, Phase}` move.".
-spec transitions() ->
    [{chryso_reconciler:phase(), chryso_reconciler:kind(), chryso_reconciler:phase()}].
transitions() ->
    Absorb = [observed, want, tick],
    Answer = [reply, deadline],
    [{idle, K, To} || K <- Absorb, To <- [idle, in_flight]] ++
        [{in_flight, K, in_flight} || K <- Absorb] ++
        [{idle, K, idle} || K <- Answer] ++
        [{in_flight, K, To} || K <- Answer, To <- [idle, in_flight]].

-doc """
Validate a want: the driver must be watched, the tick a non-negative
integer or `next`, and `next` (the tick after the newest page) needs a known
page. The events to feed, or the refusal, which changes nothing.
""".
-spec admit(Intent :: term(), State :: state()) ->
    {ok, {ok, non_neg_integer()}, [input()]}
    | {error, not_watched | no_observation | bad_tick | bad_intent}.
admit({want, Child, T}, #{params := #{drivers := Drivers}, known := Known}) ->
    Stamp =
        case {T, chryso_observe:view(Known)} of
            {next, unknown} -> {error, no_observation};
            {next, #{now := Now}} -> {ok, Now + 1};
            {Tick, _} when is_integer(Tick), Tick >= 0 -> {ok, Tick};
            {_, _} -> {error, bad_tick}
        end,
    case {lists:member(Child, Drivers), Stamp} of
        {false, _} -> {error, not_watched};
        {true, {error, _} = Error} -> Error;
        {true, {ok, Tick1}} -> {ok, {ok, Tick1}, [{want, Child, Tick1}]}
    end;
admit(_Intent, _State) ->
    {error, bad_intent}.

-doc "Each watched driver's condition, as last published.".
-spec conditions(State :: state()) -> conditions().
conditions(#{published := Published}) ->
    Published.

-doc "What the controller knows about Root.".
-spec known(State :: state()) -> chryso_observe:knowledge().
known(#{known := Known}) ->
    Known.

-doc "The wants the controller holds.".
-spec wants(State :: state()) -> chryso_plan:wants().
wants(#{wants := Wants}) ->
    Wants.

-doc """
Each want's status, from the known page and Root's refusals only, so a reader
waits on this rather than guessing from a condition's name.

Laws (`prop_lifecycle`): a `held` want's page shows `last_restart >= T`, and
a live `open` one's does not. A `held` want is never commanded. With no want
`open`, nothing is commanded. For a live driver, a want is `open` exactly
when its condition is `restarting`.
""".
-spec wants_status(State :: state()) -> #{non_neg_integer() => want_status()}.
wants_status(#{known := Known, wants := Wants} = State) ->
    #{C => want_status(C, T, Known, State) || C := T <- Wants}.

%% --- internals ------------------------------------------------------------------

-spec want_status(non_neg_integer(), non_neg_integer(), chryso_observe:knowledge(), state()) ->
    want_status().
want_status(Child, T, Known, State) ->
    case {is_failed(Child, State), chryso_observe:child(Known, Child)} of
        {true, _} -> failed;
        {false, #{last_restart := Last}} when Last >= T -> held;
        {false, _} -> open
    end.

%% Lift the waits read N settles, judged by what that read itself saw, never
%% by the merged register: a read that saw nothing, numbered after a lost
%% command, must not report it not done on the strength of an older page.
%% Only reads run this: a gone child stays gone because Root keeps it gone
%% and only the newest page is known.
-spec release(pos_integer(), chryso_observe:knowledge(), state()) -> state().
release(N, Knowledge, #{effects := E} = State) ->
    case chryso_observe:stamp(Knowledge) of
        unknown ->
            State;
        Stamp ->
            {_Settled, E1} = chryso_effect:observe(Stamp, N, E),
            State#{effects := E1}
    end.

%% A newer want lifts a refusal of the old one.
-spec renewed(non_neg_integer(), boolean(), state()) -> state().
renewed(Child, true, #{effects := E} = State) ->
    State#{effects := chryso_effect:reset(Child, E)};
renewed(_Child, false, State) ->
    State.

-spec class(result()) -> chryso_effect:class().
class(Result) when Result =:= ok; Result =:= already_done; Result =:= stale -> acted;
class(rate_limited) -> retry;
class(Result) -> {refused, Result}.

%% Root's rate limit: doubling from the first wait to the largest, cleared by
%% a success, since its tokens refill. One client, so no jitter, and no
%% budget: a rate limit is never a reason to give up.
-spec hold(params()) -> chryso_backoff:backoff().
hold(#{backoff_ms := {First, Largest}}) ->
    {ok, Hold} = chryso_backoff:new(#{
        first_ms => First,
        cap_ms => Largest,
        jitter => none,
        clear_ms => infinity,
        budget => infinity,
        window_ms => 1,
        reset_on_success => true,
        seed => 0
    }),
    Hold.

-spec replied(result(), non_neg_integer(), state()) -> state().
replied(Result, Child, #{hold := Hold} = State) when Result =:= ok; Result =:= already_done ->
    State#{hold := chryso_backoff:succeeded(Child, Hold)};
replied(rate_limited, Child, #{hold := Hold, now := Now} = State) ->
    {{retry_at, _}, Hold1} = chryso_backoff:failed(Child, Now, Hold),
    State#{hold := Hold1};
replied(_Result, _Child, State) ->
    State.

%% Plan when nothing is in flight, then publish conditions that changed.
-spec settle(state()) -> {[effect()], state()}.
settle(State) ->
    {Commands, State1} = plan_next(State),
    publish(State1, Commands).

-spec plan_next(state()) -> {[effect()], state()}.
plan_next(#{effects := E} = State) ->
    case chryso_effect:in_flight(E) of
        [] -> plan_one(State);
        _ -> {[], State}
    end.

%% One command at a time, from the known page.
-spec plan_one(state()) -> {[effect()], state()}.
plan_one(#{known := Known, wants := Wants, next_ref := Ref, now := Now} = State) ->
    case chryso_plan:commands(chryso_plan:next(Known, Wants, blocked(State))) of
        [] ->
            {[], State};
        [{restart, Child, #{root_generation := G, seq := S} = Fence}] ->
            #{params := #{deadline_ms := Deadline}, effects := E} = State,
            {ok, E1} = chryso_effect:send(Child, Ref, {G, S}, ?PROVISIONAL, E),
            Effects = [{command, Ref, Child, Fence}, {arm, Ref, Now + Deadline}],
            {Effects, State#{effects := E1, next_ref := Ref + 1}}
    end.

%% Children the plan must not address now.
-spec blocked(state()) -> sets:set(non_neg_integer()).
blocked(#{params := #{drivers := Drivers}, effects := E, hold := Hold, now := Now}) ->
    Held = [C || C <- Drivers, chryso_backoff:held(C, Now, Hold)],
    Busy = [C || C <- Drivers, chryso_effect:phase(C, E) =/= idle],
    sets:from_list(Busy ++ Held).

-spec publish(state(), [effect()]) -> {[effect()], state()}.
publish(#{published := Published} = State, Commands) ->
    Conditions = current(State),
    State1 = State#{conds := conds(Conditions, State)},
    case Conditions of
        Published -> {Commands, State1};
        _ -> {Commands ++ [{publish, Conditions}], State1#{published := Conditions}}
    end.

%% Each driver's ready, progressing and synced conditions, set from the
%% classification, the want's status and whether a page is known. A set
%% that changes nothing leaves the record as it was.
-spec conds(conditions(), state()) -> #{non_neg_integer() => chryso_cond:conds()}.
conds(Conditions, #{known := Known, now := Now, conds := Old} = State) ->
    Gen =
        case chryso_observe:stamp(Known) of
            unknown -> 0;
            {G, _} -> G
        end,
    Status = wants_status(State),
    maps:from_list([
        {C, cond_of(C, Condition, Reason, maps:get(C, Status, none), Gen, Now, Known, Old)}
     || C := {Condition, Reason} <- Conditions
    ]).

-spec cond_of(
    non_neg_integer(),
    chryso_condition:condition(),
    chryso_condition:reason(),
    want_status() | none,
    non_neg_integer(),
    non_neg_integer(),
    chryso_observe:knowledge(),
    #{non_neg_integer() => chryso_cond:conds()}
) -> chryso_cond:conds().
cond_of(C, Condition, Reason, Want, Gen, Now, Known, Old) ->
    Ready =
        case Condition of
            ready -> true;
            unknown -> unknown;
            _ -> false
        end,
    {Progressing, Why} =
        case Want of
            open -> {true, open};
            none -> {false, no_want};
            Other -> {false, Other}
        end,
    {Synced, Seen} =
        case chryso_observe:stamp(Known) of
            unknown -> {false, no_observation};
            _ -> {true, page}
        end,
    Sets = [{ready, Ready, Reason}, {progressing, Progressing, Why}, {synced, Synced, Seen}],
    lists:foldl(
        fun({Type, S, R}, Acc) -> element(2, chryso_cond:set(Type, S, R, Gen, Now, Acc)) end,
        maps:get(C, Old, chryso_cond:new()),
        Sets
    ).

%% Retry at the earliest rate-limit hold an open want waits for, wait while
%% a command is out or awaits a page, converged otherwise.
-spec wake(state()) -> chryso_wake:wake().
wake(#{params := #{drivers := Drivers}, hold := Hold, effects := E, now := Now} = State) ->
    Status = wants_status(State),
    Retries = [
        chryso_wake:at(chryso_backoff:next_at(C, Hold), retry)
     || C <- Drivers,
        maps:get(C, Status, none) =:= open,
        chryso_backoff:held(C, Now, Hold)
    ],
    Waiting = [chryso_wake:wait() || C <- Drivers, chryso_effect:phase(C, E) =/= idle],
    chryso_wake:all(Retries ++ Waiting).

-spec current(state()) -> conditions().
current(#{known := Known, params := #{drivers := Drivers}} = State) ->
    Page = chryso_observe:view(Known),
    maps:from_list([
        {C, chryso_condition:classify(chryso_observe:child(Known, C), context(C, Page, State))}
     || C <- Drivers
    ]).

-spec context(non_neg_integer(), unknown | chryso_observe:page(), state()) ->
    chryso_condition:context().
context(Child, Page, State) ->
    #{params := Params, known := Known, hold := Hold, wants := Wants, now := Now} = State,
    #{settle_ms := Settle, floor := Floor} = Params,
    {Ticks, Freq} =
        case Page of
            unknown -> {0, 0};
            #{now := T, cntfrq := F} -> {T, F}
        end,
    Row = chryso_observe:child(Known, Child),
    Requested =
        case {maps:find(Child, Wants), Row} of
            {{ok, T0}, #{last_restart := Last}} -> Last < T0 andalso not is_failed(Child, State);
            _ -> false
        end,
    #{
        now => Ticks,
        cntfrq => Freq,
        settle_ms => Settle,
        floor => Floor,
        requested => Requested,
        held => chryso_backoff:held(Child, Now, Hold)
    }.

-spec is_failed(non_neg_integer(), state()) -> boolean().
is_failed(Child, #{effects := E}) ->
    chryso_effect:phase(Child, E) =:= failed.

-module(chryso_slot_live).
-moduledoc """
One pool slot's liveness controller, a `chryso_reconciler` callback module.
It bumps the slot's round while the slot serves its wanted generation, feeds
what the worker's page says to a `chryso_heartbeat` window, and publishes the
slot's conditions. No clock and no I/O: time arrives as `{tick, Now}`.

| Input | Meaning |
|---|---|
| `{observed, Read}` | one read of the slot: Root's row and the worker's page, numbered by the engine |
| `{want, Want}` | serve generation `G` with identity CRC `C` (`#{generation, identity_crc}`) |
| `{tick, Now}` | the model's milliseconds |
| `{reply, Ref, {ok, Round, Ticks} \| {refused, Why}, Mark}` | the bump's outcome; `Mark` is how many reads the engine had asked for when it sent the bump |
| `{deadline, Ref, Mark}` | no reply in time: the bump's outcome is unknown; `Mark` as for a reply |

A read is `#{read, root, root_stamp, worker, seq, now}`: the engine's read
number, Root's row and its page stamp `{root_generation, beam_incarnation,
seq}`, the worker page as `chryso_slot_observe` reads it, the page's
`status_seq`, and Root's counter. It may carry `want`, the identity last
committed to the slot, which is wanted as if an intent had said so: the
controller watches whatever the slot lifecycle started, with no message
between them. Reads merge into newest-wins registers, so
any order of a set of reads gives one model.

**Serving at G**: the wanted generation `G` is initialized
(`chryso_slot_observe`). While serving, a bump is due every `round_ms`. The
open round closes before the next bump, and only once a read numbered after
the bump's `Mark` was absorbed (the batch rule): a read from before the bump
cannot answer it. Each such read of generation `G` answers the round, and a
read absorbed after the bump went out but before its outcome arrived
answers the round once it opens; a page
whose `heartbeat_ticks` are later than Root's counter in the same read
answers `unknown`, since one counter on one core cannot run backwards. A
bump's outcome counts only in the window of the generation it was sent at:
an older generation's bump moved another identity's round.

Conditions per slot, each a `chryso_cond` record at the wanted generation:
the five of `chryso_slot_observe`, `synced` (a page of the wanted generation
is known and the latest read is not behind it), `live` (true while healthy
or busy, false when hung, unknown otherwise with the window's reason), and
`ready` (initialized and live: the slot is deployed at `G`).

A worker page whose `status_seq` falls behind the highest seen at the same
generation, in a later read, marks the slot `synced=false` with reason
`regressed`: the generation is the restart epoch, so a regression means a
restart nothing announced.

| Phase | observed, want, tick | reply, deadline |
|---|---|---|
| idle | idle or in_flight (a bump falls due) | idle (a late answer) |
| in_flight | in_flight | idle (this bump's answer), in_flight (a late one) |
""".
-behaviour(chryso_reconciler).

-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).
-export([window/1, want/1, verdict/1, hung/1]).
-export_type([model/0, read/0, want/0, input/0, effect/0]).

-doc "One read of the slot, numbered by the engine.".
-type read() :: #{
    read := pos_integer(),
    root := chryso_slot_observe:root_row(),
    root_stamp := {non_neg_integer(), non_neg_integer(), non_neg_integer()},
    worker := chryso_slot_observe:worker(),
    seq := non_neg_integer(),
    now := non_neg_integer(),
    want => want()
}.

-doc "The generation and identity the BEAM wants the slot to run.".
-type want() :: none | #{generation := pos_integer(), identity_crc := non_neg_integer()}.

-doc "The controller's state.".
-opaque model() :: #{
    params := #{
        slot := non_neg_integer(),
        round_ms := pos_integer(),
        deadline_ms := pos_integer(),
        hang_rounds := pos_integer(),
        grace_rounds := non_neg_integer()
    },
    now := non_neg_integer(),
    want := want(),
    root := chryso_stamp:register(tuple(), chryso_slot_observe:root_row()),
    %% The newest page, with the number of the read it came from and Root's
    %% counter in that read, so a round opened later can still be answered.
    page := chryso_stamp:register(
        tuple(), {chryso_slot_observe:worker(), pos_integer(), non_neg_integer()}
    ),
    latest := chryso_stamp:register({pos_integer()}, {non_neg_integer(), non_neg_integer()}),
    window := chryso_heartbeat:window(),
    %% The bump out, if any: its reference and the generation it was sent at.
    bump := none | {pos_integer(), pos_integer()},
    %% The engine's read count when the open round's bump went out, and the
    %% highest read number absorbed: only a later read answers the round.
    round_mark := non_neg_integer(),
    last_read := non_neg_integer(),
    next_ref := pos_integer(),
    round_at := non_neg_integer(),
    conds := chryso_cond:conds()
}.

-doc "Everything the controller absorbs.".
-type input() ::
    {observed, read()}
    | {want, want()}
    | {tick, non_neg_integer()}
    | {reply, pos_integer(), {ok, pos_integer(), non_neg_integer()} | {refused, atom()},
        non_neg_integer()}
    | {deadline, pos_integer(), non_neg_integer()}.

-doc "A bump for the engine to send, and its deadline.".
-type effect() ::
    {bump, pos_integer(), non_neg_integer(), pos_integer()}
    | {arm, pos_integer(), non_neg_integer()}.

-doc "A controller for validated params, or the first one refused.".
-spec init(Params :: term()) -> {ok, model()} | {error, {bad_config, atom()}}.
init(Params) when is_map(Params) ->
    Keys = [slot, round_ms, deadline_ms, hang_rounds, grace_rounds],
    case [K || K <- Keys, not valid(K, Params)] of
        [] ->
            {ok, Window} = chryso_heartbeat:new(maps:with([hang_rounds, grace_rounds], Params)),
            {ok, #{
                params => maps:with(Keys, Params),
                now => 0,
                want => none,
                root => chryso_stamp:unknown(),
                page => chryso_stamp:unknown(),
                latest => chryso_stamp:unknown(),
                window => Window,
                bump => none,
                round_mark => 0,
                last_read => 0,
                next_ref => 1,
                round_at => 0,
                conds => chryso_cond:new()
            }};
        [K | _] ->
            {error, {bad_config, K}}
    end;
init(_) ->
    {error, {bad_config, slot}}.

-spec valid(atom(), map()) -> boolean().
valid(K, Params) when K =:= slot; K =:= grace_rounds ->
    case Params of
        #{K := V} -> is_integer(V) andalso V >= 0;
        #{} -> false
    end;
valid(K, Params) when K =:= round_ms; K =:= deadline_ms ->
    case Params of
        #{K := V} -> is_integer(V) andalso V > 0;
        #{} -> false
    end;
valid(hang_rounds, #{hang_rounds := V}) ->
    is_integer(V) andalso V >= 2;
valid(_K, _Params) ->
    false.

-doc """
Absorb a read: Root's row and the worker's page merge newest-wins, and a
read numbered after the open round's bump answers it. A want it carries is
taken first.
""".
-spec observe(Read :: read(), Model :: model()) -> model().
observe(#{want := Want} = Read, M) ->
    observe(maps:remove(want, Read), event({want, Want}, M));
observe(#{read := N, root := Row, root_stamp := RootStamp, worker := Worker, seq := Seq} = Read, M) ->
    #{root := Root, page := Page, latest := Latest, last_read := Last} = M,
    RootNow = maps:get(now, Read),
    Page1 =
        case Worker of
            #{generation := G} ->
                chryso_stamp:merge(Page, chryso_stamp:known({G, Seq}, {Worker, N, RootNow}));
            dormant ->
                chryso_stamp:merge(Page, chryso_stamp:known({0, 0}, {dormant, N, RootNow}));
            _ ->
                Page
        end,
    Latest1 =
        case Worker of
            #{generation := G1} -> chryso_stamp:merge(Latest, chryso_stamp:known({N}, {G1, Seq}));
            _ -> Latest
        end,
    answer(Read, M#{
        root := chryso_stamp:merge(Root, chryso_stamp:known(RootStamp, Row)),
        page := Page1,
        latest := Latest1,
        last_read := max(N, Last)
    }).

%% A read after the open round's bump answers it. The window keeps the join
%% of a round's answers, so answering twice or out of order changes nothing.
-spec answer(read(), model()) -> model().
answer(#{read := N, worker := Worker, now := RootNow}, #{window := W} = M) ->
    case {chryso_heartbeat:phase(W), M} of
        {in_round, #{round_mark := Mark}} when N > Mark ->
            M#{window := chryso_heartbeat:step({answer, facts(Worker, RootNow)}, W)};
        _ ->
            M
    end.

%% What a page tells the window: nothing when torn or invalid, or when it is
%% stamped after Root's counter in the same read.
-spec facts(chryso_slot_observe:worker(), non_neg_integer()) -> unknown | chryso_heartbeat:facts().
facts(#{heartbeat_ticks := T}, RootNow) when T > RootNow -> unknown;
facts(#{generation := _} = Worker, _RootNow) -> Worker;
facts(_Worker, _RootNow) -> unknown.

%% A round just opened is answered by the newest page if it came from a read
%% made after the bump: that read was absorbed before the round opened.
-spec catch_up(model()) -> model().
catch_up(#{page := Page, round_mark := Mark, window := W} = M) ->
    case {chryso_heartbeat:phase(W), chryso_stamp:view(Page)} of
        {in_round, {_, {Worker, N, RootNow}}} when N > Mark ->
            M#{window := chryso_heartbeat:step({answer, facts(Worker, RootNow)}, W)};
        _ ->
            M
    end.

-doc "Absorb a want, a tick, or a bump's outcome. A late outcome changes nothing.".
-spec event(Event :: input(), Model :: model()) -> model().
event({want, Want}, #{want := Old} = M) ->
    case newer_want(Want, Old) of
        true -> M#{want := Want};
        false -> M
    end;
event({tick, Now}, #{now := Then} = M) ->
    M#{now := max(Now, Then)};
event({reply, Ref, Outcome, Mark}, #{bump := {Ref, G}, window := W, now := Now} = M) ->
    #{params := #{round_ms := Period}} = M,
    Input =
        case Outcome of
            {ok, Round, Ticks} -> {issued, Round, Ticks};
            {refused, Why} -> {issue_refused, Why}
        end,
    %% A bump sent at another generation bumped another identity's round,
    %% so its outcome opens nothing in this window.
    W1 =
        case chryso_heartbeat:generation(W) of
            G -> chryso_heartbeat:step(Input, W);
            _ -> W
        end,
    catch_up(M#{bump := none, window := W1, round_at := Now + Period, round_mark := Mark});
event({reply, _Ref, _Outcome, _Mark}, M) ->
    M;
event({deadline, Ref, Mark}, #{bump := {Ref, G}, window := W, now := Now} = M) ->
    #{params := #{round_ms := Period}} = M,
    W1 =
        case chryso_heartbeat:generation(W) of
            G -> chryso_heartbeat:step(issue_lost, W);
            _ -> W
        end,
    catch_up(M#{bump := none, window := W1, round_at := Now + Period, round_mark := Mark});
event({deadline, _Ref, _Mark}, M) ->
    M.

%% A want replaces an older one, or repeats it exactly.
-spec newer_want(want(), want()) -> boolean().
newer_want(#{generation := G, identity_crc := _}, none) when is_integer(G), G > 0 ->
    true;
newer_want(#{generation := G}, #{generation := Old}) when G > Old ->
    true;
newer_want(Same, Same) ->
    true;
newer_want(_Want, _Old) ->
    false.

-doc """
While serving: start the window at the wanted generation, and when a round
is due and none is out, close the open round once a later read answered it,
then bump. Conditions are published on change.
""".
-spec plan(Model :: model()) -> {[effect()], model()}.
plan(M) ->
    M1 = started(M),
    {Effects, M2} = bump(M1),
    {Effects, publish(M2)}.

%% A serving generation the window has not started yet starts it.
-spec started(model()) -> model().
started(#{want := #{generation := G}, window := W} = M) ->
    case serving(M) andalso chryso_heartbeat:generation(W) =/= G of
        true -> M#{window := chryso_heartbeat:step({start, G}, W), round_at := 0, round_mark := 0};
        false -> M
    end;
started(M) ->
    M.

-spec bump(model()) -> {[effect()], model()}.
bump(#{bump := none, now := Now, round_at := At, window := W} = M) when Now >= At ->
    case serving(M) of
        false ->
            {[], M};
        true ->
            case chryso_heartbeat:phase(W) of
                in_round ->
                    case answered_since(M) of
                        true -> send(M#{window := chryso_heartbeat:step(close, W)});
                        false -> {[], M}
                    end;
                _ ->
                    send(M)
            end
    end;
bump(M) ->
    {[], M}.

%% Whether a read numbered after the bump's mark was absorbed, torn or not.
-spec answered_since(model()) -> boolean().
answered_since(#{last_read := Last, round_mark := Mark}) ->
    Last > Mark.

-spec send(model()) -> {[effect()], model()}.
send(#{next_ref := Ref, now := Now, want := #{generation := G}} = M) ->
    #{params := #{slot := K, deadline_ms := D}} = M,
    {[{bump, Ref, K, G}, {arm, Ref, Now + D}], M#{bump := {Ref, G}, next_ref := Ref + 1}}.

%% Serving: the wanted generation is initialized.
-spec serving(model()) -> boolean().
serving(M) ->
    {Truth, _} = maps:get(initialized, observed(M)),
    Truth =:= true.

-spec observed(model()) -> chryso_slot_observe:conditions().
observed(#{root := Root, page := Page, want := Want}) ->
    View = #{
        root =>
            case chryso_stamp:view(Root) of
                unknown -> unknown;
                {_, Row} -> Row
            end,
        worker =>
            case chryso_stamp:view(Page) of
                unknown -> torn;
                {_, {Worker, _, _}} -> Worker
            end,
        want => Want
    },
    chryso_slot_observe:conditions(View).

%% Every condition set at the wanted generation and the model's clock. A set
%% that changes nothing leaves the record as it was.
-spec publish(model()) -> model().
publish(#{now := Now, conds := Conds} = M) ->
    G =
        case M of
            #{want := #{generation := WG}} -> WG;
            _ -> 0
        end,
    Obs = observed(M),
    Sets =
        [
            {C, element(1, maps:get(C, Obs)), page}
         || C <- [launched, registered, initialized, superseded]
        ] ++
            [{failed, element(1, maps:get(failed, Obs)), maps:get(reason, Obs)}] ++
            [synced(M, G), live(M), ready(Obs, M)],
    M#{
        conds := lists:foldl(
            fun({Type, Status, Reason}, Acc) ->
                element(2, chryso_cond:set(Type, Status, Reason, G, Now, Acc))
            end,
            Conds,
            Sets
        )
    }.

-spec synced(model(), non_neg_integer()) -> {synced, boolean(), atom()}.
synced(#{page := Page, latest := Latest}, G) ->
    case {chryso_stamp:stamp(Page), chryso_stamp:view(Latest)} of
        {{G, Top}, {_, {G, Seq}}} when Seq < Top -> {synced, false, regressed};
        {{G, _}, _} when G > 0 -> {synced, true, page};
        _ -> {synced, false, no_page}
    end.

-spec live(model()) -> {live, true | false | unknown, atom()}.
live(#{window := W}) ->
    #{verdict := V, reason := Why} = chryso_heartbeat:report(W),
    case V of
        healthy -> {live, true, healthy};
        busy -> {live, true, busy};
        hung -> {live, false, hung};
        unknown -> {live, unknown, Why}
    end.

-spec ready(chryso_slot_observe:conditions(), model()) -> {ready, true | false | unknown, atom()}.
ready(Obs, M) ->
    {_, Live, _} = live(M),
    case {element(1, maps:get(initialized, Obs)), Live} of
        {true, true} -> {ready, true, deployed};
        {false, _} -> {ready, false, not_initialized};
        {_, false} -> {ready, false, hung};
        _ -> {ready, unknown, not_judged}
    end.

-doc "The slot's conditions, and when to run next.".
-spec report(Model :: model()) ->
    #{conditions := #{non_neg_integer() => chryso_cond:conds()}, wake := chryso_wake:wake()}.
report(#{params := #{slot := K}, conds := Conds} = M) ->
    #{conditions => #{K => Conds}, wake => wake(M)}.

%% Wait while a bump is out or a due round waits for a read; requeue at the
%% next round while serving; nothing otherwise.
-spec wake(model()) -> chryso_wake:wake().
wake(#{bump := {_, _}}) ->
    chryso_wake:wait();
wake(#{now := Now, round_at := At} = M) ->
    case serving(M) of
        false -> chryso_wake:converged();
        true when At > Now -> chryso_wake:at(At, requeue);
        true -> chryso_wake:wait()
    end.

-doc "`in_flight` while a bump is out.".
-spec phase(Model :: model()) -> chryso_reconciler:phase().
phase(#{bump := none}) -> idle;
phase(#{bump := {_, _}}) -> in_flight.

-doc "The table column of an input.".
-spec kind(Input :: input()) -> chryso_reconciler:kind().
kind({observed, _}) -> observed;
kind({want, _}) -> want;
kind({tick, _}) -> tick;
kind({reply, _, _, _}) -> reply;
kind({deadline, _, _}) -> deadline.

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
Validate a want: a positive generation and a CRC, not older than the
current want, and the same CRC when it repeats the generation.
""".
-spec admit(Intent :: term(), Model :: model()) ->
    {ok, ok, [input()]} | {error, bad_intent | stale | conflict}.
admit({want, #{generation := G, identity_crc := C} = Want}, #{want := Old}) when
    is_integer(G), G > 0, is_integer(C), C >= 0, map_size(Want) =:= 2
->
    case Old of
        none -> {ok, ok, [{want, Want}]};
        #{generation := OG} when G > OG -> {ok, ok, [{want, Want}]};
        Want -> {ok, ok, [{want, Want}]};
        #{generation := G} -> {error, conflict};
        #{} -> {error, stale}
    end;
admit(_Intent, _Model) ->
    {error, bad_intent}.

-doc "The liveness window, for laws and the engine's report.".
-spec window(Model :: model()) -> chryso_heartbeat:window().
window(#{window := W}) ->
    W.

-doc """
The slot's liveness verdict: what the operator reads. `hung` is said only of
a generation that is running: a slot since stopped reads `unknown`.
""".
-spec verdict(Model :: model()) -> chryso_heartbeat:verdict().
verdict(#{window := W} = M) ->
    case maps:get(verdict, chryso_heartbeat:report(W)) of
        hung ->
            case hung(M) of
                none -> unknown;
                _ -> hung
            end;
        Verdict ->
            Verdict
    end.

-doc "The running generation whose worker reads hung, or `none`.".
-spec hung(Model :: model()) -> none | pos_integer().
hung(#{want := #{generation := G}, window := W} = M) ->
    #{verdict := Verdict} = chryso_heartbeat:report(W),
    case Verdict =:= hung andalso chryso_heartbeat:generation(W) =:= G andalso serving(M) of
        true -> G;
        false -> none
    end;
hung(_M) ->
    none.

-doc "The current want.".
-spec want(Model :: model()) -> want().
want(#{want := W}) ->
    W.

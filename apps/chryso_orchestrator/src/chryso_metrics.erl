-module(chryso_metrics).
-moduledoc """
The pool's sampler (B6.11): every `period_ms` it reads the port's pool
snapshot, the slot lifecycle's model and the dispatcher's stats, turns them
into `chryso_metric` samples with `chryso_pool_metrics:samples/3`, adds the
window's reply figures from telemetry, and keeps the result in a bounded
ring (`chryso_metric_ring`) that a reader such as B7.1's autoscaler takes
from with `latest/0` or `history/0`.

**Never blocking.** The three reads go out together with
`gen_server:send_request/4` into one request collection and come back as
messages. A read still out at the next tick is abandoned
(`gen_server:receive_response/3` with a zero timeout), so a late answer
never lands in a later window, and what it would have given is
`unreadable`, never a zero or an older value. A read that fails (`noproc`,
a crash) is `unreadable` the same way.

**Telemetry.** `chryso_dispatch` emits `[chryso, dispatch, reply]` with the
answer's kind and the latency. The handler runs in the dispatcher's
process, so it only bumps two `atomics` per event (count and latency sum,
per kind from a closed list) and cannot raise on any event the dispatcher
sends. The counters only grow: a window is the totals now less the totals
the last window read, so nothing is lost between two reads. telemetry
detaches a handler that raises, and a sampler killed
outright leaves its own attached to counters nobody reads. So a sampler
takes the handler over when it starts, and each window checks that the
handler attached is the one bumping this sampler's counters; when it is
not, the window replaces it and marks its reply figures `detached`, since
their counts are incomplete.
Per window and kind: `replies` (count) and `reply_latency` (mean ms,
`empty` with no reply), labelled by `reason` (the kind).

Each ring entry is one read: `#{at, samples}`, with the read's number from
the ring. `aggregate/0` folds the newest read's samples, validated at the
call's time, through `chryso_metric:aggregate/1`, so a read older than its
window shows as `stale`.

`period_ms` 0 turns the sampler off: no reads, an empty ring, and no
handler attached.
""".
-behaviour(gen_server).

-export([start_link/1, latest/0, history/0, aggregate/0, read_now/0, next_tick/3]).
-export([handle_event/4]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-export_type([config/0, entry/0]).

-define(NAME, ?MODULE).
-define(EVENT, [chryso, dispatch, reply]).
-define(HANDLER, {?MODULE, reply}).
-define(CALL_MS, 5000).
%% The answer kinds the reply figures are kept for; anything else is
%% `other`, so the label set stays closed.
-define(KINDS, [ok, failed, expired, cancelled, unknown, retry, busy, rejected, error, other]).

-doc """
The sampler's configuration: the period (0 for off), the ring's capacity,
and each slot's class, slot 0 first. `servers` names the port, the fleet
and the dispatcher (the pool's registered names by default), so a test can
point it at fakes.
""".
-type config() :: #{
    period_ms := non_neg_integer(),
    ring := pos_integer(),
    classes := [non_neg_integer()],
    servers => #{snapshot | fleet | dispatch => gen_server:server_ref()}
}.

-doc "One read: when it was taken and its samples.".
-type entry() :: #{at := integer(), samples := [chryso_metric:sample()]}.

-doc "Start the sampler.".
-spec start_link(Config :: config()) -> gen_server:start_ret().
start_link(Config) ->
    gen_server:start_link({local, ?NAME}, ?MODULE, Config, []).

-doc "The newest read and its number, or `none` before the first.".
-spec latest() -> {pos_integer(), entry()} | none.
latest() ->
    gen_server:call(?NAME, latest, ?CALL_MS).

-doc "Every read kept, oldest first, and how many the ring dropped.".
-spec history() -> #{entries := [{pos_integer(), entry()}], dropped := non_neg_integer()}.
history() ->
    gen_server:call(?NAME, history, ?CALL_MS).

-doc "The newest read's samples, validated now and aggregated; `#{}` before the first read.".
-spec aggregate() -> chryso_metric:aggregate().
aggregate() ->
    gen_server:call(?NAME, aggregate, ?CALL_MS).

-doc """
Take a read now, outside the period, and answer once it is in the ring:
for probes that need a sample at a known moment. The answer is always a
read requested after the call: with a read already out, it is the next one,
started as soon as that one is in.
""".
-spec read_now() -> {pos_integer(), entry()}.
read_now() ->
    gen_server:call(?NAME, read_now, ?CALL_MS).

-doc """
The deadline after the tick due at `At`, read at `Now`, on a schedule of
period `P`: the first point `At + k * P` (k >= 1) after `Now`. Deadlines
stay on the schedule whatever the lateness, so a late tick never moves the
next (never `Now + P`), and ticks missed outright are skipped rather than
fired in a burst. Laws in `prop_metrics_schedule`.
""".
-spec next_tick(At :: integer(), Now :: integer(), P :: pos_integer()) -> integer().
next_tick(At, Now, P) when is_integer(At), is_integer(Now), is_integer(P), P > 0 ->
    At + P * (1 + max(0, (Now - At) div P)).

%% --- telemetry handler ----------------------------------------------------------

-doc false.
-spec handle_event(telemetry:event_name(), map(), map(), atomics:atomics_ref()) -> ok.
handle_event(_Event, #{latency_ms := L}, #{answer := Kind}, Counters) when is_integer(L), L >= 0 ->
    I = index(Kind),
    %% The sum before the count, and neither is ever reset: a reader that
    %% takes the count first finds every counted reply's latency in the sum.
    atomics:add(Counters, length(?KINDS) + I, L),
    atomics:add(Counters, I, 1);
handle_event(_Event, _Measurements, _Metadata, _Counters) ->
    ok.

index(Kind) -> index(Kind, ?KINDS, 1).

index(Kind, [Kind | _], I) -> I;
index(_Kind, [other], I) -> I;
index(Kind, [_ | Rest], I) -> index(Kind, Rest, I + 1).

%% --- server ---------------------------------------------------------------------

-doc false.
-spec init(config()) -> {ok, map()}.
init(#{period_ms := Period, ring := Cap, classes := Classes} = Config) when
    is_integer(Period), Period >= 0, is_integer(Cap), Cap > 0
->
    Counters = atomics:new(2 * length(?KINDS), [{signed, false}]),
    Servers = maps:merge(
        #{snapshot => chryso_pool_port, fleet => chryso_pool_fleet, dispatch => chryso_dispatch},
        maps:get(servers, Config, #{})
    ),
    D = #{
        period => Period,
        window => max(2 * Period, 1),
        classes => Classes,
        servers => Servers,
        counters => Counters,
        %% The totals the last window read, per kind: `{Count, Sum}`.
        taken => [{0, 0} || _ <- ?KINDS],
        ring => chryso_metric_ring:new(Cap),
        reqs => gen_server:reqids_new(),
        read => none,
        %% Callers answered by the read that is out, and callers that
        %% arrived while it was out, who are owed the read after it.
        waiting => [],
        next => []
    },
    case Period of
        0 ->
            {ok, D};
        _ ->
            %% Attached once started: an attach that fails is then this
            %% child's crash, which its own supervisor absorbs, never a
            %% failed start of the pool.
            {ok, D, {continue, attach}}
    end.

-doc false.
-spec handle_continue(attach, map()) -> {noreply, map()}.
handle_continue(attach, #{counters := Counters} = D) ->
    ok = attach(Counters),
    {noreply, tick(now_ms(), D)}.

-doc false.
-spec handle_call(term(), gen_server:from(), map()) -> {reply, term(), map()} | {noreply, map()}.
handle_call(latest, _From, #{ring := R} = D) ->
    {reply, chryso_metric_ring:latest(R), D};
handle_call(history, _From, #{ring := R} = D) ->
    {reply, #{entries => chryso_metric_ring:entries(R), dropped => chryso_metric_ring:dropped(R)},
        D};
handle_call(aggregate, _From, #{ring := R} = D) ->
    Agg =
        case chryso_metric_ring:latest(R) of
            none ->
                #{};
            {_, #{samples := Samples}} ->
                Now = now_ms(),
                chryso_metric:aggregate([chryso_metric:validate(S, Now, any) || S <- Samples])
        end,
    {reply, Agg, D};
handle_call(read_now, From, #{read := none, waiting := W} = D) ->
    {noreply, start_read(call, D#{waiting := [From | W]})};
handle_call(read_now, From, #{next := N} = D) ->
    %% A read is out, requested before this call: the next one answers.
    {noreply, D#{next := [From | N]}};
handle_call(_Other, _From, D) ->
    {reply, {error, unknown_call}, D}.

-doc false.
-spec handle_cast(term(), map()) -> {noreply, map()}.
handle_cast(_Msg, D) ->
    {noreply, D}.

-doc false.
-spec handle_info(term(), map()) -> {noreply, map()}.
handle_info({timeout, _Ref, {tick, At}}, D) ->
    {noreply, tick(At, D)};
handle_info(Msg, #{reqs := Reqs} = D) ->
    case gen_server:check_response(Msg, Reqs, true) of
        {Response, Label, Reqs1} ->
            {noreply, answered(Label, Response, D#{reqs := Reqs1})};
        _NoRequestOrReply ->
            %% Not a read of ours (or one already abandoned).
            {noreply, D}
    end.

-doc false.
-spec terminate(term(), map()) -> ok.
terminate(_Reason, #{period := 0}) ->
    ok;
terminate(_Reason, _D) ->
    _ = telemetry:detach(?HANDLER),
    ok.

%% --- reads ----------------------------------------------------------------------

%% Ticks keep a fixed schedule: each deadline is the last one plus the
%% period, never now plus the period, so a late tick does not push the rest
%% back. Ticks missed outright are skipped (their reads simply do not
%% exist, and the previous read goes stale). The schedule is on the
%% runtime's monotonic clock, the one `erlang:start_timer/4` takes with
%% `{abs, true}`.
tick(At, #{period := P} = D) ->
    Now = now_ms(),
    Next = next_tick(At, Now, P),
    erlang:start_timer(Next, self(), {tick, Next}, [{abs, true}]),
    case D of
        #{read := #{by := call, at := Began}} when Now - Began < P ->
            %% A read asked for outside the schedule, less than a period
            %% ago: it is this period's read, so let it finish. The next
            %% tick finds it old and abandons it if a server never answers.
            D;
        _ ->
            start_read(tick, D)
    end.

%% Any read still out is finished as it stands (its missing answers
%% abandoned and `unreadable`), then three new ones go out. `By` is who
%% asked: the schedule (`tick`) or a caller (`call`).
start_read(By, #{servers := Servers} = D0) ->
    #{waiting := Waiting, next := Next} = D1 = finish(D0),
    %% Whoever arrived during the last read is answered by this one.
    D = D1#{waiting := Next ++ Waiting, next := []},
    Reqs = maps:fold(
        fun(Label, Server, Acc) -> gen_server:send_request(Server, request(Label), Label, Acc) end,
        gen_server:reqids_new(),
        Servers
    ),
    D#{reqs := Reqs, read := #{by => By, at => now_ms(), got => #{}}}.

request(snapshot) -> snapshot;
request(fleet) -> model;
request(dispatch) -> stats.

answered(Label, {reply, Value}, #{read := #{got := Got} = Read} = D) ->
    complete(D#{read := Read#{got := Got#{Label => decode(Label, Value)}}});
answered(Label, {error, _Reason}, #{read := #{got := Got} = Read} = D) ->
    complete(D#{read := Read#{got := Got#{Label => unreadable}}});
answered(_Label, _Response, D) ->
    D.

%% A read with every answer in goes to the ring at once, and a caller who
%% arrived while it was out gets a read of its own.
complete(#{read := #{got := Got}} = D) when map_size(Got) =:= 3 ->
    case finish(D) of
        #{next := []} = Done -> Done;
        Owed -> start_read(call, Owed)
    end;
complete(D) ->
    D.

%% The fleet answers its model, and `chryso_slot_fleet:view/1` is total on
%% one: a crash here is a bug, which crashes the sampler, contained by
%% `chryso_metrics_sup`, never a quiet `unreadable`.
decode(fleet, Model) ->
    chryso_slot_fleet:view(Model);
decode(_Label, Value) when is_map(Value) ->
    Value;
decode(_Label, _Value) ->
    unreadable.

finish(#{read := none} = D) ->
    D;
finish(#{read := #{at := At, got := Got0}, reqs := Reqs, ring := Ring, waiting := Waiting} = D) ->
    %% Every answer that has arrived is used, then what is still out is
    %% abandoned: a late answer is ignored, never counted in a later window.
    Got = drain(Reqs, Got0),
    {Replies, Taken} = reply_samples(D, At),
    In = #{
        classes => maps:get(classes, D),
        snapshot => maps:get(snapshot, Got, unreadable),
        fleet => maps:get(fleet, Got, unreadable),
        dispatch => maps:get(dispatch, Got, unreadable)
    },
    Samples = chryso_pool_metrics:samples(In, At, maps:get(window, D)) ++ Replies,
    Ring1 = chryso_metric_ring:push(#{at => At, samples => Samples}, Ring),
    Latest = chryso_metric_ring:latest(Ring1),
    [gen_server:reply(From, Latest) || From <- Waiting],
    D#{
        read := none,
        reqs := gen_server:reqids_new(),
        ring := Ring1,
        waiting := [],
        taken := Taken
    }.

%% `receive_response/3` with no wait hands over one answer that is already
%% in the mailbox, and abandons the collection only when there is none.
drain(Reqs, Got) ->
    case gen_server:reqids_size(Reqs) of
        0 ->
            Got;
        _ ->
            case gen_server:receive_response(Reqs, 0, true) of
                {{reply, Value}, Label, Rest} -> drain(Rest, Got#{Label => decode(Label, Value)});
                {{error, _Reason}, Label, Rest} -> drain(Rest, Got#{Label => unreadable});
                timeout -> Got;
                no_request -> Got
            end
    end.

%% The window's reply figures and the totals it read. The counters only
%% grow, so a window is the totals now less the totals the last one read:
%% the count is read before the sum, and the handler adds the sum first, so
%% every reply this window counts has its latency in the sum. A sum with no
%% count yet is left for the window that counts it. Marked `detached` when
%% the handler had been detached (then reattached).
reply_samples(#{counters := C, window := W, period := P, taken := Taken} = _D, At) when P > 0 ->
    Attached = attached(C),
    ok =
        case Attached of
            true -> ok;
            false -> attach(C)
        end,
    N = length(?KINDS),
    Windows = [
        begin
            Total = atomics:get(C, I),
            Sum = atomics:get(C, N + I),
            Count = Total - Count0,
            Labels = #{reason => Kind},
            Replies = chryso_metric:new(replies, Labels, count, W, {0, At}, Count),
            case Count of
                0 ->
                    Empty = chryso_metric:invalid(
                        chryso_metric:new(reply_latency, Labels, ms, W, {0, At}, 0), empty
                    ),
                    {[mark(Attached, Replies), mark(Attached, Empty)], {Total, Sum0}};
                _ ->
                    Mean = (Sum - Sum0) / Count,
                    Latency = chryso_metric:new(reply_latency, Labels, ms, W, {0, At}, Mean),
                    {[mark(Attached, Replies), mark(Attached, Latency)], {Total, Sum}}
            end
        end
     || {{I, Kind}, {Count0, Sum0}} <- lists:zip(lists:enumerate(?KINDS), Taken)
    ],
    {lists:append([S || {S, _} <- Windows]), [T || {_, T} <- Windows]};
reply_samples(#{taken := Taken}, _At) ->
    {[], Taken}.

mark(true, S) -> S;
mark(false, S) -> chryso_metric:invalid(S, detached).

%% Attach this sampler's handler, replacing whatever holds its id: a
%% previous incarnation's, which bumps counters that are no longer read.
-spec attach(atomics:atomics_ref()) -> ok.
attach(Counters) ->
    _ = telemetry:detach(?HANDLER),
    ok = telemetry:attach(?HANDLER, ?EVENT, fun ?MODULE:handle_event/4, Counters).

%% Whether the handler attached is the one bumping `Counters`.
-spec attached(atomics:atomics_ref()) -> boolean().
attached(Counters) ->
    lists:any(
        fun(#{id := Id, config := Config}) -> Id =:= ?HANDLER andalso Config =:= Counters end,
        telemetry:list_handlers(?EVENT)
    ).

now_ms() ->
    erlang:monotonic_time(millisecond).

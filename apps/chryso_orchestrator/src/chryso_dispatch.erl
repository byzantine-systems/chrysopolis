-module(chryso_dispatch).
-moduledoc """
The pool dispatcher's process (B6.6 and B6.7): the shell around
`chryso_dispatch_core`, the only process that holds the pool's request
ledgers. It allocates request ids in arrival order, feeds the core one
input at a time, logs each input with the effects it produced, and only
then performs them: replies to callers, publishes, hints and acks through
`chryso_pool_port`, and deadline timers. So every reply leaves after the
ledger transition that caused it is decided and logged (law D3), and
`replay/0` refolds the log through the core to catch a shell acting on its
own.

**Bounded (law D4).** `submit/3` counts the call as offered and takes one
of `max_pending` places in a shared `atomics` counter before anything is
sent. With no place left it answers `{busy, pending}` without a message,
so the dispatcher's mailbox holds at most `max_pending` submits. A place is
given back when the dispatcher replies, whether or not the caller is still
waiting. Every other message the dispatcher receives is its own: at most
one port answer of each kind per slot, one completions read, one routes
read, and one deadline per waiting request.

**Never blocking.** Port commands go out with `gen_server:send_request/4`
and come back as messages; a port that dies answers each as `lost`, which
the core resolves by probing. Routes come from a reader process
(`spawn_monitor`), one at a time, so a slow readiness source never stalls
dispatch.

**Clock.** The core counts milliseconds from an epoch taken at `init`
(monotonic time has an arbitrary origin and may be negative), shared with
callers through `persistent_term`, so a deadline is computed by the caller
before its message is sent and the time it waits in the mailbox counts. A caller that stops waiting (`{error, timeout}`) leaves its request
to the dispatcher, which still settles it and gives its place back; a late
reply to a dead caller is dropped by the runtime.

**Settles (B6.10).** The slot lifecycle's `{settle, K, G}` is answered
only when the core emits `{settled, K, G}`, so the lifecycle commits no
newer generation before every request of the faulted slot has its answer
(law F1). The core's `{settle_read, K, G}` is a completions read sent at
once, whose answer alone may settle the slot, so the ack it decides by was
read after the fault was known. A read that fails settles nothing; the
lifecycle asks again, and its own deadline bounds the wait.

Counters (`stats/0`): `offered` (every call), `pending_refused` (refused
by the bound), `down` (the dispatcher was not running), and the core's
tallies, every reply counted by kind (`answers`), and the oldest waiting
request's age (`oldest_pending_ms`, `none` with none waiting). Law: once
quiet, `offered = pending_refused + down + core offered + stale`.

**Telemetry (B6.11).** Every reply emits `[chryso, dispatch, reply]` with
`#{latency_ms}` from its submit, and `#{answer, class}` as metadata: the
answer's kind and the request's class, never its workload, so whoever
counts the event keeps bounded labels. A handler runs in this process, so
`chryso_metrics` attaches one that only bumps preallocated counters.
""".
-behaviour(gen_server).

-export([start_link/1, submit/3, stats/0, decisions/0, replay/0, deployed_routes/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([config/0]).

-define(NAME, ?MODULE).
%% A caller waits this long past its deadline for the dispatcher's answer.
-define(GRACE_MS, 1000).
%% Counter indexes in the shared atomics array.
-define(PENDING, 1).
-define(OFFERED, 2).
-define(REFUSED, 3).
-define(DOWN, 4).

-doc """
The dispatcher's config: the core's bounds and rate, the caller-side bound,
how often completions and routes are read, and where routes come from.
""".
-type config() :: #{
    slot_max := pos_integer(),
    keep := non_neg_integer(),
    burst := non_neg_integer(),
    window := non_neg_integer(),
    max_pending := pos_integer(),
    drain_ms := pos_integer(),
    routes_ms := pos_integer(),
    routes := fun(() -> [chryso_route:route()]),
    %% Steps the decision log keeps (default 256).
    log_limit => pos_integer()
}.

-type data() :: #{
    core := chryso_dispatch_core:model(),
    counters := atomics:atomics_ref(),
    next_id := pos_integer(),
    callers := #{pos_integer() => gen_server:from()},
    requests := gen_server:request_id_collection(),
    timers := #{pos_integer() => reference()},
    %% Each caller's class and submit time, for the reply's telemetry event.
    submitted := #{pos_integer() => {non_neg_integer(), non_neg_integer()}},
    %% The lifecycle's one waiting settle per slot: its generation and caller.
    settles := #{non_neg_integer() => {pos_integer(), gen_server:from()}},
    reading := boolean(),
    router := none | {pid(), reference()},
    routes := fun(() -> [chryso_route:route()]),
    drain_ms := pos_integer(),
    routes_ms := pos_integer(),
    base := chryso_dispatch_core:model(),
    log := queue:queue({chryso_dispatch_core:input(), [chryso_dispatch_core:effect()]}),
    logged := non_neg_integer(),
    dropped := non_neg_integer(),
    log_limit := pos_integer()
}.

-doc "Start the dispatcher, registered as `chryso_dispatch`.".
-spec start_link(config()) -> gen_server:start_ret().
start_link(Config) ->
    gen_server:start_link({local, ?NAME}, ?MODULE, Config, []).

-doc """
Ask a worker of `Class` to run `Request` within `DeadlineMs`: the answer
(`chryso_dispatch_core:answer()`), `{busy, pending}` when the bound is
reached, or `{error, timeout | down}` when no answer came.
""".
-spec submit(chryso_route:class(), chryso_dispatch_core:request(), pos_integer()) ->
    chryso_dispatch_core:answer() | {busy, pending} | {error, timeout | down}.
submit(Class, #{workload := W, payload := P} = Request, DeadlineMs) when
    is_integer(Class),
    Class >= 0,
    is_integer(W),
    W >= 0,
    is_binary(P),
    is_integer(DeadlineMs),
    DeadlineMs > 0
->
    case persistent_term:get({?MODULE, counters}, none) of
        none ->
            {error, down};
        Counters ->
            atomics:add(Counters, ?OFFERED, 1),
            Max = persistent_term:get({?MODULE, max_pending}),
            case atomics:add_get(Counters, ?PENDING, 1) of
                N when N > Max ->
                    atomics:sub(Counters, ?PENDING, 1),
                    atomics:add(Counters, ?REFUSED, 1),
                    {busy, pending};
                _ ->
                    call(Counters, Class, Request, DeadlineMs)
            end
    end.

call(Counters, Class, Request, DeadlineMs) ->
    Deadline = clock() + DeadlineMs,
    case whereis(?NAME) of
        undefined ->
            %% Not registered: nothing is sent, so the place goes back.
            atomics:sub(Counters, ?PENDING, 1),
            atomics:add(Counters, ?DOWN, 1),
            {error, down};
        Pid ->
            ReqId = gen_server:send_request(Pid, {submit, Class, Request, Deadline}),
            case gen_server:receive_response(ReqId, DeadlineMs + ?GRACE_MS) of
                {reply, Answer} -> Answer;
                timeout -> {error, timeout};
                %% The dispatcher died with the request (or between the
                %% lookup and the send, as a noproc): its place died with the
                %% counter it was taken from.
                {error, _} -> {error, down}
            end
    end.

-doc "The caller-side counters and the core's tallies.".
-spec stats() -> map().
stats() ->
    gen_server:call(?NAME, stats, 5000).

-doc "The logged inputs and the effects each produced, oldest first.".
-spec decisions() -> [{chryso_dispatch_core:input(), [chryso_dispatch_core:effect()]}].
decisions() ->
    gen_server:call(?NAME, decisions, 5000).

-doc "Refold the log through the core: `ok`, or the first step whose effects differ.".
-spec replay() -> ok | {diverged, non_neg_integer()}.
replay() ->
    gen_server:call(?NAME, replay, 5000).

-doc """
The routes `chryso_slots` reports: every slot whose `ready` condition is
true, at the generation it was observed at, with its class from `Classes`
(the pool layout's class per slot, slot 0 first).
""".
-spec deployed_routes([chryso_route:class()]) -> [chryso_route:route()].
deployed_routes(Classes) ->
    lists:append([
        case chryso_slots:describe(K) of
            #{conditions := #{K := Conds}} ->
                case chryso_cond:get(ready, Conds) of
                    #{status := true, observed_generation := G} when is_integer(G), G > 0 ->
                        [#{slot => K, class => Class, generation => G}];
                    _ ->
                        []
                end;
            _ ->
                []
        end
     || {K, Class} <- lists:enumerate(0, Classes)
    ]).

%% --- gen_server ---------------------------------------------------------------

-doc false.
-spec init(config()) -> {ok, data()}.
init(#{max_pending := Max, drain_ms := Drain, routes_ms := RoutesMs, routes := Source} = Config) ->
    Counters = atomics:new(4, [{signed, false}]),
    persistent_term:put({?MODULE, epoch}, erlang:monotonic_time(millisecond)),
    persistent_term:put({?MODULE, max_pending}, Max),
    persistent_term:put({?MODULE, counters}, Counters),
    Core = chryso_dispatch_core:new(
        maps:with([slot_max, keep, burst, window], Config), clock()
    ),
    self() ! drain,
    self() ! read_routes,
    {ok, #{
        core => Core,
        counters => Counters,
        next_id => 1,
        callers => #{},
        requests => gen_server:reqids_new(),
        timers => #{},
        submitted => #{},
        settles => #{},
        reading => false,
        router => none,
        routes => Source,
        drain_ms => Drain,
        routes_ms => RoutesMs,
        base => Core,
        log => queue:new(),
        logged => 0,
        dropped => 0,
        log_limit => maps:get(log_limit, Config, 256)
    }}.

-doc false.
-spec handle_call(term(), gen_server:from(), data()) ->
    {reply, term(), data()} | {noreply, data()}.
handle_call({submit, Class, Request, Deadline}, From, #{next_id := Id, callers := C} = D) ->
    #{submitted := Sub} = D,
    D1 = D#{
        next_id := Id + 1, callers := C#{Id => From}, submitted := Sub#{Id => {Class, clock()}}
    },
    {noreply, feed({submit, Id, Class, Request, Deadline, clock()}, D1)};
handle_call({Kind, K, G}, _From, D) when
    (Kind =:= drain orelse Kind =:= abandon), is_integer(K), K >= 0, is_integer(G), G > 0
->
    %% From the slot lifecycle: drain slot K at G, or, past the drain's
    %% deadline, abandon what it holds there.
    {reply, ok, feed({Kind, K, G}, D)};
handle_call({settle, K, G}, From, #{settles := Settles} = D) when
    is_integer(K), K >= 0, is_integer(G), G > 0
->
    %% From the slot lifecycle: K faulted at G. Answered once settled. One
    %% waiter per slot: a repeat replaces the caller it repeats (that one has
    %% passed its deadline), and a newer generation supersedes an older one,
    %% so a settle that never completes holds nothing for long.
    {noreply, feed({settle, K, G}, D#{settles := Settles#{K => {G, From}}})};
handle_call(stats, _From, #{counters := Counters, core := Core} = D) ->
    Stats = (chryso_dispatch_core:stats(Core, clock()))#{
        offered => atomics:get(Counters, ?OFFERED),
        pending => atomics:get(Counters, ?PENDING),
        pending_refused => atomics:get(Counters, ?REFUSED),
        down => atomics:get(Counters, ?DOWN)
    },
    {reply, Stats, D};
handle_call(decisions, _From, #{log := Log} = D) ->
    {reply, queue:to_list(Log), D};
handle_call(replay, _From, #{base := Base, log := Log} = D) ->
    {Inputs, Logged} = lists:unzip(queue:to_list(Log)),
    {Replayed, _} = chryso_dispatch_core:replay(Base, Inputs),
    {reply, first_difference(Logged, Replayed, 0), D};
handle_call(_Other, _From, D) ->
    {reply, {error, unknown_call}, D}.

-doc false.
-spec handle_cast(term(), data()) -> {noreply, data()}.
handle_cast(_Msg, D) ->
    {noreply, D}.

-doc false.
-spec handle_info(term(), data()) -> {noreply, data()}.
handle_info(drain, #{drain_ms := Ms} = D) ->
    erlang:send_after(Ms, self(), drain),
    D1 = feed({tick, clock()}, D),
    {noreply, read_completions(D1)};
handle_info(read_routes, #{routes_ms := Ms, router := none, routes := Source} = D) ->
    erlang:send_after(Ms, self(), read_routes),
    Self = self(),
    Reader = spawn_monitor(fun() -> Self ! {routes, self(), Source()} end),
    {noreply, D#{router := Reader}};
handle_info(read_routes, #{routes_ms := Ms} = D) ->
    %% The last read is still out: skip this one.
    erlang:send_after(Ms, self(), read_routes),
    {noreply, D};
handle_info({routes, Pid, Routes}, #{router := {Pid, Mon}} = D) ->
    demonitor(Mon, [flush]),
    {noreply, feed({routes, Routes}, D#{router := none})};
handle_info({'DOWN', Mon, process, Pid, _}, #{router := {Pid, Mon}} = D) ->
    %% The reader died without an answer: try again on the next tick.
    {noreply, D#{router := none}};
handle_info({timeout, Ref, {deadline, Id}}, #{timers := T} = D) ->
    case T of
        #{Id := Ref} -> {noreply, feed({deadline, Id, clock()}, D#{timers := maps:remove(Id, T)})};
        #{} -> {noreply, D}
    end;
handle_info(Msg, #{requests := Rs} = D) ->
    case gen_server:check_response(Msg, Rs, true) of
        {Response, Label, Rest} ->
            {noreply, answered(Label, Response, D#{requests := Rest})};
        _ ->
            {noreply, D}
    end.

%% --- feeding the core and performing its effects ---------------------------------

answered(completions, {reply, Windows}, D) when is_map(Windows) ->
    D1 = lists:foldl(
        fun(K, Acc) -> feed({window, K, maps:get(K, Windows)}, Acc) end,
        D,
        lists:sort(maps:keys(Windows))
    ),
    D1#{reading := false};
answered(completions, _Error, D) ->
    D#{reading := false};
answered({published, K, G, Id}, Response, D) ->
    feed({published, K, G, Id, port_answer(Response)}, D);
answered({probed, K, G}, Response, D) ->
    feed({probed, K, G, port_answer(Response)}, D);
answered({acked, K, G}, Response, D) ->
    feed({acked, K, G, port_answer(Response)}, D);
answered({settle_read, K, G}, {reply, Windows}, D) when is_map(Windows) ->
    feed({settle_window, K, G, maps:get(K, Windows, none)}, D);
answered({settle_read, _K, _G}, _Error, D) ->
    D;
answered({drained, _K, _G}, _Response, D) ->
    %% The fleet admitted or refused the notice; a lost one leaves the slot
    %% draining until its deadline fences it, which is the failure path.
    D.

%% A port that died answers every command as lost.
port_answer({reply, Answer}) -> Answer;
port_answer({error, _}) -> lost.

%% One input: step the core, log the step, then perform its effects.
feed(Input, #{core := Core} = D) ->
    {Effects, Core1} = chryso_dispatch_core:step(Input, Core),
    D1 = log(Input, Effects, D#{core := Core1}),
    lists:foldl(fun perform/2, D1, Effects).

log(Input, Effects, #{log := Q, logged := N, log_limit := Limit} = D) when N < Limit ->
    D#{log := queue:in({Input, Effects}, Q), logged := N + 1};
log(Input, Effects, #{log := Q, base := Base, dropped := Dropped} = D) ->
    {{value, {Oldest, _}}, Q1} = queue:out(Q),
    {_, Base1} = chryso_dispatch_core:step(Oldest, Base),
    D#{log := queue:in({Input, Effects}, Q1), base := Base1, dropped := Dropped + 1}.

perform({reply, Id, Answer}, #{callers := C, counters := Counters, timers := T} = D) ->
    case maps:take(Id, C) of
        {From, C1} ->
            gen_server:reply(From, Answer),
            atomics:sub(Counters, ?PENDING, 1),
            cancel_timer(maps:get(Id, T, none)),
            D1 = replied(Id, Answer, D),
            D1#{callers := C1, timers := maps:remove(Id, T)};
        error ->
            D
    end;
perform({publish, K, G, #{id := Id} = Entry}, D) ->
    send(chryso_pool_port:publish_request(K, G, Entry), {published, K, G, Id}, D);
perform({hint, K, G}, D) ->
    send(chryso_pool_port:hint_request(K, G), {probed, K, G}, D);
perform({ack, K, G, Seq}, D) ->
    send(chryso_pool_port:ack_request(K, G, Seq), {acked, K, G}, D);
perform({drained, K, G}, D) ->
    %% The drain's gate opened: tell the slot lifecycle, without waiting.
    send({chryso_pool_fleet, {intent, {drain_complete, K, G}}}, {drained, K, G}, D);
perform({settle_read, K, G}, D) ->
    send(chryso_pool_port:completions_request(), {settle_read, K, G}, D);
perform({settled, K, G}, #{settles := Settles} = D) ->
    case Settles of
        #{K := {G, From}} ->
            gen_server:reply(From, ok),
            D#{settles := maps:remove(K, Settles)};
        #{} ->
            D
    end;
perform({deadline, Id, At}, #{timers := T} = D) ->
    Epoch = persistent_term:get({?MODULE, epoch}),
    Ref = erlang:start_timer(At + Epoch, self(), {deadline, Id}, [{abs, true}]),
    D#{timers := T#{Id => Ref}}.

%% One telemetry event per reply: its latency from the submit, with the
%% answer's kind and the class as metadata, never the workload (law M7).
replied(Id, Answer, #{submitted := Sub} = D) ->
    case maps:take(Id, Sub) of
        {{Class, At}, Sub1} ->
            telemetry:execute(
                [chryso, dispatch, reply],
                #{latency_ms => max(clock() - At, 0)},
                #{answer => answer_kind(Answer), class => Class}
            ),
            D#{submitted := Sub1};
        error ->
            D
    end.

answer_kind(A) when is_atom(A) -> A;
answer_kind(A) when is_tuple(A) -> element(1, A).

send({Server, Request}, Label, #{requests := Rs} = D) ->
    D#{requests := gen_server:send_request(Server, Request, Label, Rs)}.

read_completions(#{reading := true} = D) ->
    D;
read_completions(D) ->
    send(chryso_pool_port:completions_request(), completions, D#{reading := true}).

cancel_timer(none) ->
    ok;
cancel_timer(Ref) ->
    _ = erlang:cancel_timer(Ref, [{async, true}, {info, false}]),
    ok.

first_difference([], [], _N) -> ok;
first_difference([E | Es], [E | Rs], N) -> first_difference(Es, Rs, N + 1);
first_difference(_, _, N) -> {diverged, N}.

%% Milliseconds since the dispatcher's epoch, never negative.
clock() ->
    max(0, erlang:monotonic_time(millisecond) - persistent_term:get({?MODULE, epoch})).

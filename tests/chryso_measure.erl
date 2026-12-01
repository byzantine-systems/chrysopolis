-module(chryso_measure).
-moduledoc """
Measurement probes for the native worker pool (B6.11). Each prints one
framed run, `MEASURE.<TAG>`, whose records follow schema `chryso.trace/1`
(the table in `tools/testbed/src/chryso_testbed/measure.py`): every record
names its metric, workload, offered load, timer source, source generation,
validity and reason, and its unit, and carries integers only (frames have
no floats; durations are integer microseconds or milliseconds as `unit`
says).

Three record kinds:

- `sample`: one measured value (`value`, or `none` when invalid);
- `summary`: nearest-rank figures over a series (`count`, `min`, `p50`,
  `p90`, `p99`, `max`, rank r of n being the sample at index
  ceil(r * n / 1000) - 1 of the sorted series, as `measure.h` defines it),
  with `invalid` samples counted and `warmup` ones discarded; a series with
  no valid sample is `valid=false`, `reason=empty`, never zeros;
- `window`: the dispatcher's counters over one 100 ms window of a rate step.

Timing follows the plan's measurement rules. Every interval is taken from
`erlang:monotonic_time/1`. Periodic ticks follow a fixed schedule of
absolute deadlines (`erlang:start_timer/4` with `{abs, true}`, each deadline
the last plus the period, never now plus the period), so a late tick does
not move the next (nowayos's budget probe). A tick that arrives before its
deadline is `invalid(early)`, never a negative or a clamped zero; a tick
later than a whole period counts the deadlines it passed as `missed`.
Warm-up iterations are discarded and counted (Genode's timer_rate test).

Under QEMU's TCG every figure is the emulator's, not hardware's: the
testbed records them and judges only their validity and accounting.

Probes may call kernel, stdlib, `apps/chryso_core` and, through
`chryso_orch`, `apps/chryso_orchestrator` (`chryso_test`'s header).
""".
-include("orchestrator_abi.hrl").

-export([lifecycle/4, service/4, rate_step/5, tick_jitter/4, clock_cost/3]).

-define(SCHEMA, "chryso.trace/1").
-define(ECHO, <<"measure">>).
-define(WINDOW_MS, 100).
-define(READY_POLLS, 3000).
-define(POLL_MS, 20).

%% --- common ---------------------------------------------------------------------

ensure_pool({Small, Large}, ChildBase, Extra) ->
    ok = chryso_orch:ensure(
        [
            {pool, on},
            {pool_layout, {Small, Large, ChildBase}},
            {start_deadline_ms, 60000},
            {pool_resync_ms, 200},
            %% The same sampler period for every probe: the application
            %% keeps the settings of whichever probe started it.
            {pool_metrics_ms, ?WINDOW_MS}
        ] ++ Extra
    ).

%% The fields every record carries, in schema order.
base(Metric, Workload, Offered, Source, Gen, Valid, Reason, Unit) ->
    [
        {schema, ?SCHEMA},
        {metric, Metric},
        {workload, Workload},
        {offered, Offered},
        {source, Source},
        {gen, Gen},
        {valid, Valid},
        {reason, Reason},
        {unit, Unit}
    ].

now_us() -> erlang:monotonic_time(microsecond).
now_ms() -> erlang:monotonic_time(millisecond).

%% A summary record over Values (valid samples), with Invalid counted and
%% Warmup discarded ones noted.
summary(Metric, Workload, Offered, Source, Unit, Values, Invalid, Warmup, Extra) ->
    case lists:sort(Values) of
        [] ->
            {summary,
                base(Metric, Workload, Offered, Source, 0, false, empty, Unit) ++
                    [
                        {count, 0},
                        {min, none},
                        {p50, none},
                        {p90, none},
                        {p99, none},
                        {max, none},
                        {invalid, Invalid},
                        {warmup, Warmup}
                    ] ++ Extra};
        Sorted ->
            N = length(Sorted),
            {summary,
                base(Metric, Workload, Offered, Source, 0, true, none, Unit) ++
                    [
                        {count, N},
                        {min, rank(Sorted, N, 1)},
                        {p50, rank(Sorted, N, 500)},
                        {p90, rank(Sorted, N, 900)},
                        {p99, rank(Sorted, N, 990)},
                        {max, rank(Sorted, N, 1000)},
                        {invalid, Invalid},
                        {warmup, Warmup}
                    ] ++ Extra}
    end.

%% Nearest rank in per mille, as measure.h: the sample at index
%% ceil(R * N / 1000) - 1 of the sorted series.
rank(Sorted, N, R) ->
    lists:nth((R * N + 999) div 1000, Sorted).

run(Tag, Records) ->
    chryso_test:emit_run("MEASURE." ++ string:uppercase(atom_to_list(Tag)), Records, 0).

%% Waits until slot K's lifecycle phase is Want, or the bound passes.
await_phase(K, Want) -> await_phase(K, Want, ?READY_POLLS).

await_phase(_K, _Want, 0) ->
    timeout;
await_phase(K, Want, Left) ->
    case chryso_slots:fleet() of
        #{K := #{phase := Want}} ->
            ok;
        _ ->
            timer:sleep(?POLL_MS),
            await_phase(K, Want, Left - 1)
    end.

%% Waits until the dispatcher routes class 0 to slot K (an echo answers).
await_served(Class) -> await_served(Class, 100).

await_served(_Class, 0) ->
    timeout;
await_served(Class, Left) ->
    case chryso_dispatch:submit(Class, echo(), 2000) of
        {ok, ?ECHO} ->
            ok;
        _ ->
            timer:sleep(100),
            await_served(Class, Left - 1)
    end.

echo() -> #{workload => ?CHRYSO_NATIVE_WORKLOAD_ECHO, payload => ?ECHO}.

work(echo) -> {echo(), 0};
work(checksum) -> {#{workload => ?CHRYSO_NATIVE_WORKLOAD_CHECKSUM, payload => ?ECHO}, 0};
work({spin, C}) -> {#{workload => ?CHRYSO_NATIVE_WORKLOAD_SPIN, payload => <<C:32/little>>}, C}.

workload_name(echo) -> echo;
workload_name(checksum) -> checksum;
workload_name({spin, C}) -> "spin" ++ integer_to_list(C).

%% An answer's kind, from the closed set the dispatcher answers with.
kind({ok, _}) -> ok;
kind({error, timeout}) -> no_answer;
kind({error, _}) -> error;
kind({failed, _, _}) -> failed;
kind({Tag, _}) when is_atom(Tag) -> Tag;
kind(Tag) when is_atom(Tag) -> Tag.

%% --- lifecycle: start to ready, and drain ----------------------------------------

-doc """
Print `MEASURE.<TAG>`: `Rounds` assign-ready-release cycles per class on a
pool of `Small` small and `Large` large slots whose slot 0 is Root child
`ChildBase`. Each ready gives a `start_to_ready` sample read from the
sampler (`chryso_metrics`, the life's own ready minus start) beside the
probe's own assign-to-ready time (`probe_ms`), and each release a `drain`
sample (release to unassigned), idle except in the last round, which
releases with a spin in flight. A slot that never becomes ready gives an
invalid sample (`not_ready`), never a figure.
""".
-spec lifecycle(atom(), {non_neg_integer(), non_neg_integer()}, non_neg_integer(), pos_integer()) ->
    ok.
lifecycle(Tag, {Small, Large} = Layout, ChildBase, Rounds) ->
    ensure_pool(Layout, ChildBase, []),
    Classes = [C || {C, Count} <- [{0, Small}, {1, Large}], Count > 0],
    Cycles = [{Class, R} || Class <- Classes, R <- lists:seq(1, Rounds)],
    Records = lists:append([
        cycle(Class, 9000 + Class * 100 + R, R =:= Rounds)
     || {Class, R} <- Cycles
    ]),
    run(Tag, Records).

cycle(Class, Ref, Busy) ->
    T0 = now_ms(),
    case chryso_slots:assign(Ref, Class) of
        {assigned, K} ->
            Ready = await_phase(K, ready),
            T1 = now_ms(),
            Start = start_sample(K, Class, Ready, T1 - T0),
            ok = slow_start(K, T1 - T0),
            Spin =
                case Busy andalso Ready =:= ok andalso await_served(Class) =:= ok of
                    true -> spawn_spin(Class, 512);
                    false -> none
                end,
            %% The fleet refuses a release of a slot that never became
            %% ready: that drain is `not_ready`, never a crash of the probe.
            Released = chryso_slots:release(Ref),
            T2 = now_ms(),
            {Drained, Trail} =
                case Released of
                    {released, _} -> phase_trail(K, unassigned, T2);
                    _Refused -> {refused, []}
                end,
            T3 = now_ms(),
            ok = slow_drain(K, T3 - T2, Trail),
            stop_spin(Spin),
            DrainWorkload =
                case Spin of
                    none -> idle;
                    _ -> spin512
                end,
            DrainValid = Drained =:= ok,
            Drain =
                {sample,
                    base(
                        drain,
                        DrainWorkload,
                        0,
                        erts,
                        slot_gen(K),
                        DrainValid,
                        reason_of(DrainValid, drain_reason(Drained)),
                        ms
                    ) ++
                        [
                            {class, Class},
                            {slot, K},
                            {value, value_of(DrainValid, T3 - T2)},
                            {probe_ms, none}
                        ]},
            [Start, Drain];
        _NotAssigned ->
            [
                {sample,
                    base(start_to_ready, none, 0, sampler, 0, false, not_ready, ms) ++
                        [{class, Class}, {slot, none}, {value, none}, {probe_ms, none}]}
            ]
    end.

%% A start that takes this long is not the pool's ordinary start (about 1 to
%% 3 s under TCG): print the lifecycle's own view of the slot, for whoever
%% reads the console, since the trace schema has no field for it.
-define(SLOW_START_MS, 10000).
%% A drain or a service submit this slow prints its evidence too: the
%% phases a drain passed and when, and the pool as a slow submit left it.
-define(SLOW_MS, 10000).

slow_start(K, Ms) when Ms >= ?SLOW_START_MS ->
    View =
        case chryso_slots:fleet() of
            #{K := V} -> V;
            Other -> Other
        end,
    chryso_test:emit("MEASURE_SLOW_START", #{slot => K, ms => Ms, view => View});
slow_start(_K, _Ms) ->
    ok.

%% Waits like await_phase/2, recording each phase slot K passes and the ms
%% since Since when it was first seen, so a slow drain shows where it waited:
%% a long `draining` then `stopping` is the drain deadline's fence, a long
%% `stopping` a slow stop.
phase_trail(K, Want, Since) -> phase_trail(K, Want, Since, ?READY_POLLS, []).

phase_trail(_K, _Want, _Since, 0, Trail) ->
    {timeout, lists:reverse(Trail)};
phase_trail(K, Want, Since, Left, Trail) ->
    Phase =
        case chryso_slots:fleet() of
            #{K := #{phase := P}} -> P;
            _ -> unknown
        end,
    Trail1 =
        case Trail of
            [{Phase, _} | _] -> Trail;
            _ -> [{Phase, now_ms() - Since} | Trail]
        end,
    case Phase of
        Want ->
            {ok, lists:reverse(Trail1)};
        _ ->
            timer:sleep(?POLL_MS),
            phase_trail(K, Want, Since, Left - 1, Trail1)
    end.

slow_drain(K, Ms, Trail) when Ms >= ?SLOW_MS ->
    chryso_test:emit("MEASURE_SLOW_DRAIN", #{slot => K, ms => Ms, trail => Trail});
slow_drain(_K, _Ms, _Trail) ->
    ok.

%% A submit that took ?SLOW_MS or more: its answer, what the dispatcher
%% holds per slot and how the fleet stands, read right after it answered.
slow_service(W, Us, Answer, Before, Pool, Timeline) when Us >= ?SLOW_MS * 1000 ->
    Stats = chryso_dispatch:stats(),
    After = pool_counters(Pool),
    %% The slots whose worker counters moved across the slow submit, and
    %% whether the port's scan tick hints them (only slots it committed).
    Moved =
        #{K => {maps:get(K, Before, none), C} || K := C <- After, maps:get(K, Before, none) =/= C},
    Port =
        case port_stats(2000) of
            #{} = P -> maps:with([committed, hints, hinted, idle], P);
            Unanswered -> Unanswered
        end,
    Phases =
        case chryso_slots:fleet() of
            #{} = Fleet -> #{K => maps:get(phase, V, none) || K := V <- Fleet};
            Other -> Other
        end,
    chryso_test:emit("MEASURE_SLOW_SERVICE", #{
        workload => workload_name(W),
        ms => Us div 1000,
        answer => Answer,
        pending => maps:get(per_slot, Stats, #{}),
        in_flight => maps:get(in_flight, Stats, #{}),
        phases => Phases,
        moved => Moved,
        port => Port,
        timeline => Timeline
    });
slow_service(_W, _Us, _Answer, _Before, _Pool, _Timeline) ->
    ok.

%% A watcher across one timed submit: every 250 ms it reads every slot's
%% worker counters and times one port `stats` call (bounded at 200 ms), and
%% keeps a sample only when something changed. Its own sample times show
%% whether the BEAM itself stalled: a gap far over 250 ms between samples
%% means the watcher could not run either (W23).
%%
%% Off unless `persistent_term:put({chryso_measure, watch}, true)` was set
%% from the shell: its device reads block the BEAM, so it inflates the very
%% figures a baseline records. It is for diagnosis (W23, W26).
watch(Pool) ->
    case persistent_term:get({chryso_measure, watch}, false) of
        true ->
            T0 = now_ms(),
            spawn(fun() -> watch_loop(Pool, T0, T0, none, []) end);
        _ ->
            none
    end.

watch_loop(Pool, T0, Last, Prev, Acc) ->
    receive
        {stop, From} -> From ! {timeline, self(), lists:reverse(Acc)}
    after 250 ->
        Now = now_ms(),
        Counters = pool_counters(Pool),
        P0 = now_ms(),
        %% The port's hint counters and the slots its scan targets, with how
        %% long it took to answer: with its queue bounded (S39) 2 s is ample.
        Port =
            case port_stats(2000) of
                #{} = St ->
                    {
                        now_ms() - P0,
                        maps:with([hints, hinted, idle], St),
                        maps:get(0, maps:get(committed, St), none),
                        maps:get(0, maps:get(seen, St, #{}), none)
                    };
                Unanswered ->
                    Unanswered
            end,
        Gap = Now - Last,
        %% What the port and the dispatcher are doing, read from the process
        %% itself (never through a call it would have to answer).
        Busy = [{Name, proc(Name)} || Name <- [chryso_pool_port, chryso_dispatch]],
        Moved = #{K => C || K := C <- Counters, C =/= {0, 0, 0, 0}},
        Seen = {Moved, Port =:= timeout, Busy},
        Acc1 =
            case Seen =/= Prev orelse Gap > 1000 of
                true -> [{Now - T0, gap, Gap, port, Port, Moved, Busy} | Acc];
                false -> Acc
            end,
        watch_loop(Pool, T0, Now, Seen, Acc1)
    end.

proc(Name) ->
    case whereis(Name) of
        undefined ->
            gone;
        Pid ->
            case erlang:process_info(Pid, [message_queue_len, current_stacktrace]) of
                [{message_queue_len, Q}, {current_stacktrace, Stack}] ->
                    {Q, [{M, F, A} || {M, F, A, _} <- lists:sublist(Stack, 4)]};
                undefined ->
                    gone
            end
    end.

stop_watch(none) ->
    off;
stop_watch(Pid) ->
    Pid ! {stop, self()},
    receive
        {timeline, Pid, T} -> T
    after 5000 -> watcher_lost
    end.

%% The port's stats within Timeout ms, through the request API (the erlang
%% skill's gen-server reference, section 6): its documented results are
%% matched, never an exit caught. `timeout` abandons the request, so a late
%% reply is dropped; `gone` is a port not registered or one that died with
%% the request.
port_stats(Timeout) ->
    case whereis(chryso_pool_port) of
        undefined ->
            gone;
        Pid ->
            case gen_statem:receive_response(gen_statem:send_request(Pid, stats), Timeout) of
                {reply, #{} = Stats} -> Stats;
                timeout -> timeout;
                {error, {_Reason, _ServerRef}} -> gone
            end
    end.

%% Every slot's worker counters, {accepted, completed, queue depth, request
%% ack}, from one read of the pool device; empty when it cannot be read.
pool_counters(Pool) ->
    case {chryso_pool_files:read_pool(), chryso_pool_files:read_root()} of
        {{ok, P}, {ok, R}} ->
            maps:from_list([
                {K, {A, C, Q, Ack}}
             || #{
                    slot := K,
                    stats := #{accepted := A, completed := C, queue_depth := Q, request_ack := Ack}
                } <- chryso_pool_page:slots(P, R, Pool)
            ]);
        _ ->
            #{}
    end.

%% The sampler's start_to_ready sample for slot K, read now.
start_sample(K, Class, Ready, ProbeMs) ->
    {_, #{samples := Samples}} = chryso_metrics:read_now(),
    Mine = [
        S
     || S <- Samples,
        chryso_metric:metric(S) =:= start_to_ready,
        maps:get(slot, chryso_metric:labels(S), none) =:= K
    ],
    {Valid, Reason, Value, Gen} =
        case {Ready, Mine} of
            {ok, [S]} ->
                {
                    chryso_metric:valid(S),
                    chryso_metric:reason(S),
                    chryso_metric:value(S),
                    chryso_metric:generation(S)
                };
            {ok, []} ->
                {false, unknown_source, none, 0};
            {timeout, _} ->
                {false, not_ready, none, 0}
        end,
    {sample,
        base(start_to_ready, none, 0, sampler, Gen, Valid, Reason, ms) ++
            [{class, Class}, {slot, K}, {value, Value}, {probe_ms, ProbeMs}]}.

slot_gen(K) ->
    case chryso_slots:fleet() of
        #{K := #{gen := G}} -> G;
        _ -> 0
    end.

drain_reason(refused) -> not_ready;
drain_reason(_Timeout) -> timeout.

reason_of(true, _Why) -> none;
reason_of(false, Why) -> Why.

value_of(true, V) -> V;
value_of(false, _V) -> none.

spawn_spin(Class, Chunks) ->
    {Req, _} = work({spin, Chunks}),
    spawn(fun() -> _ = chryso_dispatch:submit(Class, Req, 60000) end).

stop_spin(none) -> ok;
stop_spin(Pid) -> exit(Pid, kill).

%% --- service time -----------------------------------------------------------------

-doc """
Print `MEASURE.<TAG>`: one `summary` of submit-to-answer time in
microseconds per workload (echo, checksum, and spins of 16, 128 and 512
chunks), each over `N` sequential submits to one ready small slot after 4
discarded warm-up submits. A submit answered other than `ok` is an invalid
sample, counted in `invalid` and by kind in `answers`.
""".
-spec service(atom(), {non_neg_integer(), non_neg_integer()}, non_neg_integer(), pos_integer()) ->
    ok.
service(Tag, Layout, ChildBase, N) ->
    ensure_pool(Layout, ChildBase, []),
    Ref = 9500,
    Records =
        case chryso_slots:assign(Ref, 0) of
            {assigned, K} ->
                Ready = await_phase(K, ready),
                Served = Ready =:= ok andalso await_served(0) =:= ok,
                {Small, Large} = Layout,
                Pool = #{
                    classes => lists:duplicate(Small, 0) ++ lists:duplicate(Large, 1),
                    child_base => ChildBase
                },
                Rs = [
                    series(W, N, Served, Pool)
                 || W <- [echo, checksum, {spin, 16}, {spin, 128}, {spin, 512}]
                ],
                _ = chryso_slots:release(Ref),
                Rs;
            _NotAssigned ->
                [summary(service, none, 0, erts, us, [], 0, 0, [{answers, "none"}])]
        end,
    run(Tag, Records).

series(W, N, false, _Pool) ->
    summary(service, workload_name(W), 0, erts, us, [], N, 0, [{answers, "none"}]);
series(W, N, true, Pool) ->
    {Req, _} = work(W),
    Warmup = 4,
    [_ = chryso_dispatch:submit(0, Req, 30000) || _ <- lists:seq(1, Warmup)],
    Timed = [
        begin
            %% Each slot's counters before the timed interval, so a slow
            %% answer can be traced to the slot whose work moved (W23).
            Before = pool_counters(Pool),
            Watch = watch(Pool),
            T0 = now_us(),
            A = chryso_dispatch:submit(0, Req, 30000),
            Us = now_us() - T0,
            Timeline = stop_watch(Watch),
            ok = slow_service(W, Us, kind(A), Before, Pool, Timeline),
            {kind(A), Us}
        end
     || _ <- lists:seq(1, N)
    ],
    Ok = [T || {ok, T} <- Timed],
    Kinds = lists:usort([K || {K, _} <- Timed, K =/= ok]),
    Answers = lists:flatten(lists:join(",", [atom_to_list(K) || K <- Kinds])),
    summary(service, workload_name(W), 0, erts, us, Ok, N - length(Ok), Warmup, [
        {answers,
            case Answers of
                [] -> "none";
                _ -> Answers
            end}
    ]).

%% --- rate step --------------------------------------------------------------------

-doc """
Print `MEASURE.<TAG>`: for each rate in `Rates` (submits per second), an
in-guest generator offers echoes to class 0 on a fixed schedule for
`StepMs`, each submit from its own process so a slow answer never holds the
schedule back. Every 100 ms (absolute deadlines) one `window` record gives
the dispatcher's counters since the step began: offered, admitted, the four
rejections, pending, in flight, terminal answers, retries, the oldest
pending age, and whether the sampler's latest read conserves
`offered = admitted + rejected` (`sampler`). After each step the probe
waits up to 5 s for pending work to drain, and a `summary` gives the
step's answer latency in microseconds.
""".
-spec rate_step(
    atom(),
    {non_neg_integer(), non_neg_integer()},
    non_neg_integer(),
    [pos_integer()],
    pos_integer()
) ->
    ok.
rate_step(Tag, Layout, ChildBase, Rates, StepMs) ->
    ensure_pool(Layout, ChildBase, []),
    Refs = [9700, 9701],
    Slots = [element(2, chryso_slots:assign(R, 0)) || R <- Refs],
    Ready = lists:all(fun(K) -> is_integer(K) andalso await_phase(K, ready) =:= ok end, Slots),
    Served = Ready andalso await_served(0) =:= ok,
    Records =
        case Served of
            true -> lists:append([step(Rate, StepMs) || Rate <- Rates]);
            false -> [summary(answer_latency, echo, 0, erts, us, [], 0, 0, [{sent, 0}])]
        end,
    [_ = chryso_slots:release(R) || R <- Refs],
    run(Tag, Records).

step(Rate, StepMs) ->
    Base = counters(chryso_dispatch:stats()),
    Self = self(),
    Start = now_ms(),
    Gen = spawn_link(fun() -> generate(Self, Rate, Start, Start + StepMs, 0) end),
    Windows = windows(Rate, Base, Start, Start + ?WINDOW_MS, Start + StepMs, []),
    receive
        {generated, Gen, Sent} -> ok
    end,
    Latencies = collect(Sent, now_ms() + 5000, []),
    Ok = [L || {ok, L} <- Latencies],
    Windows ++
        [
            summary(answer_latency, echo, Rate, erts, us, Ok, length(Latencies) - length(Ok), 0, [
                {sent, Sent}
            ])
        ].

%% Offers one echo per period on a fixed schedule until End; each submitter
%% reports its answer and latency to Parent.
generate(Parent, Rate, Start, End, Sent) when Start + (Sent * 1000) div Rate >= End ->
    Parent ! {generated, self(), Sent};
generate(Parent, Rate, Start, End, Sent) ->
    %% Submit `Sent` is due at the start plus `Sent / Rate` seconds, from
    %% the count each time, so a rate that does not divide 1000 keeps its
    %% mean and no rounding accumulates.
    Next = Start + (Sent * 1000) div Rate,
    erlang:start_timer(Next, self(), offer, [{abs, true}]),
    receive
        {timeout, _, offer} -> ok
    end,
    spawn(fun() ->
        T0 = now_us(),
        A = chryso_dispatch:submit(0, echo(), 2000),
        Parent ! {answered, kind(A), now_us() - T0}
    end),
    generate(Parent, Rate, Start, End, Sent + 1).

windows(_Rate, _Base, _Start, At, End, Acc) when At > End ->
    lists:reverse(Acc);
windows(Rate, Base, Start, At, End, Acc) ->
    erlang:start_timer(At, self(), window, [{abs, true}]),
    receive
        {timeout, _, window} -> ok
    end,
    Stats = chryso_dispatch:stats(),
    Now = counters(Stats),
    D = #{K => V - maps:get(K, Base) || K := V <- Now},
    Sampler = sampler_conserved(),
    W =
        {window,
            base(rate_window, echo, Rate, erts, 0, true, none, count) ++
                [
                    {t, At - Start},
                    {offered_n, maps:get(offered, D)},
                    {admitted, maps:get(admitted, D)},
                    {rej_rate, maps:get(rate, D)},
                    {rej_noslot, maps:get(noslot, D)},
                    {rej_full, maps:get(full, D)},
                    {rej_expired, maps:get(expired, D)},
                    {pending, lists:sum(maps:values(maps:get(per_slot, Stats, #{})))},
                    {in_flight, lists:sum(maps:values(maps:get(in_flight, Stats, #{})))},
                    {terminal, maps:get(terminal, D)},
                    {retries, maps:get(retries, D)},
                    {oldest, maps:get(oldest_pending_ms, Stats, none)},
                    {sampler, Sampler}
                ]},
    windows(Rate, Base, Start, At + ?WINDOW_MS, End, [W | Acc]).

%% The cumulative counters a window subtracts: the gate's tallies and the
%% answers by kind, counted apart (law M6).
counters(#{core := T} = Stats) ->
    Answers = maps:get(answers, Stats, #{}),
    Terminal = lists:sum([
        maps:get(K, Answers, 0)
     || K <- [ok, failed, expired, cancelled, unknown, retry]
    ]),
    (maps:with([offered, admitted, rate, noslot, full, expired], T))#{
        terminal => Terminal, retries => maps:get(retry, Answers, 0)
    }.

%% Whether the sampler's newest read holds offered = admitted + rejected:
%% `true`, `false`, or `unreadable` when its dispatcher figures were.
sampler_conserved() ->
    case chryso_metrics:latest() of
        none ->
            unreadable;
        {_, #{samples := Samples}} ->
            Figure = fun(Metric, Labels) ->
                [
                    chryso_metric:value(S)
                 || S <- Samples,
                    chryso_metric:metric(S) =:= Metric,
                    chryso_metric:labels(S) =:= Labels
                ]
            end,
            case {Figure(offered, #{}), Figure(admitted, #{})} of
                {[O], [A]} when is_integer(O), is_integer(A) ->
                    Rejected = [
                        V
                     || R <- [rate, noslot, full, expired], V <- Figure(rejected, #{reason => R})
                    ],
                    case lists:all(fun is_integer/1, Rejected) of
                        true -> O =:= A + lists:sum(Rejected);
                        false -> unreadable
                    end;
                _ ->
                    unreadable
            end
    end.

collect(0, _Deadline, Acc) ->
    Acc;
collect(Left, Deadline, Acc) ->
    Wait = max(0, Deadline - now_ms()),
    receive
        {answered, Kind, Us} -> collect(Left - 1, Deadline, [{Kind, Us} | Acc])
    after Wait ->
        %% Unanswered within the bound: counted as invalid, never as 0.
        [{no_answer, 0} || _ <- lists:seq(1, Left)] ++ Acc
    end.

%% --- tick jitter ------------------------------------------------------------------

-doc """
Print `MEASURE.<TAG>`: for each period in `Periods` (ms), the lateness in
microseconds of `N` ticks on a fixed schedule of absolute deadlines, after
10 discarded warm-up ticks. `Mode` is `idle`, or `{spin, Layout,
ChildBase}` to measure while a small slot runs back-to-back spins: workers
run above beam_server, so this shows what worker load does to the BEAM's
timers. A tick before its deadline is invalid (`early`); a tick later than
a whole period passes deadlines, counted as `missed`.
""".
-spec tick_jitter(
    atom(),
    [pos_integer()],
    pos_integer(),
    idle | {spin, {non_neg_integer(), non_neg_integer()}, non_neg_integer()}
) ->
    ok.
tick_jitter(Tag, Periods, N, idle) ->
    run(Tag, [jitter(T, N, idle) || T <- Periods]);
tick_jitter(Tag, Periods, N, {spin, Layout, ChildBase}) ->
    ensure_pool(Layout, ChildBase, []),
    Ref = 9800,
    Records =
        case chryso_slots:assign(Ref, 0) of
            {assigned, K} ->
                case await_phase(K, ready) =:= ok andalso await_served(0) =:= ok of
                    true ->
                        Load = spawn(fun() -> spin_forever() end),
                        Rs = [jitter(T, N, spin) || T <- Periods],
                        exit(Load, kill),
                        Rs;
                    false ->
                        [
                            summary(tick_lateness, spin, 0, erts, us, [], 0, 0, [
                                {period_ms, T}, {missed, 0}
                            ])
                         || T <- Periods
                        ]
                end;
            _ ->
                [
                    summary(tick_lateness, spin, 0, erts, us, [], 0, 0, [
                        {period_ms, T}, {missed, 0}
                    ])
                 || T <- Periods
                ]
        end,
    _ = chryso_slots:release(Ref),
    run(Tag, Records).

spin_forever() ->
    {Req, _} = work({spin, 4096}),
    _ = chryso_dispatch:submit(0, Req, 60000),
    spin_forever().

jitter(Period, N, Workload) ->
    Warmup = 10,
    First = now_ms() + Period,
    {Late, Early, Missed} = ticks(Period, First, Warmup + N, [], 0, 0),
    Kept = lists:nthtail(min(Warmup, length(Late)), lists:reverse(Late)),
    summary(tick_lateness, Workload, 0, erts, us, Kept, Early, Warmup, [
        {period_ms, Period}, {missed, Missed}
    ]).

%% Waits for each deadline in turn; the next deadline is the last plus the
%% period, skipping only deadlines already passed (counted as missed).
ticks(_Period, _Deadline, 0, Late, Early, Missed) ->
    {Late, Early, Missed};
ticks(Period, Deadline, Left, Late, Early, Missed) ->
    erlang:start_timer(Deadline, self(), tick, [{abs, true}]),
    receive
        {timeout, _, tick} -> ok
    end,
    Arrived = now_us(),
    Lateness = Arrived - Deadline * 1000,
    {Late1, Early1} =
        case Lateness >= 0 of
            true -> {[Lateness | Late], Early};
            false -> {Late, Early + 1}
        end,
    %% From the lateness, a difference: the clock itself is negative, and
    %% `div` rounds toward zero.
    Passed = max(0, Lateness div (Period * 1000)),
    ticks(Period, Deadline + Period * (1 + Passed), Left - 1, Late1, Early1, Missed + Passed).

%% --- clock cost -------------------------------------------------------------------

-doc """
Print `MEASURE.<TAG>`: the cost of one `erlang:monotonic_time/0` call in
nanoseconds, as a `summary` over `Batches` batches of `PerBatch` calls
each (the batch's elapsed time divided by its calls), after one discarded
warm-up batch. The fixture `CLOCK_FIXTURE` lines give the PPC's own cost
beside it.
""".
-spec clock_cost(atom(), pos_integer(), pos_integer()) -> ok.
clock_cost(Tag, Batches, PerBatch) ->
    _ = batch(PerBatch),
    Costs = [batch(PerBatch) || _ <- lists:seq(1, Batches)],
    run(Tag, [
        summary(clock_call, monotonic_time, 0, erts, ns, Costs, 0, 1, [{per_batch, PerBatch}])
    ]).

batch(PerBatch) ->
    T0 = erlang:monotonic_time(nanosecond),
    calls(PerBatch),
    (erlang:monotonic_time(nanosecond) - T0) div PerBatch.

calls(0) ->
    ok;
calls(N) ->
    _ = erlang:monotonic_time(),
    calls(N - 1).

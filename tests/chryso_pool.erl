-module(chryso_pool).
-moduledoc """
Probe for the worker pool's status device, `/dev/chrysopool`
(`src/pd/beam/control/runtime_pool_dev.c`).

`slots/4` reads one pool snapshot and one Root status page, decodes them
through `chryso_pool_page`, joins each slot with the want the caller passes
(the generation and identity CRC the fixture wrote, from its console lines,
so the probe never derives a CRC itself), and derives the slot's conditions
with `chryso_slot_observe`. It prints one framed run with one `slot` record
per slot and judges nothing: the testbed holds the expectations.

`requests/4` drives the command side of `/dev/chrysopool` on one dormant
slot and records every answer, judging nothing: commit an identity, START
the slot through Root (`chryso_ctl:start_slot/2`), wait for the worker to
report ready, hint (nothing waits), publish an echo, find its completion in
the snapshot's completion window and ack it, publish without acking until
`full`, then publish at the next generation (`stale`). The testbed judges
the run against its credit model (`chryso_testbed.pool`).

`notified/6` drives the OTP port itself (`chryso_pool_port` over
`chryso_pool_files`, started bare with a given scan period): commit and
START a dormant slot, publish the work asked for, then poll the port's
completions read. `{echo, N}` on an image whose publish loses its
notification (pool-quiet-image) needs the tick for every echo; `{spin,
Chunks}` on pool-image needs it to finish a job longer than one wake's
bounded batches, since the worker returns with the job still queued.
`{early, Work}` publishes before the START, so the work waits for a worker
that does not exist yet.

`lifecycle/4` starts the orchestrator itself with the pool on and drives
the slot lifecycle (`chryso_slot_fleet`) through its API alone: assign one
workload, wait until the fleet reports its slot `ready`, read the worker's
own page at that moment, send an echo through `chryso_dispatch`, release
the slot, and replay the fleet's decision log. The probe never sends a
START itself: Root's `ctl-start` line for the slot is the lifecycle's.

`drain/4` drives a release's drain the same way: assign, wait for ready,
send a spin that is still running when the slot is released, then watch
the slot drain, stop and return to unassigned. `normal` mode gives the
drain a generous deadline, so the spin must answer `ok` before the slot
stops; `timeout` mode gives it 2 s against a spin far longer, so the slot
must be fenced and the spin answer `unknown`.

`hang/4` runs the native `stall` workload, which neither moves progress nor
answers rounds, with the liveness settings the orchestrator ships, and waits
for the slot to come back at a newer generation.

Apart from `lifecycle/4`, `drain/4` and `hang/4`, the orchestrator's modules are loaded, never
started, so the probes take neither `/dev/chrysoctl` nor a controller with
them.
""".

-include("orchestrator_abi.hrl").

-export([slots/4, requests/4, notified/6, lifecycle/4, drain/4]).
-export([fault_matrix/4, before_reset/4, after_reset/4, hang/4]).

-define(POOL, "/dev/chrysopool").
%% The echo's payload, checked byte for byte in the completion.
-define(ECHO, <<"chrysopolis">>).
%% Polls of the snapshot, each after a short sleep, before a wait gives up.
-define(POLLS, 200).
-define(POLL_MS, 25).
%% More publishes than credit could ever admit, so `full` must come first.
-define(FILL_MAX, 40).

-doc """
Print `POOL.<TAG>` with one `slot` record per slot of a pool of `Small`
small and `Large` large slots whose slot 0 is Root child `ChildBase`, each
judged against its entry in `Wants` (`{Slot, Generation, Crc}`). Malformed
wants, or a device or status failure, give one `error` record naming the
source and its reason instead.
""".
-spec slots(atom(), {non_neg_integer(), non_neg_integer()}, non_neg_integer(), [
    chryso_pool_page:want_spec()
]) ->
    ok.
slots(Tag, {Small, Large}, ChildBase, Wants) ->
    Name = chryso_test:tag(Tag),
    ok = chryso_orch:load_modules(),
    Layout = #{
        classes => lists:duplicate(Small, 0) ++ lists:duplicate(Large, 1),
        child_base => ChildBase
    },
    Records =
        case
            {
                chryso_pool_page:wants(Wants, Small + Large),
                read_pool(Small + Large),
                chryso_ctl:read_page()
            }
        of
            {{ok, BySlot}, {ok, Pool}, {ok, Root}} ->
                [
                    {slot, chryso_pool_page:report(S, maps:get(K, BySlot, none))}
                 || #{slot := K} = S <- chryso_pool_page:slots(Pool, Root, Layout)
                ];
            {{error, Reason}, _, _} ->
                [{error, [{source, wants}, {reason, Reason}]}];
            {_, {error, Reason}, _} ->
                [{error, [{source, pool}, {reason, Reason}]}];
            {_, _, {error, Reason}} ->
                [{error, [{source, status}, {reason, Reason}]}]
        end,
    chryso_test:emit_run("POOL." ++ Name, Records, 0).

-doc """
Print `POOL.<TAG>` with one record per step of the request script on slot
`Slot` of a pool of `Small` small and `Large` large slots whose slot 0 is
Root child `ChildBase`. The slot must be dormant and stopped; the probe
commits generation 1 for it.
""".
-spec requests(
    atom(), non_neg_integer(), {non_neg_integer(), non_neg_integer()}, non_neg_integer()
) ->
    ok.
requests(Tag, Slot, {Small, Large}, ChildBase) ->
    Name = chryso_test:tag(Tag),
    ok = chryso_orch:load_modules(),
    Slots = Small + Large,
    Layout = #{
        classes => lists:duplicate(Small, 0) ++ lists:duplicate(Large, 1),
        child_base => ChildBase
    },
    Gen = 1,
    Records =
        case file:open(?POOL, [read, write, raw, binary]) of
            {ok, F} ->
                try
                    script(F, Slot, Gen, Slots, Layout, ChildBase)
                after
                    file:close(F)
                end;
            {error, Reason} ->
                [{error, [{source, open}, {reason, atom_or(Reason)}]}]
        end,
    chryso_test:emit_run("POOL." ++ Name, Records, 0).

script(F, Slot, Gen, Slots, Layout, ChildBase) ->
    Commit = command(F, ?CHRYSO_POOL_OP_COMMIT_IDENTITY, Slot, Gen, commit_body(Slot)),
    Start =
        case chryso_ctl:start_slot(ChildBase + Slot, Gen) of
            {ok, CtlResult} ->
                case chryso_abi_codec:ctl_result_to_atom(CtlResult) of
                    {ok, Atom} -> [{result, Atom}];
                    error -> [{result, CtlResult}]
                end;
            {error, _} ->
                [{result, error}]
        end,
    {Ready, Tries} = await(fun() -> ready(Slot, Gen, Slots, Layout) end),
    Hint = command(F, ?CHRYSO_POOL_OP_HINT, Slot, Gen, empty_body()),
    Publish = command(F, ?CHRYSO_POOL_OP_PUBLISH_REQUEST, Slot, Gen, echo_body(1)),
    {Found, Waited} = await(fun() -> completion(Slot, 1, Slots) end),
    Completion =
        case Found of
            #{request_id := Id, status := St, payload := P} ->
                [{found, true}, {waited, Waited}, {request_id, Id}, {status, St}, {echo, echo(P)}];
            _ ->
                [{found, false}, {waited, Waited}]
        end,
    Ack = command(F, ?CHRYSO_POOL_OP_ACK_COMPLETION, Slot, Gen, ack_body(1)),
    Stale = command(F, ?CHRYSO_POOL_OP_PUBLISH_REQUEST, Slot, Gen + 1, echo_body(2)),
    EchoHead =
        case Publish of
            [{result, ok}, {value, H}] -> H;
            _ -> 0
        end,
    {Fill, Last} = fill(F, Slot, Gen, 3, 0, EchoHead),
    RequestAck = request_ack(Slot, Slots, Layout),
    [
        {commit, Commit},
        {start, Start},
        {ready, [{ok, Ready =:= true}, {tries, Tries}]},
        {hint, Hint},
        {publish, Publish},
        {completion, Completion},
        {ack, Ack},
        {stale, Stale},
        {fill, [{ok_count, Fill}, {request_ack, RequestAck} | Last]}
    ].

-doc """
Print `POOL.<TAG>` with one record per step of the notification script on
slot `Slot`, through a bare `chryso_pool_port` whose scan tick runs every
`ScanMs` (0 for none), publishing `Work`: `{echo, N}` (at most 13 echoes,
so none is full) or `{spin, Chunks}` (one spin of that many chunks), once the
worker is ready, or before the START for `{early, Work}`.
""".
-spec notified(
    atom(),
    non_neg_integer(),
    {non_neg_integer(), non_neg_integer()},
    non_neg_integer(),
    non_neg_integer(),
    Work | {early, Work}
) -> ok when Work :: {echo, 1..13} | {spin, pos_integer()}.
notified(Tag, Slot, {Small, Large}, ChildBase, ScanMs, Work) ->
    Name = chryso_test:tag(Tag),
    ok = chryso_orch:load_modules(),
    Slots = Small + Large,
    Layout = #{
        classes => lists:duplicate(Small, 0) ++ lists:duplicate(Large, 1),
        child_base => ChildBase
    },
    Gen = 1,
    {ok, Port} = chryso_pool_port:start_link(chryso_pool_files, Layout, #{scan_ms => ScanMs}),
    unlink(Port),
    Records =
        try
            notify_script(Slot, Gen, Slots, Layout, ChildBase, Work)
        after
            exit(Port, shutdown)
        end,
    chryso_test:emit_run("POOL." ++ Name, Records, 0).

notify_script(Slot, Gen, Slots, Layout, ChildBase, Work) ->
    {Order, Kind} = order(Work),
    {N, Workload, Payload, Want} = work(Kind),
    Publish = fun() ->
        [
            port(
                chryso_pool_port:publish_request(Slot, Gen, #{
                    id => Id,
                    workload => Workload,
                    deadline => 0,
                    kind => work,
                    payload => Payload
                })
            )
         || Id <- lists:seq(1, N)
        ]
    end,
    %% The port opens its channel on its own; a commit sent before is
    %% not_sent, so the first one that is sent is the probe's answer.
    {Commit, _} = await(fun() ->
        case port(chryso_pool_port:commit_request(Slot, Gen, Slot)) of
            {not_sent, closed} -> false;
            Sent -> Sent
        end
    end),
    Early = [A || early <- [Order], A <- Publish()],
    Start =
        case chryso_ctl:start_slot(ChildBase + Slot, Gen) of
            {ok, CtlResult} ->
                case chryso_abi_codec:ctl_result_to_atom(CtlResult) of
                    {ok, Atom} -> Atom;
                    error -> CtlResult
                end;
            {error, _} ->
                error
        end,
    {Ready, Tries} = await(fun() -> ready(Slot, Gen, Slots, Layout) end),
    Published = Early ++ [A || ready <- [Order], A <- Publish()],
    Accepted = length([ok || {ok, _} <- Published]),
    {Entries, Waited} = await(fun() -> arrived(Slot, N) end, polls(Kind)),
    Got =
        case Entries of
            false -> last_entries(Slot);
            _ -> Entries
        end,
    Ids = [Id || {_Seq, #{request_id := Id}} <- Got],
    #{hints := Hints, hinted := Hinted, idle := Idle} = port(chryso_pool_port:stats_request()),
    [
        {commit, [{result, commit_result(Commit)}]},
        {start, [{result, Start}]},
        {ready, [{ok, Ready =:= true}, {tries, Tries}]},
        {publish, [{accepted, Accepted}, {total, N}]},
        {arrived, [
            {count, length(Got)},
            {total, N},
            {in_order, Ids =:= lists:seq(1, length(Ids))},
            {answer, all_answered(Got, Want)},
            {waited, Waited}
        ]},
        {hints, [{hints, Hints}, {hinted, Hinted}, {idle, Idle}]}
    ].

port({Server, Req}) -> gen_server:call(Server, Req, 5000).

commit_result(ok) -> ok;
commit_result({refused, Why}) -> Why;
commit_result(_) -> error.

%% Every completion of the slot's window once all N are there, else false.
arrived(Slot, N) ->
    case last_entries(Slot) of
        Entries when length(Entries) >= N -> Entries;
        _ -> false
    end.

last_entries(Slot) ->
    case maps:get(Slot, port(chryso_pool_port:completions_request())) of
        #{window := #{entries := Entries}} -> [E || {_, #{}} = E <- Entries];
        _ -> []
    end.

%% When the work goes out: before the slot's START, or once its worker is ready.
order({early, Work}) -> {early, Work};
order(Work) -> {ready, Work}.

%% What to publish for each kind of work, and the answer each must carry:
%% an echo answers its payload, a spin answers nothing.
work({echo, N}) -> {N, ?CHRYSO_NATIVE_WORKLOAD_ECHO, ?ECHO, ?ECHO};
work({spin, Chunks}) -> {1, ?CHRYSO_NATIVE_WORKLOAD_SPIN, <<Chunks:32/little>>, <<>>}.

all_answered(Entries, Answer) ->
    case
        lists:all(
            fun({_, #{status := St, payload := P}}) -> St =:= ok andalso P =:= Answer end, Entries
        )
    of
        true -> match;
        false -> differ
    end.

%% Publishes echoes without acking until one is refused: how many were
%% accepted, the refusal, the request head the last accepted publish
%% answered (Head on entry, the echo's), and the worker's request_ack the
%% refusal was judged against, which the reply carries because the worker
%% may move it right after.
fill(_F, _Slot, _Gen, _Id, N, Head) when N >= ?FILL_MAX ->
    {N, [{last, none}, {head, Head}]};
fill(F, Slot, Gen, Id, N, Head) ->
    case command(F, ?CHRYSO_POOL_OP_PUBLISH_REQUEST, Slot, Gen, echo_body(Id)) of
        [{result, ok}, {value, V}] -> fill(F, Slot, Gen, Id + 1, N + 1, V);
        [{result, Why}, {value, Ack}] -> {N, [{last, Why}, {head, Head}, {refused_ack, Ack}]};
        _ -> {N, [{last, error}, {head, Head}]}
    end.

%% One command and its reply, as `[{result, Atom}, {value, V}]`.
command(F, Op, Slot, Gen, Body) ->
    Cmd = chryso_abi_codec:pool_command_to_binary(#{
        magic => ?CHRYSO_MAGIC_POOL_COMMAND,
        version => ?CHRYSO_ABI_VERSION,
        op => Op,
        slot => Slot,
        generation => Gen,
        body => Body
    }),
    maybe
        ok ?= file:write(F, Cmd),
        {ok, Bin} ?= file:read(F, ?CHRYSO_POOL_REPLY_SIZE),
        {ok, #{result := R, value := V}} ?= chryso_abi_codec:decode_pool_reply(Bin),
        {ok, Result} ?= chryso_abi_codec:pool_result_to_atom(R),
        [{result, Result}, {value, V}]
    else
        {error, Reason} -> [{result, error}, {reason, atom_or(Reason)}];
        _ -> [{result, error}, {reason, reply}]
    end.

commit_body(Slot) -> chryso_abi_codec:pool_commit_body_to_binary(#{workload_ref => Slot}).

empty_body() -> chryso_abi_codec:pool_empty_body_to_binary(#{}).

ack_body(Ack) -> chryso_abi_codec:pool_ack_body_to_binary(#{ack => Ack}).

echo_body(Id) ->
    Len = byte_size(?ECHO),
    chryso_abi_codec:journal_entry_to_binary(#{
        generation => 0,
        sequence => 0,
        request_id => Id,
        workload_id => ?CHRYSO_NATIVE_WORKLOAD_ECHO,
        deadline_ticks => 0,
        kind => ?CHRYSO_REQUEST_KIND_WORK,
        status => 0,
        payload_length => Len,
        flags => 0,
        payload => <<?ECHO/binary, 0:((192 - Len) * 8)>>
    }).

echo(?ECHO) -> match;
echo(_) -> differ.

%% Repeats Probe until it answers something other than false: the answer
%% and the polls it took, or false after Max polls (?POLLS by default).
await(Probe) -> await(Probe, ?POLLS).
await(Probe, Max) ->
    Asked = fun() ->
        case Probe() of
            false -> wait;
            Got -> {done, Got}
        end
    end,
    case chryso_test:await(Asked, ?POLL_MS, Max) of
        {done, Got, N} -> {Got, N};
        {timeout, N} -> {false, N}
    end.

%% A spin runs under the worker's MCS budget (a few percent of the CPU),
%% which TCG stretches, so its completion gets four times the usual wait.
polls({spin, _}) -> 4 * ?POLLS;
polls(_) -> ?POLLS.

ready(Slot, Gen, Slots, Layout) ->
    case snapshot(Slots) of
        {ok, Pool, Root} ->
            case lists:nth(Slot + 1, chryso_pool_page:slots(Pool, Root, Layout)) of
                #{worker := #{generation := Gen, phase := ready}} -> true;
                _ -> false
            end;
        _ ->
            false
    end.

completion(Slot, Seq, Slots) ->
    case read_pool(Slots) of
        {ok, Pool} ->
            case lists:nth(Slot + 1, chryso_pool_page:completions(Pool, Slots)) of
                #{entries := Entries} ->
                    case lists:keyfind(Seq, 1, Entries) of
                        {Seq, #{} = Entry} -> Entry;
                        _ -> false
                    end;
                _ ->
                    false
            end;
        _ ->
            false
    end.

request_ack(Slot, Slots, Layout) ->
    case snapshot(Slots) of
        {ok, Pool, Root} ->
            #{stats := #{request_ack := A}} = lists:nth(
                Slot + 1, chryso_pool_page:slots(Pool, Root, Layout)
            ),
            A;
        _ ->
            -1
    end.

snapshot(Slots) ->
    maybe
        {ok, Pool} ?= read_pool(Slots),
        {ok, Root} ?= chryso_ctl:read_page(),
        {ok, Pool, Root}
    end.

atom_or(Reason) when is_atom(Reason) -> Reason;
atom_or(_) -> other.

%% One open, one read of the whole snapshot. The device answers the whole
%% snapshot or an errno, and reports a torn page in band, so there is
%% nothing to retry here. Every reason is an atom, which a frame can carry.
-spec read_pool(non_neg_integer()) -> {ok, binary()} | {error, atom()}.
read_pool(Slots) ->
    %% Every status page, then every completion window, then every
    %% identity header.
    Size =
        Slots *
            (?CHRYSO_WORKER_STATUS_SIZE + ?CHRYSO_JOURNAL_PAGE_SIZE +
                ?CHRYSO_WORKER_IDENTITY_HEADER_SIZE),
    case file:open(?POOL, [read, raw, binary]) of
        {ok, F} ->
            Result = file:read(F, Size),
            ok = file:close(F),
            case Result of
                {ok, Bytes} when byte_size(Bytes) =:= Size -> {ok, Bytes};
                {ok, _Bytes} -> {error, short};
                eof -> {error, eof};
                {error, Reason} when is_atom(Reason) -> {error, Reason};
                {error, _Reason} -> {error, read}
            end;
        {error, Reason} when is_atom(Reason) ->
            {error, Reason};
        {error, _Reason} ->
            {error, open}
    end.

-doc """
Print `POOL.<TAG>` with one record per step of the lifecycle script on a
pool of `Small` small and `Large` large slots whose slot 0 is Root child
`ChildBase`: assign workload `Ref` to the small class, wait for `ready`
(the worker's own phase read at that moment), echo through the
dispatcher, release, replay.
""".
-spec lifecycle(atom(), {non_neg_integer(), non_neg_integer()}, non_neg_integer(), pos_integer()) ->
    ok.
lifecycle(Tag, {Small, Large}, ChildBase, Ref) ->
    Name = string:uppercase(atom_to_list(Tag)),
    ok = chryso_orch:ensure([
        {pool, on},
        {pool_layout, {Small, Large, ChildBase}},
        {start_deadline_ms, 60000},
        {pool_resync_ms, 200}
    ]),
    Records = lifecycle_script(Ref),
    chryso_test:emit_run("POOL." ++ Name, Records, 0).

lifecycle_script(Ref) ->
    Assigned = chryso_slots:assign(Ref, 0),
    K =
        case Assigned of
            {assigned, Slot} -> Slot;
            _ -> none
        end,
    {Phases, Waited, Page} = await_ready(K),
    ok = await_routed(K),
    Echo = chryso_dispatch:submit(
        0, #{workload => ?CHRYSO_NATIVE_WORKLOAD_ECHO, payload => ?ECHO}, 20000
    ),
    Released = chryso_slots:release(Ref),
    After = slot_phase(K),
    Replay = chryso_slots:fleet_replay(),
    [
        {assign, [{result, element(1, Assigned)}, {slot, slot_or(K)}]},
        {ready, [
            {phase, lists:last([none | Phases])},
            {phases, lists:flatten(lists:join(">", [atom_to_list(P) || P <- Phases]))},
            {waited, Waited},
            {worker_phase, maps:get(phase, Page, none)},
            {worker_generation, maps:get(generation, Page, 0)},
            {generation, slot_gen(K)}
        ]},
        {echo, [{answer, answer(Echo)}, {payload, payload(Echo)}]},
        {release, [{result, element(1, Released)}, {phase, After}]},
        {replay, [{result, replay_result(Replay)}]}
    ].

%% Polls the fleet until slot K is ready, recording each phase it passes,
%% and reads the worker's page in the same poll that first sees `ready`.
await_ready(none) ->
    {[], 0, #{}};
await_ready(K) ->
    Step = fun(Seen) ->
        case slot_phase(K) of
            ready -> {done, worker_page(K), passed(ready, Seen)};
            Phase -> {wait, passed(Phase, Seen)}
        end
    end,
    case chryso_test:await_fold(Step, [], 200, 600) of
        {done, Page, Seen, N} -> {lists:reverse(Seen), N, Page};
        {timeout, Seen, N} -> {lists:reverse(Seen), N, #{}}
    end.

%% Phases passed, newest first, each once per run of it.
passed(Phase, [Phase | _] = Seen) -> Seen;
passed(Phase, Seen) -> [Phase | Seen].

worker_page(K) ->
    case gen_statem:call(chryso_pool_port, snapshot, 5000) of
        #{slots := Slots} ->
            case [W || #{slot := S, worker := W} <- Slots, S =:= K] of
                [#{} = W] -> W;
                [Other] -> #{phase => Other};
                [] -> #{}
            end;
        _ ->
            #{}
    end.

slot_phase(none) ->
    none;
slot_phase(K) ->
    case chryso_slots:fleet() of
        #{K := #{phase := P}} -> P;
        _ -> unknown
    end.

slot_gen(none) ->
    0;
slot_gen(K) ->
    case chryso_slots:fleet() of
        #{K := #{gen := G}} -> G;
        _ -> 0
    end.

slot_or(none) -> none;
slot_or(K) -> K.

answer({ok, _}) -> ok;
%% The caller's own wait ran out: nothing ever answered the request.
answer({error, timeout}) -> no_answer;
answer({failed, Status, _}) -> Status;
answer({Tag, _}) when is_atom(Tag) -> Tag;
answer(Tag) when is_atom(Tag) -> Tag.

payload({ok, ?ECHO}) -> match;
payload({ok, _}) -> differ;
payload(_) -> none.

replay_result(match) -> match;
replay_result(_) -> differ.

-doc """
Print `POOL.<TAG>` with one record per step of the drain script on a pool
of `Small` small and `Large` large slots whose slot 0 is Root child
`ChildBase`, in `Mode` `normal` (a 512-chunk spin, a 60 s drain deadline)
or `timeout` (an 8192-chunk spin, a 2 s deadline).
""".
-spec drain(atom(), {non_neg_integer(), non_neg_integer()}, non_neg_integer(), normal | timeout) ->
    ok.
drain(Tag, {Small, Large}, ChildBase, Mode) ->
    Name = string:uppercase(atom_to_list(Tag)),
    {Chunks, DeadlineMs} =
        case Mode of
            normal -> {512, 60000};
            timeout -> {8192, 2000}
        end,
    ok = chryso_orch:ensure([
        {pool, on},
        {pool_layout, {Small, Large, ChildBase}},
        {start_deadline_ms, 60000},
        {pool_resync_ms, 200},
        {pool_drain_deadline_ms, DeadlineMs}
    ]),
    Records = drain_script(7171, {Small, Large}, Chunks),
    chryso_test:emit_run("POOL." ++ Name, Records, 0).

drain_script(Ref, {Small, _Large}, Chunks) ->
    Assigned = chryso_slots:assign(Ref, 0),
    K =
        case Assigned of
            {assigned, Slot} -> Slot;
            _ -> none
        end,
    {ReadyPhases, _Waited, _Page} = await_ready(K),
    %% The spin must land on K: no other small slot may take it.
    ok = sole_route(K, Small),
    Self = self(),
    Spin = #{workload => ?CHRYSO_NATIVE_WORKLOAD_SPIN, payload => <<Chunks:32/little>>},
    _ = spawn(fun() -> Self ! {spin, chryso_dispatch:submit(0, Spin, 180000)} end),
    InFlight = await_pending(K),
    Released = chryso_slots:release(Ref),
    {Phases, _} = await_phase(K, unassigned),
    Answer =
        receive
            {spin, A} -> A
            %% Longer than submit's own bound, so its answer always wins.
        after 240000 -> timeout
        end,
    Owner =
        case chryso_slots:fleet() of
            #{K := #{owner := O}} -> O;
            _ -> unknown
        end,
    [
        {assign, [{result, element(1, Assigned)}, {slot, slot_or(K)}]},
        {ready, [{phase, lists:last([none | ReadyPhases])}]},
        {release, [{result, element(1, Released)}, {in_flight, InFlight} | release_why(Released)]},
        {drain, [
            {phases, lists:flatten(lists:join(">", [atom_to_list(P) || P <- Phases]))},
            {final, lists:last([none | Phases])},
            {owner, Owner}
        ]},
        {work, [{answer, answer(Answer)}]},
        {replay, [{result, replay_result(chryso_slots:fleet_replay())}]}
    ].

%% Why a release was refused, with the slots then draining or stopping
%% (what the fleet's disruption budget counts): evidence for a failure the
%% bare result could not explain. `none` when it was released.
release_why({released, _}) ->
    [{reason, none}];
release_why({error, Reason}) when is_atom(Reason) ->
    Disrupting =
        case chryso_slots:fleet() of
            #{} = Fleet ->
                [
                    integer_to_list(K)
                 || K := #{phase := P} <- Fleet, P =:= draining orelse P =:= stopping
                ];
            _ ->
                ["unknown"]
        end,
    [{reason, Reason}, {disrupting, lists:flatten(lists:join(",", ["none" | Disrupting]))}];
release_why(_Other) ->
    [{reason, other}].

%% Waits until slot K has one request in flight (published or taken by the
%% worker), so the spin runs when the slot is released, never still queued.
await_pending(none) ->
    false;
await_pending(K) ->
    Probe = fun() ->
        case maps:get(K, maps:get(in_flight, chryso_dispatch:stats()), 0) of
            1 -> {done, true};
            _ -> wait
        end
    end,
    element(1, chryso_test:await(Probe, 50, 200)) =:= done.

%% Polls the fleet until slot K reaches Want, recording each phase passed.
await_phase(none, _Want) ->
    {[], 0};
await_phase(K, Want) ->
    Step = fun(Seen) ->
        case slot_phase(K) of
            Want -> {done, Want, passed(Want, Seen)};
            Phase -> {wait, passed(Phase, Seen)}
        end
    end,
    case chryso_test:await_fold(Step, [], 200, 900) of
        {done, Want, Seen, N} -> {lists:reverse(Seen), N};
        {timeout, Seen, N} -> {lists:reverse(Seen), N}
    end.

%% Waits until the dispatcher has taken a routes input naming slot K: it
%% reads routes on its own tick, so a submit sent before would be refused
%% for want of a route. Gives up after 10 s (the submit then shows why).
await_routed(none) ->
    ok;
await_routed(K) ->
    routed(fun(#{slot := S}) -> S =:= K end).

%% Waits until the dispatcher has taken a routes input with a route Wanted
%% accepts. Gives up after 10 s (the submit then shows why).
routed(Wanted) ->
    Probe = fun() ->
        Routed = lists:any(
            fun
                ({{routes, Routes}, _}) -> lists:any(Wanted, Routes);
                (_) -> false
            end,
            chryso_dispatch:decisions()
        ),
        case Routed of
            true -> {done, ok};
            false -> wait
        end
    end,
    _ = chryso_test:await(Probe, 50, 200),
    ok.

%% --- fault recovery (B6.10) -------------------------------------------------------

%% pool-crash-image's worker (WORKER_DEFECT_CRASH): 0xC0 traps when run,
%% after the worker announced it accepted; 0xC1 traps when offered, before
%% its ack moves.
-define(CRASH_RUN, 16#C0).
-define(CRASH_OFFER, 16#C1).

-doc """
Print `POOL.<TAG>` with one record per step of the fault matrix on
pool-crash-image, a pool of `Small` small and `Large` large slots whose
slot 0 is Root child `ChildBase`, for workload `Ref`. The dispatcher reads
completions only every 30 s, so a completion waits unread on the page when
the next crash comes. Three faults on one slot: after a completion was
published (an echo, then a crash once the echo's completion is on the page),
before acceptance (a crash at offer with an echo behind it), and a third
crash, which fills Root's window and quarantines the slot. Then a START is
refused, the slot is reclaimed, the workload is refused as poisoned (budget
1), and a pardoned workload comes back ready.
""".
-spec fault_matrix(
    atom(), {non_neg_integer(), non_neg_integer()}, non_neg_integer(), pos_integer()
) ->
    ok.
fault_matrix(Tag, {Small, Large}, ChildBase, Ref) ->
    Name = string:uppercase(atom_to_list(Tag)),
    ok = chryso_orch:ensure([
        {pool, on},
        {pool_layout, {Small, Large, ChildBase}},
        {start_deadline_ms, 60000},
        {pool_resync_ms, 200},
        {pool_completions_ms, 30000},
        {pool_settle_deadline_ms, 30000},
        {pool_poison_budget, 1}
    ]),
    Records = matrix_script(Ref, {Small, Large}, ChildBase),
    chryso_test:emit_run("POOL." ++ Name, Records, 0).

matrix_script(Ref, {Small, _Large}, ChildBase) ->
    Assigned = chryso_slots:assign(Ref, 0),
    K =
        case Assigned of
            {assigned, Slot} -> Slot;
            _ -> none
        end,
    {_, _, _} = await_ready(K),
    G1 = slot_gen(K),
    ok = sole_route(K, Small),
    %% 1. After completion publication: the echo's completion is on the page,
    %% unread, when the crash comes.
    Head0 = completion_head(K),
    EchoA = async(echo()),
    Published = await_head(K, Head0 + 1),
    CrashC = async(#{workload => ?CRASH_RUN, payload => <<>>}),
    {A, C} = {collect(EchoA), collect(CrashC)},
    G2 = await_back(K, G1),
    ok = await_routed_at(K, G2),
    ok = sole_route(K, Small),
    %% 2. Before acceptance: the crash traps when offered; the echo behind it
    %% is never taken.
    CrashD = async(#{workload => ?CRASH_OFFER, payload => <<>>}),
    EchoE = async(echo()),
    {D, E} = {collect(CrashD), collect(EchoE)},
    G3 = await_back(K, G2),
    ok = await_routed_at(K, G3),
    ok = sole_route(K, Small),
    %% 3. A third fault: Root's window fills and the slot is quarantined.
    CrashX = async(#{workload => ?CRASH_RUN, payload => <<>>}),
    X = collect(CrashX),
    {Phases, _} = await_phase(K, quarantined),
    Row = slot_row(K),
    Start = start_result(chryso_ctl:start_slot(ChildBase + slot_or0(K), slot_gen(K) + 100)),
    Reclaimed = chryso_slots:reclaim(slot_or0(K)),
    {After, _} = await_phase(K, unassigned),
    Poisoned = chryso_slots:assign(Ref, 0),
    Pardoned = chryso_slots:pardon(Ref),
    Again = chryso_slots:assign(Ref, 0),
    K2 =
        case Again of
            {assigned, S2} -> S2;
            _ -> none
        end,
    {ReadyAgain, _, _} = await_ready(K2),
    [
        {assign, [{result, element(1, Assigned)}, {slot, slot_or(K)}, {generation, G1}]},
        {published, [{seen, Published}]},
        {after_completion, [{echo, answer(A)}, {crash, answer(C)}, {generation, G2}]},
        {before_acceptance, [{crash, answer(D)}, {echo, answer(E)}, {generation, G3}]},
        {quarantine, [
            {crash, answer(X)},
            {final, lists:last([none | Phases])},
            {row, maps:get(state, Row, unknown)}
        ]},
        {start, [{result, Start}]},
        {reclaim, [
            {result, element(1, Reclaimed)}, {final, lists:last([none | After])}
        ]},
        {poison, [
            {assign, reason(Poisoned)},
            {pardon, Pardoned},
            {again, reason(Again)},
            {ready, lists:last([none | ReadyAgain])}
        ]},
        {replay, [{result, replay_result(chryso_slots:fleet_replay())}]}
    ].

echo() -> #{workload => ?CHRYSO_NATIVE_WORKLOAD_ECHO, payload => ?ECHO}.

%% More chunks than a small worker's budget runs in any test.
-define(STALL_CHUNKS, 10000000).

-doc """
Print `POOL.<TAG>` with one record per step of a hang on a pool of `Small`
small and `Large` large slots whose slot 0 is Root child `ChildBase`, for
workload `Ref`: a stall in flight with an echo behind it, the slot back ready at
a newer generation, what the two answered, and a fresh echo.
""".
-spec hang(atom(), {non_neg_integer(), non_neg_integer()}, non_neg_integer(), pos_integer()) -> ok.
hang(Tag, {Small, Large}, ChildBase, Ref) ->
    Name = chryso_test:tag(Tag),
    ok = chryso_orch:ensure([
        {pool, on},
        {pool_layout, {Small, Large, ChildBase}},
        {start_deadline_ms, 60000},
        {pool_resync_ms, 200}
    ]),
    chryso_test:emit_run("POOL." ++ Name, hang_script(Ref, Small), 0).

hang_script(Ref, Small) ->
    Assigned = chryso_slots:assign(Ref, 0),
    K =
        case Assigned of
            {assigned, Slot} -> Slot;
            _ -> none
        end,
    {_, _, _} = await_ready(K),
    G1 = slot_gen(K),
    ok = sole_route(K, Small),
    Stall = async(#{
        workload => ?CHRYSO_NATIVE_WORKLOAD_STALL, payload => <<?STALL_CHUNKS:32/little>>
    }),
    InFlight = await_pending(K),
    Behind = async(echo()),
    G2 = await_back(K, G1),
    Answers = [{stall, answer(collect(Stall))}, {behind, answer(collect(Behind))}],
    ok = await_routed_at(K, G2),
    Echo = chryso_dispatch:submit(0, echo(), 60000),
    [
        {assign, [{result, element(1, Assigned)}, {slot, slot_or(K)}, {generation, G1}]},
        {stalled, [{in_flight, InFlight}]},
        {replaced, [{generation, G2}]},
        {answers, Answers},
        {echo, [{answer, answer(Echo)}, {payload, payload(Echo)}]},
        {replay, [{result, replay_result(chryso_slots:fleet_replay())}]}
    ].

%% The dispatcher routes work to any ready slot of the class, so a probe
%% that aims at slot K first makes it the class's only ready slot: every
%% other owned small slot (the fixture's, adopted by the fleet) is released
%% and left to drain, then the dispatcher's own routes must name K alone.
%% A bound that passes first is an error naming what was still in the way,
%% so the probe stops there instead of faulting whichever slot the
%% dispatcher routes to (W31).
sole_route(none, _Small) ->
    ok;
sole_route(K, Small) ->
    Step = fun(_Last) ->
        Fleet =
            case chryso_slots:fleet() of
                #{} = F -> F;
                unknown -> #{}
            end,
        Others = [
            {S, P, O}
         || S := #{phase := P, owner := O} <- Fleet, S =/= K, S < Small, P =:= ready
        ],
        [_ = chryso_slots:release(O) || {_, ready, O} <- Others, O =/= none],
        %% Quiet only once every release this made has finished: a slot still
        %% draining or stopping holds the fleet's disruption budget (one at a
        %% time), so the caller's own release would be refused `budget` (W24).
        Disrupting = [
            S
         || S := #{phase := P} <- Fleet, S =/= K, P =:= draining orelse P =:= stopping
        ],
        Routed = only_route(K, Small),
        Seen = #{others => Others, disrupting => Disrupting, only_route => Routed},
        case Others =:= [] andalso Disrupting =:= [] andalso Routed of
            true -> {done, ok, Seen};
            false -> {wait, Seen}
        end
    end,
    case chryso_test:await_fold(Step, #{}, 200, 900) of
        {done, ok, _, _} -> ok;
        {timeout, Seen, Polls} -> error({sole_route_timeout, K, Polls, Seen})
    end.

%% The dispatcher's newest routes input names K and no other small slot.
only_route(K, Small) ->
    case [Rs || {{routes, Rs}, _} <- chryso_dispatch:decisions()] of
        [] ->
            false;
        Inputs ->
            Small0 = [S || #{slot := S} <- lists:last(Inputs), S < Small],
            Small0 =:= [K]
    end.

%% A submit from its own process; collect/1 waits for its answer.
async(Request) ->
    Self = self(),
    Ref = make_ref(),
    _ = spawn(fun() -> Self ! {Ref, chryso_dispatch:submit(0, Request, 120000)} end),
    Ref.

collect(Ref) ->
    receive
        {Ref, Answer} -> Answer
    after 180000 -> {error, timeout}
    end.

%% The head of slot K's completion journal, from one port read. A read the
%% port is slow to serve (a loaded host) reads as no head yet, and the
%% caller polls again.
completion_head(none) ->
    0;
completion_head(K) ->
    %% The request API, its results matched (the erlang skill's gen-server
    %% reference, section 6): a timeout abandons the request and reads as no
    %% head yet; a port that is gone has no clause, so it fails the probe.
    Port = whereis(chryso_pool_port),
    case gen_statem:receive_response(gen_statem:send_request(Port, completions), 10000) of
        {reply, #{K := #{window := #{head := H}}}} -> H;
        {reply, #{}} -> 0;
        timeout -> 0
    end.

await_head(K, Want) ->
    Probe = fun() ->
        case completion_head(K) >= Want of
            true -> {done, true};
            false -> wait
        end
    end,
    element(1, chryso_test:await(Probe, 50, 600)) =:= done.

%% Waits until slot K is ready again at a generation above G.
await_back(none, G) ->
    G;
await_back(K, G) ->
    Probe = fun() ->
        case {slot_phase(K), slot_gen(K)} of
            {ready, G1} when G1 > G -> {done, G1};
            _ -> wait
        end
    end,
    case chryso_test:await(Probe, 200, 900) of
        {done, G1, _} -> G1;
        {timeout, _} -> G
    end.

%% Waits until the dispatcher has taken a route naming slot K at G.
await_routed_at(none, _G) ->
    ok;
await_routed_at(K, G) ->
    routed(fun(#{slot := S, generation := RG}) -> {S, RG} =:= {K, G} end).

slot_row(none) ->
    #{};
slot_row(K) ->
    case chryso_slots:fleet() of
        #{K := #{root := #{} = Row}} -> Row;
        _ -> #{}
    end.

slot_or0(none) -> 0;
slot_or0(K) -> K.

start_result({ok, R}) when is_atom(R) -> R;
start_result({ok, 2}) -> refused;
start_result({ok, R}) when is_integer(R) -> code;
start_result({error, _}) -> error.

reason({assigned, _}) -> assigned;
reason({error, Why}) when is_atom(Why) -> Why;
reason(_) -> other.

-doc """
Print `POOL.<TAG>` for the boot before a BEAM reset on pool-image: workload
`Ref` assigned and ready, an echo completed but not yet read (the
dispatcher reads completions only every 30 s), a spin accepted and running.
The scenario then halts the BEAM with the workers still live.
""".
-spec before_reset(
    atom(), {non_neg_integer(), non_neg_integer()}, non_neg_integer(), pos_integer()
) ->
    ok.
before_reset(Tag, {Small, Large}, ChildBase, Ref) ->
    Name = string:uppercase(atom_to_list(Tag)),
    ok = chryso_orch:ensure([
        {pool, on},
        {pool_layout, {Small, Large, ChildBase}},
        {start_deadline_ms, 60000},
        {pool_resync_ms, 200},
        {pool_completions_ms, 30000}
    ]),
    Assigned = chryso_slots:assign(Ref, 0),
    K =
        case Assigned of
            {assigned, Slot} -> Slot;
            _ -> none
        end,
    {_, _, _} = await_ready(K),
    G = slot_gen(K),
    ok = sole_route(K, Small),
    Head0 = completion_head(K),
    _ = async(echo()),
    Published = await_head(K, Head0 + 1),
    _ = async(#{workload => ?CHRYSO_NATIVE_WORKLOAD_SPIN, payload => <<8192:32/little>>}),
    Running = await_pending(K),
    Records = [
        {assign, [{result, element(1, Assigned)}, {slot, slot_or(K)}, {generation, G}]},
        {pending, [{published, Published}, {running, Running}]}
    ],
    chryso_test:emit_run("POOL." ++ Name, Records, 0).

-doc """
Print `POOL.<TAG>` for the boot after a BEAM reset: the orchestrator starts
over the live workers, and slot `Slot` must be adopted for workload `Ref`
from its identity, its old incarnation (generation `OldGen`) stopped, and
the slot ready at a newer generation, where a fresh echo answers its own
payload. Old completions are counted inert by the new dispatcher.
""".
-spec after_reset(atom(), {non_neg_integer(), non_neg_integer()}, non_neg_integer(), {
    pos_integer(), non_neg_integer(), pos_integer()
}) ->
    ok.
after_reset(Tag, {Small, Large}, ChildBase, {Ref, Slot, OldGen}) ->
    Name = string:uppercase(atom_to_list(Tag)),
    ok = chryso_orch:ensure([
        {pool, on},
        {pool_layout, {Small, Large, ChildBase}},
        {start_deadline_ms, 60000},
        {pool_resync_ms, 200}
    ]),
    {Phases, _, _} = await_ready(Slot),
    G = slot_gen(Slot),
    Owner =
        case chryso_slots:fleet() of
            #{Slot := #{owner := O}} -> O;
            _ -> unknown
        end,
    ok = await_routed_at(Slot, G),
    Echo = collect(async(echo())),
    Records = [
        {adopt, [
            {owner, owner_or(Owner, Ref)},
            {phases, lists:flatten(lists:join(">", [atom_to_list(P) || P <- Phases]))},
            {old_generation, OldGen},
            {generation, G}
        ]},
        {echo, [{answer, answer(Echo)}, {payload, payload(Echo)}]},
        {replay, [{result, replay_result(chryso_slots:fleet_replay())}]}
    ],
    chryso_test:emit_run("POOL." ++ Name, Records, 0).

%% The owner as a frame can carry it: whether it is the workload asked for.
owner_or(Ref, Ref) -> match;
owner_or(none, _Ref) -> none;
owner_or(_, _Ref) -> other.

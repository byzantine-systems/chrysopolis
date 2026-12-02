-module(chryso_flood).
-moduledoc """
SYNC on `/dev/chrysoctl`: one call (`sync/0`, which also reads Root's command
tallies) or a bounded flood that drains Root's command bucket. The one flood
every probe uses (W29: `chryso_ctl` and `chryso_orch` had one each).

A flood has a mode. `per_call` opens the device, sends one SYNC and closes it
each round, so the orchestrator's port gets the device between calls and a
round that finds it held counts `busy` (`chryso_orch`). `held` opens it once
and keeps it for the whole flood, so every round reaches Root
(`chryso_ctl:latency/3`); `start/2` returns only once it holds the device, so
every fault the caller injects afterwards lands during the flood.

Rounds are counted by Root's own tally rule (`command.c`): `ok` and
`already_done` are accepted, `rate_limited` is limited, any other reply is
rejected, and a round with no reply is `failed`, which Root never counted.
So a probe's rounds compare class by class with Root's tallies.

The worker is a two-state loop, `flooding` then `done`, left when the stop
flag is set or its time budget runs out, so it ends by itself. Control and
observation never pass through its mailbox: `tally/1` reads shared
`counters`, and `stop/1` sets an `atomics` flag and waits on a monitor.
""".

-include("orchestrator_abi.hrl").

-export([start/2, tally/1, stop/1, sync/0]).
-export_type([flood/0, mode/0, tally/0]).

-define(CTL, "/dev/chrysoctl").
-define(STOP_WAIT, 5000).
%% Counter slots, and the flag slots.
-define(ACCEPTED, 1).
-define(LIMITED, 2).
-define(REJECTED, 3).
-define(BUSY, 4).
-define(FAILED, 5).
-define(STOP, 1).
-define(HOLDING, 2).

-doc "A running or finished flood.".
-opaque flood() :: #{
    pid := pid(), counts := counters:counters_ref(), flags := atomics:atomics_ref()
}.

-doc "Whether each round opens the device (`per_call`) or one open serves all (`held`).".
-type mode() :: per_call | held.

-doc "Rounds by Root's tally class, `busy` when the device was held, `failed` with no reply.".
-type tally() :: #{
    accepted := non_neg_integer(),
    limited := non_neg_integer(),
    rejected := non_neg_integer(),
    busy := non_neg_integer(),
    failed := non_neg_integer()
}.

-doc """
One SYNC. Root's reply carries its tallies of every command it has counted:
accepted, rate limited, and rejected. `busy` when another opener holds the
device.
""".
-spec sync() ->
    {ok, ok | rate_limited, #{
        accepted := non_neg_integer(), limited := non_neg_integer(), rejected := non_neg_integer()
    }}
    | busy
    | failed.
sync() ->
    case file:open(?CTL, [read, write, raw, binary]) of
        {ok, F} ->
            Got = chryso_ctl:sync_call(F),
            ok = file:close(F),
            case Got of
                {ok, ?CHRYSO_CTL_RESULT_OK, [_Seq, A, L, R]} ->
                    {ok, ok, #{accepted => A, limited => L, rejected => R}};
                {ok, ?CHRYSO_CTL_RESULT_RATE_LIMITED, [_Seq, A, L, R]} ->
                    {ok, rate_limited, #{accepted => A, limited => L, rejected => R}};
                _ ->
                    failed
            end;
        {error, ebusy} ->
            busy;
        {error, _} ->
            failed
    end.

-doc "Flood for at most `Ms` milliseconds in `Mode`, linked to the caller.".
-spec start(pos_integer(), mode()) -> flood().
start(Ms, Mode) ->
    Counts = counters:new(5, []),
    Flags = atomics:new(2, []),
    Deadline = erlang:monotonic_time(millisecond) + Ms,
    Pid = spawn_link(fun() -> worker(Mode, Counts, Flags, Deadline) end),
    Flood = #{pid => Pid, counts => Counts, flags => Flags},
    case Mode of
        per_call ->
            Flood;
        held ->
            Holding = fun() ->
                case atomics:get(Flags, ?HOLDING) of
                    1 -> {done, ok};
                    0 -> wait
                end
            end,
            case chryso_test:await(Holding, 1, ?STOP_WAIT) of
                {done, ok, _} -> Flood;
                {timeout, _} -> error(flood_did_not_start)
            end
    end.

-doc "The counts so far, read without messaging the worker.".
-spec tally(flood()) -> tally().
tally(#{counts := C}) ->
    #{
        accepted => counters:get(C, ?ACCEPTED),
        limited => counters:get(C, ?LIMITED),
        rejected => counters:get(C, ?REJECTED),
        busy => counters:get(C, ?BUSY),
        failed => counters:get(C, ?FAILED)
    }.

-doc "Stop the flood, wait for the worker to end, and return the final counts.".
-spec stop(flood()) -> tally().
stop(#{pid := Pid, flags := Flags} = Flood) ->
    Ref = monitor(process, Pid),
    ok = atomics:put(Flags, ?STOP, 1),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after ?STOP_WAIT -> error(flood_did_not_stop)
    end,
    tally(Flood).

%% --- the worker ------------------------------------------------------------------

-spec worker(mode(), counters:counters_ref(), atomics:atomics_ref(), integer()) -> ok.
worker(per_call, Counts, Flags, Deadline) ->
    flooding(fun per_call_round/0, Counts, Flags, Deadline);
worker(held, Counts, Flags, Deadline) ->
    {ok, F} = file:open(?CTL, [read, write, raw, binary]),
    ok = atomics:put(Flags, ?HOLDING, 1),
    ok = flooding(fun() -> class(chryso_ctl:sync_call(F)) end, Counts, Flags, Deadline),
    file:close(F).

-spec flooding(fun(() -> pos_integer()), counters:counters_ref(), atomics:atomics_ref(), integer()) ->
    ok.
flooding(Round, Counts, Flags, Deadline) ->
    case atomics:get(Flags, ?STOP) =:= 1 orelse erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            ok;
        false ->
            ok = counters:add(Counts, Round(), 1),
            flooding(Round, Counts, Flags, Deadline)
    end.

-spec per_call_round() -> pos_integer().
per_call_round() ->
    case file:open(?CTL, [read, write, raw, binary]) of
        {ok, F} ->
            Got = chryso_ctl:sync_call(F),
            ok = file:close(F),
            class(Got);
        {error, ebusy} ->
            ?BUSY;
        {error, _} ->
            ?FAILED
    end.

%% Root's tally rule (command.c), as chryso_ctl counts its own calls.
-spec class(term()) -> pos_integer().
class({ok, Result, _}) when
    Result =:= ?CHRYSO_CTL_RESULT_OK; Result =:= ?CHRYSO_CTL_RESULT_ALREADY_DONE
->
    ?ACCEPTED;
class({ok, ?CHRYSO_CTL_RESULT_RATE_LIMITED, _}) ->
    ?LIMITED;
class({ok, _, _}) ->
    ?REJECTED;
class(_NoReply) ->
    ?FAILED.

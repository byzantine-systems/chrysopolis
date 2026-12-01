-module(chryso_pool_port_batch_tests).
-moduledoc """
Laws of the port's read batching (S39), against `chryso_fake_pool` through
`pool_counting_device`, which counts pool reads and holds one open. With one
read held in the device, the test queues reads of every kind and a command
behind it, moves slot 1 to a new live generation, and releases:

- bounded work: the queued reads cost one more pool read in all
- fresh: every queued read shows the change (slot 1's Root row going from
  unset to stopped) made after the held read began,
  so each was answered from an observation taken after it arrived
- one observation: every queued `read_slot` agrees with the queued snapshot
- bounded wait: the command behind the reads is answered with no more pool
  reads than that one batch

The scan law (W25): the scan tick hints every slot the port last saw live,
whoever started it, so a lost wake-up on a slot started outside the port
(the pool fixture's, or one adopted after a BEAM reset) is recovered too.

| Planted defect | Caught by |
|---|---|
| the scan hinting only the slots this port committed (the code before W25) | the scan woke slot 1 anyway |
| each read served alone, no batch (`f12`) | bounded work, bounded wait |
| the batch answered from the previous batch's observation (`f13`) | fresh |
""".
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).
-define(PORT, chryso_pool_port).
-define(QUEUED, 20).

batch_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun queued_reads_share_one_fresh_observation/1}.

%% W25: the scan tick recovers a lost wake-up on every slot the port last
%% saw live, whoever started it. Slot 1 is started outside the port (as the
%% pool fixture starts a slot, or a BEAM before a reset), shows a queued
%% job, and must be woken by the scan's hint without any command of ours.
scan_test_() ->
    {setup, fun scan_setup/0, fun cleanup/1, fun the_scan_hints_a_slot_it_did_not_commit/1}.

scan_setup() ->
    ok = pool_counting_device:setup(),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, Port} = chryso_pool_port:start_link(pool_counting_device, ?LAYOUT, #{scan_ms => 50}),
    unlink(Port),
    Port.

the_scan_hints_a_slot_it_did_not_commit(_Port) ->
    ok = chryso_fake_pool:want(1, 3, 16#C0FFEE),
    ok = chryso_fake_pool:queued(1, 1),
    Before = chryso_fake_pool:wakes(1),
    %% One observation, as the fleet or the sampler takes every period.
    #{slots := _} = gen_statem:call(?PORT, snapshot, 5000),
    timer:sleep(400),
    After = chryso_fake_pool:wakes(1),
    Committed = maps:get(committed, gen_statem:call(?PORT, stats, 5000)),
    [
        {"the port never committed slot 1", ?_assertNot(maps:is_key(1, Committed))},
        {"the scan woke slot 1 anyway", ?_assert(After > Before)}
    ].

setup() ->
    ok = pool_counting_device:setup(),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    {ok, Port} = chryso_pool_port:start_link(pool_counting_device, ?LAYOUT, #{scan_ms => 0}),
    unlink(Port),
    Port.

cleanup(Port) ->
    exit(Port, kill),
    ok = chryso_fake_pool:stop(),
    ok = pool_counting_device:teardown().

ask(Request) ->
    Self = self(),
    spawn(fun() -> Self ! {answer, Request, gen_statem:call(?PORT, Request, 10000)} end).

queued_reads_share_one_fresh_observation(Port) ->
    %% One read held inside the device: the port is busy, so everything
    %% sent now waits in its mailbox.
    ok = pool_counting_device:arm(),
    _ = ask(snapshot),
    Device =
        receive
            {held, D} -> D
        after 5000 -> error(not_held)
        end,
    HeldReads = pool_counting_device:reads(),
    %% Every kind of read, and a read of every slot, several times over.
    Kinds = [snapshot, completions, {read_slot, 0}, {read_slot, 1}, {read_slot, 2}],
    Reads = [lists:nth(I rem length(Kinds) + 1, Kinds) || I <- lists:seq(1, ?QUEUED)],
    [_ = ask(R) || R <- Reads],
    %% A command behind the reads: it must not jump them, and must wait for
    %% one batch at most.
    {Name, Hint} = chryso_pool_port:hint_request(1, 2),
    _ = ask_command(Name, Hint),
    ok = await_queue(Port, ?QUEUED + 1),
    %% Slot 1's Root row changes (unset to stopped) after the held read
    %% began: only a fresh observation sees it.
    ok = chryso_fake_pool:stop_row(1),
    ok = pool_counting_device:release(Device),
    Answers = [
        receive
            {answer, R, A} -> {R, A}
        after 10000 -> error({no_answer, R})
        end
     || R <- [snapshot | Reads]
    ],
    CommandReads =
        receive
            {command_answered, N} -> N
        after 10000 -> error(no_command_answer)
        end,
    Queued = tl(Answers),
    [{snapshot, Snap} | _] = [X || {snapshot, _} = X <- Queued],
    Slot1 = [A || {{read_slot, 1}, A} <- Queued],
    true = length(Slot1) >= 2,
    [
        {"bounded work: one pool read for every queued read",
            ?_assertEqual(HeldReads + 1, pool_counting_device:reads())},
        {"fresh: every queued slot-1 read sees the row stopped",
            ?_assertEqual([stopped], lists:usort([St || #{root := #{state := St}} <- Slot1]))},
        {"the change is visible: the held read, taken before it, did not see it",
            ?_assertNotEqual(stopped, slot_state(1, element(2, hd(Answers))))},
        {"one observation: each read_slot equals the snapshot's slot",
            ?_assertEqual(
                [],
                [
                    K
                 || {{read_slot, K}, #{root := Row, worker := W}} <- Queued,
                    not lists:member(#{slot => K, root => Row, worker => W}, [
                        maps:with([slot, root, worker], S)
                     || S <- maps:get(slots, Snap)
                    ])
                ]
            )},
        {"bounded wait: the command waited for that one batch at most",
            ?_assert(CommandReads =< HeldReads + 1)}
    ].

slot_state(K, #{slots := Slots}) ->
    hd([St || #{slot := S, root := #{state := St}} <- Slots, S =:= K] ++ [none]).

ask_command(Name, Request) ->
    Self = self(),
    spawn(fun() ->
        _ = gen_statem:call(Name, Request, 10000),
        Self ! {command_answered, pool_counting_device:reads()}
    end).

await_queue(Port, N) -> await_queue(Port, N, 200).

await_queue(_Port, _N, 0) ->
    error(not_queued);
await_queue(Port, N, Left) ->
    case erlang:process_info(Port, message_queue_len) of
        {message_queue_len, Q} when Q >= N ->
            ok;
        _ ->
            timer:sleep(5),
            await_queue(Port, N, Left - 1)
    end.

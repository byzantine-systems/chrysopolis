-module(prop_pool_port).
-moduledoc """
`chryso_pool_port` against `chryso_fake_pool` as a `proper_statem`: commit,
start, publish, ack, wake mode, scan, read and a killed port, over three
slots. The model keeps only what the port promises, never the worker's
internals:

- P1 (credit): a slot's publishes answer consecutive sequences from 1, a
  `{full, Ack}` comes only at `head - Ack + 2 >= 15` for the ack it carries,
  and nothing else (no `lost`, no refusal) answers a publish to a committed
  slot.
- P3 (answers): every answer has its op's shape; a commit's ok is `ok`.
- P4 (window): a read gives each started slot the completions past its ack
  in sequence order, each the echo of the work request published at that
  position, with its payload.
- P2 (scan): after a scan, every committed and started slot's worker has
  caught up as far as completion credit allows: its completion head is
  `min(request head, ack + 15)`, whatever notifications were lost or
  coalesced before.
- P6 (committed): the port's committed set is the slots it committed since it
  last started; a killed port starts empty.

`prop_publish_and_start_commute` is the arrival-order law (B6.12): on a fresh
slot, publish then start gives the same completions, in the same order, as
start then publish, as long as a scan follows. It splits the publishes around
the start at every point, with scans before the start or not, under every
wake mode, and judges the window against the requests themselves.

| Planted defect | Caught by |
|---|---|
| a commit's ok answered `{refused, ok}` | prop_port_keeps_its_promises (P3) |
| `full` answered as `lost` | prop_port_keeps_its_promises (P1) |
| the scan skipping a committed slot | prop_port_keeps_its_promises (P2) |
| a commit ok not adding its slot | prop_port_keeps_its_promises (P6) |
| the committed set kept across a port restart | prop_port_keeps_its_promises (P6) |
| a slot dropped from the scan once a hint was answered | prop_publish_and_start_commute |

`prop_every_answer_is_reached` is the reachability claim behind those laws.
""".
-include_lib("proper/include/proper.hrl").

-export([prop_port_keeps_its_promises/0, prop_every_answer_is_reached/0]).
-export([prop_publish_and_start_commute/0]).
-export([initial_state/0, command/1, precondition/2, next_state/3, postcondition/3]).
-export([commit/1, start/1, publish/2, ack/1, wake_mode/2, scan/0, read/0, kill_port/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(LAYOUT, #{classes => [0, 0, 1], child_base => 6}).
-define(SLOTS, [0, 1, 2]).
-define(GEN, 1).
-define(CAP, 15).
-define(RESERVE, 2).
-define(TIMEOUT, 2000).
%% Answer kinds seen, kept only while prop_every_answer_is_reached runs.
-define(REACH, prop_pool_port_reach).

%% --- properties -------------------------------------------------------------------

prop_port_keeps_its_promises() ->
    ?FORALL(
        Cmds,
        long_commands(),
        begin
            setup(),
            {History, State, Result} = proper_statem:run_commands(?MODULE, Cmds),
            teardown(),
            ?WHENFAIL(
                io:format("history ~p~nstate ~p~nresult ~p~n", [History, State, Result]),
                aggregate(proper_statem:command_names(Cmds), Result =:= ok)
            )
        end
    ).

%% Every answer the laws speak of occurs across a batch of runs. The batch is
%% drawn at a fixed size: PropEr draws a property's first case at size 1,
%% where no resize holds and every command list is a few commands long, and a
%% reach claim is about the batch, not a case to shrink.
prop_every_answer_is_reached() ->
    Want = [commit_ok, publish_ok, publish_full, ack_ok, scan_stats, read_window],
    %% One batch is the claim, whatever -n the runner passes.
    proper:numtests(1, reached(Want)).

reached(Want) ->
    ?FORALL(
        Runs,
        ?LET(
            _Draw,
            exactly(batch),
            [element(2, proper_gen:pick(long_commands(), 20)) || _ <- lists:seq(1, 20)]
        ),
        begin
            Table = ets:new(?REACH, [named_table, public, bag]),
            lists:foreach(
                fun(Cmds) ->
                    setup(),
                    _ = proper_statem:run_commands(?MODULE, Cmds),
                    teardown()
                end,
                Runs
            ),
            Seen = lists:usort([K || {K} <- ets:tab2list(Table)]),
            true = ets:delete(Table),
            Missing = Want -- Seen,
            ?WHENFAIL(io:format("never reached: ~p (seen ~p)~n", [Missing, Seen]), Missing =:= [])
        end
    ).

%% Early of the Early + Late publishes go out before the start. The early ones
%% meet a slot with no worker, so only a later wake can serve them.
prop_publish_and_start_commute() ->
    ?FORALL(
        {{Early, Late}, Scans, Mode},
        {split(), range(0, 2), oneof([normal, quiet, coalesce])},
        begin
            setup(),
            N = Early + Late,
            ok = commit(0),
            ok = wake_mode(0, Mode),
            Before = [publish(0, Id) || Id <- lists:seq(1, Early)],
            _ = [scan() || _ <- lists:seq(1, Scans)],
            ok = start(0),
            After = [publish(0, Id) || Id <- lists:seq(Early + 1, N)],
            _ = scan(),
            #{0 := #{window := #{entries := Entries}}} = read(),
            teardown(),
            Got = [{Seq, Id, P} || {Seq, #{request_id := Id, payload := P}} <- Entries],
            Want = [{Id, Id, payload(Id)} || Id <- lists:seq(1, N)],
            ?WHENFAIL(
                io:format("published ~p~ngot ~p~nwant ~p~n", [Before ++ After, Got, Want]),
                aggregate(
                    [order(Early, Late), {mode, Mode}, {scanned_first, Scans > 0}],
                    Before ++ After =:= [{ok, Seq} || Seq <- lists:seq(1, N)] andalso
                        Got =:= Want
                )
            )
        end
    ).

%% At most the 13 requests the journal takes with no ack.
split() ->
    ?LET(N, range(1, ?CAP - ?RESERVE), ?LET(Early, range(0, N), {Early, N - Early})).

order(0, _) -> start_first;
order(_, 0) -> publish_first;
order(_, _) -> split.

%% Long enough to fill one slot's journal: a full answer needs 13 accepted
%% publishes to one slot, and plain command lists stop near a dozen commands
%% in all (the reach law caught this: no publish was ever ok or full).
long_commands() ->
    proper_statem:more_commands(12, proper_statem:commands(?MODULE)).

kind(commit, ok) -> commit_ok;
kind(publish, {ok, _}) -> publish_ok;
kind(publish, {full, _}) -> publish_full;
kind(ack, {ok, _}) -> ack_ok;
kind(scan, #{committed := _}) -> scan_stats;
kind(read, #{entries := [_ | _]}) -> read_window;
kind(_, _) -> other.

%% --- the system under test --------------------------------------------------------

setup() ->
    teardown(),
    {ok, _} = chryso_fake_pool:start(?LAYOUT),
    [ok = chryso_fake_pool:stop_row(K) || K <- ?SLOTS],
    start_port().

start_port() ->
    {ok, Pid} = chryso_pool_port:start_link(chryso_fake_pool, ?LAYOUT, #{scan_ms => 0}),
    unlink(Pid),
    ok = until_open().

teardown() ->
    case whereis(chryso_pool_port) of
        undefined -> ok;
        Pid -> stop(Pid)
    end,
    ok = chryso_fake_pool:stop().

stop(Pid) ->
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    end.

until_open() -> until_open(200).
until_open(0) ->
    timeout;
until_open(N) ->
    case chryso_fake_pool:held() of
        true ->
            ok;
        false ->
            timer:sleep(5),
            until_open(N - 1)
    end.

call({Server, Req}) -> gen_server:call(Server, Req, ?TIMEOUT).

%% Records the answer's kind for the reach law, when it runs.
noted(Call, Answer) ->
    case ets:whereis(?REACH) of
        undefined -> ok;
        _ -> true = ets:insert(?REACH, {kind(Call, Answer)})
    end,
    Answer.

commit(K) -> noted(commit, call(chryso_pool_port:commit_request(K, ?GEN, K))).

start(K) -> chryso_fake_pool:start(K, ?GEN).

publish(K, Id) ->
    noted(
        publish,
        call(
            chryso_pool_port:publish_request(K, ?GEN, #{
                id => Id, workload => 1, deadline => 0, kind => work, payload => payload(Id)
            })
        )
    ).

%% Acks up to the head only when the window shows completions past the ack.
ack(K) ->
    case maps:get(K, call(chryso_pool_port:completions_request())) of
        #{window := #{head := Head, entries := [_ | _]}} ->
            Answer = call(chryso_pool_port:ack_request(K, ?GEN, Head)),
            _ = noted(ack, Answer),
            {acked_to, Head, Answer};
        _ ->
            nothing_to_ack
    end.

wake_mode(K, Mode) -> chryso_fake_pool:wake_mode(K, Mode).

scan() -> noted(scan, call(chryso_pool_port:scan_request())).

read() ->
    Read = call(chryso_pool_port:completions_request()),
    _ = [noted(read, W) || #{window := W} <- maps:values(Read)],
    Read.

kill_port() ->
    Pid = whereis(chryso_pool_port),
    stop(Pid),
    start_port().

payload(Id) -> <<Id:32>>.

%% --- the model ----------------------------------------------------------------------

%% Per slot: committed, started, the ids published in order (the request
%% head is their count), and the completion ack. `committed` is the port's
%% set since it last started.
initial_state() ->
    #{
        slots => maps:from_list([
            {K, #{committed => false, started => false, ids => [], ack => 0}}
         || K <- ?SLOTS
        ]),
        port_committed => [],
        next_id => 1
    }.

command(#{next_id := Id}) ->
    frequency([
        {2, {call, ?MODULE, commit, [slot()]}},
        {3, {call, ?MODULE, start, [slot()]}},
        {8, {call, ?MODULE, publish, [slot(), Id]}},
        {3, {call, ?MODULE, ack, [slot()]}},
        {2, {call, ?MODULE, wake_mode, [slot(), oneof([normal, quiet, coalesce])]}},
        {3, {call, ?MODULE, scan, []}},
        {3, {call, ?MODULE, read, []}},
        {1, {call, ?MODULE, kill_port, []}}
    ]).

%% Weighted toward slot 0, so one slot's journal fills (13 publishes before
%% `full`) while the others still interleave.
slot() -> frequency([{6, 0}, {1, 1}, {1, 2}]).

precondition(#{slots := Slots}, {call, _, commit, [K]}) ->
    not maps:get(committed, maps:get(K, Slots));
precondition(#{slots := Slots}, {call, _, start, [K]}) ->
    #{committed := C, started := S} = maps:get(K, Slots),
    C andalso not S;
precondition(#{slots := Slots}, {call, _, Op, [K | _]}) when Op =:= publish; Op =:= ack ->
    maps:get(committed, maps:get(K, Slots));
precondition(_S, _Call) ->
    true.

next_state(#{slots := Slots, port_committed := PC} = S, _V, {call, _, commit, [K]}) ->
    S#{
        slots := Slots#{K := (maps:get(K, Slots))#{committed := true}},
        port_committed := lists:usort([K | PC])
    };
next_state(#{slots := Slots} = S, _V, {call, _, start, [K]}) ->
    S#{slots := Slots#{K := (maps:get(K, Slots))#{started := true}}};
%% The id comes from the command, not next_id: shrinking keeps a command's
%% own arguments while dropping the ones before it.
next_state(#{slots := Slots, next_id := Next} = S, V, {call, _, publish, [K, Id]}) ->
    #{ids := Ids} = Slot = maps:get(K, Slots),
    %% A symbolic answer cannot be inspected here, so the model asks the
    %% answer shape itself: the id is recorded as published only on ok.
    S#{
        slots := Slots#{K := Slot#{ids := {published_if_ok, V, Ids, Id}}},
        next_id := max(Next, Id + 1)
    };
next_state(#{slots := Slots} = S, V, {call, _, ack, [K]}) ->
    Slot = maps:get(K, Slots),
    S#{slots := Slots#{K := Slot#{ack := {acked_if_ok, V, maps:get(ack, Slot)}}}};
next_state(S, _V, {call, _, kill_port, []}) ->
    S#{port_committed := []};
next_state(S, _V, _Call) ->
    S.

%% The model's symbolic fields, resolved now that answers are concrete.
ids({published_if_ok, {ok, _}, Ids, Id}) -> ids(Ids) ++ [Id];
ids({published_if_ok, _, Ids, _Id}) -> ids(Ids);
ids(Ids) when is_list(Ids) -> Ids.

ack_of({acked_if_ok, {acked_to, Head, {ok, Head}}, _Old}) -> Head;
ack_of({acked_if_ok, _, Old}) -> ack_of(Old);
ack_of(Ack) when is_integer(Ack) -> Ack.

postcondition(_S, {call, _, commit, [_K]}, Answer) ->
    %% P3: a commit on a stopped row at a newer generation is ok.
    Answer =:= ok;
postcondition(#{slots := Slots}, {call, _, publish, [K, _Id]}, Answer) ->
    Head = length(ids(maps:get(ids, maps:get(K, Slots)))),
    %% P1: consecutive sequences, and full only at the credit bound for the
    %% ack it carries. An ok carries no ack, so its side of the bound is the
    %% device's (suite_pool_device) and the smoke's.
    case Answer of
        {ok, Seq} -> Seq =:= Head + 1;
        {full, Ack} -> Head - Ack + ?RESERVE >= ?CAP;
        _ -> false
    end;
postcondition(_S, {call, _, ack, [_K]}, Answer) ->
    case Answer of
        nothing_to_ack -> true;
        {acked_to, Head, {ok, Head}} -> true;
        _ -> false
    end;
postcondition(S, {call, _, scan, []}, Answer) ->
    is_map(Answer) andalso committed_matches(S, Answer) andalso caught_up(S);
postcondition(S, {call, _, read, []}, Answer) ->
    windows_match(S, Answer);
postcondition(S, {call, _, kill_port, []}, _Answer) ->
    #{committed := C} = call(chryso_pool_port:stats_request()),
    S1 = next_state(S, ok, {call, ?MODULE, kill_port, []}),
    maps:keys(C) =:= maps:get(port_committed, S1);
postcondition(_S, _Call, _Answer) ->
    true.

%% P6: the port's committed set is the model's.
committed_matches(#{port_committed := PC}, #{committed := C}) ->
    lists:sort(maps:keys(C)) =:= PC.

%% P2: after the scan every committed, started slot has caught up as far
%% as credit allows.
caught_up(#{slots := Slots, port_committed := PC}) ->
    Read = call(chryso_pool_port:completions_request()),
    lists:all(
        fun(K) ->
            #{started := Started, ids := IdsT, ack := AckT} = maps:get(K, Slots),
            Head = length(ids(IdsT)),
            Ack = ack_of(AckT),
            case {Started, lists:member(K, PC), maps:get(K, Read)} of
                {true, true, #{window := #{head := CHead}}} -> CHead =:= min(Head, Ack + ?CAP);
                {true, true, _} -> Head =:= 0;
                _ -> true
            end
        end,
        ?SLOTS
    ).

%% P4: each started slot's window lists the completions past its ack, in
%% order, each the echo of the request published at that position.
windows_match(#{slots := Slots}, Read) ->
    lists:all(
        fun(K) ->
            #{started := Started, ids := IdsT, ack := AckT} = maps:get(K, Slots),
            Ids = ids(IdsT),
            Ack = ack_of(AckT),
            case {Started, maps:get(window, maps:get(K, Read))} of
                {true, #{head := CHead, entries := Entries}} ->
                    Want = [
                        {Seq, lists:nth(Seq, Ids)}
                     || Seq <- lists:seq(Ack + 1, CHead), Seq =< length(Ids)
                    ],
                    Got = [
                        {Seq, Id}
                     || {Seq, #{request_id := Id, payload := P}} <- Entries, P =:= payload(Id)
                    ],
                    Got =:= Want andalso length(Entries) =:= length(Want);
                {true, dormant} ->
                    true;
                {false, _} ->
                    true;
                _ ->
                    false
            end
        end,
        ?SLOTS
    ).

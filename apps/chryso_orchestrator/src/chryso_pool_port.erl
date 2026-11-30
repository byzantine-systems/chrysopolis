-module(chryso_pool_port).
-moduledoc """
The sole owner of `/dev/chrysopool`. Callers reach it through the requests
the `*_request` functions build, sent with `gen_server:send_request/2`, so
no caller waits on the port.

| State | read | command | `state_timeout` | `{timeout, scan}` |
|---|---|---|---|---|
| `closed` | served | `{not_sent, closed}` | reopen the command channel, backing off | re-armed, nothing sent |
| `open` | served | sent on the held channel | none | one HINT per committed slot |

The command channel has one opener, so it is held for the port's life once
open. A failed call (`eio`, a reply that does not decode) closes it, answers
`lost` (the command may have been applied) and the port reopens with backoff.

Commands, each one device round trip, answered from the reply alone:

| Request | Answers |
|---|---|
| `bump_request/2` | `{ok, Round, Ticks}`, `{refused, Why}` |
| `commit_request/3` | `ok`, `{refused, Why}` |
| `publish_request/3` | `{ok, Seq}`, `{full, Ack}`, `{refused, Why, Ack}` |
| `ack_request/3` | `{ok, Ack}`, `{refused, Why}` |
| `hint_request/2` | `{ok, Head}`, `{idle, Head}`, `{refused, Why}` |

Each also answers `{not_sent, closed}` or `lost`. `{full, Ack}` is the
request journal out of credit, and `Ack` is the worker's `request_ack` the
device judged it against (the worker may move it right after). A body built
from a malformed argument is refused here as `{refused, bad_request}` (or
`{refused, bad_request, 0}`), never sent, so a caller's mistake cannot close
the channel for everyone.

The port never waits for credit and keeps no queue: a full journal is an
answer, and callers bound their own concurrency.

Reads take a fresh snapshot when served, so every answer was read after its
request arrived. `read_request/1` answers one slot as `#{root, root_stamp,
worker, seq, now}`; `completions_request/0` answers every slot's completion
window with its worker's `request_ack` and generation from one snapshot.

The scan tick (`scan_ms`, 0 for none) recovers lost or coalesced
notifications. It hints every slot this port committed (a HINT notifies only
when a request waits), and forgets a slot whose hint is refused `stale`,
`dormant` or `invalid_identity`, since another generation now owns it. The
committed set does not survive a port restart.
""".
-behaviour(gen_statem).

-include("orchestrator_abi.hrl").
-include_lib("kernel/include/logger.hrl").

-export([start_link/2, start_link/3]).
-export([
    read_request/1,
    snapshot_request/0,
    bump_request/2,
    commit_request/3,
    publish_request/3,
    ack_request/3,
    hint_request/2,
    completions_request/0,
    stats_request/0,
    scan_request/0
]).
-export([callback_mode/0, init/1, handle_event/4]).
-export_type([read/0, answer/0, entry/0, window/0, stats/0, options/0, snapshot/0]).

-define(NAME, ?MODULE).
-define(META, #{domain => [chryso, orchestrator, pool]}).
-define(BACKOFF_FIRST, 100).
-define(BACKOFF_CAP, 5000).
-define(U64, 16#FFFFFFFFFFFFFFFF).
%% JournalEntry.payload, the most a request carries.
-define(PAYLOAD, 192).

-doc "One slot read.".
-type read() :: #{
    root := chryso_slot_observe:root_row(),
    root_stamp := {non_neg_integer(), non_neg_integer(), non_neg_integer()},
    worker := chryso_slot_observe:worker(),
    seq := non_neg_integer(),
    now := non_neg_integer()
}.

-doc """
Every slot's facts and Root's fence from one snapshot of the pool and of
Root's page. The fence is `none` when Root's page could not be read, so a
command is never planned from it. `identity` is the slot's last commit, as
`chryso_pool_page:identities/2` reads it: what a restarted BEAM adopts.
""".
-type snapshot() :: #{
    slots := [
        #{
            slot := non_neg_integer(),
            root := chryso_slot_observe:root_row(),
            worker := chryso_slot_observe:worker(),
            identity := none | #{generation := pos_integer(), workload := non_neg_integer()}
        }
    ],
    fence := none | #{root_generation := non_neg_integer(), seq := non_neg_integer()}
}.

-doc "A command's answer.".
-type answer() ::
    ok
    | {ok, non_neg_integer()}
    | {ok, pos_integer(), non_neg_integer()}
    | {full, non_neg_integer()}
    | {idle, non_neg_integer()}
    | {refused, atom()}
    | {refused, atom(), non_neg_integer()}
    | {not_sent, closed}
    | lost.

-doc "A request to publish: its id, workload, deadline in ticks (0 for none), kind and payload.".
-type entry() :: #{
    id := pos_integer(),
    workload := non_neg_integer(),
    deadline := non_neg_integer(),
    kind := work | drain | cancel,
    payload := binary()
}.

-doc "One slot's completion window, with its worker's request ack and generation.".
-type window() :: #{
    window := chryso_pool_page:window(),
    request_ack := non_neg_integer(),
    worker_generation := non_neg_integer()
}.

-doc "The port's own counters, and the slots it would hint.".
-type stats() :: #{
    committed := #{non_neg_integer() => pos_integer()},
    hints := non_neg_integer(),
    hinted := non_neg_integer(),
    idle := non_neg_integer()
}.

-doc "`scan_ms`: the scan tick's period, 0 for none.".
-type options() :: #{scan_ms := non_neg_integer()}.

-type op() :: bump | commit | publish | ack | hint.

-type data() :: #{
    device := module(),
    layout := chryso_pool_page:layout(),
    handle := none | chryso_pool_device:handle(),
    backoff := pos_integer(),
    scan_ms := non_neg_integer(),
    committed := #{non_neg_integer() => pos_integer()},
    hints := non_neg_integer(),
    hinted := non_neg_integer(),
    idle := non_neg_integer()
}.

-doc "Start the port over `Device` for a pool shaped `Layout`, with no scan tick.".
-spec start_link(Device :: module(), Layout :: chryso_pool_page:layout()) -> gen_statem:start_ret().
start_link(Device, Layout) ->
    start_link(Device, Layout, #{scan_ms => 0}).

-doc "Start the port over `Device`, a `chryso_pool_device` module, for a pool shaped `Layout`.".
-spec start_link(module(), chryso_pool_page:layout(), options()) -> gen_statem:start_ret().
start_link(Device, Layout, #{scan_ms := Scan} = Options) when is_integer(Scan), Scan >= 0 ->
    gen_statem:start_link({local, ?NAME}, ?MODULE, {Device, Layout, Options}, []).

-doc "The server and request for one snapshot of every slot, for the slot lifecycle.".
-spec snapshot_request() -> {atom(), term()}.
snapshot_request() ->
    {?NAME, snapshot}.

-doc "The server and request for one read of slot `K`.".
-spec read_request(K :: non_neg_integer()) -> {atom(), term()}.
read_request(K) ->
    {?NAME, {read_slot, K}}.

-doc "The server and request to bump slot `K`'s round, fenced by identity generation `G`.".
-spec bump_request(K :: non_neg_integer(), G :: pos_integer()) -> {atom(), term()}.
bump_request(K, G) ->
    {?NAME, {command, bump, K, G, none}}.

-doc """
The server and request to commit slot `K`'s identity at generation `G`,
running workload `Ref`. Root must hold the slot stopped.
""".
-spec commit_request(non_neg_integer(), pos_integer(), non_neg_integer()) -> {atom(), term()}.
commit_request(K, G, Ref) ->
    {?NAME, {command, commit, K, G, Ref}}.

-doc "The server and request to publish `Entry` to slot `K` at generation `G`.".
-spec publish_request(non_neg_integer(), pos_integer(), entry()) -> {atom(), term()}.
publish_request(K, G, Entry) ->
    {?NAME, {command, publish, K, G, Entry}}.

-doc """
The server and request to move slot `K`'s completion ack to `Ack`. An ack
only moves forward, so 0 is refused here as `{refused, bad_request}`.
""".
-spec ack_request(non_neg_integer(), pos_integer(), non_neg_integer()) -> {atom(), term()}.
ack_request(K, G, Ack) ->
    {?NAME, {command, ack, K, G, Ack}}.

-doc "The server and request to hint slot `K`'s worker, if a request waits.".
-spec hint_request(non_neg_integer(), pos_integer()) -> {atom(), term()}.
hint_request(K, G) ->
    {?NAME, {command, hint, K, G, none}}.

-doc "The server and request for every slot's completion window, from one snapshot.".
-spec completions_request() -> {atom(), term()}.
completions_request() ->
    {?NAME, completions}.

-doc "The server and request for the port's counters and committed slots.".
-spec stats_request() -> {atom(), term()}.
stats_request() ->
    {?NAME, stats}.

-doc """
The server and request for one scan now, as the tick runs it: one HINT per
committed slot. Answers the stats after it, or `{not_sent, closed}` or
`lost` as a command does.
""".
-spec scan_request() -> {atom(), term()}.
scan_request() ->
    {?NAME, scan}.

-doc false.
-spec callback_mode() -> handle_event_function.
callback_mode() ->
    handle_event_function.

%% Opens nothing: the first reopen is a zero timeout.
-doc false.
-spec init({module(), chryso_pool_page:layout(), options()}) -> gen_statem:init_result(closed).
init({Device, Layout, #{scan_ms := Scan}}) ->
    Data = #{
        device => Device,
        layout => Layout,
        handle => none,
        backoff => ?BACKOFF_FIRST,
        scan_ms => Scan,
        committed => #{},
        hints => 0,
        hinted => 0,
        idle => 0
    },
    {ok, closed, Data, [{state_timeout, 0, reopen} | scan(Scan)]}.

-doc false.
-spec handle_event(gen_statem:event_type(), term(), closed | open, data()) ->
    gen_statem:event_handler_result(closed | open).
handle_event(state_timeout, reopen, closed, #{device := Device, backoff := Backoff} = Data) ->
    case Device:open_cmd() of
        {ok, H} ->
            {next_state, open, Data#{handle := H, backoff := ?BACKOFF_FIRST}};
        {error, Reason} ->
            ?LOG_INFO(#{what => pool_channel_closed, reason => Reason}, ?META),
            Next = min(Backoff * 2, ?BACKOFF_CAP),
            {keep_state, Data#{backoff := Next}, [{state_timeout, Backoff, reopen}]}
    end;
handle_event({timeout, scan}, scan, closed, #{scan_ms := Scan}) ->
    {keep_state_and_data, scan(Scan)};
handle_event({timeout, scan}, scan, open, #{committed := Committed, scan_ms := Scan} = Data) ->
    case tick(lists:sort(maps:to_list(Committed)), Data) of
        {ok, Data1} ->
            {keep_state, Data1, scan(Scan)};
        {lost, K, Reason, Data1} ->
            {next_state, closed, lose(K, Reason, Data1), [
                {state_timeout, ?BACKOFF_FIRST, reopen} | scan(Scan)
            ]}
    end;
handle_event({call, From}, {read_slot, K}, _State, Data) ->
    {keep_state_and_data, [{reply, From, read_slot(K, Data)}]};
handle_event({call, From}, snapshot, _State, Data) ->
    {keep_state_and_data, [{reply, From, snapshot(Data)}]};
handle_event({call, From}, completions, _State, Data) ->
    {keep_state_and_data, [{reply, From, completions(Data)}]};
handle_event({call, From}, stats, _State, Data) ->
    {keep_state_and_data, [{reply, From, stats(Data)}]};
handle_event({call, From}, scan, closed, _Data) ->
    {keep_state_and_data, [{reply, From, {not_sent, closed}}]};
handle_event({call, From}, scan, open, #{committed := Committed} = Data) ->
    case tick(lists:sort(maps:to_list(Committed)), Data) of
        {ok, Data1} ->
            {keep_state, Data1, [{reply, From, stats(Data1)}]};
        {lost, K, Reason, Data1} ->
            {next_state, closed, lose(K, Reason, Data1), [
                {reply, From, lost}, {state_timeout, ?BACKOFF_FIRST, reopen}
            ]}
    end;
handle_event({call, From}, {command, _Op, _K, _G, _Arg}, closed, _Data) ->
    {keep_state_and_data, [{reply, From, {not_sent, closed}}]};
handle_event({call, From}, {command, Op, K, G, Arg}, open, Data) ->
    case command(Op, K, G, Arg, Data) of
        {ok, Answer, Data1} ->
            {keep_state, Data1, [{reply, From, Answer}]};
        {error, Reason} ->
            {next_state, closed, lose(K, Reason, Data), [
                {reply, From, lost}, {state_timeout, ?BACKOFF_FIRST, reopen}
            ]}
    end;
handle_event({call, From}, _Other, _State, _Data) ->
    {keep_state_and_data, [{reply, From, {error, unknown_call}}]};
handle_event(Type, Content, _State, _Data) ->
    ?LOG_WARNING(#{what => unexpected, type => Type, content => Content}, ?META),
    keep_state_and_data.

%% --- commands ---------------------------------------------------------------------

-spec scan(non_neg_integer()) -> [{{timeout, scan}, pos_integer(), scan}].
scan(0) -> [];
scan(Ms) -> [{{timeout, scan}, Ms, scan}].

%% The channel failed under slot K's command: close it, answer lost.
-spec lose(non_neg_integer(), term(), data()) -> data().
lose(K, Reason, #{device := Device, handle := H} = Data) ->
    ?LOG_WARNING(#{what => pool_command_lost, slot => K, reason => Reason}, ?META),
    ok = Device:close(H),
    Data#{handle := none}.

%% One HINT per committed slot, in slot order, stopping at a lost channel.
-spec tick([{non_neg_integer(), pos_integer()}], data()) ->
    {ok, data()} | {lost, non_neg_integer(), term(), data()}.
tick([], Data) ->
    {ok, Data};
tick([{K, G} | Rest], Data) ->
    case command(hint, K, G, none, Data) of
        {ok, _Answer, Data1} -> tick(Rest, Data1);
        {error, Reason} -> {lost, K, Reason, Data}
    end.

-spec command(op(), non_neg_integer(), pos_integer(), term(), data()) ->
    {ok, answer(), data()} | {error, term()}.
command(Op, K, G, Arg, #{device := Device, handle := H} = Data) ->
    case body(Op, Arg) of
        {ok, Body} when is_integer(K), K >= 0, K =< 16#FFFF, is_integer(G), G > 0, G =< ?U64 ->
            maybe
                {ok, Reply} ?= Device:call(H, encode(Op, K, G, Body)),
                {ok, #{result := Wire} = R} ?= chryso_abi_codec:decode_pool_reply(Reply),
                {ok, Result} ?= result(chryso_abi_codec:pool_result_to_atom(Wire)),
                Answer = answer(Op, Result, R),
                {ok, Answer, account(Op, K, G, Answer, Data)}
            end;
        _ ->
            {ok, bad_request(Op), Data}
    end.

-spec bad_request(op()) -> answer().
bad_request(publish) -> {refused, bad_request, 0};
bad_request(_Op) -> {refused, bad_request}.

-spec encode(op(), non_neg_integer(), pos_integer(), binary()) -> binary().
encode(Op, K, G, Body) ->
    chryso_abi_codec:pool_command_to_binary(#{
        magic => ?CHRYSO_MAGIC_POOL_COMMAND,
        version => ?CHRYSO_ABI_VERSION,
        op => op_value(Op),
        slot => K,
        generation => G,
        body => Body
    }).

-spec op_value(op()) -> pos_integer().
op_value(bump) -> ?CHRYSO_POOL_OP_BUMP_ROUND;
op_value(commit) -> ?CHRYSO_POOL_OP_COMMIT_IDENTITY;
op_value(publish) -> ?CHRYSO_POOL_OP_PUBLISH_REQUEST;
op_value(ack) -> ?CHRYSO_POOL_OP_ACK_COMPLETION;
op_value(hint) -> ?CHRYSO_POOL_OP_HINT.

%% The op's body, held to the same generated checker beam_server holds it
%% to, so a malformed argument is refused here and never reaches the device.
-spec body(op(), term()) -> {ok, binary()} | error.
body(Op, Arg) ->
    try encode_body(Op, Arg) of
        Body ->
            case check_body(Op, Body) of
                ok -> {ok, Body};
                {error, _} -> error
            end
    catch
        error:_ -> error
    end.

-spec encode_body(op(), term()) -> binary().
encode_body(Op, none) when Op =:= bump; Op =:= hint ->
    chryso_abi_codec:pool_empty_body_to_binary(#{});
encode_body(commit, Ref) when is_integer(Ref) ->
    chryso_abi_codec:pool_commit_body_to_binary(#{workload_ref => Ref});
encode_body(ack, Ack) when is_integer(Ack) ->
    chryso_abi_codec:pool_ack_body_to_binary(#{ack => Ack});
encode_body(publish, #{id := Id, workload := W, deadline := D, kind := Kind, payload := P}) when
    is_binary(P), byte_size(P) =< ?PAYLOAD
->
    chryso_abi_codec:journal_entry_to_binary(#{
        generation => 0,
        sequence => 0,
        request_id => Id,
        workload_id => W,
        deadline_ticks => D,
        kind => chryso_abi_codec:request_kind_value(Kind),
        status => 0,
        payload_length => byte_size(P),
        flags => 0,
        payload => <<P/binary, 0:((?PAYLOAD - byte_size(P)) * 8)>>
    }).

-spec check_body(op(), binary()) -> ok | {error, chryso_abi_codec:reject()}.
check_body(Op, Body) when Op =:= bump; Op =:= hint -> chryso_abi_codec:check_pool_empty_body(Body);
check_body(commit, Body) -> chryso_abi_codec:check_pool_commit_body(Body);
check_body(ack, Body) -> chryso_abi_codec:check_pool_ack_body(Body);
check_body(publish, Body) -> chryso_abi_codec:check_pool_publish_body(Body).

-spec result({ok, atom()} | error) -> {ok, atom()} | {error, bad_result}.
result({ok, Atom}) -> {ok, Atom};
result(error) -> {error, bad_result}.

%% The answer is a function of the reply alone. Only BUMP_ROUND answers a
%% round; every other op's ok carries round 0.
-spec answer(op(), atom(), map()) -> answer().
answer(bump, ok, #{round := Round, ticks := Ticks}) when Round > 0 -> {ok, Round, Ticks};
answer(bump, Why, _R) -> {refused, Why};
answer(commit, ok, _R) -> ok;
answer(commit, Why, _R) -> {refused, Why};
answer(publish, ok, #{value := Seq}) -> {ok, Seq};
answer(publish, full, #{value := Ack}) -> {full, Ack};
answer(publish, Why, #{value := Ack}) -> {refused, Why, Ack};
answer(ack, ok, #{value := Ack}) -> {ok, Ack};
answer(ack, Why, _R) -> {refused, Why};
answer(hint, ok, #{value := Head}) -> {ok, Head};
answer(hint, idle, #{value := Head}) -> {idle, Head};
answer(hint, Why, _R) -> {refused, Why}.

%% The committed set and the hint counters. A hint refused because the slot
%% no longer runs this generation forgets the slot.
-spec account(op(), non_neg_integer(), pos_integer(), answer(), data()) -> data().
account(commit, K, G, ok, #{committed := C} = Data) ->
    Data#{committed := C#{K => G}};
account(hint, K, _G, Answer, #{hints := N} = Data) ->
    hinted(K, Answer, Data#{hints := N + 1});
account(_Op, _K, _G, _Answer, Data) ->
    Data.

-spec hinted(non_neg_integer(), answer(), data()) -> data().
hinted(_K, {ok, _}, #{hinted := N} = Data) ->
    Data#{hinted := N + 1};
hinted(_K, {idle, _}, #{idle := N} = Data) ->
    Data#{idle := N + 1};
hinted(K, {refused, Why}, #{committed := C} = Data) when
    Why =:= stale; Why =:= dormant; Why =:= invalid_identity
->
    Data#{committed := maps:remove(K, C)};
hinted(_K, _Answer, Data) ->
    Data.

-spec stats(data()) -> stats().
stats(#{committed := C, hints := H, hinted := Hd, idle := I}) ->
    #{committed => C, hints => H, hinted => Hd, idle => I}.

%% --- reads ------------------------------------------------------------------------

-spec read_slot(non_neg_integer(), data()) -> read().
read_slot(K, #{device := Device, layout := Layout}) ->
    Pool = bytes(Device:read_pool()),
    Root = bytes(Device:read_root()),
    {Stamp, Now} =
        case chryso_observe:view(chryso_root_page:knowledge(Root, [])) of
            unknown -> {{0, 0, 0}, 0};
            #{root_generation := G, beam_incarnation := I, seq := S, now := N} -> {{G, I, S}, N}
        end,
    #{root := Row, worker := Worker, stats := #{status_seq := Seq}} =
        lists:nth(K + 1, chryso_pool_page:slots(Pool, Root, Layout)),
    #{root => Row, root_stamp => Stamp, worker => Worker, seq => Seq, now => Now}.

%% Every slot's Root row and page facts from one pool snapshot, and Root's
%% fence from the same read of its page.
-spec snapshot(data()) -> snapshot().
snapshot(#{device := Device, layout := Layout}) ->
    Pool = bytes(Device:read_pool()),
    Root = bytes(Device:read_root()),
    Fence =
        case chryso_observe:view(chryso_root_page:knowledge(Root, [])) of
            unknown -> none;
            #{root_generation := G, seq := S} -> #{root_generation => G, seq => S}
        end,
    Slots = [
        #{slot => K, root => Row, worker => Worker, identity => Identity}
     || {#{slot := K, root := Row, worker := Worker}, Identity} <- lists:zip(
            chryso_pool_page:slots(Pool, Root, Layout), chryso_pool_page:identities(Pool, Layout)
        )
    ],
    #{slots => Slots, fence => Fence}.

%% Every slot's window and its worker's ack, from one pool snapshot. Root's
%% page is not needed: the ack and generation are the worker's own.
-spec completions(data()) -> #{non_neg_integer() => window()}.
completions(#{device := Device, layout := #{classes := Classes} = Layout}) ->
    Pool = bytes(Device:read_pool()),
    Windows = chryso_pool_page:completions(Pool, length(Classes)),
    Slots = chryso_pool_page:slots(Pool, <<>>, Layout),
    maps:from_list([
        {K, #{window => W, request_ack => Ack, worker_generation => generation(Worker)}}
     || {#{slot := K, worker := Worker, stats := #{request_ack := Ack}}, W} <- lists:zip(
            Slots, Windows
        )
    ]).

-spec generation(chryso_slot_observe:worker()) -> non_neg_integer().
generation(#{generation := G}) -> G;
generation(_) -> 0.

%% An unreadable file reads as no bytes, which the page decoders turn into
%% torn slots and an unknown Root.
-spec bytes({ok, binary()} | {error, term()}) -> binary().
bytes({ok, Bytes}) -> Bytes;
bytes({error, _}) -> <<>>.

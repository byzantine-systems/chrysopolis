-module(chryso_pool_port).
-moduledoc """
The sole owner of `/dev/chrysopool`. Slot controllers reach it through the
requests `read_request/1` and `bump_request/2` build, sent with
`gen_server:send_request/2`, so a controller never waits on the port.

| State | read a slot | bump a round | `state_timeout` |
|---|---|---|---|
| `closed` | served | `{not_sent, closed}` | reopen the command channel, backing off |
| `open` | served | sent on the held channel | none |

The command channel has one opener, so it is held for the port's life once
open. A failed call (`eio`, a reply that does not decode) closes it, answers
`lost` (the bump may have been applied) and the port reopens with backoff.

A slot read takes a fresh snapshot of the pool and of Root's page when it is
served, so every answer was read after its request arrived: a snapshot from
before would show a done bump as not done. Reads are not coalesced yet.

A slot read answers `#{root, root_stamp, worker, seq, now}`: Root's row for
the slot, Root's page stamp `{root_generation, beam_incarnation, seq}` and
counter, and the slot's page as `chryso_slot_observe` reads it with its
`status_seq`. An unreadable Root page gives row `unknown`, stamp `{0, 0, 0}`
and counter 0. A bump answers `{ok, Round, Ticks}`, `{refused, Why}`,
`{not_sent, closed}` or `lost`.
""".
-behaviour(gen_statem).

-include("orchestrator_abi.hrl").
-include_lib("kernel/include/logger.hrl").

-export([start_link/2, read_request/1, bump_request/2]).
-export([callback_mode/0, init/1, handle_event/4]).
-export_type([read/0, answer/0]).

-define(NAME, ?MODULE).
-define(META, #{domain => [chryso, orchestrator, pool]}).
-define(BACKOFF_FIRST, 100).
-define(BACKOFF_CAP, 5000).

-doc "One slot read.".
-type read() :: #{
    root := chryso_slot_observe:root_row(),
    root_stamp := {non_neg_integer(), non_neg_integer(), non_neg_integer()},
    worker := chryso_slot_observe:worker(),
    seq := non_neg_integer(),
    now := non_neg_integer()
}.

-doc "A bump's answer.".
-type answer() ::
    {ok, pos_integer(), non_neg_integer()} | {refused, atom()} | {not_sent, closed} | lost.

-type data() :: #{
    device := module(),
    layout := chryso_pool_page:layout(),
    handle := none | chryso_pool_device:handle(),
    backoff := pos_integer()
}.

-doc "Start the port over `Device`, a `chryso_pool_device` module, for a pool shaped `Layout`.".
-spec start_link(Device :: module(), Layout :: chryso_pool_page:layout()) -> gen_statem:start_ret().
start_link(Device, Layout) ->
    gen_statem:start_link({local, ?NAME}, ?MODULE, {Device, Layout}, []).

-doc "The server and request for one read of slot `K`.".
-spec read_request(K :: non_neg_integer()) -> {atom(), term()}.
read_request(K) ->
    {?NAME, {read_slot, K}}.

-doc "The server and request to bump slot `K`'s round, fenced by identity generation `G`.".
-spec bump_request(K :: non_neg_integer(), G :: pos_integer()) -> {atom(), term()}.
bump_request(K, G) ->
    {?NAME, {bump, K, G}}.

-doc false.
-spec callback_mode() -> handle_event_function.
callback_mode() ->
    handle_event_function.

%% Opens nothing: the first reopen is a zero timeout.
-doc false.
-spec init({module(), chryso_pool_page:layout()}) -> gen_statem:init_result(closed).
init({Device, Layout}) ->
    Data = #{device => Device, layout => Layout, handle => none, backoff => ?BACKOFF_FIRST},
    {ok, closed, Data, [{state_timeout, 0, reopen}]}.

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
handle_event({call, From}, {read_slot, K}, _State, Data) ->
    {keep_state_and_data, [{reply, From, read_slot(K, Data)}]};
handle_event({call, From}, {bump, _K, _G}, closed, _Data) ->
    {keep_state_and_data, [{reply, From, {not_sent, closed}}]};
handle_event({call, From}, {bump, K, G}, open, #{device := Device, handle := H} = Data) ->
    case bump(Device, H, K, G) of
        {ok, Answer} ->
            {keep_state_and_data, [{reply, From, Answer}]};
        {error, Reason} ->
            ?LOG_WARNING(#{what => pool_bump_lost, slot => K, reason => Reason}, ?META),
            ok = Device:close(H),
            Data1 = Data#{handle := none},
            {next_state, closed, Data1, [
                {reply, From, lost}, {state_timeout, ?BACKOFF_FIRST, reopen}
            ]}
    end;
handle_event({call, From}, _Other, _State, _Data) ->
    {keep_state_and_data, [{reply, From, {error, unknown_call}}]};
handle_event(Type, Content, _State, _Data) ->
    ?LOG_WARNING(#{what => unexpected, type => Type, content => Content}, ?META),
    keep_state_and_data.

%% --- internals --------------------------------------------------------------------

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

%% An unreadable file reads as no bytes, which the page decoders turn into
%% torn slots and an unknown Root.
-spec bytes({ok, binary()} | {error, term()}) -> binary().
bytes({ok, Bytes}) -> Bytes;
bytes({error, _}) -> <<>>.

-spec bump(module(), chryso_pool_device:handle(), non_neg_integer(), pos_integer()) ->
    {ok, answer()} | {error, term()}.
bump(Device, H, K, G) ->
    Command = chryso_abi_codec:pool_command_to_binary(#{
        magic => ?CHRYSO_MAGIC_POOL_COMMAND,
        version => ?CHRYSO_ABI_VERSION,
        op => ?CHRYSO_POOL_OP_BUMP_ROUND,
        slot => K,
        generation => G,
        body => <<0:(256 * 8)>>
    }),
    maybe
        {ok, Reply} ?= Device:call(H, Command),
        {ok, #{result := Wire, round := Round, ticks := Ticks}} ?=
            chryso_abi_codec:decode_pool_reply(Reply),
        {ok, Result} ?= result(chryso_abi_codec:pool_result_to_atom(Wire)),
        {ok, answer(Result, Round, Ticks)}
    end.

-spec result({ok, atom()} | error) -> {ok, atom()} | {error, bad_result}.
result({ok, Atom}) -> {ok, Atom};
result(error) -> {error, bad_result}.

-spec answer(atom(), non_neg_integer(), non_neg_integer()) -> answer().
answer(ok, Round, Ticks) when Round > 0 -> {ok, Round, Ticks};
answer(Why, _Round, _Ticks) -> {refused, Why}.

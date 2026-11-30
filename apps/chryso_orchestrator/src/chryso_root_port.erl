-module(chryso_root_port).
-moduledoc """
The sole owner of Root's devices. Reads return knowledge, never bytes.
Reads and commands are calls, which the controller engine sends with
`gen_server:send_request/2` from the requests `read_request/1` and
`command_request/4` build, so it never waits on one.

A command's answer is one of:

- `{ok, Result}`: Root answered with `Result` (`ok`, `rate_limited`, ...)
- `{not_sent, expired}`: its deadline passed while it was queued
- `{not_sent, {open, Reason}}`: the channel could not be opened (`ebusy`
  while a probe holds it), so nothing reached Root
- `lost`: the call reached Root but no answer came back (`eio`, a frame the
  codec rejects). Root may have acted

Only the first is an outcome. For the others the controller's deadline
fires and its next read settles what happened.

- `/dev/chrysoctl` has one opener, so the port holds it for one command
  only: open, write, read the reply, close. Other callers (`chryso_ctl`
  probes, a SYNC flood) get it between commands.
- A command still queued when its deadline passes is dropped unsent.
- A PPC blocks the whole TCB, and a call blocks this process, so the
  controller only ever sends requests and takes the answers as messages.
- The port counts the commands each controller hands it, for the newest
  controller only, so the count stays one entry. `received/2` lets a
  controller check that it sent exactly what it decided.
""".
-behaviour(gen_server).

-include("orchestrator_abi.hrl").
-include_lib("kernel/include/logger.hrl").

-export([
    start_link/1,
    read/2,
    read_request/1,
    command_request/4,
    slot_command_request/6,
    received/2,
    received_request/1,
    sync/1
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(NAME, ?MODULE).
-define(META, #{domain => [chryso, orchestrator]}).

-type state() :: #{device := module(), received := {pid(), non_neg_integer()} | none}.

-doc "A command's answer: Root's result, or why there is none.".
-type answer() :: {ok, chryso_lifecycle:result()} | {not_sent, expired | {open, term()}} | lost.
-export_type([answer/0]).

-doc "Start the port over `Device`, a `chryso_root_device` module.".
-spec start_link(Device :: module()) -> gen_server:start_ret().
start_link(Device) ->
    gen_server:start_link({local, ?NAME}, ?MODULE, Device, []).

-doc "One read of Root's status, as knowledge of `Drivers`. Exits on timeout.".
-spec read(Drivers :: [non_neg_integer()], Timeout :: non_neg_integer()) ->
    chryso_observe:knowledge().
read(Drivers, Timeout) ->
    gen_server:call(?NAME, {read, Drivers}, Timeout).

-doc "The server and request for one read of `Drivers`, for `gen_server:send_request/2`.".
-spec read_request(Drivers :: [non_neg_integer()]) -> {atom(), term()}.
read_request(Drivers) ->
    {?NAME, {read, Drivers}}.

-doc """
The server and request to restart `Child` fenced by `Fence`, unless the
monotonic millisecond `At` has passed when the port gets to it. The answer
is an `answer()`.
""".
-spec command_request(
    Ref :: pos_integer(), Child :: non_neg_integer(), Fence :: chryso_plan:fence(), At :: integer()
) -> {atom(), term()}.
command_request(Ref, Child, Fence, At) ->
    {?NAME, {command, Ref, Child, Fence, At}}.

-doc """
The server and request to START (`start`), STOP (`stop`) or RECLAIM
(`reclaim`, a quarantined slot back to stopped) pool slot `Child` at slot
generation `Gen`, fenced by Root's generation and status
sequence, unless the monotonic millisecond `At` has passed when the port
gets to it. The answer is an `answer()`, as for `command_request/4`.
""".
-spec slot_command_request(
    Ref :: term(),
    Op :: start | stop | reclaim,
    Child :: non_neg_integer(),
    Fence :: #{root_generation := non_neg_integer(), seq := non_neg_integer()},
    Gen :: pos_integer(),
    At :: integer()
) -> {atom(), term()}.
slot_command_request(Ref, Op, Child, Fence, Gen, At) when
    Op =:= start; Op =:= stop; Op =:= reclaim
->
    {?NAME, {slot_command, Ref, Op, Child, Fence, Gen, At}}.

-doc """
How many commands the port was handed by `From`. Called by `From` itself
once its requests are answered, every command it sent is counted.
""".
-spec received(From :: pid(), Timeout :: non_neg_integer()) -> non_neg_integer().
received(From, Timeout) ->
    gen_server:call(?NAME, {received, From}, Timeout).

-doc """
The server and request for `received/2`, for `gen_server:send_request/2`.
The port serves requests in order, so every command `Pid` sent before it is
counted.
""".
-spec received_request(Pid :: pid()) -> {atom(), term()}.
received_request(Pid) ->
    {?NAME, {received, Pid}}.

-doc "Returns once every earlier request has been handled.".
-spec sync(Timeout :: non_neg_integer()) -> ok.
sync(Timeout) ->
    gen_server:call(?NAME, sync, Timeout).

%% --- callbacks ------------------------------------------------------------------

%% Opens nothing: the channel is held per command, and a raw file closes with
%% its owner if the port dies mid-call.
-doc false.
-spec init(module()) -> {ok, state()}.
init(Device) ->
    {ok, #{device => Device, received => none}}.

-doc false.
-spec handle_call(term(), gen_server:from(), state()) -> {reply, term(), state()}.
handle_call({read, Drivers}, _From, #{device := Device} = State) ->
    Known =
        case Device:read_status() of
            {ok, Bytes} -> chryso_root_page:knowledge(Bytes, Drivers);
            {error, _} -> chryso_observe:unknown()
        end,
    {reply, Known, State};
handle_call({command, Ref, Child, Fence, At}, {Pid, _}, #{received := Received} = State0) ->
    State = State0#{received := count(Pid, Received)},
    case erlang:monotonic_time(millisecond) >= At of
        true ->
            ?LOG_INFO(#{what => command_expired, ref => Ref, child => Child}, ?META),
            {reply, {not_sent, expired}, State};
        false ->
            {reply, send(Ref, Child, Fence, State), State}
    end;
handle_call(
    {slot_command, Ref, Op, Child, Fence, Gen, At}, {Pid, _}, #{received := Received} = State0
) ->
    State = State0#{received := count(Pid, Received)},
    case erlang:monotonic_time(millisecond) >= At of
        true ->
            {reply, {not_sent, expired}, State};
        false ->
            #{root_generation := RG, seq := S} = Fence,
            Opcode =
                case Op of
                    start -> ?CHRYSO_PP_OPCODE_START_SLOT;
                    stop -> ?CHRYSO_PP_OPCODE_STOP_CHILD;
                    reclaim -> ?CHRYSO_PP_OPCODE_RECLAIM_SLOT
                end,
            {reply, call(Opcode, [Child, RG, S, Gen], Ref, Child, State), State}
    end;
handle_call(sync, _From, State) ->
    {reply, ok, State};
handle_call({received, Pid}, _From, #{received := Received} = State) ->
    Count =
        case Received of
            {Pid, N} -> N;
            _ -> 0
        end,
    {reply, Count, State};
handle_call(_Other, _From, State) ->
    {reply, {error, unknown_call}, State}.

-doc false.
-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(Other, State) ->
    ?LOG_WARNING(#{what => unexpected, type => cast, content => Other}, ?META),
    {noreply, State}.

%% A new controller incarnation replaces the old one's count.
-spec count(pid(), {pid(), non_neg_integer()} | none) -> {pid(), non_neg_integer()}.
count(Pid, {Pid, N}) -> {Pid, N + 1};
count(Pid, _Other) -> {Pid, 1}.

-doc false.
-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info(Info, State) ->
    ?LOG_WARNING(#{what => unexpected, type => info, content => Info}, ?META),
    {noreply, State}.

%% --- internals ------------------------------------------------------------------

-spec send(pos_integer(), non_neg_integer(), chryso_plan:fence(), state()) -> answer().
send(Ref, Child, Fence, State) ->
    #{root_generation := G, seq := S, lifetime := L} = Fence,
    call(?CHRYSO_PP_OPCODE_RESTART_CHILD, [Child, G, S, L], Ref, Child, State).

%% One command over /dev/chrysoctl, held for that command only.
-spec call(pos_integer(), [non_neg_integer()], term(), non_neg_integer(), state()) -> answer().
call(Opcode, Args, Ref, Child, #{device := Device}) ->
    Command = chryso_abi_codec:ctl_command_to_binary(#{
        magic => ?CHRYSO_MAGIC_COMMAND,
        version => ?CHRYSO_ABI_VERSION,
        opcode => Opcode,
        args => Args
    }),
    case Device:open_ctl() of
        {ok, H} ->
            Reply = result(Device:call(H, Command)),
            ok = Device:close(H),
            answer(Reply, Ref, Child);
        {error, Reason} ->
            ?LOG_INFO(
                #{what => command_not_sent, ref => Ref, child => Child, reason => Reason}, ?META
            ),
            {not_sent, {open, Reason}}
    end.

-spec answer({ok, chryso_lifecycle:result()} | {error, term()}, term(), non_neg_integer()) ->
    answer().
answer({ok, Result}, Ref, Child) ->
    ?LOG_INFO(#{what => command, ref => Ref, child => Child, result => Result}, ?META),
    {ok, Result};
answer({error, Reason}, Ref, Child) ->
    ?LOG_WARNING(#{what => command_lost, ref => Ref, child => Child, reason => Reason}, ?META),
    lost.

-spec result({ok, binary()} | {error, term()}) -> {ok, chryso_lifecycle:result()} | {error, term()}.
result({ok, Reply}) ->
    case chryso_abi_codec:decode_ctl_reply(Reply) of
        {ok, #{result := Value}} ->
            case chryso_abi_codec:ctl_result_to_atom(Value) of
                {ok, Result} -> {ok, Result};
                error -> {error, {bad_result, Value}}
            end;
        {error, Reject} ->
            {error, Reject}
    end;
result({error, _} = Error) ->
    Error.

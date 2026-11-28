-module(pool_device_script).
-moduledoc """
A scripted `chryso_pool_device` for `chryso_pool_port_tests`: opens and calls
answer from queues the test fills, reads answer the bytes it set, and every
call is counted.
""".
-behaviour(chryso_pool_device).
-behaviour(gen_server).

-export([read_pool/0, read_root/0, open_cmd/0, call/2, close/1]).
-export([start/0, stop/0, set/2, push/2, count/1, calls/0]).
-export([init/1, handle_call/3, handle_cast/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

start() -> gen_server:start({local, ?MODULE}, ?MODULE, [], []).

stop() ->
    case whereis(?MODULE) of
        undefined -> ok;
        _ -> gen_server:stop(?MODULE)
    end.

%% set(pool | root, Bytes); push(open | call, Answer).
set(Key, Value) -> gen_server:call(?MODULE, {set, Key, Value}).
push(Key, Answer) -> gen_server:call(?MODULE, {push, Key, Answer}).
count(Key) -> gen_server:call(?MODULE, {count, Key}).
calls() -> gen_server:call(?MODULE, calls).

read_pool() -> gen_server:call(?MODULE, {do, read_pool}).
read_root() -> gen_server:call(?MODULE, {do, read_root}).
open_cmd() -> gen_server:call(?MODULE, {do, open}).
call(_H, Command) -> gen_server:call(?MODULE, {do, call, Command}).
close(_H) -> gen_server:call(?MODULE, {do, close}).

init([]) ->
    {ok, #{pool => <<>>, root => <<>>, open => [], call => [], counts => #{}, commands => []}}.

handle_call({set, K, V}, _From, S) ->
    {reply, ok, S#{K := V}};
handle_call({push, K, A}, _From, S) ->
    {reply, ok, S#{K := maps:get(K, S) ++ [A]}};
handle_call({count, K}, _From, #{counts := C} = S) ->
    {reply, maps:get(K, C, 0), S};
handle_call(calls, _From, #{commands := Cs} = S) ->
    {reply, lists:reverse(Cs), S};
handle_call({do, Op}, _From, S) ->
    do(Op, none, S);
handle_call({do, call, Command}, _From, #{commands := Cs} = S) ->
    do(call, none, S#{commands := [Command | Cs]}).

handle_cast(_Msg, S) ->
    {noreply, S}.

do(Op, _Arg, #{counts := C} = S0) ->
    S = S0#{counts := C#{Op => maps:get(Op, C, 0) + 1}},
    case Op of
        read_pool ->
            {reply, {ok, maps:get(pool, S)}, S};
        read_root ->
            {reply, {ok, maps:get(root, S)}, S};
        close ->
            {reply, ok, S};
        _ ->
            case maps:get(Op, S) of
                [] -> {reply, {error, unscripted}, S};
                [A | Rest] -> {reply, A, S#{Op := Rest}}
            end
    end.

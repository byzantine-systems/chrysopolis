-module(controller_fake_server).
-moduledoc """
The server `prop_controller`'s engine reads from and commands: counts for
keys `a` and `b` under a stamp `{1, Seq}`, a scale command that sets a count
and bumps the stamp, and a count of commands per caller. It can be
suspended, so every request waits until `resume/0` answers it in order, and
killed, so its pending requests die with it.
""".
-behaviour(gen_server).

-export([start/0, stop/0, suspend/0, resume/0, sync/0]).
-export([init/1, handle_call/3, handle_cast/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

start() ->
    gen_server:start({local, ?MODULE}, ?MODULE, [], []).

stop() ->
    case whereis(?MODULE) of
        undefined ->
            ok;
        Pid ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive
                {'DOWN', Ref, process, Pid, _} -> ok
            end
    end.

suspend() -> gen_server:call(?MODULE, suspend).
resume() -> gen_server:call(?MODULE, resume).
sync() -> gen_server:call(?MODULE, sync).

init([]) ->
    {ok, #{seq => 0, counts => #{a => 0, b => 0}, sent => #{}, held => none}}.

handle_call(suspend, _From, S) ->
    {reply, ok, S#{held := []}};
handle_call(resume, _From, #{held := Held} = S) when is_list(Held) ->
    S1 = lists:foldl(
        fun({Req, From}, Acc) -> serve(Req, From, Acc) end, S#{held := none}, lists:reverse(Held)
    ),
    {reply, ok, S1};
handle_call(resume, _From, S) ->
    {reply, ok, S};
handle_call(sync, _From, S) ->
    {reply, ok, S};
handle_call(Req, From, #{held := Held} = S) when is_list(Held) ->
    {noreply, S#{held := [{Req, From} | Held]}};
handle_call(Req, From, S) ->
    {noreply, serve(Req, From, S)}.

handle_cast(_Msg, S) ->
    {noreply, S}.

serve(read, From, #{seq := Seq, counts := C} = S) ->
    gen_server:reply(From, {{1, Seq}, C}),
    S;
serve({scale, K, N}, {Pid, _} = From, #{seq := Seq, counts := C, sent := Sent} = S) ->
    gen_server:reply(From, acted),
    S#{seq := Seq + 1, counts := C#{K := N}, sent := Sent#{Pid => maps:get(Pid, Sent, 0) + 1}};
serve({sent, Pid}, From, #{sent := Sent} = S) ->
    gen_server:reply(From, maps:get(Pid, Sent, 0)),
    S.

-module(raises).
-moduledoc """
Observe whether a function raises, without catching anything: the function
runs in its own monitored process and the outcome is the `'DOWN'` reason,
matched. For laws whose documented behaviour is a raise (a guard refusing a
bad argument, `badarg` from a constructor).

The emulator reports an uncaught error as a crash report, which reaches
logger after the `'DOWN'` does; a law that raises on purpose in every case
would flood the log. So every child is recorded in a named ETS set before it
runs, and one primary filter, installed once and left in place, drops the
reports of recorded pids, late ones included. The filter checks the table
exists, so it is harmless once the test process that owns it has gone.
""".

-export([outcome/1, quiet/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(CHILDREN, raises_children).
-define(FILTER, raises_quiet).

%% `{returned, Value}`, or `{raised, Reason}` with the exception's reason
%% (`badarg`, `function_clause`, ...).
outcome(Fun) ->
    ok = quiet_children(),
    Self = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        receive
            go -> Self ! {?MODULE, self(), Fun()}
        end
    end),
    true = ets:insert(?CHILDREN, {Pid}),
    Pid ! go,
    %% The value, sent before the child ends, arrives before its 'DOWN'.
    receive
        {'DOWN', Ref, process, Pid, normal} ->
            receive
                {?MODULE, Pid, Value} -> {returned, Value}
            end;
        {'DOWN', Ref, process, Pid, {Reason, Stack}} when is_list(Stack) ->
            {raised, Reason}
    end.

quiet_children() ->
    _ =
        case ets:whereis(?CHILDREN) of
            undefined -> ets:new(?CHILDREN, [named_table, public, set]);
            Table -> Table
        end,
    install_filter().

install_filter() ->
    #{filters := Filters} = logger:get_primary_config(),
    case lists:keymember(?FILTER, 1, Filters) of
        true -> ok;
        false -> logger:add_primary_filter(?FILTER, {fun ?MODULE:quiet/2, ?CHILDREN})
    end.

quiet(#{meta := #{pid := Pid}}, Table) ->
    case ets:whereis(Table) =/= undefined andalso ets:member(Table, Pid) of
        true -> stop;
        false -> ignore
    end;
quiet(_Event, _Table) ->
    ignore.

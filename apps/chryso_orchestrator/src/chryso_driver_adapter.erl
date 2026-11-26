-module(chryso_driver_adapter).
-moduledoc """
The `chryso_controller_adapter` of the driver controller (`chryso_lifecycle`):
it reads Root's status through `chryso_root_port`, sends restarts through
it, and keeps each driver's newest wanted tick across a controller restart.

Params: `#{drivers := [Child]}`.
""".
-behaviour(chryso_controller_adapter).

-include_lib("kernel/include/logger.hrl").

-export([read/1, observation/4, perform/3, outcome/4, deadline/3, sent/2, remember/3, recall/1]).

-define(META, #{domain => [chryso, orchestrator]}).

-doc false.
-spec read(#{drivers := [non_neg_integer()]}) -> {atom(), term()}.
read(#{drivers := Drivers}) ->
    chryso_root_port:read_request(Drivers).

-doc false.
-spec observation(
    {reply, chryso_observe:knowledge()} | lost, pos_integer(), non_neg_integer(), map()
) ->
    [chryso_lifecycle:input()].
observation({reply, Knowledge}, N, _Now, _Params) ->
    [{observed, #{read => N, knowledge => Knowledge}}];
observation(lost, N, _Now, _Params) ->
    [{observed, #{read => N, knowledge => chryso_observe:unknown()}}].

-doc false.
-spec perform(chryso_lifecycle:effect(), #{term() => integer()}, map()) ->
    {request, pos_integer(), {atom(), term()}} | ok.
perform({command, Ref, Child, Fence}, Deadlines, _Params) ->
    {request, Ref, chryso_root_port:command_request(Ref, Child, Fence, maps:get(Ref, Deadlines))};
perform({publish, Conditions}, _Deadlines, _Params) ->
    ?LOG_INFO(#{what => conditions, conditions => Conditions}, ?META),
    ok.

-doc false.
-spec outcome(chryso_lifecycle:effect(), chryso_root_port:answer(), non_neg_integer(), map()) ->
    [chryso_lifecycle:input()].
outcome({command, Ref, _, _}, {ok, Result}, Mark, _Params) ->
    [{reply, Ref, Result, Mark}];
outcome(_Effect, {not_sent, _Why}, _Mark, _Params) ->
    [];
outcome(_Effect, lost, _Mark, _Params) ->
    [].

-doc false.
-spec deadline(chryso_lifecycle:effect(), non_neg_integer(), map()) -> [chryso_lifecycle:input()].
deadline({command, Ref, _, _}, Mark, _Params) ->
    [{deadline, Ref, Mark}].

-doc false.
-spec sent(pid(), map()) -> {atom(), term()}.
sent(Pid, _Params) ->
    chryso_root_port:received_request(Pid).

-doc false.
-spec remember({want, non_neg_integer(), term()}, {ok, non_neg_integer()}, none | map()) ->
    #{non_neg_integer() => non_neg_integer()}.
remember({want, Child, _T}, {ok, Tick}, none) ->
    #{Child => Tick};
remember({want, Child, _T}, {ok, Tick}, Wants) ->
    Wants#{Child => max(Tick, maps:get(Child, Wants, 0))}.

-doc false.
-spec recall(none | #{non_neg_integer() => non_neg_integer()}) ->
    [{want, non_neg_integer(), non_neg_integer()}].
recall(none) ->
    [];
recall(Wants) ->
    lists:sort([{want, C, T} || C := T <- Wants]).

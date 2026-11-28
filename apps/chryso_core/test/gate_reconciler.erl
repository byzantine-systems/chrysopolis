-module(gate_reconciler).
-moduledoc """
A gate for `chryso_waves` tests: one key, `gate`, whose `ready` is what the
last `{set, Boolean}` said. It emits nothing, ignores every other event and
every read, and is never in flight.
""".
-behaviour(chryso_reconciler).

-export([init/1, observe/2, event/2, plan/1, report/1, phase/1, kind/1, transitions/0, admit/2]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

init(#{ready := R}) when is_boolean(R) ->
    {ok, #{ready => R, now => 0}};
init(_) ->
    {error, {bad_config, ready}}.

observe(_Obs, M) ->
    M.

event({set, R}, M) when is_boolean(R) ->
    M#{ready := R};
event({tick, T}, #{now := Now} = M) when is_integer(T) ->
    M#{now := max(T, Now)};
event(_Other, M) ->
    M.

plan(M) ->
    {[], M}.

report(#{ready := R, now := Now}) ->
    {_, C} = chryso_cond:set(ready, R, gate, 1, Now, chryso_cond:new()),
    #{conditions => #{gate => C}, wake => chryso_wake:converged()}.

phase(_M) ->
    idle.

kind({observed, _}) -> observed;
kind({set, _}) -> set;
kind({tick, _}) -> tick;
kind(_) -> other.

transitions() ->
    [{idle, K, idle} || K <- [observed, set, tick, other]].

admit({set, R}, _M) when is_boolean(R) ->
    {ok, ok, [{set, R}]};
admit(_, _M) ->
    {error, bad_intent}.

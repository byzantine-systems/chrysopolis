-module(chryso_core_cluster_SUITE).
-moduledoc """
The fence law across nodes. A `peer` node hosts a simulated Root
(`chryso_sim_root`). This node sends fenced restart intents to it over
distribution. Replies may be lost (the effect happens, the reply does not
arrive) and the connection may drop between attempts. A caller retries the
same words until it gets a reply.

Law, observed through Snabbkaffe's trace of `sim_effect` and the replies:
every intent to a live driver has exactly one effect, and its final reply is
`ok` or `already_done`. An intent to a gone child has no effect and is
refused.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("snabbkaffe/include/snabbkaffe.hrl").

-export([all/0, init_per_testcase/2, end_per_testcase/2]).
-export([fenced_intent_has_one_effect/1]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

all() ->
    [fenced_intent_has_one_effect].

%% The peer, its simulated Root and the trace live for the whole case. The
%% peer is started unlinked so it does not depend on which CT process runs
%% which callback, and end_per_testcase stops it whatever the case did.
init_per_testcase(_Case, Config) ->
    {Peer, Node} = start_peer(),
    ok = peer:call(Peer, application, ensure_started, [snabbkaffe]),
    {ok, _} = peer:call(Peer, chryso_sim_root, start, [config()]),
    ok = snabbkaffe:start_trace(),
    %% Runs on the collector: makes Node forward its trace here.
    ok = snabbkaffe:forward_trace(Node),
    [{peer, Peer}, {node, Node} | Config].

end_per_testcase(_Case, Config) ->
    ok = snabbkaffe:stop(),
    peer:stop(proplists:get_value(peer, Config)).

start_peer() ->
    %% The model and the simulated Root it hosts, wherever the build put
    %% them: rebar3 keeps test modules apart from the sources.
    Dirs = lists:usort([filename:dirname(code:which(M)) || M <- [chryso_root, chryso_sim_root]]),
    {ok, Peer, Node} = peer:start(#{
        name => peer:random_name(sim),
        host => "127.0.0.1",
        longnames => true,
        %% A control channel outside distribution, so a dropped connection
        %% does not stop the peer.
        connection => standard_io,
        args => ["-pa" | Dirs] ++ ["-setcookie", atom_to_list(erlang:get_cookie())]
    }),
    {Peer, Node}.

fenced_intent_has_one_effect(Config) ->
    Node = proplists:get_value(node, Config),
    true = proper:quickcheck(law(Node), [{numtests, 40}, {to_file, user}]).

%% Each run starts from a fresh model and an empty trace, so a run that
%% failed part way leaves nothing behind for the next one or for shrinking.
law(Node) ->
    ?FORALL(
        Plan,
        plan(),
        begin
            ok = chryso_sim_root:reset(Node, config()),
            ok = snabbkaffe:cleanup(),
            Outcomes = [intent(Node, Step) || Step <- Plan],
            Trace = snabbkaffe:collect_trace(200),
            Effects = ?projection(child, ?of_kind(sim_effect, Trace)),
            ?WHENFAIL(
                ct:pal("plan=~p~noutcomes=~p~neffects=~p", [Plan, Outcomes, Effects]),
                aggregate(
                    [L || {_, _, #{losses := L}} <- Outcomes],
                    lists:all(fun holds/1, Outcomes) andalso
                        Effects =:= [C || {C, live, _} <- Outcomes]
                )
            )
        end
    ).

%% One intent: observe, then send the same fenced words until a reply
%% arrives, dropping replies and the connection as the plan says.
intent(Node, {Child, Losses, Disconnect}) ->
    #{records := Records, seq := Seq} = chryso_sim_root:observe(Node),
    #{state := State, lifetime := Lifetime} = maps:get(Child, Records),
    Args = [Child, 1, Seq, Lifetime],
    Reply = attempt(Node, Args, Losses, Disconnect),
    {Child, State, #{reply => Reply, losses => length(Losses)}}.

%% Sends the same words until a reply arrives. A dropped reply is a timeout,
%% after which the connection may be dropped too, as the plan says.
attempt(Node, Args, [Drop | Rest], Disconnect) ->
    case chryso_sim_root:command(Node, 2, Args, #{drop_reply => Drop}) of
        {ok, #{result := Result}} ->
            Result;
        timeout ->
            Disconnect andalso erlang:disconnect_node(Node),
            attempt(Node, Args, Rest, Disconnect);
        %% An unreachable Root is an outcome the law rejects, with the plan
        %% printed, rather than a crash in the middle of the run.
        {error, Reason} ->
            {error, Reason}
    end;
attempt(Node, Args, [], Disconnect) ->
    attempt(Node, Args, [false], Disconnect).

holds({_, live, #{reply := R}}) -> R =:= ok orelse R =:= already_done;
holds({_, gone, #{reply := R}}) -> R =:= refused.

config() ->
    #{
        mapped => true,
        now => 1000,
        tokens => 1000,
        refill => 1000,
        hard_max => 64,
        entry => 16#200000,
        pp => 11,
        beam => 5,
        present => 16#2f,
        drivers => 16#0f,
        compiled => [3, 3, 3, 3, 3, 2],
        generation => 1,
        incarnation => 1,
        seq => 2,
        abi => 1,
        cntfrq => 62500000
    }.

%% Intents to drivers, each with up to two lost replies before one that
%% arrives, and sometimes a dropped connection after a loss.
plan() ->
    list({integer(0, 3), list_of_losses(), boolean()}).

list_of_losses() ->
    ?LET(N, integer(0, 2), lists:duplicate(N, true)).

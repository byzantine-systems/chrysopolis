-module(chryso_slot_sup).
-moduledoc """
The slot controllers, a dynamic supervisor of `temporary` children: it never
restarts one. Restarting belongs to the pool operator, which backs off and
quarantines per slot (`chryso_pool_set`), so a slot that crashes in a loop
cannot spend this supervisor's intensity and take the others down with it.
Children are started only by `chryso_slot_keeper`.
""".
-behaviour(supervisor).

-export([start_link/1, init/1]).

-doc "Start the supervisor; each child is `chryso_slots:start_slot(Config, K)`.".
-spec start_link(Config :: chryso_slots:config()) -> supervisor:startlink_ret().
start_link(Config) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, Config).

-doc false.
-spec init(chryso_slots:config()) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init(Config) ->
    Flags = #{strategy => simple_one_for_one, intensity => 0, period => 1},
    Child = #{
        id => chryso_slot,
        start => {chryso_slots, start_slot, [Config]},
        restart => temporary,
        shutdown => 2000
    },
    {ok, {Flags, [Child]}}.

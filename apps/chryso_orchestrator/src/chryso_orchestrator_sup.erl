-module(chryso_orchestrator_sup).
-moduledoc """
The top of the tree, `one_for_one` over two independent halves:

1. `chryso_driver_sup`: Root's port and the driver controllers.
2. `chryso_pool_sup`, only when a pool is configured: the pool's port, its
   slot controllers, their keeper and the operator.

The halves share no process and no device handle, so a crash one half
absorbs never restarts the other. Each half has its own restart intensity.
This supervisor has none: a half that spends its own stops the tree, the
application with it, and so the BEAM, which Root counts against its budget.
A crash loop never hides inside a restarted half.
""".
-behaviour(supervisor).

-export([start_link/2, start_link/3, init/1]).

-doc "Start the tree with no pool.".
-spec start_link(Device :: module(), Config :: chryso_lifecycle_ctl:config()) ->
    supervisor:startlink_ret().
start_link(Device, Config) ->
    start_link(Device, Config, none).

-doc "Start the tree over Root's `Device`, with the drivers' `Config` and the pool's, if any.".
-spec start_link(
    Device :: module(),
    Config :: chryso_lifecycle_ctl:config(),
    Pool :: none | chryso_slots:config()
) -> supervisor:startlink_ret().
start_link(Device, Config, Pool) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, {Device, Config, Pool}).

-doc false.
-spec init({module(), chryso_lifecycle_ctl:config(), none | chryso_slots:config()}) ->
    {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init({Device, Config, Pool}) ->
    Flags = #{strategy => one_for_one, intensity => 0, period => 1},
    Drivers = #{
        id => chryso_driver_sup,
        start => {chryso_driver_sup, start_link, [Device, Config]},
        type => supervisor,
        shutdown => infinity
    },
    Pools =
        case Pool of
            none ->
                [];
            #{} ->
                [
                    #{
                        id => chryso_pool_sup,
                        start => {chryso_pool_sup, start_link, [Pool]},
                        type => supervisor,
                        shutdown => infinity
                    }
                ]
        end,
    {ok, {Flags, [Drivers | Pools]}}.

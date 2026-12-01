-module(chryso_pool_sup).
-moduledoc """
The pool, `rest_for_one`, in dependency order:

1. `chryso_pool_port`, the one owner of `/dev/chrysopool`.
2. `chryso_slot_sup`, the slot controllers, which read and bump through it.
3. `chryso_slot_keeper`, which starts and watches them.
4. `chryso_pool_operator`, which keeps one controller per slot through it.
5. `chryso_pool_fleet`, the slot lifecycle (`chryso_slot_fleet`): which
   workload runs where, committed and started through the ports.
6. `chryso_dispatch`, which routes work to the slots the lifecycle has
   ready.
7. `chryso_metrics_sup`, which keeps `chryso_metrics`, the sampler that
   reads all three without blocking on any (B6.11), and keeps its crashes
   out of this supervisor's intensity.

A port crash restarts everything after it, each controller starting again
from what it reads. A keeper crash restarts the keeper and the operator, and
leaves the slot controllers running: the new keeper adopts them. An operator
crash restarts the operator and the dispatcher; the operator reads back the
keeper's crash times. A dispatcher crash restarts only the dispatcher: its
callers get `{error, down}`, and work it had published runs to completion
unanswered, since a ledger lives in exactly one incarnation. The sampler
is last: nothing depends on it, and a crash anywhere before it restarts it
with an empty ring, so no read in its history mixes two incarnations. Its
own crashes restart only it, a few times, and then leave it gone: an
observer never stops the pool it observes.
""".
-behaviour(supervisor).

-export([start_link/1, init/1]).

-doc "Start the pool from a validated `Config`.".
-spec start_link(Config :: chryso_slots:config()) -> supervisor:startlink_ret().
start_link(Config) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, Config).

-doc false.
-spec init(chryso_slots:config()) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init(#{device := Device, layout := Layout} = Config) ->
    Flags = #{strategy => rest_for_one, intensity => 3, period => 10},
    Children = [
        #{
            id => chryso_pool_port,
            start =>
                {chryso_pool_port, start_link, [
                    Device, Layout, #{scan_ms => maps:get(scan_ms, Config, 0)}
                ]},
            shutdown => 2000
        },
        #{
            id => chryso_slot_sup,
            start => {chryso_slot_sup, start_link, [Config]},
            type => supervisor,
            shutdown => infinity
        },
        #{
            id => chryso_slot_keeper,
            start => {chryso_slot_keeper, start_link, [chryso_slots:slots(Config)]},
            shutdown => 2000
        },
        #{
            id => chryso_pool_operator,
            start =>
                {chryso_controller, start_link, [
                    chryso_pool_operator, chryso_slots:operator_spec(Config)
                ]},
            shutdown => 2000
        },
        #{
            id => chryso_pool_fleet,
            start =>
                {chryso_controller, start_link, [
                    chryso_pool_fleet, chryso_slots:fleet_spec(Config)
                ]},
            shutdown => 2000
        },
        #{
            id => chryso_dispatch,
            start => {chryso_dispatch, start_link, [dispatch(Config)]},
            shutdown => 2000
        },
        #{
            id => chryso_metrics_sup,
            start => {chryso_metrics_sup, start_link, [metrics(Config)]},
            type => supervisor,
            shutdown => infinity
        }
    ],
    {ok, {Flags, Children}}.

%% The dispatcher's config: the pool's own `dispatch` overrides on top of
%% the defaults. 13 pending per slot is what the request journal holds
%% after its work reserve (15 entries, reserve 2).
-spec dispatch(chryso_slots:config()) -> chryso_dispatch:config().
dispatch(#{layout := #{classes := Classes}} = Config) ->
    Defaults = #{
        slot_max => 13,
        keep => 64,
        burst => 64,
        window => 1000,
        max_pending => 256,
        drain_ms => 20,
        routes_ms => 250,
        routes => fun() -> chryso_slots:ready_routes(Classes) end
    },
    maps:merge(Defaults, maps:get(dispatch, Config, #{})).

-spec metrics(chryso_slots:config()) -> chryso_metrics:config().
metrics(#{layout := #{classes := Classes}} = Config) ->
    maps:merge(
        #{period_ms => 1000, ring => 256, classes => Classes}, maps:get(metrics, Config, #{})
    ).

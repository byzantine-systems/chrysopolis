-module(chryso_metrics_sup).
-moduledoc """
The sampler's two supervisors, so that its crashes stay its own.

`chryso_metrics` observes the pool and nothing depends on it. As a child of
the pool supervisor its restarts counted against the pool's intensity, so a
sampler that crashed on every tick stopped the pool it was measuring.

- The outer supervisor (`start_link/1`) is the pool supervisor's last child,
  permanent. Its one child is `temporary`, so it never restarts anything,
  never spends an intensity and never exits because of the sampler.
- That child is the inner supervisor (`start_retrying/1`), which restarts
  the sampler up to 3 times in 60 s and then gives up and exits.

A sampler that keeps crashing therefore ends up gone, with the pool
untouched: a call to it is `noproc`, which a reader takes as no metric,
never as zero. When an earlier child of the pool restarts, the outer
supervisor restarts with the rest (`rest_for_one`) and starts both again,
the sampler with an empty ring.
""".
-behaviour(supervisor).

-export([start_link/1, start_retrying/1, init/1]).

-doc "Start the outer supervisor with the sampler's validated `Config`.".
-spec start_link(Config :: chryso_metrics:config()) -> supervisor:startlink_ret().
start_link(Config) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, {outer, Config}).

-doc "Start the inner supervisor, which restarts the sampler a few times.".
-spec start_retrying(Config :: chryso_metrics:config()) -> supervisor:startlink_ret().
start_retrying(Config) ->
    supervisor:start_link(?MODULE, {retrying, Config}).

-doc false.
-spec init({outer | retrying, chryso_metrics:config()}) ->
    {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init({outer, Config}) ->
    %% The intensity is never spent, since the one child is `temporary`. Were
    %% that child ever made restartable, its first exit would stop this
    %% supervisor and be charged to the pool: the opposite of its purpose.
    Flags = #{strategy => one_for_one, intensity => 0, period => 1},
    Retrying = #{
        id => retrying,
        start => {?MODULE, start_retrying, [Config]},
        restart => temporary,
        type => supervisor,
        shutdown => infinity
    },
    {ok, {Flags, [Retrying]}};
init({retrying, Config}) ->
    Flags = #{strategy => one_for_one, intensity => 3, period => 60},
    Sampler = #{
        id => chryso_metrics,
        start => {chryso_metrics, start_link, [Config]},
        shutdown => 2000
    },
    {ok, {Flags, [Sampler]}}.

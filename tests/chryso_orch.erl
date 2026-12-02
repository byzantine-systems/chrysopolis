-module(chryso_orch).
-moduledoc """
Probes for `apps/chryso_orchestrator`, one per testbed step: `want/3`,
`rewant/2`, `absorb/3`, `held_want/2`, `look/2`, and `replay/1` for the
in-situ audit. Each starts the
application on first use and emits one framed run after its work, so a frame
never crosses a restart it asked for. Results are data in the frame, never a
crash. Waits poll Root a bounded number of times, since Root publishes no
completion notification.
""".

-export([
    want/3,
    rewant/2,
    absorb/3,
    held_want/2,
    look/2,
    replay/1,
    ensure/0,
    ensure/1,
    load_modules/0,
    preload/1
]).

-define(APPS, [
    {telemetry, "/lib/telemetry/ebin"},
    {chryso_core, "/lib/chryso_core/ebin"},
    {chryso_abi, "/lib/chryso_abi/ebin"},
    {chryso_orchestrator, "/lib/chryso_orchestrator/ebin"}
]).
-define(ENV, [
    {settle_ms, 0},
    {floor, 0},
    {scan_ms, 250},
    {deadline_ms, 1000}
]).
%% Waits read up to ROUNDS times, PAUSE ms apart. QUIET reads let a command
%% the reads caused run before the probe reports. A flood ends by itself after
%% FLOOD_MS even if nothing stops it.
-define(ROUNDS, 40).
-define(FLOOD_MS, 10000).
-define(QUIET, 4).
-define(PAUSE, 100).

-doc """
Ask for one restart of `Child` after the page read now. With `Flood`, a
`chryso_flood` is rate limited by Root first, runs while the want is
made, and is stopped before the want settles. `outcome` is `held`, `failed`,
`gone`, `timeout`, or the orchestrator's error. `flood_limited` counts the
flood's rate-limited rounds. `asked` is how many commands Root counted
during the want, not counting the probe's own SYNCs (and the flood's, when
flooded): Root's own evidence of whether it was asked at all.
""".
-spec want(atom(), non_neg_integer(), boolean()) -> ok.
want(Tag, Child, Flood) ->
    ok = ensure(),
    ok = chryso_orchestrator:scan(),
    {Before, _} = tallies(),
    Flooder = flood(Flood),
    Requested = chryso_orchestrator:want(Child),
    ok = read_for(?QUIET),
    #{limited := Limited} = Rounds = unflood(Flooder),
    Outcome =
        case Requested of
            {ok, _Tick} -> poll(fun() -> settled(Child) end, ?ROUNDS, timeout);
            {error, Reason} -> Reason
        end,
    {After, Retries} = tallies(),
    %% The delta holds one of the two measuring SYNCs, whichever way Root
    %% counts the call it is replying to, plus the retries of the second one
    %% and every flood round that reached Root.
    Asked = After - Before - 1 - Retries - reached(Rounds),
    emit("ORCH_WANT.", Tag, [
        {want, [{child, Child}, {outcome, Outcome}, {flood_limited, Limited}, {asked, Asked}]}
    ]).

-doc """
Apply again the newest want made for `Child` since the application started,
word for word. `applied` is `false` when there was none, `true`, or the
orchestrator's error.
""".
-spec rewant(atom(), non_neg_integer()) -> ok.
rewant(Tag, Child) ->
    ok = ensure(),
    Applied =
        case maps:find(Child, chryso_orchestrator:wanted()) of
            error ->
                false;
            {ok, Tick} ->
                case chryso_orchestrator:want(Child, Tick) of
                    {ok, _} -> true;
                    {error, Reason} -> Reason
                end
        end,
    ok = read_for(?QUIET),
    emit("ORCH_REWANT.", Tag, [{rewant, [{child, Child}, {applied, Applied}]}]).

-doc """
A fault of driver `Class` (child `Child`) forced inside a want: hold
`/dev/chrysoctl`, which has one opener, so the orchestrator's command cannot
reach Root; make the want; fault the driver; wait until the page shows Root's
decision (the want `held`, or the driver `gone`); release; settle. `outcome`
is the want's settled status and `asked` the commands Root counted, which
must be zero.
""".
-spec absorb(atom(), non_neg_integer(), atom()) -> ok.
absorb(Tag, Child, Class) ->
    ok = ensure(),
    ok = chryso_orchestrator:scan(),
    {Before, _} = tallies(),
    Held = hold(?ROUNDS),
    Requested = chryso_orchestrator:want(Child),
    ok = chryso_test:fault_pd(Class),
    Decided = poll(fun() -> settled(Child) end, ?ROUNDS, timeout),
    ok = release(Held),
    Outcome =
        case Requested of
            {ok, _Tick} -> poll(fun() -> settled(Child) end, ?ROUNDS, timeout);
            {error, Reason} -> Reason
        end,
    {After, Retries} = tallies(),
    emit("ORCH_ABSORB.", Tag, [
        {absorb, [
            {child, Child},
            {decided, Decided},
            {outcome, Outcome},
            {asked, After - Before - 1 - Retries}
        ]}
    ]).

-doc """
Make a want of `Child` that cannot reach Root, and leave it so: hold
`/dev/chrysoctl` (one opener) in the shell's evaluator, make the want, and
return with the device still held. The next step halts the VM, which drops
the device and the want together, so Root must never see that command.
`requested` is the want's result.
""".
-spec held_want(atom(), non_neg_integer()) -> ok.
held_want(Tag, Child) ->
    ok = ensure(),
    _Held = hold(?ROUNDS),
    Requested =
        case chryso_orchestrator:want(Child) of
            {ok, _Tick} -> ok;
            {error, Reason} -> Reason
        end,
    emit("ORCH_HELD.", Tag, [{held, [{child, Child}, {requested, Requested}]}]).

-doc "Read Root, then report the orchestrator's condition for `Child`.".
-spec look(atom(), non_neg_integer()) -> ok.
look(Tag, Child) ->
    ok = ensure(),
    ok = chryso_orchestrator:scan(),
    #{conditions := #{Child := {Condition, Reason}}} = chryso_orchestrator:status(),
    emit("ORCH_LOOK.", Tag, [
        {look, [{child, Child}, {condition, Condition}, {reason, Reason}]}
    ]).

-doc """
Replay the decision log through the pure step. `verdict` is `match` or
`mismatch` (at `index`), `dropped` counts entries the bound let go, and
`limited` counts the `rate_limited` replies the log still holds. `table` is
`ok` when every kept move is in the controller's transition table, else the
index of the first that is not, `checked` how many moves the audit checked
and `kept` how many entries the log holds. `decided` and `sent` count the
commands the controller decided and those the root port was handed.
`ready`, `not_ready`, `unknown` and `total` count the drivers by their
published `ready` condition, and `c_ready`, `c_not_ready` and `c_unknown`
count the same drivers by the conditions `status/0` serves, so the two
views of one classification are compared on every boot.
""".
-spec replay(atom()) -> ok.
replay(Tag) ->
    ok = ensure(),
    %% One snapshot: replies and scans keep arriving, so separate calls
    %% could each see a different log.
    #{
        entries := Entries,
        dropped := Dropped,
        replay := Replay,
        audit := {Checked, Bad},
        decided := Decided,
        sent := Sent,
        counts := #{total := Total, ready := Ready, not_ready := NotReady, unknown := Unknown},
        conditions := Conditions
    } = chryso_orchestrator:snapshot(),
    {Verdict, Index} =
        case Replay of
            match -> {match, 0};
            {mismatch, I} -> {mismatch, I}
        end,
    Limited = length([R || {{reply, _, rate_limited, _} = R, _} <- Entries]),
    Served = [C || _ := {C, _} <- Conditions],
    Table =
        case Bad of
            [] -> ok;
            [{First, _} | _] -> First
        end,
    emit("ORCH_REPLAY.", Tag, [
        {replay, [
            {verdict, Verdict},
            {index, Index},
            {dropped, Dropped},
            {limited, Limited},
            {table, Table},
            {checked, Checked},
            {kept, length(Entries)},
            {decided, Decided},
            {sent, Sent},
            {total, Total},
            {ready, Ready},
            {not_ready, NotReady},
            {unknown, Unknown},
            {c_ready, length([x || ready <- Served])},
            {c_not_ready, length([C || C <- Served, C =/= ready, C =/= unknown])},
            {c_unknown, length([x || unknown <- Served])}
        ]}
    ]).

-doc """
Start the application and its declared dependencies if they are not running.
Embedded mode loads nothing on demand, so each application's listed modules
are loaded by name first. The orchestrator's log domain is kept off the
console handler, where it could cut into a frame. Idempotent.

On an image that boots `orch.boot` the application is already running with
its own configuration, read once at start, so the probe's settings are not
applied and the probes' bounded waits cover the defaults.
""".
-spec ensure() -> ok.
ensure() ->
    ensure([]).

-doc """
`ensure/0` with `Extra` settings applied on top of the probe's own before
the application starts (the pool, for `chryso_pool:lifecycle/4`).
""".
-spec ensure([{atom(), term()}]) -> ok.
ensure(Extra) ->
    ok = load_modules(),
    ok = quiet_domain(),
    case lists:keymember(chryso_orchestrator, 1, application:which_applications()) of
        true ->
            ok;
        false ->
            lists:foreach(
                fun({K, V}) -> ok = application:set_env(chryso_orchestrator, K, V) end,
                ?ENV ++ Extra
            ),
            {ok, _Started} = application:ensure_all_started(chryso_orchestrator),
            ok
    end.

-doc """
Load the orchestrator's applications and their listed modules without
starting anything, for a probe that only decodes (`chryso_pool`). Embedded
mode loads nothing on demand. Idempotent.
""".
-spec load_modules() -> ok.
load_modules() ->
    lists:foreach(fun load_app/1, ?APPS).

-doc """
Print `<TAG>_ORCH_LOADED|ok` once every orchestrator module is loaded,
starting nothing. The fuzz calls it right after each boot, while the disk is
certainly there: a later step may come after Root has given up on the block
driver, and code cannot be read from a disk that is gone.
""".
-spec preload(atom()) -> ok.
preload(Tag) ->
    ok = load_modules(),
    chryso_test:emit(chryso_test:tag(Tag) ++ "_ORCH_LOADED", ok).

%% --- internals ------------------------------------------------------------------

%% code:ensure_loaded/1 refuses in embedded mode. Only load_file/1 loads.
-spec load(module()) -> ok.
load(M) ->
    case code:is_loaded(M) of
        {file, _} ->
            ok;
        false ->
            {module, M} = code:load_file(M),
            ok
    end.

%% An application whose listed modules are all loaded is left alone: the code
%% server checks a path's directory on disk, which is `eio` once Root has
%% given up on the block driver, and a probe must still run then.
-spec load_app({atom(), file:filename()}) -> ok.
load_app({App, Ebin}) ->
    case loaded(App) of
        true ->
            ok;
        false ->
            true = code:add_patha(Ebin),
            case application:load(App) of
                ok -> ok;
                {error, {already_loaded, App}} -> ok
            end,
            {ok, Modules} = application:get_key(App, modules),
            lists:foreach(fun load/1, Modules)
    end.

-spec loaded(atom()) -> boolean().
loaded(App) ->
    case application:get_key(App, modules) of
        {ok, Modules} -> lists:all(fun(M) -> code:is_loaded(M) =/= false end, Modules);
        undefined -> false
    end.

%% A filter on the console handler only, so another handler would still get
%% the orchestrator's events.
-spec quiet_domain() -> ok.
quiet_domain() ->
    Filter = {fun logger_filters:domain/2, {stop, sub, [chryso, orchestrator]}},
    case logger:add_handler_filter(default, chryso_orch_quiet, Filter) of
        ok -> ok;
        {error, {already_exist, chryso_orch_quiet}} -> ok
    end.

%% A flood that Root has already rate limited, or none.
-spec flood(boolean()) -> none | chryso_flood:flood().
flood(false) ->
    none;
flood(true) ->
    Flood = chryso_flood:start(?FLOOD_MS, per_call),
    _ = poll(fun() -> limited(Flood) end, ?ROUNDS, false),
    Flood.

-spec limited(chryso_flood:flood()) -> true | continue.
limited(Flood) ->
    case chryso_flood:tally(Flood) of
        #{limited := 0} -> continue;
        #{} -> true
    end.

-spec unflood(none | chryso_flood:flood()) -> chryso_flood:tally().
unflood(none) ->
    #{accepted => 0, limited => 0, rejected => 0, busy => 0, failed => 0};
unflood(Flood) ->
    chryso_flood:stop(Flood).

%% Open the command device and keep it, retrying while the orchestrator's
%% port holds it for one command.
-spec hold(non_neg_integer()) -> file:io_device().
hold(Tries) ->
    Probe = fun() ->
        case file:open("/dev/chrysoctl", [read, write, raw, binary]) of
            {ok, F} -> {done, F};
            {error, ebusy} -> wait
        end
    end,
    case chryso_test:await(Probe, ?PAUSE, Tries) of
        {done, F, _} -> F;
        {timeout, _} -> error(device_held)
    end.

-spec release(file:io_device()) -> ok.
release(F) ->
    file:close(F).

%% Flood rounds Root answered, so counted.
-spec reached(chryso_flood:tally()) -> non_neg_integer().
reached(#{accepted := Accepted, limited := Limited, rejected := Rejected}) ->
    Accepted + Limited + Rejected.

%% Every command Root has counted, through one SYNC, and how many of the
%% probe's tries Root rate limited first. A held device is retried.
-spec tallies() -> {non_neg_integer(), non_neg_integer()}.
tallies() ->
    tallies(?ROUNDS, 0).

-spec tallies(non_neg_integer(), non_neg_integer()) -> {non_neg_integer(), non_neg_integer()}.
tallies(Tries, Retries) ->
    Step = fun(Limited) ->
        case chryso_flood:sync() of
            {ok, ok, #{accepted := A, limited := L, rejected := R}} -> {done, A + L + R, Limited};
            {ok, rate_limited, _} -> {wait, Limited + 1};
            busy -> {wait, Limited};
            failed -> error(tallies_failed)
        end
    end,
    case chryso_test:await_fold(Step, Retries, ?PAUSE, Tries) of
        {done, Counted, Limited, _} -> {Counted, Limited};
        {timeout, _, _} -> error(tallies_unavailable)
    end.

%% The want's status, as the orchestrator reports it. Gone ends the wait too:
%% a want of a gone driver can never hold.
-spec settled(non_neg_integer()) -> held | failed | gone | continue.
settled(Child) ->
    #{conditions := Conditions, wants := Wants} = chryso_orchestrator:status(),
    case {maps:get(Child, Conditions), maps:get(Child, Wants, open)} of
        {{gone, _}, _} -> gone;
        {_, held} -> held;
        {_, failed} -> failed;
        {_, open} -> continue
    end.

%% Read Root, ask `Done`, and pause, at most `Rounds` times. `Done` returns
%% `continue` or the result to stop with, and `Exhausted` is the result when
%% the rounds run out.
-spec poll(fun(() -> continue | Result), non_neg_integer(), Result) -> Result.
poll(Done, Rounds, Exhausted) ->
    Probe = fun() ->
        ok = chryso_orchestrator:scan(),
        case Done() of
            continue -> wait;
            Result -> {done, Result}
        end
    end,
    case chryso_test:await(Probe, ?PAUSE, Rounds) of
        {done, Result, _} -> Result;
        {timeout, _} -> Exhausted
    end.

-spec read_for(non_neg_integer()) -> ok.
read_for(Rounds) ->
    %% A pause follows every read, the last one included.
    ok = poll(fun() -> continue end, Rounds, ok),
    timer:sleep(?PAUSE).

-spec emit(string(), atom(), [chryso_frame:record()]) -> ok.
emit(Prefix, Tag, Records) ->
    chryso_test:emit_run(Prefix ++ chryso_test:tag(Tag), Records, 0).

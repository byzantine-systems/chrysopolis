-module(chryso_test).
-moduledoc """
Shared helpers for the probes the testbed (tools/testbed) types at the
guest's Eshell. Results are logger events, notices for what the testbed
reads and errors for failures, and probe runs arrive as frames.

Two properties of the serial console shape every API here.

1. THE CONSOLE ECHOES THE TYPED LINE, so a pattern that matched the echo
   would pass before the command ran. The caller types a lower-case tag
   atom and the module supplies the upper-case prefix, so the joined tag
   exists only in evaluated output. A pattern the testbed waits on must
   never be a substring of the line it types. Exported functions return ok
   rather than anything tag-shaped for the same reason. eval_check/0 is the
   one exception, and says why.

2. ESHELL BINDINGS PERSIST FOR THE WHOLE SESSION. Function-local variables
   do not, so calls never collide with an earlier binding.

Everything in tests/ may call kernel, stdlib, the pure modules of
apps/chryso_core, and, from chryso_orch only, apps/chryso_orchestrator and
the ABI codec. The FAT disk carries only those, the probes and the Gleam app,
and ERTS boots -mode embedded, so an unresolvable remote call is a plain undef
with no autoload to rescue it. The loader below loads chryso_core's modules
with the probes, and chryso_orch:ensure/0 loads the orchestrator's.
""".

-include_lib("kernel/include/logger.hrl").

%% Loader, used once per boot by the testbed.
-export([loaded/1]).
%% Tag plumbing, shared with the sibling chryso_* modules.
-export([emit/2, tag/1, emit_run/3, isolated/1]).
%% Console framing self-check.
-export([frame_check/1]).
%% Shared probe mechanisms (W29): bounded waits, step verdicts, ranks.
-export([await/3, await_fold/4, step/3, steps/3, summary/1]).
-export_type([outcome/0]).
%% Assertions.
-export([eval_check/0, alive/1, restart_pd/1, fault_pd/1, settle_driver/0]).
-export([serial_before/0, serial_after/0, serial_rx/0]).

-define(EBIN, "/lib/chryso_test/ebin").

-doc "One step's verdict: 1 when it was unexpected, and its record.".
-type outcome() :: {0 | 1, chryso_frame:record()}.
%% apps/chryso_core, the model chryso_ctl's audit folds Root's inputs through.
-define(CORE_EBIN, "/lib/chryso_core/ebin").

-doc """
Load the sibling test modules and report in ONE line whether they all made
it. Called with chryso_test itself already loaded by hand: something has to
bootstrap the path, and doing it from the shell keeps the module list in
the testbed manifest (generated from the directory listing) as the single
source of truth.

code:load_file/1 rather than code:ensure_loaded/1: the latter returns
{error,embedded} under -mode embedded and would report every module as
missing. Reporting failures instead of crashing turns a bad disk or a bad
path into an immediate, named error rather than a timeout at whatever
assertion happens to run first.

The via= field is not decoration. code:load_file/1 resolves through the code
path, which means code_server has to stat the directory added by
code:add_patha/1, and whether that works over the fatfs client is the one
assumption in this migration that could not be checked on the host. So the
fallback below reads the beam directly and loads it as a binary, needing
neither the path nor a stat, and the report says which route won. If via=
ever reads load_binary, add_patha is not working over fatfs and the tests
are still fine.
""".
-spec loaded([module()]) -> ok.
loaded(Mods) ->
    %% Only debug images load the probes, so their debug events are wanted
    %% here. A release image never runs this and keeps the default level.
    ok = logger:set_primary_config(level, debug),
    Results = [{M, load(M)} || M <- Mods],
    case [M || {M, error} <- Results] of
        [] ->
            Via =
                case lists:keymember(binary, 2, Results) of
                    true -> "load_binary";
                    false -> "load_file"
                end,
            ?LOG_NOTICE("TEST_MODULES|ok|mods=~p|via=~s", [length(Results), Via]);
        Missing ->
            ?LOG_ERROR("TEST_MODULES|missing ~p", [Missing])
    end.

-spec load(module()) -> file | binary | loaded | error.
load(M) ->
    %% A boot script may have loaded M already (orch.boot loads chryso_core
    %% in embedded mode). Loading it again would make the running code old,
    %% and a later load would fail not_purged, so a loaded module is kept.
    case code:is_loaded(M) of
        {file, _} ->
            loaded;
        false ->
            case code:load_file(M) of
                {module, M} -> file;
                {error, _} -> load_binary(M)
            end
    end.

%% Path-free fallback: read the beam and hand ERTS the bytes. Note the plain
%% file:read_file/1 rather than anything that lists a directory. The LionsOS
%% libc registers no getdents64 (see the openat handler in src/pd/beam/compat/syscall/runtime_sys_devices.c),
%% so directory listing is unavailable on the guest: never pass `cache` to
%% code:add_patha/2 or code:set_path/2 either, both of those list the directory.
-spec load_binary(module()) -> binary | error.
load_binary(M) ->
    load_binary(M, [?EBIN, ?CORE_EBIN]).

-spec load_binary(module(), [string()]) -> binary | error.
load_binary(_M, []) ->
    error;
load_binary(M, [Dir | Dirs]) ->
    Path = Dir ++ "/" ++ atom_to_list(M) ++ ".beam",
    case file:read_file(Path) of
        {ok, Bin} ->
            case code:load_binary(M, Path, Bin) of
                {module, M} -> binary;
                {error, _} -> error
            end;
        {error, _} ->
            load_binary(M, Dirs)
    end.

-doc """
Log Tag|Value as a notice. Every assertion in tests/ funnels through here,
so the format is uniform and greppable. ~p, not ~w, because a value can be
an error tuple.
""".
-spec emit(string(), term()) -> ok.
emit(Tag, Value) ->
    ?LOG_NOTICE("~s|~p", [Tag, Value]).

-doc """
Log a probe run as frames in one notice, so the handler writes the whole run
at once and the testbed can tell a whole result from one another writer cut
into.
""".
-spec emit_run(string(), [chryso_frame:record()], non_neg_integer()) -> ok.
emit_run(Run, Records, Unexpected) ->
    ?LOG_NOTICE("~ts", [chryso_frame:encode_run(Run, Records, Unexpected)]).

-doc """
Run `Fun` in its own monitored process and report how it ended, without
catching anything: `{value, V}` when it returned `V`, `{exit, Reason}` when
it raised or exited. For probes that must print a failure rather than die
with it (a file operation after the block driver was given up on). The
process owns whatever it opens, so `Fun` must do the whole operation, open
to close.
""".
-spec isolated(fun(() -> term())) -> {value, term()} | {exit, term()}.
isolated(Fun) ->
    Self = self(),
    {Pid, Ref} = spawn_monitor(fun() -> Self ! {?MODULE, self(), Fun()} end),
    %% The value, sent before the process ends, arrives before its 'DOWN'.
    receive
        {'DOWN', Ref, process, Pid, normal} ->
            receive
                {?MODULE, Pid, V} -> {value, V}
            end;
        {'DOWN', Ref, process, Pid, Reason} ->
            {exit, Reason}
    end.

-doc """
Print a control run `<TAG>.CONTROL`, then `<TAG>.PLANTED` with one CRC digit
changed. The testbed must accept the first and report the second as damaged,
which proves framing survives the real console path.
""".
-spec frame_check(atom()) -> ok.
frame_check(Tag) ->
    Name = tag(Tag),
    Records = [{check, [{value, 42}, {text, "a|b@c"}]}],
    emit_run(Name ++ ".CONTROL", Records, 0),
    Planted = iolist_to_binary(chryso_frame:encode_run(Name ++ ".PLANTED", Records, 0)),
    {At, Len} = binary:match(Planted, <<"|crc=">>),
    <<Pre:(At + Len)/binary, Digit, Post/binary>> = Planted,
    Changed =
        case Digit of
            $0 -> $1;
            _ -> $0
        end,
    ?LOG_NOTICE("~ts", [<<Pre/binary, Changed, Post/binary>>]).

-doc """
Ask `Probe` every `PeriodMs` until it answers `{done, V}`, at most `Max`
times: `{done, V, Waited}` or `{timeout, Waited}`, `Waited` the asks that
answered `wait`. The loop is `chryso_poll:until/3` (laws P1 to P4 in
`prop_poll`); this only supplies the sleep. Every probe waits through here
or `await_fold/4`, so each bound is one number at its call (W29).
""".
-spec await(fun(() -> {done, V} | wait), non_neg_integer(), non_neg_integer()) ->
    {done, V, non_neg_integer()} | {timeout, non_neg_integer()}.
await(Probe, PeriodMs, Max) ->
    chryso_poll:until(Probe, fun() -> timer:sleep(PeriodMs) end, Max).

-doc "`await/3` threading an accumulator, as `chryso_poll:fold/4`.".
-spec await_fold(
    fun((Acc) -> {done, V, Acc} | {wait, Acc}), Acc, non_neg_integer(), non_neg_integer()
) -> {done, V, Acc, non_neg_integer()} | {timeout, Acc, non_neg_integer()}.
await_fold(Step, Acc, PeriodMs, Max) ->
    chryso_poll:fold(Step, Acc, fun() -> timer:sleep(PeriodMs) end, Max).

-doc """
One step's verdict, `Got` against `Expected`: a `step` record naming it,
with 1 when it was unexpected.
""".
-spec step(atom(), term(), term()) -> outcome().
step(Name, Expected, Got) ->
    {Verdict, Unexpected} =
        case Got of
            Expected -> {ok, 0};
            _ -> {unexpected, 1}
        end,
    {Unexpected, {step, [{name, Name}, {got, Got}, {verdict, Verdict}]}}.

-doc "Emit `Run`: the steps' records, then `Extra`, the unexpected steps counted.".
-spec steps(string(), [outcome()], [chryso_frame:record()]) -> ok.
steps(Run, Steps, Extra) ->
    Unexpected = lists:sum([U || {U, _} <:- Steps]),
    emit_run(Run, [R || {_, R} <:- Steps] ++ Extra, Unexpected).

-doc """
The count and nearest ranks (min, p50, p90, p99, max) of `Samples`, as
`measure.h` reads them (`chryso_rank`, laws K1 to K4 in `prop_rank`), or
`empty`.
""".
-spec summary([integer()]) -> chryso_rank:summary() | empty.
summary(Samples) ->
    chryso_rank:summary(Samples).

-doc """
Upper-case a lower-case tag atom. This is what keeps the typed line free of
the string the driver waits for (see the header): the caller types `before`,
the log gets `BEFORE`.
""".
-spec tag(atom()) -> string().
tag(Atom) ->
    string:uppercase(atom_to_list(Atom)).

-doc """
shell-smoke: the Eshell evaluates real code. This is the one function that
returns its value rather than ok, so the shell still prints a bare `2`. The
tagged line is the stronger assertion, since a bare 2 could come from
anywhere in the log.
""".
-spec eval_check() -> integer().
eval_check() ->
    V = 1 + 1,
    emit("SHELL_EVAL", V),
    V.

-doc """
blk-giveup-smoke: the shell still evaluates after the block device has been
stopped for good, so losing the disk cost us the disk and nothing else.
""".
-spec alive(atom()) -> ok.
alive(Class) ->
    emit(tag(Class) ++ "_ALIVE", 6 * 7).

-doc """
Ask root to restart a driver PD by class, via the /dev/pd-restart shim in
src/pd/beam/restart/runtime_pd_restart.c. Only present in images built with restartDebug (the
shim is gated on a patched .pd_restart_config section), so on a production
image the open fails with enoent and this badmatches loudly rather than
silently doing nothing.

The shim prints PD_RESTART|request before notifying root, and it does so
while the OLD instance is still alive, which is what makes that line proof
the write reached the shim at all.
""".
-spec restart_pd(serial | timer | blk | eth) -> ok.
restart_pd(Class) ->
    request_pd(atom_to_binary(Class, latin1)).

-doc """
Ask Root to resume the real driver at address 0. The resulting instruction
fault is delivered to Root's fault() callback, so this exercises the same
detection, budget and recovery path as a production driver bug.
""".
-spec fault_pd(serial | timer | blk | eth) -> ok.
fault_pd(Class) ->
    request_pd(<<"fault:", (atom_to_binary(Class, latin1))/binary>>).

-spec request_pd(binary()) -> ok.
request_pd(Request) ->
    {ok, F} = file:open("/dev/pd-restart", [write, raw]),
    ok = file:write(F, Request),
    ok = file:close(F),
    settle_driver().

-doc """
Wait for a just-restarted driver to finish its boot lines. Drivers print
through the kernel debug console under their own budget (eth: 100 us per
400 us), so a line can span several periods. Console output written in
between lands inside it. 100 ms is about 250 eth periods.
""".
-spec settle_driver() -> ok.
settle_driver() ->
    timer:sleep(100).

-doc """
serial-restart-smoke, in order: console output works before the restart,
output works after it (only true if the restarted driver re-initialised the
UART, drained the TX ring and re-armed its IRQ), and input survived too.

Three different computations rather than one repeated constant: each line
has to prove the shell evaluated it just now, and distinct values make a
stale line in the accumulated log obvious.
""".
-spec serial_before() -> ok.
serial_before() ->
    emit("SERIAL_BEFORE", 1 + 1).

-spec serial_after() -> ok.
serial_after() ->
    emit("SERIAL_AFTER", 6 * 7).

-doc """
The AFTER line above already required RX (its command was typed), but a
second round trip means a single buffered keystroke cannot carry the test.
This is the part that fails when the IRQ ack is missing.
""".
-spec serial_rx() -> ok.
serial_rx() ->
    emit("SERIAL_RX", length([a, b, c])).

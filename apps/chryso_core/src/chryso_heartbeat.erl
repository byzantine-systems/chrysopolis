-module(chryso_heartbeat).
-moduledoc """
One slot's liveness window, as a value: whether its worker answers the
BEAM's rounds, makes progress without answering, or does neither. No clock
and no I/O: the slot controller feeds it what happened, one input at a time,
and reads the verdict back.

A round is the controller's bump of the slot's identity `round` word. It is
opened by the bump's outcome and ended by `close`:

| Input | Meaning |
|---|---|
| `{start, G}` | the slot now runs generation G: a new window |
| `{issued, Round, Ticks}` | the bump was accepted at counter `Ticks` and the word is now `Round` |
| `issue_lost` | the bump's deadline passed with no reply |
| `{issue_refused, Reason}` | the bump was refused (`stale`, `dormant`, `exhausted`, ...) |
| `{answer, unknown}` | a read that told nothing (torn, invalid, unreadable page) |
| `{answer, Facts}` | the worker's page: generation, echo, progress and ticks |
| `close` | the round ends and is judged |

At `close`, an issued round is

- **answered** when some answer of the window's generation echoes the round
  or a later one, stamped at or after the bump: `healthy`, misses cleared
- **moved** when it was not answered but progress passed the last progress
  known before the bump: `busy`, misses cleared
- **unknown** when no answer told anything: the verdict is `unknown` and the
  misses stay as they were
- otherwise **missed**: one more miss, and `hung` once `hang_rounds` misses
  follow each other. A miss short of that keeps the verdict as it was.

A lost or refused round is unknown too. The first `grace_rounds` issued
rounds of a generation cannot miss, since a large slot may still be
scrubbing its heap. After `hang_rounds`
unknown rounds in a row the verdict stays `unknown`, with reason
`unreadable`, so a page torn at every read is named, never taken for hung.

The window is a state machine over three phases, with every transition
listed in `transitions/0` and checked by the laws, so a step outside it
cannot happen (`phase/1` is the state and `event/2` names the input):

| Phase | start_same | start_new | issued | issued_stale | lost, refused | answer | close |
|---|---|---|---|---|---|---|---|
| unstarted | | between_rounds | | unstarted | unstarted | unstarted | unstarted |
| between_rounds | between_rounds | between_rounds | in_round | between_rounds | in_round | between_rounds | between_rounds |
| in_round | in_round | between_rounds | | in_round | in_round | in_round | between_rounds (judged) |

The slot controller's `gen_statem` takes this phase as its state, so the
process and the value share one table.

Rounds are numbered per generation: a new identity zeroes the word, so
`{start, G}` for a new G forgets the last round, and an issued round must
exceed the last one only within the generation.

The window is a Mealy machine judged by one observation, `report/1`, and
held to a list-of-rounds reference. Laws (`prop_heartbeat`), each with the
planted defect that breaks it:

- the window agrees with a list-of-rounds model after every input
  (`missed` reset on an unknown round)
- a worker that echoes every round is never hung (answered only when
  the echo equals the round exactly)
- a worker whose progress moves is never hung (progress ignored)
- no echo and no progress reads hung once `hang_rounds` issued rounds
  close after grace (hung only past `hang_rounds`)
- one miss between answers is never hung (`hang_rounds` = 1 accepted)
- an echo of an older round counts nothing (any echo counted)
- an answer after a hang reads healthy again (sticky hung)
- another generation's answer counts nothing, and a new generation
  starts a fresh window (generation ignored)
- `unknown` until the first issued round closes (initial verdict
  healthy)
- unknown, lost and refused rounds never make hung or healthy (an
  unknown round counted as a miss)
- an answer stamped before its bump counts nothing (tick comparison
  dropped)
- an issued round never goes backwards within a generation (a lower
  round accepted)
- `hang_rounds` unknown rounds in a row read `unreadable` (reason never
  set)
- answers to one round commute and are idempotent: what a round heard
  is the join of its answers (an earlier answer overwritten by a later one)
- `issued + lost + refused` counts every round opened, each once (a lost
  round not counted)
- generations are names: renaming them injectively, keeping 0, renames
  the report and changes nothing else (generations compared in 32 bits)
- moving the time origin moves nothing: one shift of every bump tick and
  answer stamp leaves every report as it was (ticks compared in 32 bits)
- every step follows a row of the transition table (a new generation's
  start inside a round keeps the round open), and the table names one next
  phase per phase and event (a pair with two next phases)

Inputs the window cannot use change nothing: a step before any `start`, a
round not above the last, a second bump outcome while a round is open, a
`close` with none open, and an answer of another generation. Any other
shape is a caller bug and fails with `function_clause`.
""".

-export([new/1, step/2, phase/1, event/2, transitions/0, verdict/1, report/1, round/1, generation/1]).
-export_type([
    config/0, window/0, input/0, facts/0, refusal/0, verdict/0, reason/0, report/0, phase/0, event/0
]).

-doc """
`hang_rounds` misses in a row read hung, and must be at least 2 so that one
lost wakeup is never a hang. `grace_rounds` issued rounds after a start
cannot miss.
""".
-type config() :: #{hang_rounds := pos_integer(), grace_rounds := non_neg_integer()}.

-doc "What a read of the worker's status page said, of interest here.".
-type facts() :: #{
    generation := non_neg_integer(),
    round_echo := non_neg_integer(),
    progress := non_neg_integer(),
    heartbeat_ticks := non_neg_integer(),
    atom() => term()
}.

-doc "Why the BEAM's device refused a bump, as its reply names it.".
-type refusal() :: bad_slot | dormant | invalid_identity | stale | exhausted | closed.

-doc "One input.".
-type input() ::
    {start, pos_integer()}
    | {issued, pos_integer(), non_neg_integer()}
    | issue_lost
    | {issue_refused, refusal()}
    | {answer, unknown | facts()}
    | close.

-doc "The state of the window's transition table.".
-type phase() :: unstarted | between_rounds | in_round.

-doc """
What an input is to the window: a start of its own or a new generation, a
bump that opens a round or one it ignores (`issued_stale`: not above the
last round, or a round already open), a lost or refused bump, an answer, or
a close.
""".
-type event() ::
    start_same | start_new | issued | issued_stale | lost | refused | answer | close.

-doc "The slot's liveness.".
-type verdict() :: unknown | healthy | busy | hung.

-doc """
Why the verdict is what it is: `none` before any round closed, `answered`,
`moved`, `missed`, `grace`, `no_answer` (nothing read told anything), `lost`,
the bump's refusal, or `unreadable`.
""".
-type reason() ::
    none | answered | moved | missed | grace | no_answer | lost | unreadable | refusal().

-doc "The one observation of a window.".
-type report() :: #{
    verdict := verdict(),
    reason := reason(),
    generation := non_neg_integer(),
    round := non_neg_integer(),
    missed := non_neg_integer(),
    issued := non_neg_integer(),
    lost := non_neg_integer(),
    refused := non_neg_integer()
}.

%% What the round in progress has heard so far, as a chain joined by max:
%% nothing, then a readable page (silent), progress (moved), an answer.
-type heard() :: nothing | silent | moved | answered.

-type issue() :: {issued, pos_integer(), non_neg_integer()} | lost | {refused, refusal()}.

-type open() ::
    closed | #{issue := issue(), baseline := none | non_neg_integer(), heard := heard()}.

-doc "One slot's window.".
-opaque window() :: #{
    config := config(),
    generation := non_neg_integer(),
    round := non_neg_integer(),
    progress := none | non_neg_integer(),
    open := open(),
    grace := non_neg_integer(),
    missed := non_neg_integer(),
    unknown_run := non_neg_integer(),
    verdict := verdict(),
    reason := reason(),
    issued := non_neg_integer(),
    lost := non_neg_integer(),
    refused := non_neg_integer()
}.

-define(IS_REFUSAL(R),
    (R =:= bad_slot orelse R =:= dormant orelse R =:= invalid_identity orelse
        R =:= stale orelse R =:= exhausted orelse R =:= closed)
).

-doc "A window that has seen no generation yet, or the key it refuses.".
-spec new(Config :: config()) -> {ok, window()} | {error, {bad_config, atom()}}.
new(Config) when is_map(Config) ->
    case Config of
        #{hang_rounds := K} when not is_integer(K); K < 2 ->
            {error, {bad_config, hang_rounds}};
        #{hang_rounds := _, grace_rounds := Grace} when is_integer(Grace), Grace >= 0 ->
            {ok, fresh(Config, 0)};
        #{hang_rounds := _} ->
            {error, {bad_config, grace_rounds}};
        #{} ->
            {error, {bad_config, hang_rounds}}
    end.

-spec fresh(config(), non_neg_integer()) -> window().
fresh(#{grace_rounds := Grace} = Config, G) ->
    #{
        config => maps:with([hang_rounds, grace_rounds], Config),
        generation => G,
        round => 0,
        progress => none,
        open => closed,
        grace => Grace,
        missed => 0,
        unknown_run => 0,
        verdict => unknown,
        reason => none,
        issued => 0,
        lost => 0,
        refused => 0
    }.

-doc """
The window's phase, the state of its transition table: `unstarted` before
any generation, `between_rounds` with no round open, `in_round` while one
is.
""".
-spec phase(Window :: window()) -> phase().
phase(#{generation := 0}) -> unstarted;
phase(#{open := closed}) -> between_rounds;
phase(#{open := _}) -> in_round.

-doc """
The event an input is, in this window. It also checks the input's shape: a
shape outside `input()` fails here with `function_clause`.
""".
-spec event(Input :: input(), Window :: window()) -> event().
event({start, G}, #{generation := G}) when is_integer(G), G > 0 ->
    start_same;
event({start, G}, _W) when is_integer(G), G > 0 ->
    start_new;
event({issued, R, T}, #{round := Last} = W) when is_integer(R), R > 0, is_integer(T), T >= 0 ->
    case phase(W) =:= between_rounds andalso R > Last of
        true -> issued;
        false -> issued_stale
    end;
event(issue_lost, _W) ->
    lost;
event({issue_refused, R}, _W) when ?IS_REFUSAL(R) ->
    refused;
event({answer, unknown}, _W) ->
    answer;
event({answer, #{generation := _}}, _W) ->
    answer;
event(close, _W) ->
    close.

-doc """
Every transition the window can take, as `{Phase, Event, Next}`: one row per
pair that can occur, so a step outside the table cannot happen.
""".
-spec transitions() -> [{phase(), event(), phase()}].
transitions() ->
    [
        {unstarted, start_new, between_rounds},
        {unstarted, issued_stale, unstarted},
        {unstarted, lost, unstarted},
        {unstarted, refused, unstarted},
        {unstarted, answer, unstarted},
        {unstarted, close, unstarted},
        {between_rounds, start_same, between_rounds},
        {between_rounds, start_new, between_rounds},
        {between_rounds, issued, in_round},
        {between_rounds, issued_stale, between_rounds},
        {between_rounds, lost, in_round},
        {between_rounds, refused, in_round},
        {between_rounds, answer, between_rounds},
        {between_rounds, close, between_rounds},
        {in_round, start_same, in_round},
        {in_round, start_new, between_rounds},
        {in_round, issued_stale, in_round},
        {in_round, lost, in_round},
        {in_round, refused, in_round},
        {in_round, answer, in_round},
        {in_round, close, between_rounds}
    ].

-doc "Take one input.".
-spec step(Input :: input(), Window :: window()) -> window().
step(Input, W) ->
    in(phase(W), event(Input, W), Input, W).

%% One clause group per phase, as gen_statem state functions are. Events
%% that act the same in every phase come first.
-spec in(phase(), event(), input(), window()) -> window().
in(_Phase, start_same, _Input, W) ->
    W;
in(_Phase, start_new, {start, G}, #{config := Config}) ->
    fresh(Config, G);
in(_Phase, issued_stale, _Input, W) ->
    W;
in(_Phase, answer, {answer, unknown}, W) ->
    W;
in(unstarted, _Event, _Input, W) ->
    W;
in(_Phase, answer, {answer, Facts}, W) ->
    answer(Facts, W);
%% between_rounds: a bump outcome opens the round it judges.
in(between_rounds, issued, {issued, Round, Ticks}, #{progress := P, issued := N} = W) ->
    W#{open := opened({issued, Round, Ticks}, P), round := Round, issued := N + 1};
in(between_rounds, lost, issue_lost, #{progress := P, lost := N} = W) ->
    W#{open := opened(lost, P), lost := N + 1};
in(between_rounds, refused, {issue_refused, Reason}, #{progress := P, refused := N} = W) ->
    W#{open := opened({refused, Reason}, P), refused := N + 1};
in(between_rounds, close, close, W) ->
    W;
%% in_round: a second bump outcome is ignored, and close judges the round.
in(in_round, lost, issue_lost, W) ->
    W;
in(in_round, refused, {issue_refused, _}, W) ->
    W;
in(in_round, close, close, #{open := Open} = W) ->
    judge(Open, W#{open := closed}).

-spec opened(issue(), none | non_neg_integer()) -> open().
opened(Issue, Progress) ->
    #{issue => Issue, baseline => Progress, heard => nothing}.

-spec answer(facts(), window()) -> window().
answer(
    #{generation := G, round_echo := Echo, progress := P, heartbeat_ticks := Ticks},
    #{generation := G, open := Open} = W
) when
    is_integer(Echo), Echo >= 0, is_integer(P), P >= 0, is_integer(Ticks), Ticks >= 0
->
    W#{progress := most(P, maps:get(progress, W)), open := hear(heard(Echo, P, Ticks, Open), Open)};
answer(_Foreign, W) ->
    W.

%% Progress only grows within a generation, so the largest seen is the last
%% on honest input, and taking it makes answers commute.
-spec most(non_neg_integer(), none | non_neg_integer()) -> non_neg_integer().
most(P, none) -> P;
most(P, Q) -> max(P, Q).

-spec heard(non_neg_integer(), non_neg_integer(), non_neg_integer(), open()) -> heard().
heard(_Echo, _P, _Ticks, closed) ->
    nothing;
heard(Echo, _P, Ticks, #{issue := {issued, Round, At}}) when Echo >= Round, Ticks >= At ->
    answered;
heard(_Echo, P, _Ticks, #{baseline := Base}) when is_integer(Base), P > Base ->
    moved;
heard(_Echo, _P, _Ticks, _Open) ->
    silent.

-spec hear(heard(), open()) -> open().
hear(_Heard, closed) ->
    closed;
hear(Heard, #{heard := Before} = Open) ->
    Open#{heard := join(Before, Heard)}.

-spec join(heard(), heard()) -> heard().
join(A, B) ->
    case rank(A) >= rank(B) of
        true -> A;
        false -> B
    end.

-spec rank(heard()) -> 0..3.
rank(nothing) -> 0;
rank(silent) -> 1;
rank(moved) -> 2;
rank(answered) -> 3.

-spec judge(open(), window()) -> window().
judge(#{issue := lost}, W) ->
    unknown(lost, W);
judge(#{issue := {refused, Reason}}, W) ->
    unknown(Reason, W);
judge(#{heard := answered}, W) ->
    settle(healthy, answered, W);
judge(#{heard := moved}, W) ->
    settle(busy, moved, W);
judge(#{heard := nothing}, W) ->
    unknown(no_answer, W);
judge(#{heard := silent}, #{grace := Grace} = W) when Grace > 0 ->
    (spend(W))#{verdict := unknown, reason := grace, unknown_run := 0};
judge(#{heard := silent}, #{config := #{hang_rounds := K}, missed := M} = W) ->
    W1 = (spend(W))#{missed := min(M + 1, K), unknown_run := 0},
    case M + 1 >= K of
        true -> W1#{verdict := hung, reason := missed};
        false -> W1
    end.

-spec settle(healthy | busy, answered | moved, window()) -> window().
settle(Verdict, Reason, W) ->
    (spend(W))#{verdict := Verdict, reason := Reason, missed := 0, unknown_run := 0}.

%% An issued round that closed with an answer, progress or a miss uses up one
%% round of grace.
-spec spend(window()) -> window().
spend(#{grace := Grace} = W) ->
    W#{grace := max(0, Grace - 1)}.

-spec unknown(reason(), window()) -> window().
unknown(Reason, #{config := #{hang_rounds := K}, unknown_run := Run} = W) ->
    Run1 = min(Run + 1, K),
    Why =
        case Run1 >= K of
            true -> unreadable;
            false -> Reason
        end,
    W#{verdict := unknown, reason := Why, unknown_run := Run1}.

-doc "The window's verdict.".
-spec verdict(Window :: window()) -> verdict().
verdict(#{verdict := V}) ->
    V.

-doc "The last round issued in this generation, 0 before any.".
-spec round(Window :: window()) -> non_neg_integer().
round(#{round := R}) ->
    R.

-doc "The generation the window judges, 0 before any start.".
-spec generation(Window :: window()) -> non_neg_integer().
generation(#{generation := G}) ->
    G.

-doc "The window's one observation.".
-spec report(Window :: window()) -> report().
report(W) ->
    maps:with([verdict, reason, generation, round, missed, issued, lost, refused], W).

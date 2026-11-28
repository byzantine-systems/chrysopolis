-module(chryso_backoff).
-moduledoc """
Per-key retry backoff with a crash budget, as a value: how long a key waits
after failing, and when to stop retrying it. Root's rate limit
(`chryso_lifecycle`) and slot controller restarts (the pool operator) use
it with different settings.

Capped exponential backoff with jitter, after
https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/.
After the Nth failure since the attempts last cleared:

```
base(N) = min(cap_ms, first_ms * 2^(N-1))
none:   sleep = base(N)
full:   sleep = random_between(0, base(N))
equal:  sleep = base(N) div 2 + random_between(0, base(N) div 2)
```

Full jitter does the least work under contention. Equal jitter keeps a
floor of half the backoff but takes longer. No jitter keeps retries in
lockstep and is used only by a single client (Root's rate limit). The
random draw is `erlang:phash2({Seed, Key, N})`, so one history always gives
the same sleeps and the value holds no random state.

- Attempts clear after a quiet run of `clear_ms`, and on a success when
  `reset_on_success` is set. Root's rate limit sets it, since its tokens
  refill. Slot restarts do not: a crash-looping slot looks healthy after
  every restart.
- More than `budget` failures within `window_ms` quarantine the key until
  `reset/2`. A key whose failures cannot be read is `spent/2`: quarantined,
  so a lost record fails safe.
- `tighten/2` only makes the limits stricter: a lower budget, longer waits,
  a longer clearing run.

| Phase | failed | quiet_failed | succeeded | reset | spent |
|---|---|---|---|---|---|
| clear | backing_off | | clear | clear | quarantined |
| backing_off | backing_off or quarantined | backing_off or quarantined | clear or backing_off | clear | quarantined |
| quarantined | quarantined | | quarantined | clear | quarantined |

A quiet failure follows a clearing run: its count starts again at 1. A
first failure cannot quarantine, since a budget is at least 1, and a
quarantined key ignores every failure, quiet or not.

Laws (`prop_backoff`), each with the planted defect that breaks it:

- agrees with a reference replaying each key's failures from the list (a
  quarantine lifted by a later failure)
- `base` doubles to `cap_ms`, and each sleep lies in its jitter's range
  (linear growth, the retry time set at the failure)
- a key is held exactly until its retry time (held through the retry time
  itself)
- attempts clear only after a quiet run, or a success when
  `reset_on_success` (a success resetting regardless)
- more than `budget` failures in the window quarantine the key, only
  `reset/2` lifts it, and `spent/2` quarantines (a spent key read as fresh)
- one history gives one sequence of sleeps, and the value is plain data
  (jitter ignoring the seed)
- `tighten/2` never shortens a sleep or raises the budget (a looser setting
  accepted)
- every step follows a row of the table, and every row is reached
""".

-export([
    new/1,
    failed/3,
    succeeded/2,
    reset/2,
    spent/2,
    tighten/2,
    phase/2,
    next_at/2,
    held/3,
    attempts/2,
    transitions/0
]).
-export_type([backoff/0, config/0, decision/0, phase/0, event/0]).

-doc """
The settings. `budget` and `clear_ms` may be `infinity`: no quarantine, or
attempts that never clear by time alone.
""".
-type config() :: #{
    first_ms := pos_integer(),
    cap_ms := 1..16#FFFFFFFF,
    jitter := none | full | equal,
    clear_ms := pos_integer() | infinity,
    budget := pos_integer() | infinity,
    window_ms := pos_integer(),
    reset_on_success := boolean(),
    seed := non_neg_integer()
}.

-doc "What a failure leads to.".
-type decision() :: {retry_at, integer()} | quarantined.

-doc "Where one key stands.".
-type phase() :: clear | backing_off | quarantined.

-doc "What an input is to one key, the columns of the table.".
-type event() :: failed | quiet_failed | succeeded | reset | spent.

-type entry() :: #{
    attempt := pos_integer(),
    last := integer(),
    failures := [integer()],
    next_at := integer(),
    quarantined := boolean()
}.

-doc "Every key's backoff. A key with no entry is clear.".
-opaque backoff() :: #{config := config(), keys := #{term() => entry()}}.

-define(KEYS, [first_ms, cap_ms, jitter, clear_ms, budget, window_ms, reset_on_success, seed]).

-doc "A backoff with no failures, or the first setting it refuses.".
-spec new(Config :: config()) -> {ok, backoff()} | {error, {bad_config, atom()}}.
new(Config) when is_map(Config) ->
    case [K || K <- ?KEYS, not valid(K, Config)] of
        [] -> {ok, #{config => maps:with(?KEYS, Config), keys => #{}}};
        [K | _] -> {error, {bad_config, K}}
    end.

-spec valid(atom(), map()) -> boolean().
valid(first_ms, #{first_ms := F}) ->
    is_integer(F) andalso F > 0;
%% The draw's range is at most 2^32, so a cap past it (about 49 days) is
%% refused here rather than failing at the first retry.
valid(cap_ms, #{cap_ms := C, first_ms := F}) ->
    is_integer(C) andalso is_integer(F) andalso C >= F andalso C =< 16#FFFFFFFF;
valid(jitter, #{jitter := J}) ->
    J =:= none orelse J =:= full orelse J =:= equal;
valid(clear_ms, #{clear_ms := infinity}) ->
    true;
valid(clear_ms, #{clear_ms := C}) ->
    is_integer(C) andalso C > 0;
valid(budget, #{budget := infinity}) ->
    true;
valid(budget, #{budget := B}) ->
    is_integer(B) andalso B > 0;
valid(window_ms, #{window_ms := W}) ->
    is_integer(W) andalso W > 0;
valid(reset_on_success, #{reset_on_success := R}) ->
    is_boolean(R);
valid(seed, #{seed := S}) ->
    is_integer(S) andalso S >= 0;
valid(_Key, _Config) ->
    false.

-doc "Key failed at time `Now`: when to retry it, or that it is quarantined.".
-spec failed(Key :: term(), Now :: integer(), Backoff :: backoff()) -> {decision(), backoff()}.
failed(Key, Now, #{config := Config, keys := Keys} = B) when is_integer(Now) ->
    case Keys of
        #{Key := #{quarantined := true}} ->
            {quarantined, B};
        #{} ->
            Entry = failure(Key, Now, maps:get(Key, Keys, none), Config),
            Decision =
                case Entry of
                    #{quarantined := true} -> quarantined;
                    #{next_at := At} -> {retry_at, At}
                end,
            {Decision, B#{keys := Keys#{Key => Entry}}}
    end.

-spec failure(term(), integer(), none | entry(), config()) -> entry().
failure(Key, Now, Old, Config) ->
    #{clear_ms := Clear, window_ms := Window, budget := Budget} = Config,
    Attempt =
        case Old of
            none -> 1;
            #{last := Last, attempt := A} -> after_quiet(Now - Last, Clear, A)
        end,
    Failures = recent(Now, previous(Old), Window, Budget),
    %% A failure reported out of order, at or before the last one (a crash
    %% time read back after a restart, or the same crash reported twice),
    %% never moves the hold earlier nor the last failure back. In order, each
    %% retry draws its own delay.
    {Last1, Held} =
        case Old of
            #{last := L, next_at := N} when Now =< L ->
                {L, max(N, Now + delay(Key, Attempt, Config))};
            _ ->
                {Now, Now + delay(Key, Attempt, Config)}
        end,
    #{
        attempt => Attempt,
        last => Last1,
        failures => Failures,
        next_at => Held,
        quarantined => Budget =/= infinity andalso length(Failures) > Budget
    }.

%% A failure after a quiet run of at least clear_ms starts the count again.
-spec after_quiet(integer(), pos_integer() | infinity, pos_integer()) -> pos_integer().
after_quiet(_Quiet, infinity, A) -> A + 1;
after_quiet(Quiet, Clear, _A) when Quiet >= Clear -> 1;
after_quiet(_Quiet, _Clear, A) -> A + 1.

%% Only the budget reads the failure times, and only the latest budget + 1
%% matter to it, so the list stays bounded: empty with no budget.
-spec recent(integer(), [integer()], pos_integer(), pos_integer() | infinity) -> [integer()].
recent(_Now, _Old, _Window, infinity) ->
    [];
recent(Now, Old, Window, Budget) ->
    lists:sublist([Now | [T || T <- Old, Now - T < Window]], Budget + 1).

-spec previous(none | entry()) -> [integer()].
previous(none) -> [];
previous(#{failures := Failures}) -> Failures.

-spec delay(term(), pos_integer(), config()) -> non_neg_integer().
delay(Key, Attempt, #{jitter := Jitter, seed := Seed} = Config) ->
    Base = base(Attempt, Config),
    case Jitter of
        none -> Base;
        full -> draw(Seed, Key, Attempt, Base);
        equal -> Base div 2 + draw(Seed, Key, Attempt, Base div 2)
    end.

-spec base(pos_integer(), config()) -> pos_integer().
base(Attempt, #{first_ms := First, cap_ms := Cap}) ->
    min(Cap, First bsl min(Attempt - 1, 62)).

%% random_between(0, Max), the same for one seed, key and attempt.
-spec draw(non_neg_integer(), term(), pos_integer(), non_neg_integer()) -> non_neg_integer().
draw(Seed, Key, Attempt, Max) ->
    erlang:phash2({Seed, Key, Attempt}, Max + 1).

-doc """
Key succeeded. Its attempts clear only when `reset_on_success` is set, and a
quarantine stays.
""".
-spec succeeded(Key :: term(), Backoff :: backoff()) -> backoff().
succeeded(Key, #{config := #{reset_on_success := true}, keys := Keys} = B) ->
    case Keys of
        #{Key := #{quarantined := true}} -> B;
        #{} -> B#{keys := maps:remove(Key, Keys)}
    end;
succeeded(_Key, B) ->
    B.

-doc "Clear key entirely, quarantine included: a new intent.".
-spec reset(Key :: term(), Backoff :: backoff()) -> backoff().
reset(Key, #{keys := Keys} = B) ->
    B#{keys := maps:remove(Key, Keys)}.

-doc "Key's failure count cannot be read: treat it as spent, quarantined.".
-spec spent(Key :: term(), Backoff :: backoff()) -> backoff().
spent(Key, #{keys := Keys} = B) ->
    Entry = maps:get(Key, Keys, #{attempt => 1, last => 0, failures => [], next_at => 0}),
    B#{keys := Keys#{Key => Entry#{quarantined => true}}}.

-doc """
Apply the limits of `New`, each at its stricter value: the lower budget,
the longer first wait, cap, clearing run and window. `jitter`, `seed` and
`reset_on_success` are not limits and keep their values. A setting `new/1`
refuses is refused here too.
""".
-spec tighten(New :: config(), Backoff :: backoff()) ->
    {ok, backoff()} | {error, {bad_config, atom()}}.
tighten(New, #{config := Old} = B) ->
    case new(New) of
        {ok, _} ->
            Merged = Old#{
                first_ms := max(maps:get(first_ms, Old), maps:get(first_ms, New)),
                cap_ms := max(maps:get(cap_ms, Old), maps:get(cap_ms, New)),
                clear_ms := longest(maps:get(clear_ms, Old), maps:get(clear_ms, New)),
                budget := lowest(maps:get(budget, Old), maps:get(budget, New)),
                window_ms := max(maps:get(window_ms, Old), maps:get(window_ms, New))
            },
            {ok, B#{config := Merged}};
        {error, _} = Error ->
            Error
    end.

-spec longest(pos_integer() | infinity, pos_integer() | infinity) -> pos_integer() | infinity.
longest(infinity, _) -> infinity;
longest(_, infinity) -> infinity;
longest(A, B) -> max(A, B).

-spec lowest(pos_integer() | infinity, pos_integer() | infinity) -> pos_integer() | infinity.
lowest(infinity, B) -> B;
lowest(A, infinity) -> A;
lowest(A, B) -> min(A, B).

-doc "Where key stands, the state of its table.".
-spec phase(Key :: term(), Backoff :: backoff()) -> phase().
phase(Key, #{keys := Keys}) ->
    case Keys of
        #{Key := #{quarantined := true}} -> quarantined;
        #{Key := _} -> backing_off;
        #{} -> clear
    end.

-doc "When key may be retried, or `none` when it has no failure on record.".
-spec next_at(Key :: term(), Backoff :: backoff()) -> none | integer().
next_at(Key, #{keys := Keys}) ->
    case Keys of
        #{Key := #{next_at := At}} -> At;
        #{} -> none
    end.

-doc "Whether key must not be tried at `Now`: before its retry time, or quarantined.".
-spec held(Key :: term(), Now :: integer(), Backoff :: backoff()) -> boolean().
held(Key, Now, #{keys := Keys}) ->
    case Keys of
        #{Key := #{quarantined := true}} -> true;
        #{Key := #{next_at := At}} -> Now < At;
        #{} -> false
    end.

-doc "Failures since the attempts last cleared.".
-spec attempts(Key :: term(), Backoff :: backoff()) -> non_neg_integer().
attempts(Key, #{keys := Keys}) ->
    case Keys of
        #{Key := #{attempt := A}} -> A;
        #{} -> 0
    end.

-doc "Every transition one key can take, as `{Phase, Event, Next}`.".
-spec transitions() -> [{phase(), event(), phase()}].
transitions() ->
    [
        {clear, failed, backing_off},
        {clear, succeeded, clear},
        {clear, reset, clear},
        {clear, spent, quarantined},
        {backing_off, failed, backing_off},
        {backing_off, failed, quarantined},
        {backing_off, quiet_failed, backing_off},
        {backing_off, quiet_failed, quarantined},
        {backing_off, succeeded, clear},
        {backing_off, succeeded, backing_off},
        {backing_off, reset, clear},
        {backing_off, spent, quarantined},
        {quarantined, failed, quarantined},
        {quarantined, succeeded, quarantined},
        {quarantined, reset, clear},
        {quarantined, spent, quarantined}
    ].

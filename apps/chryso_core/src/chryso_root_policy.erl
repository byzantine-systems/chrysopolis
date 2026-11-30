-module(chryso_root_policy).
-moduledoc """
Root's per-child fault policy as a Mealy machine: `step/3` takes a child's
record and the budget that applies, and returns the action and the next
record. The same decision as `root_restart_plan` with the lifetime selector
(`src/pd/root/restart_plan.c`). Production Root has no timed window, so the
test-only `ROOT_TEST_BUDGET` window is not modelled.

Laws, observed through the action and the record:

- **absorption**: a `gone` record yields `ignore_gone` and stays unchanged.
- **monotone**: the lifetime count never decreases, and grows only on
  `resume`.
- **identity**: with no spec, `budget/3` is the compiled budget.
- **cap**: with a spec, the budget is `min(spec, hard_max)`. A spec entry of
  0 means the compiled budget.

A pool slot decides with `slot_step/4` instead (`plan_slot` in
`restart_plan.c`): Root never restarts a slot. Within budget a fault is
charged and the slot held stopped, and the charge that fills the slot window
(the ABI's `pool.slot_window`, one charge leaking every `leak` ticks)
quarantines it. Its laws:

- **window**: a fault quarantines exactly when it is the `faults`-th charge
  in the window after leaks.
- **lifetime first**: past its ceiling a slot is `gone`, whatever the window.
- **no clock**: without a clock nothing leaks, so a slot quarantines no
  later than with one.
- **held**: a quarantined slot stays quarantined through any fault but a
  give-up, and only `reclaim/1` returns it to `stopped`, with an empty
  window and its lifetime and generation kept.

`prop_root_slot_window` replays every case of the C grid through
`slot_step/4` and `reclaim/1`.

Non-law: a spec may *raise* a budget, up to `hard_max`.
""".

-export([new/0, budget/3, step/3, slot_step/4, reclaim/1]).
-export_type([record/0, action/0, slot_action/0, window/0]).

-doc """
One child's restart record. A slot's window, when present: `window` charges,
the newest charge time `since`, and `charged` whether `since` is valid.
""".
-type record() :: #{
    state := live | gone | stopped | quarantined,
    lifetime := non_neg_integer(),
    slot_generation => non_neg_integer(),
    window => non_neg_integer(),
    charged => boolean(),
    since => non_neg_integer()
}.

-doc "What Root does with a slot's fault.".
-type slot_action() :: hold | quarantine | giveup_budget | giveup_no_entry | ignore_gone.

-doc """
The slot window and the clock at the fault: `faults` charges fill it, one
leaks every `leak` ticks (0: never), and `clock` says whether `now` is usable.
""".
-type window() :: #{
    faults := pos_integer(),
    leak := non_neg_integer(),
    clock := boolean(),
    now := non_neg_integer()
}.

-doc "What Root does with a fault or an accepted restart request.".
-type action() ::
    resume
    | giveup_budget
    | giveup_no_entry
    | ignore_gone.

-doc "A live child that has never been restarted.".
-spec new() -> record().
new() ->
    #{state => live, lifetime => 0}.

-doc """
The lifetime ceiling for one child: `Compiled` when no spec applies or the
spec's entry is 0, otherwise the spec entry capped at `HardMax`.
""".
-spec budget(none | non_neg_integer(), non_neg_integer(), pos_integer()) -> non_neg_integer().
budget(none, Compiled, _HardMax) ->
    Compiled;
budget(0, Compiled, _HardMax) ->
    Compiled;
budget(SpecBudget, _Compiled, HardMax) ->
    min(SpecBudget, HardMax).

-doc """
Decide one restart request. Checks run in Root's order: gone, then the
budget, then the entry. `Entry` is the restart entry address. 0 means the
image carries none.
""".
-spec step(record(), non_neg_integer(), non_neg_integer()) -> {action(), record()}.
step(#{state := gone} = Record, _Budget, _Entry) ->
    {ignore_gone, Record};
step(#{lifetime := Lifetime} = Record, Budget, _Entry) when Lifetime >= Budget ->
    {giveup_budget, Record#{state := gone}};
step(Record, _Budget, 0) ->
    {giveup_no_entry, Record#{state := gone}};
step(#{lifetime := Lifetime} = Record, _Budget, _Entry) ->
    {resume, Record#{lifetime := Lifetime + 1}}.

-doc """
Decide a slot's fault against lifetime `Ceiling` and `Entry`, in Root's
order: gone, the ceiling, the entry, then the charge. A record whose window
could not have come from the window (more charges than `faults`, or
`charged` disagreeing with the count) reads as full.
""".
-spec slot_step(record(), non_neg_integer(), non_neg_integer(), window()) ->
    {slot_action(), record()}.
slot_step(#{state := gone} = Record, _Ceiling, _Entry, _Window) ->
    {ignore_gone, Record};
slot_step(#{lifetime := Lifetime} = Record, Ceiling, _Entry, _Window) when Lifetime >= Ceiling ->
    {giveup_budget, Record#{state := gone}};
slot_step(Record, _Ceiling, 0, _Window) ->
    {giveup_no_entry, Record#{state := gone}};
slot_step(#{lifetime := Lifetime, state := State} = Record, _Ceiling, _Entry, Window) ->
    #{faults := Faults, now := Now} = Window,
    {Count0, Charged0, Since0} = leaked(Record, Window),
    {Charged, Since} =
        case Count0 of
            0 -> {true, Now};
            _ -> {Charged0, Since0}
        end,
    Count = min(Count0 + 1, Faults),
    Action =
        case Count =:= Faults of
            true -> quarantine;
            false -> hold
        end,
    Next =
        case Action =:= quarantine orelse State =:= quarantined of
            true -> quarantined;
            false -> stopped
        end,
    {Action, Record#{
        state := Next,
        lifetime := Lifetime + 1,
        window => Count,
        charged => Charged,
        since => Since
    }}.

%% The window after the leaks the clock allows: {Count, Charged, Since}.
-spec leaked(record(), window()) -> {non_neg_integer(), boolean(), non_neg_integer()}.
leaked(Record, #{faults := Faults, leak := Leak, clock := Clock, now := Now}) ->
    Count = maps:get(window, Record, 0),
    Charged = maps:get(charged, Record, false),
    Since = maps:get(since, Record, 0),
    Consistent = Count =< Faults andalso Charged =:= (Count =/= 0),
    if
        not Consistent ->
            {Faults, true, Now};
        not Charged; not Clock; Leak =:= 0; Now < Since ->
            {Count, Charged, Since};
        true ->
            case (Now - Since) div Leak of
                Gone when Gone >= Count -> {0, false, 0};
                Gone -> {Count - Gone, true, Since + Gone * Leak}
            end
    end.

-doc """
RECLAIM_SLOT's effect: a quarantined slot returns to `stopped` with an empty
window, its lifetime and generation kept. Any other record is unchanged.
""".
-spec reclaim(record()) -> record().
reclaim(#{state := quarantined} = Record) ->
    Record#{state := stopped, window => 0, charged => false, since => 0};
reclaim(Record) ->
    Record.

-module(chryso_decisions).
-moduledoc """
A controller's decision log: the last `Limit` inputs a `chryso_reconciler`
callback module was fed, each with the wake and effects its step returned
and the model after it. `Base` is the model before the oldest kept entry.

`record/2` is how a shell steps its controller: it steps, logs the decision,
and only then hands back the effects to perform. So a decision is in the log
before any of its effects happen, and a crash while performing them still
leaves the decision that caused it.

Laws (`prop_decisions`):

- `replay/1` folds `chryso_reconciler:step/3` over the inputs from `Base`
  and gets every logged decision and model back, so a shell that acts on
  its own (a resend the controller never asked for) is caught on the guest.
- Replay is a fold: a log of `A ++ B` replays exactly when `A` does and `B`
  does from `A`'s final model.
- `audit/1` finds every entry whose move is not in the module's table.
- The log is bounded and counts what it drops.
""".

-export([new/3, record/2, log/4, entries/1, dropped/1, final/1, replay/1, audit/1]).
-export_type([ring/0, entry/0, decision/0]).

-doc "What one step decided: when to run next, and the effects to perform.".
-type decision() :: {chryso_wake:wake(), [chryso_reconciler:effect()]}.

-doc "One input and the decision the controller made for it.".
-type entry() :: {chryso_reconciler:input(), decision()}.

-doc "A bounded log.".
-opaque ring() :: #{
    limit := pos_integer(),
    module := module(),
    base := chryso_reconciler:model(),
    entries := queue:queue({entry(), chryso_reconciler:model()}),
    count := non_neg_integer(),
    dropped := non_neg_integer()
}.

-doc "An empty log of `Mod`'s decisions, starting from `Model`.".
-spec new(Limit :: pos_integer(), Mod :: module(), Model :: chryso_reconciler:model()) -> ring().
new(Limit, Mod, Model) ->
    #{
        limit => Limit,
        module => Mod,
        base => Model,
        entries => queue:new(),
        count => 0,
        dropped => 0
    }.

-doc """
Step the log's final model with `Input`, log the decision, then return it
with the new model and log. The caller performs the effects afterwards.
""".
-spec record(Input :: chryso_reconciler:input(), Ring :: ring()) ->
    {decision(), chryso_reconciler:model(), ring()}.
record(Input, #{module := Mod} = Ring) ->
    {Wake, Effects, Model} = chryso_reconciler:step(Mod, Input, final(Ring)),
    Decision = {Wake, Effects},
    {Decision, Model, log(Input, Decision, Model, Ring)}.

-doc "Append one step. When full, the oldest entry goes and `Base` moves past it.".
-spec log(
    Input :: chryso_reconciler:input(),
    Decision :: decision(),
    After :: chryso_reconciler:model(),
    Ring :: ring()
) -> ring().
log(Input, Decision, After, #{limit := Limit, entries := Q, count := N} = Ring) when N < Limit ->
    Ring#{entries := queue:in({{Input, Decision}, After}, Q), count := N + 1};
log(Input, Decision, After, #{entries := Q, dropped := D} = Ring) ->
    {{value, {_Oldest, Base}}, Q1} = queue:out(Q),
    Ring#{base := Base, entries := queue:in({{Input, Decision}, After}, Q1), dropped := D + 1}.

-doc "The kept entries, oldest first.".
-spec entries(Ring :: ring()) -> [entry()].
entries(#{entries := Q}) ->
    [Entry || {Entry, _After} <- queue:to_list(Q)].

-doc "How many entries the bound has dropped.".
-spec dropped(Ring :: ring()) -> non_neg_integer().
dropped(#{dropped := D}) ->
    D.

-doc "The model after the newest entry, or `Base` when the log is empty.".
-spec final(Ring :: ring()) -> chryso_reconciler:model().
final(#{base := Base, entries := Q}) ->
    case queue:peek_r(Q) of
        {value, {_Entry, After}} -> After;
        empty -> Base
    end.

-doc """
`match` when stepping from `Base` reproduces every logged decision and model,
else the 1-based index of the first entry that differs.
""".
-spec replay(Ring :: ring()) -> match | {mismatch, pos_integer()}.
replay(#{module := Mod, base := Base, entries := Q}) ->
    replay(Mod, queue:to_list(Q), Base, 1).

-spec replay(
    module(), [{entry(), chryso_reconciler:model()}], chryso_reconciler:model(), pos_integer()
) ->
    match | {mismatch, pos_integer()}.
replay(_Mod, [], _Model, _Index) ->
    match;
replay(Mod, [{{Input, {Wake, Effects}}, After} | Rest], Model, Index) ->
    case chryso_reconciler:step(Mod, Input, Model) of
        {Wake, Effects, After} -> replay(Mod, Rest, After, Index + 1);
        _ -> {mismatch, Index}
    end.

-doc """
Check every entry's move against the module's table: how many entries were
checked, and the 1-based index and move of each one the table does not allow.
""".
-spec audit(Ring :: ring()) ->
    {Checked :: non_neg_integer(), Bad :: [{pos_integer(), {atom(), atom(), atom()}}]}.
audit(#{module := Mod, base := Base, entries := Q}) ->
    {_, Checked, Bad} = lists:foldl(
        fun({{Input, _Decision}, After}, {Before, N, Acc}) ->
            Move = {Mod:phase(Before), Mod:kind(Input), Mod:phase(After)},
            {From, Kind, To} = Move,
            Acc1 =
                case chryso_reconciler:allowed(Mod, From, Kind, To) of
                    true -> Acc;
                    false -> [{N + 1, Move} | Acc]
                end,
            {After, N + 1, Acc1}
        end,
        {Base, 0, []},
        queue:to_list(Q)
    ),
    {Checked, lists:reverse(Bad)}.

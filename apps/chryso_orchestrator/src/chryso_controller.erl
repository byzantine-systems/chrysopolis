-module(chryso_controller).
-moduledoc """
The engine every controller runs on: a `gen_statem` interpreting one
`chryso_reconciler` callback module through its `chryso_controller_adapter`.
It never blocks. Reads and commands go out with `gen_server:send_request/4`
and come back as messages, so a call to the engine is answered while a read
or a command is out.

The state is always the model's phase, `idle` or `in_flight`
(`Mod:phase/1`), so the process and the value share one table. Inputs, all
recorded in a `chryso_decisions` log before their effects are performed:

| Event | Inputs fed |
|---|---|
| named timeout `read` | `{tick, Now}`, then a read is requested if none is out |
| the read's reply, or its server's death | `{tick, Now}`, `{observed, Obs}` |
| named timeout `read_deadline` | `{tick, Now}`, `{observed, Lost}`; the request is abandoned |
| a command's answer that is an outcome | the adapter's inputs for it (`{reply, Ref, Result, Mark}` for most) |
| named timeout `{deadline, Ref}` | the adapter's inputs for it (`{deadline, Ref, Mark}` for most) |
| call `{intent, I}` | `{tick, Now}`, then the events `Mod:admit/2` returns for the model after that tick |

Reads are numbered in the order the engine requests them, and each command
carries its mark, the number of reads requested when it was sent, back with
its outcome or deadline. At most one read is out at a time. An abandoned
read is removed from the request collection, so its late reply is a stray
message, logged and dropped, and never reaches the model.

The next read is due at the earlier of `resync_ms` after the last one and
the time the model's wake names (`chryso_wake:next/1`). An admitted intent
is folded into a `persistent_term` record by the adapter, written only by
an `intent` call, and fed again when the engine restarts. Time is
milliseconds since the engine started.
""".
-behaviour(gen_statem).

-include_lib("kernel/include/logger.hrl").

-export([start_link/2, report/2, model/2, ask/3, decisions/2, replay/2, audit/2, snapshot/2]).
-export([scan/2, intent/3]).
-export([callback_mode/0, init/1, handle_event/4]).
-export_type([spec/0, snapshot/0]).

-define(META, #{domain => [chryso, orchestrator]}).

-doc """
What an engine runs: the callback module and its params, the adapter and its
params, the resync period, how long a read may take, the log's bound, and
the `persistent_term` key intents are kept under (`none` keeps none).
""".
-type spec() :: #{
    mod := module(),
    params := term(),
    adapter := module(),
    adapter_params := term(),
    resync_ms := pos_integer(),
    read_deadline_ms := pos_integer(),
    ring := pos_integer(),
    intent_key := term()
}.

-doc "Every view of the engine, from one state.".
-type snapshot() :: #{
    entries := [chryso_decisions:entry()],
    dropped := non_neg_integer(),
    replay := match | {mismatch, pos_integer()},
    audit := {non_neg_integer(), [{pos_integer(), {atom(), atom(), atom()}}]},
    decided := non_neg_integer(),
    sent := non_neg_integer() | unknown,
    model := chryso_reconciler:model(),
    counts := #{atom() => non_neg_integer()}
}.

-type data() :: #{
    spec := spec(),
    origin := integer(),
    model := chryso_reconciler:model(),
    ring := chryso_decisions:ring(),
    requests := gen_server:request_id_collection(),
    reading := none | pos_integer(),
    asked := non_neg_integer(),
    %% Each request out: its mark and the effect it came from, kept until
    %% its deadline fires.
    marks := #{term() => {non_neg_integer(), term()}},
    next_read := integer(),
    decided := non_neg_integer(),
    %% scan callers, each waiting for a read numbered above the count
    %% requested when it called.
    scans := [{gen_statem:from(), non_neg_integer()}]
}.

%% --- API --------------------------------------------------------------------------

-doc "Start an engine registered as `Name`.".
-spec start_link(Name :: atom(), Spec :: spec()) -> gen_statem:start_ret().
start_link(Name, Spec) ->
    gen_statem:start_link({local, Name}, ?MODULE, Spec, []).

-doc "The model's one observation.".
-spec report(Name :: gen_statem:server_ref(), Timeout :: timeout()) -> map().
report(Name, Timeout) ->
    gen_statem:call(Name, report, Timeout).

-doc "The model itself.".
-spec model(Name :: gen_statem:server_ref(), Timeout :: timeout()) -> chryso_reconciler:model().
model(Name, Timeout) ->
    gen_statem:call(Name, model, Timeout).

-doc """
Ask the controller registered as `Name` for its `report` or its `model`
within `Timeout`, for an observer that must not fail when the controller is
down or restarting: `{reply, Answer}`, or `unknown` when it is not
registered, died with the request, or did not answer in time. The request
API's documented results are matched, never an exit caught, and a timed-out
request is abandoned, so a late reply is dropped.
""".
-spec ask(Name :: atom(), Request :: report | model, Timeout :: timeout()) ->
    {reply, term()} | unknown.
ask(Name, Request, Timeout) when Request =:= report; Request =:= model ->
    case whereis(Name) of
        undefined ->
            unknown;
        Pid ->
            case gen_statem:receive_response(gen_statem:send_request(Pid, Request), Timeout) of
                {reply, Answer} -> {reply, Answer};
                timeout -> unknown;
                {error, {_Reason, _ServerRef}} -> unknown
            end
    end.

-doc "The decision log, oldest first, and how many entries it dropped.".
-spec decisions(Name :: gen_statem:server_ref(), Timeout :: timeout()) ->
    {[chryso_decisions:entry()], non_neg_integer()}.
decisions(Name, Timeout) ->
    gen_statem:call(Name, decisions, Timeout).

-doc "Replay the decision log through the pure step.".
-spec replay(Name :: gen_statem:server_ref(), Timeout :: timeout()) ->
    match | {mismatch, pos_integer()}.
replay(Name, Timeout) ->
    gen_statem:call(Name, replay, Timeout).

-doc "Check the decision log's moves against the callback module's table.".
-spec audit(Name :: gen_statem:server_ref(), Timeout :: timeout()) ->
    {non_neg_integer(), [{pos_integer(), {atom(), atom(), atom()}}]}.
audit(Name, Timeout) ->
    gen_statem:call(Name, audit, Timeout).

-doc """
Every view from one state, with how many commands the adapter's server
handled from this engine (`unknown` when the adapter keeps no count or the
server could not answer).
""".
-spec snapshot(Name :: gen_statem:server_ref(), Timeout :: timeout()) -> snapshot().
snapshot(Name, Timeout) ->
    gen_statem:call(Name, snapshot, Timeout).

-doc """
Read now, outside the resync period, and return once a read requested after
this call has been absorbed. A read already out is left to finish, and the
next one is requested as soon as it answers.
""".
-spec scan(Name :: gen_statem:server_ref(), Timeout :: timeout()) -> ok.
scan(Name, Timeout) ->
    gen_statem:call(Name, scan, Timeout).

-doc "Admit an intent: the callback module's reply, or its refusal, which changes nothing.".
-spec intent(Name :: gen_statem:server_ref(), Intent :: term(), Timeout :: timeout()) -> term().
intent(Name, Intent, Timeout) ->
    gen_statem:call(Name, {intent, Intent}, Timeout).

%% --- callbacks --------------------------------------------------------------------

-doc false.
-spec callback_mode() -> handle_event_function.
callback_mode() ->
    handle_event_function.

%% Opens nothing and reads nothing: the first read is a zero timeout.
-doc false.
-spec init(spec()) -> gen_statem:init_result(chryso_reconciler:phase()).
init(#{mod := Mod, params := Params, adapter := Adapter, intent_key := Key} = Spec) ->
    case Mod:init(Params) of
        {ok, Model} ->
            Data0 = #{
                spec => Spec,
                origin => erlang:monotonic_time(millisecond),
                model => Model,
                ring => chryso_decisions:new(maps:get(ring, Spec), Mod, Model),
                requests => gen_server:reqids_new(),
                reading => none,
                asked => 0,
                marks => #{},
                next_read => 0,
                decided => 0,
                scans => []
            },
            Kept = Adapter:recall(kept(Key)),
            {Data, Actions} = feed([{tick, 0} | Kept], Data0),
            {ok, Mod:phase(maps:get(model, Data)), Data, Actions ++ [read_at(0, Data)]};
        {error, Reason} ->
            {stop, Reason}
    end.

-doc false.
-spec handle_event(gen_statem:event_type(), term(), chryso_reconciler:phase(), data()) ->
    gen_statem:event_handler_result(chryso_reconciler:phase()).
handle_event({timeout, read}, read, _Phase, #{reading := none} = Data) ->
    {Data1, Actions} = feed([{tick, now(Data)}], Data),
    {Data2, ReadActions} = request_read(Data1),
    settle(Data2, Actions ++ ReadActions);
handle_event({timeout, read}, read, _Phase, _Reading) ->
    %% A read is out: its answer arms the next one.
    keep_state_and_data;
handle_event({timeout, read_deadline}, N, _Phase, #{reading := N} = Data) ->
    Data1 = (forget({read, N}, Data))#{reading := none},
    observed(lost, N, Data1);
handle_event({timeout, read_deadline}, _Stale, _Phase, _Data) ->
    keep_state_and_data;
handle_event({timeout, {deadline, Ref}}, Ref, _Phase, #{marks := Marks, spec := Spec} = Data) ->
    case Marks of
        #{Ref := {Mark, Effect}} ->
            #{adapter := Adapter, adapter_params := AP} = Spec,
            Inputs = Adapter:deadline(Effect, Mark, AP),
            {Data1, Actions} = feed(Inputs, Data#{marks := maps:remove(Ref, Marks)}),
            settle(Data1, Actions);
        #{} ->
            %% Armed with no request behind it: nothing to settle.
            keep_state_and_data
    end;
handle_event(info, Msg, _Phase, #{requests := Requests} = Data) ->
    case gen_server:check_response(Msg, Requests, true) of
        {Response, Label, Rest} ->
            answered(Label, Response, Data#{requests := Rest});
        no_reply ->
            ?LOG_DEBUG(#{what => stray, message => Msg}, ?META),
            keep_state_and_data;
        no_request ->
            ?LOG_DEBUG(#{what => stray, message => Msg}, ?META),
            keep_state_and_data
    end;
handle_event({call, From}, Call, _Phase, Data) ->
    call(Call, From, Data);
handle_event(Type, Content, _Phase, _Data) ->
    ?LOG_WARNING(#{what => unexpected, type => Type, content => Content}, ?META),
    keep_state_and_data.

%% --- answers ----------------------------------------------------------------------

-spec answered(term(), {reply, term()} | {error, {term(), term()}}, data()) ->
    gen_statem:event_handler_result(chryso_reconciler:phase()).
answered({read, N}, {reply, Reply}, Data) ->
    observed({reply, Reply}, N, Data#{reading := none});
answered({read, N}, {error, {Reason, _Server}}, Data) ->
    ?LOG_WARNING(#{what => read_failed, reason => Reason}, ?META),
    observed(lost, N, Data#{reading := none});
%% The mark stays until the command's deadline fires, so a deadline after
%% the reply still carries it. Every command arms one, so marks stay bounded.
answered({command, Ref, Mark}, {reply, Answer}, #{spec := Spec, marks := Marks} = Data) ->
    #{adapter := Adapter, adapter_params := AP} = Spec,
    case Marks of
        #{Ref := {_, Effect}} ->
            case Adapter:outcome(Effect, Answer, Mark, AP) of
                [] ->
                    keep_state_and_data;
                Inputs ->
                    {Data1, Actions} = feed(Inputs, Data),
                    settle(Data1, Actions)
            end;
        #{} ->
            %% Its deadline already fired: the answer is late.
            keep_state_and_data
    end;
answered({command, Ref, _Mark}, {error, {Reason, _Server}}, Data) ->
    %% No outcome: the deadline settles it.
    ?LOG_WARNING(#{what => command_unanswered, ref => Ref, reason => Reason}, ?META),
    {keep_state, Data};
answered({snapshot, From, Snap}, {reply, Sent}, Data) ->
    {keep_state, Data, [{reply, From, Snap#{sent := Sent}}]};
answered({snapshot, From, Snap}, {error, _}, Data) ->
    {keep_state, Data, [{reply, From, Snap}]}.

%% Read N answered (or lost): its observation goes in after a tick, and the
%% next read is due one resync from now.
-spec observed({reply, term()} | lost, pos_integer(), data()) ->
    gen_statem:event_handler_result(chryso_reconciler:phase()).
observed(Answer, N, #{spec := Spec} = Data) ->
    #{adapter := Adapter, adapter_params := AP, resync_ms := Resync} = Spec,
    Now = now(Data),
    Inputs = Adapter:observation(Answer, N, Now, AP),
    {Data1, Actions} = feed([{tick, Now} | Inputs], Data#{next_read := Now + Resync}),
    {Data2, Replies} = answer_scans(N, Data1),
    settle(Data2, [{{timeout, read_deadline}, cancel} | Actions] ++ Replies).

%% Callers whose read has now been absorbed get their reply. Any still
%% waiting (they called while an earlier read was out) get a read at once.
-spec answer_scans(pos_integer(), data()) -> {data(), [gen_statem:action()]}.
answer_scans(N, #{scans := Scans} = Data) ->
    {Done, Waiting} = lists:partition(fun({_From, After}) -> N > After end, Scans),
    Data1 =
        case Waiting of
            [] -> Data#{scans := []};
            _ -> Data#{scans := Waiting, next_read := now(Data)}
        end,
    {Data1, [{reply, From, ok} || {From, _} <- Done]}.

%% --- calls ------------------------------------------------------------------------

-spec call(term(), gen_statem:from(), data()) ->
    gen_statem:event_handler_result(chryso_reconciler:phase()).
call(report, From, #{spec := #{mod := Mod}, model := M}) ->
    {keep_state_and_data, [{reply, From, Mod:report(M)}]};
call(model, From, #{model := M}) ->
    {keep_state_and_data, [{reply, From, M}]};
call(decisions, From, #{ring := Ring}) ->
    Reply = {chryso_decisions:entries(Ring), chryso_decisions:dropped(Ring)},
    {keep_state_and_data, [{reply, From, Reply}]};
call(replay, From, #{ring := Ring}) ->
    {keep_state_and_data, [{reply, From, chryso_decisions:replay(Ring)}]};
call(audit, From, #{ring := Ring}) ->
    {keep_state_and_data, [{reply, From, chryso_decisions:audit(Ring)}]};
call(snapshot, From, #{spec := Spec, requests := Requests} = Data) ->
    %% Every view now. The count comes from the adapter's server, which
    %% serves requests in order, so it counts every command sent before.
    #{adapter := Adapter, adapter_params := AP} = Spec,
    Snap = snapshot_of(Data),
    case Adapter:sent(self(), AP) of
        none ->
            {keep_state_and_data, [{reply, From, Snap}]};
        {Server, Request} ->
            Requests1 = gen_server:send_request(Server, Request, {snapshot, From, Snap}, Requests),
            {keep_state, Data#{requests := Requests1}}
    end;
call(scan, From, #{scans := Scans, asked := Asked, reading := Reading} = Data) ->
    Data1 = Data#{scans := [{From, Asked} | Scans]},
    case Reading of
        none -> settle(Data1#{next_read := now(Data)}, []);
        _ -> {keep_state, Data1}
    end;
call({intent, Intent}, From, #{spec := Spec} = Data0) ->
    #{mod := Mod, adapter := Adapter, intent_key := Key} = Spec,
    %% The time first, as for every other input: the intent is admitted
    %% against the model as it is now, and what it starts is timed from this
    %% call, not from the last tick.
    {#{model := M} = Data, Ticked} = feed([{tick, now(Data0)}], Data0),
    case Mod:admit(Intent, M) of
        {error, _} = Error ->
            settle(Data, [{reply, From, Error} | Ticked]);
        {ok, Reply, Events} ->
            keep(Key, Adapter:remember(Intent, Reply, kept(Key))),
            {Data1, Actions} = feed(Events, Data),
            settle(Data1, [{reply, From, Reply} | Ticked ++ Actions])
    end;
call(_Other, From, _Data) ->
    {keep_state_and_data, [{reply, From, {error, unknown_call}}]}.

-spec snapshot_of(data()) -> snapshot().
snapshot_of(#{spec := #{mod := Mod}, model := M, ring := Ring, decided := Decided}) ->
    #{
        entries => chryso_decisions:entries(Ring),
        dropped => chryso_decisions:dropped(Ring),
        replay => chryso_decisions:replay(Ring),
        audit => chryso_decisions:audit(Ring),
        decided => Decided,
        sent => unknown,
        model => M,
        counts => chryso_reconciler:counts(Mod, M)
    }.

%% --- the step ---------------------------------------------------------------------

%% Each input recorded, then its effects performed: log before act.
-spec feed([term()], data()) -> {data(), [gen_statem:action()]}.
feed(Inputs, Data) ->
    lists:foldl(
        fun(Input, {#{ring := Ring} = D, Acc}) ->
            {{Wake, Effects}, Model, Ring1} = chryso_decisions:record(Input, Ring),
            {D1, Actions} = perform(Effects, D#{model := Model, ring := Ring1}),
            {woken(Wake, D1), Acc ++ Actions}
        end,
        {Data, []},
        Inputs
    ).

%% The next read moves earlier when the model's wake names an earlier time.
-spec woken(chryso_wake:wake(), data()) -> data().
woken(Wake, #{next_read := Next} = Data) ->
    case chryso_wake:next(Wake) of
        none -> Data;
        T -> Data#{next_read := min(Next, T)}
    end.

-spec perform([term()], data()) -> {data(), [gen_statem:action()]}.
perform(Effects, #{origin := Origin, spec := Spec} = Data) ->
    #{adapter := Adapter, adapter_params := AP} = Spec,
    Deadlines = #{Ref => Origin + At || {arm, Ref, At} <- Effects},
    lists:foldl(
        fun
            ({arm, Ref, At}, {D, Acc}) ->
                {D, Acc ++ [{{timeout, {deadline, Ref}}, Origin + At, Ref, [{abs, true}]}]};
            (Effect, {D, Acc}) ->
                case Adapter:perform(Effect, Deadlines, AP) of
                    {request, Ref, {Server, Request}} ->
                        {send(Ref, Server, Request, Effect, D), Acc};
                    ok ->
                        {D, Acc}
                end
        end,
        {Data, []},
        Effects
    ).

%% One command out, under its mark, with the effect it came from.
-spec send(term(), gen_server:server_ref(), term(), term(), data()) -> data().
send(
    Ref,
    Server,
    Request,
    Effect,
    #{requests := Rs, asked := Asked, marks := Marks, decided := N} = D
) ->
    Rs1 = gen_server:send_request(Server, Request, {command, Ref, Asked}, Rs),
    D#{requests := Rs1, marks := Marks#{Ref => {Asked, Effect}}, decided := N + 1}.

-spec request_read(data()) -> {data(), [gen_statem:action()]}.
request_read(#{reading := none, spec := Spec, requests := Rs, asked := Asked} = Data) ->
    #{adapter := Adapter, adapter_params := AP, read_deadline_ms := Limit} = Spec,
    N = Asked + 1,
    {Server, Request} = Adapter:read(AP),
    Rs1 = gen_server:send_request(Server, Request, {read, N}, Rs),
    {Data#{requests := Rs1, reading := N, asked := N}, [{{timeout, read_deadline}, Limit, N}]}.

%% Removes one request from the collection, so its reply is a stray message.
-spec forget(term(), data()) -> data().
forget(Label, #{requests := Rs} = Data) ->
    Kept = [{Id, L} || {Id, L} <- gen_server:reqids_to_list(Rs), L =/= Label],
    Data#{
        requests := lists:foldl(
            fun({Id, L}, Acc) -> gen_server:reqids_add(Id, L, Acc) end,
            gen_server:reqids_new(),
            Kept
        )
    }.

%% The state is the model's phase. The read timer is armed at the next read,
%% unless one is out, when its answer arms it.
-spec settle(data(), [gen_statem:action()]) ->
    gen_statem:event_handler_result(chryso_reconciler:phase()).
settle(#{spec := #{mod := Mod}, model := M, reading := Reading, next_read := Next} = Data, Actions) ->
    Read =
        case Reading of
            none -> [read_at(Next, Data)];
            _ -> []
        end,
    {next_state, Mod:phase(M), Data, Actions ++ Read}.

-spec read_at(integer(), data()) -> gen_statem:action().
read_at(T, #{origin := Origin} = Data) ->
    {{timeout, read}, Origin + max(T, now(Data)), read, [{abs, true}]}.

-spec now(data()) -> non_neg_integer().
now(#{origin := Origin}) ->
    max(0, erlang:monotonic_time(millisecond) - Origin).

-spec kept(term()) -> term().
kept(none) -> none;
kept(Key) -> persistent_term:get(Key, none).

-spec keep(term(), term()) -> ok.
keep(none, _Value) -> ok;
keep(Key, Value) -> persistent_term:put(Key, Value).

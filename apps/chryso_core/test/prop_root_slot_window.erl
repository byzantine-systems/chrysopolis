-module(prop_root_slot_window).
-moduledoc """
Differential law: every case of the slot-window grid that
`tests/host/root/suite_root_fallback.c --traces` writes to
`slot_window.txt` (inputs, Root's plan and the reclaim of the input record)
is reproduced by `chryso_root_policy:slot_step/4` and
`chryso_root_policy:reclaim/1`. `CHRYSO_ROOT_TRACES` names the corpus.

The C grid holds the laws (window, lifetime first, no clock, held), so an
agreeing model holds them over the same cases. The file is finite, so one
case replays all of it and reports the first divergences. Text is matched
against a closed vocabulary; nothing read becomes an atom.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([prop_slot_model_agrees_with_c/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

prop_slot_model_agrees_with_c() ->
    ?FORALL(
        File,
        exactly(corpus_file()),
        begin
            {ok, Bin} = file:read_file(File),
            [Header | Lines] = [L || L <- binary:split(Bin, <<"\n">>, [global]), L =/= <<>>],
            <<"slot-window 1 count ", Count/binary>> = Header,
            Diverged = [{N, Why} || {N, L} <- numbered(Lines), {error, Why} <- [replay(L)]],
            ?WHENFAIL(
                ?LOG_ERROR("~b of ~b slot cases diverged, first:~n~p", [
                    length(Diverged), length(Lines), lists:sublist(Diverged, 5)
                ]),
                binary_to_integer(Count) =:= length(Lines) andalso Lines =/= [] andalso
                    Diverged =:= []
            )
        end
    ).

corpus_file() ->
    case os:getenv("CHRYSO_ROOT_TRACES") of
        false -> error(chryso_root_traces_unset);
        Dir -> filename:join(Dir, "slot_window.txt")
    end.

numbered(Lines) ->
    lists:zip(lists:seq(1, length(Lines)), Lines).

replay(Line) ->
    [<<"case ", In/binary>>, <<"action=", Out/binary>>, <<"reclaim ", Back/binary>>] =
        binary:split(Line, <<" | ">>, [global]),
    Fields = fields(In),
    Record = record(Fields),
    Window = #{
        faults => int(Fields, <<"faults">>),
        leak => int(Fields, <<"leak">>),
        clock => bool(Fields, <<"clock">>),
        now => int(Fields, <<"now">>)
    },
    Entry =
        case bool(Fields, <<"entry">>) of
            true -> 16#200000;
            false -> 0
        end,
    [ActionText, OutRest] = binary:split(Out, <<" ">>),
    Want = {action(ActionText), record(fields(OutRest))},
    {Action, Next} = chryso_root_policy:slot_step(
        Record, int(Fields, <<"ceiling">>), Entry, Window
    ),
    Got = {Action, comparable(Next)},
    WantBack = record(fields(Back)),
    GotBack = comparable(chryso_root_policy:reclaim(Record)),
    case {Got =:= comparable_pair(Want), GotBack =:= comparable(WantBack)} of
        {true, true} -> ok;
        {false, _} -> {error, {plan, Line, Got}};
        {_, false} -> {error, {reclaim, Line, GotBack}}
    end.

comparable_pair({Action, Record}) -> {Action, comparable(Record)}.

%% Only the fields Root's record carries, with the defaults of an absent
%% window, so a model record and a parsed one compare exactly.
comparable(R) ->
    #{
        state => maps:get(state, R),
        lifetime => maps:get(lifetime, R),
        window => maps:get(window, R, 0),
        charged => maps:get(charged, R, false),
        since => maps:get(since, R, 0)
    }.

record(F) ->
    #{
        state => state(maps:get(<<"state">>, F)),
        lifetime => int(F, <<"lifetime">>),
        window => int(F, <<"window">>),
        charged => bool(F, <<"valid">>),
        since => int(F, <<"since">>),
        slot_generation => 9
    }.

fields(Text) ->
    maps:from_list([
        list_to_tuple(binary:split(KV, <<"=">>))
     || KV <- binary:split(Text, <<" ">>, [global]), KV =/= <<>>
    ]).

int(F, K) -> binary_to_integer(maps:get(K, F)).

bool(F, K) ->
    case maps:get(K, F) of
        <<"1">> -> true;
        <<"0">> -> false
    end.

state(<<"live">>) -> live;
state(<<"stopped">>) -> stopped;
state(<<"quarantined">>) -> quarantined;
state(<<"gone">>) -> gone.

action(<<"hold">>) -> hold;
action(<<"quarantine">>) -> quarantine;
action(<<"giveup_budget">>) -> giveup_budget;
action(<<"giveup_no_entry">>) -> giveup_no_entry;
action(<<"ignore_gone">>) -> ignore_gone.

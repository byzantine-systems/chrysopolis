-module(prop_journal_traces).
-moduledoc """
Differential law: for every run traced from the C journal
(`tests/host/lib/journal/suite_journal.c --traces`, packaged as
`.#journal-traces`), `chryso_journal` gives the same result to every
publish and take, takes the same entries, and ends at the same head. A
trace restarts the journal on a new generation (`restart`) and keeps taking
with the consumer left on the old one, so the two also agree on the restart
law's corrupt, empty and stale answers.
`CHRYSO_JOURNAL_TRACES` names the corpus.

The corpus is finite, so one case replays all of it and reports every
divergence with its file and line. Trace words are matched against a closed
table: nothing read from a file becomes an atom.
""".
-include_lib("proper/include/proper.hrl").
-include_lib("kernel/include/logger.hrl").

-export([prop_model_agrees_with_c/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

prop_model_agrees_with_c() ->
    ?FORALL(
        Dir,
        exactly(corpus_dir()),
        begin
            Files = corpus(Dir),
            Diverged = [{filename:basename(F), E} || F <- Files, {error, E} <- [replay(F)]],
            ?WHENFAIL(
                ?LOG_ERROR("~b of ~b traces diverged:~n~p", [
                    length(Diverged), length(Files), Diverged
                ]),
                Files =/= [] andalso Diverged =:= []
            )
        end
    ).

corpus_dir() ->
    case os:getenv("CHRYSO_JOURNAL_TRACES") of
        false -> error(chryso_journal_traces_unset);
        Dir -> Dir
    end.

%% The traces the manifest promises, all of them, or an error.
corpus(Dir) ->
    {ok, Manifest} = file:read_file(filename:join(Dir, "manifest.txt")),
    [<<"journal-traces 2">>, <<"count ", N/binary>> | _] = binary:split(Manifest, <<"\n">>, [global]),
    Files = lists:sort(filelib:wildcard(filename:join(Dir, "trace_*.txt"))),
    Count = binary_to_integer(N),
    Count = length(Files),
    Files.

%% Replays one trace: ok, or the first line where the model and the C part.
replay(File) ->
    {ok, Text} = file:read_file(File),
    Lines = [L || L <- binary:split(Text, <<"\n">>, [global]), L =/= <<>>],
    step(lists:enumerate(1, Lines), none).

step([], _J) ->
    ok;
step([{N, Line} | Rest], J) ->
    [Op | Words] = binary:split(Line, <<" ">>, [global]),
    case apply_line(Op, fields(Words), J) of
        {ok, J1} -> step(Rest, J1);
        {diverged, Why} -> {error, {line, N, Why}}
    end.

%% One trace line against the model: the next journal, or why they differ.
apply_line(<<"init">>, F, none) ->
    {ok, chryso_journal:new(int(generation, F), int(capacity, F), int(reserve, F))};
apply_line(<<"publish">>, F, J) ->
    Control = int(control, F) =:= 1,
    Item = #{
        id => int(id, F), control => Control, payload => payload(int(length, F), int(first, F))
    },
    {Got, J1} = chryso_journal:publish(Item, int(acked, F), Control, J),
    agree(result(F), Got, J1);
apply_line(<<"take">>, F, J) ->
    agree(want_take(F), got_take(chryso_journal:take(int(generation, F), int(acked, F), J)), J);
apply_line(<<"restart">>, F, _J) ->
    %% The producer starts a new generation's journal from nothing; the
    %% consumer left on the old one keeps its own generation and ack, which
    %% later take lines carry.
    {ok, chryso_journal:new(int(generation, F), int(capacity, F), int(reserve, F))};
apply_line(<<"end">>, F, J) ->
    agree(int(head, F), chryso_journal:head(J), J);
apply_line(Op, _F, _J) ->
    {diverged, {unknown_line, Op}}.

%% A take as the C side printed it, and the model's in the same words: the
%% entry's id, length and first byte when one was taken.
want_take(F) ->
    case result(F) of
        ok -> {ok, int(id, F), int(length, F), int(first, F)};
        Other -> Other
    end.

got_take({ok, _Seq, #{id := Id, payload := P}}) -> {ok, Id, byte_size(P), first_byte(P)};
got_take(Other) -> Other.

agree(Same, Same, J) -> {ok, J};
agree(Want, Got, _J) -> {diverged, {c, Want, model, Got}}.

%% The words key=value, and the bare result word the C side printed last.
fields(Words) ->
    lists:foldl(
        fun(W, Acc) ->
            case binary:split(W, <<"=">>) of
                [K, V] -> Acc#{K => V};
                [Bare] -> Acc#{result => Bare}
            end
        end,
        #{},
        Words
    ).

int(Key, F) -> binary_to_integer(maps:get(atom_to_binary(Key), F)).

%% The closed vocabulary of results the C side prints. A word outside it
%% becomes a value no model result equals, so the line diverges.
result(#{result := <<"ok">>}) -> ok;
result(#{result := <<"empty">>}) -> empty;
result(#{result := <<"full">>}) -> full;
result(#{result := <<"corrupt">>}) -> corrupt;
result(#{result := <<"stale">>}) -> stale;
result(#{result := <<"exhausted">>}) -> exhausted;
result(#{result := Other}) -> {unknown_result, Other};
%% A successful take prints ok followed by the entry's fields, so its last
%% word is a field and the bare word is the ok before them.
result(_) -> ok.

payload(Length, First) -> <<<<((First + I) band 255)>> || I <- lists:seq(0, Length - 1)>>.

first_byte(<<B, _/binary>>) -> B;
first_byte(<<>>) -> 0.

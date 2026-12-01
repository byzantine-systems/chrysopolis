-module(chryso_orch_config).
-moduledoc """
The orchestrator's config as a document: what a Nix attrset becomes through
`builtins.toJSON`, decoded here by one schema into the overrides
`chryso_orchestrator_app:validate/1` checks over the defaults. Pure: no
processes, no I/O, no application environment.

A JSON document has no atoms and no tuples, so the decoder needs each key's
shape: an integer, an integer or `"infinity"`, a list of integers, an array
of fixed length for a tuple, or a string from a closed list for an atom. A
module name is a string from an allowlist, never `binary_to_atom`, so a
document cannot create atoms (erlang `security.md`, "Trust boundaries"). The
decoder checks shape only; `validate/1` checks ranges and relations.

The overrides are exactly the keys the document names. The empty document
decodes to no overrides, so the defaults stand (the identity of the overlay).
A name outside the schema is refused, never ignored (W28).

Laws (`prop_orch_config`): every generated config is valid; `to_doc/1` then
JSON then `decode/1` gives the overrides back, and a hand-worked document
decodes to its hand-worked meaning; a wrong shape or an out-of-range value
is refused naming its key; an unknown name is refused.
""".

-export([shapes/0, decode/1, to_doc/1]).
-export_type([shape/0, doc/0, overrides/0]).

-doc "How a key's value is spelled in a document.".
-type shape() :: int | int_or_infinity | int_list | {tuple, pos_integer()} | {one_of, [atom()]}.

-doc "A decoded JSON document: binary keys, JSON values.".
-type doc() :: #{binary() => term()}.

-doc "The settings a document names, as `validate/1` reads them.".
-type overrides() :: #{atom() => term()}.

-doc """
Every key the orchestrator reads and its shape in a document. The keys are
exactly `chryso_orchestrator_app`'s defaults (`prop_orch_config` holds the
two sets equal).
""".
-spec shapes() -> #{atom() => shape()}.
shapes() ->
    #{
        device => {one_of, [chryso_root_files]},
        drivers => int_list,
        scan_ms => int,
        deadline_ms => int,
        backoff_ms => {tuple, 2},
        settle_ms => int,
        floor => int,
        pool => {one_of, [none, on]},
        pool_device => {one_of, [chryso_pool_files]},
        pool_layout => {tuple, 3},
        round_ms => int,
        round_deadline_ms => int,
        hang_rounds => int,
        grace_rounds => int,
        pool_resync_ms => int,
        pool_scan_ms => int,
        start_deadline_ms => int,
        pool_drain_deadline_ms => int,
        pool_settle_deadline_ms => int,
        pool_poison_budget => int_or_infinity,
        pool_completions_ms => int,
        pool_metrics_ms => int,
        pool_metrics_ring => int,
        slot_backoff_ms => {tuple, 2},
        slot_budget => int_or_infinity,
        slot_window_ms => int,
        degraded_percent => int,
        class_period_us => int
    }.

-doc """
The overrides a document names, or the first refusal in key order: a name
outside the schema as `{unknown_config, Name}`, a value of the wrong shape
as `{bad_config, Key, Value}` with the document's own value.
""".
-spec decode(term()) ->
    {ok, overrides()}
    | {error, {unknown_config, term()} | {bad_config, atom(), term()} | {not_a_document, term()}}.
decode(Doc) when is_map(Doc) ->
    Shapes = shapes(),
    Names = #{atom_to_binary(K) => K || K := _ <- Shapes},
    fields(lists:sort(maps:to_list(Doc)), Names, Shapes, #{});
decode(Other) ->
    {error, {not_a_document, Other}}.

fields([], _Names, _Shapes, Acc) ->
    {ok, Acc};
fields([{Name, Raw} | Rest], Names, Shapes, Acc) ->
    case Names of
        #{Name := Key} ->
            case value(maps:get(Key, Shapes), Raw) of
                {ok, V} -> fields(Rest, Names, Shapes, Acc#{Key => V});
                error -> {error, {bad_config, Key, Raw}}
            end;
        #{} ->
            {error, {unknown_config, Name}}
    end.

value(int, V) when is_integer(V) -> {ok, V};
value(int_or_infinity, <<"infinity">>) ->
    {ok, infinity};
value(int_or_infinity, V) when is_integer(V) -> {ok, V};
value({one_of, Atoms}, V) when is_binary(V) -> member(V, Atoms);
value(int_list, V) when is_list(V) -> ints(V);
value({tuple, N}, V) when is_list(V), length(V) =:= N ->
    case ints(V) of
        {ok, Is} -> {ok, list_to_tuple(Is)};
        error -> error
    end;
value(_Shape, _V) ->
    error.

ints(V) ->
    case lists:all(fun erlang:is_integer/1, V) of
        true -> {ok, V};
        false -> error
    end.

member(Bin, Atoms) ->
    case [A || A <- Atoms, atom_to_binary(A) =:= Bin] of
        [A] -> {ok, A};
        [] -> error
    end.

-doc """
The document for some overrides, the printer `decode/1` inverts: atoms as
strings, tuples as arrays.
""".
-spec to_doc(overrides()) -> doc().
to_doc(Overrides) ->
    #{atom_to_binary(K) => doc_value(V) || K := V <- Overrides}.

doc_value(V) when is_tuple(V) -> tuple_to_list(V);
doc_value(V) when is_atom(V) -> atom_to_binary(V);
doc_value(V) -> V.

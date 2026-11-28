-module(chryso_route).
-moduledoc """
Which slot takes a request (B6.7, law D2). A route is a fact about one slot
as the pool last observed it: its class and the generation it is deployed
at (`chryso_slots:deployed/2`). A slot that is not deployed has no route.

`pick/3` takes the request's class, the routes, and each slot's pending
count with the per-slot bound. It chooses among the routes of that class
whose slot has room, the one with the fewest pending requests, and of
those the lowest slot id. It answers the slot and the generation it was
chosen at, which the dispatcher records with the request, so work is only
ever published to the generation it was routed to.

Laws (`prop_route`), each with the planted defect that breaks it:

- soundness: a chosen slot has a route of the request's class at the
  answered generation, and room (a class mismatch accepted)
- completeness: `none` only when no route of that class has room (a full
  slot skipped as if absent when it is the only one, answering a slot
  without room)
- least loaded, then lowest id: no candidate has fewer pending, and none
  with as few has a lower id (the tie broken by the highest id)
- determinism: the answer is a function of the class, the set of routes and
  the counts, whatever order the routes come in (the first route in list
  order taken)

Not a law: fairness across classes, or across slots over time. A class
with no route gets `none`, never another class's slot.
""".

-export([pick/4]).
-export_type([route/0, class/0]).

-doc "A slot's class: its index in the pool layout's class table.".
-type class() :: non_neg_integer().

-doc "One deployed slot: its id, class and generation.".
-type route() :: #{slot := non_neg_integer(), class := class(), generation := pos_integer()}.

-doc """
The slot and generation for a request of `Class`, given each slot's pending
count (absent is 0) and the per-slot bound, or `none`.
""".
-spec pick(
    Class :: class(),
    Routes :: [route()],
    Pending :: #{non_neg_integer() => non_neg_integer()},
    Max :: pos_integer()
) -> {ok, non_neg_integer(), pos_integer()} | none.
pick(Class, Routes, Pending, Max) when is_integer(Max), Max > 0 ->
    Candidates = [
        {maps:get(K, Pending, 0), K, G}
     || #{slot := K, class := C, generation := G} <- Routes,
        C =:= Class,
        maps:get(K, Pending, 0) < Max
    ],
    case lists:sort(Candidates) of
        [] -> none;
        [{_, K, G} | _] -> {ok, K, G}
    end.

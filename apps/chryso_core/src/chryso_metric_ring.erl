-module(chryso_metric_ring).
-moduledoc """
The sampler's bounded history (B6.11): the last `Capacity` reads, oldest
dropped first, and how many were dropped. A reader keeps its own place by
each entry's sequence number, so a gap in the numbers it sees is the drops
it missed (Genode's trace buffer keeps a lost count the same way).

Law S1 (`prop_metric`): after any pushes, the ring holds the last
`min(N, Capacity)` of the `N` pushed, in order, numbered `N - len + 1` to
`N`, and `dropped = N - len` (an unbounded ring; the newest dropped first).
""".

-export([new/1, push/2, entries/1, latest/1, dropped/1, capacity/1]).
-export_type([ring/1]).

-doc "A bounded ring of `T`, each entry numbered from 1 by push order.".
-opaque ring(T) :: #{
    capacity := pos_integer(),
    entries := queue:queue({pos_integer(), T}),
    size := non_neg_integer(),
    pushed := non_neg_integer(),
    dropped := non_neg_integer()
}.

-doc "An empty ring holding at most `Capacity` entries.".
-spec new(Capacity :: pos_integer()) -> ring(_).
new(Capacity) when is_integer(Capacity), Capacity > 0 ->
    #{capacity => Capacity, entries => queue:new(), size => 0, pushed => 0, dropped => 0}.

-doc "`X` as the newest entry; at capacity, the oldest is dropped and counted.".
-spec push(X :: T, Ring :: ring(T)) -> ring(T).
push(X, #{capacity := C, entries := Q, size := C, pushed := P, dropped := D} = R) ->
    {_, Q1} = queue:out(Q),
    R#{entries := queue:in({P + 1, X}, Q1), pushed := P + 1, dropped := D + 1};
push(X, #{entries := Q, size := S, pushed := P} = R) ->
    R#{entries := queue:in({P + 1, X}, Q), size := S + 1, pushed := P + 1}.

-doc "Every entry kept, oldest first, each with its number.".
-spec entries(Ring :: ring(T)) -> [{pos_integer(), T}].
entries(#{entries := Q}) ->
    queue:to_list(Q).

-doc "The newest entry, or `none`.".
-spec latest(Ring :: ring(T)) -> {pos_integer(), T} | none.
latest(#{entries := Q}) ->
    case queue:peek_r(Q) of
        {value, E} -> E;
        empty -> none
    end.

-doc "How many entries were dropped to keep the bound.".
-spec dropped(Ring :: ring(_)) -> non_neg_integer().
dropped(#{dropped := D}) ->
    D.

-doc "The bound.".
-spec capacity(Ring :: ring(_)) -> pos_integer().
capacity(#{capacity := C}) ->
    C.

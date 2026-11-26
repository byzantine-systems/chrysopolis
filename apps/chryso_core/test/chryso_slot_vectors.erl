-module(chryso_slot_vectors).
-moduledoc """
What `chryso_slot_observe:conditions/1` says for every small slot view, as
the fields `chryso_pool_page:report/2` prints for it. The testbed's
`pool.derive` must agree on every row, so the guest's classification and the
judge's are two statements of one table.

Views: no want, or generation 2 with CRC 5; Root's row unknown or each state
at generations 0 to 3; the worker dormant, torn, invalid, or a page in every
phase at generations 0 to 3 with reason `none`, `identity_slot` or `journal`
and CRC 5 or 6. Output is deterministic: no clock, no seed, no node.
""".

-export([write/1]).

-define(STATES, [unset, live, stopped, gone, quarantined]).
-define(PHASES, [unset, booting, scrubbing, reconciling, ready, failed, draining, drained]).

-doc "Write `vectors.jsonl` and `manifest.txt` into `Dir`, which must exist.".
-spec write(file:filename()) -> ok.
write(Dir) ->
    Wants = [none, #{generation => 2, identity_crc => 5}],
    Roots =
        [unknown] ++ [#{state => S, slot_generation => G} || S <:- ?STATES, G <:- lists:seq(0, 3)],
    Pages = [
        #{
            generation => G,
            phase => P,
            reason => R,
            progress => 0,
            round_echo => 0,
            heartbeat_ticks => 0,
            identity_crc => C
        }
     || G <:- lists:seq(0, 3), P <:- ?PHASES, R <:- [none, identity_slot, journal], C <:- [5, 6]
    ],
    Workers = [dormant, torn, invalid] ++ Pages,
    Rows = [row(W, Root, Worker) || W <:- Wants, Root <:- Roots, Worker <:- Workers],
    ok = file:write_file(filename:join(Dir, "vectors.jsonl"), [[json:encode(R), $\n] || R <:- Rows]),
    Manifest = io_lib:format("chryso-slot-vectors 1~ncount ~b~n", [length(Rows)]),
    ok = file:write_file(filename:join(Dir, "manifest.txt"), Manifest).

-spec row(chryso_slot_observe:want(), chryso_slot_observe:root_row(), chryso_slot_observe:worker()) ->
    map().
row(Want, Root, Worker) ->
    C = chryso_slot_observe:conditions(#{root => Root, worker => Worker, want => Want}),
    Expect = #{
        launched => text(element(1, maps:get(launched, C))),
        registered => text(element(1, maps:get(registered, C))),
        initialized => text(element(1, maps:get(initialized, C))),
        failed => text(element(1, maps:get(failed, C))),
        superseded => text(element(1, maps:get(superseded, C))),
        why => text(maps:get(reason, C)),
        wanted => text(element(2, maps:get(launched, C)))
    },
    WantJson =
        case Want of
            none -> null;
            #{generation := G, identity_crc := Crc} -> #{generation => G, crc => Crc}
        end,
    #{fields => fields(Root, Worker), want => WantJson, expect => Expect}.

%% The fields `chryso_pool_page:report/2` prints for the root row and the
%% worker, as frame text.
-spec fields(chryso_slot_observe:root_row(), chryso_slot_observe:worker()) -> map().
fields(Root, Worker) ->
    RootFields =
        case Root of
            unknown -> #{root => <<"unknown">>};
            #{state := S, slot_generation := G} -> #{root => text(S), root_gen => text(G)}
        end,
    WorkerFields =
        case Worker of
            Kind when is_atom(Kind) ->
                #{worker => text(Kind)};
            #{generation := G1, phase := P, reason := R, identity_crc := Crc} ->
                #{
                    worker => <<"page">>,
                    gen => text(G1),
                    phase => text(P),
                    reason => text(R),
                    icrc => text(Crc)
                }
        end,
    maps:merge(RootFields, WorkerFields).

-spec text(atom() | integer()) -> binary().
text(A) when is_atom(A) -> atom_to_binary(A);
text(N) when is_integer(N) -> integer_to_binary(N).

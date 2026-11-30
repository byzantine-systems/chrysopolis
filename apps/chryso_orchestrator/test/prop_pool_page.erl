-module(prop_pool_page).
-moduledoc """
Laws of `chryso_pool_page`. Layouts come from menus (1, 2, 3 or 16 slots,
the class split anywhere, Root's child base anywhere it fits), Root rows
from every wire state and generation, pages from every kind (dormant, torn,
invalid by each reject at any reserved offset, foreign by any other slot,
valid). The any-bytes law also feeds random bytes and byte mutations of
valid pages.

| Planted defect | Caught by |
|---|---|
| `progress` and `round_echo` swapped | prop_valid_decodes_to_its_fields |
| `accepted` and `completed` swapped | prop_valid_decodes_to_its_fields |
| a zero page read as torn | prop_zero_is_dormant |
| a torn page read as dormant | prop_odd_is_torn |
| a rejected page read as dormant | prop_rejected_is_invalid |
| the slot stride off by one page | prop_slots_are_independent |
| the window's slot check dropped | prop_foreign_is_invalid |
| Root's row taken one child early | prop_root_rows_follow_the_base |
| a report field carrying a tuple | prop_report_is_a_frame_record |
| a want at generation 0 accepted | prop_wants_accept_exactly_the_well_formed |
| a slot wanted twice accepted | prop_wants_accept_exactly_the_well_formed |
| the zero entries (acked, not copied) read as entries | prop_window_takes_exactly_the_copied_entries |
| the payload not cut to its length | prop_window_takes_exactly_the_copied_entries |
| a sub-binary of the snapshot kept as the payload | prop_window_takes_exactly_the_copied_entries |
| the entry check skipped | prop_window_corrupt_entry_stays_alone |
| a zero window read through the header check | prop_window_zero_is_dormant_bad_header_invalid |

`prop_enums_match_the_codec` is exhaustive, not sampled: it compares the
closed sets once.
""".
-include_lib("proper/include/proper.hrl").
-include("orchestrator_abi.hrl").

-export([
    prop_valid_decodes_to_its_fields/0,
    prop_zero_is_dormant/0,
    prop_odd_is_torn/0,
    prop_rejected_is_invalid/0,
    prop_slots_are_independent/0,
    prop_foreign_is_invalid/0,
    prop_enums_match_the_codec/0,
    prop_any_bytes_give_closed_results/0,
    prop_root_rows_follow_the_base/0,
    prop_result_holds_no_binary/0,
    prop_report_is_a_frame_record/0,
    prop_wants_accept_exactly_the_well_formed/0,
    prop_window_takes_exactly_the_copied_entries/0,
    prop_window_corrupt_entry_stays_alone/0,
    prop_window_zero_is_dormant_bad_header_invalid/0
]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(PAGE, 4096).
-define(IDENTITY, 64).
-define(U64, 16#FFFFFFFFFFFFFFFF).
-define(U32, 16#FFFFFFFF).

%% A valid page decodes to the fields and counters it was encoded from.
prop_valid_decodes_to_its_fields() ->
    ?FORALL(
        {Layout, K, H},
        ?LET(L, layout(), ?LET(K, slot_of(L), {L, K, header(K, class(L, K))})),
        begin
            #{worker := W, stats := S} = slot(K, decode(Layout, #{K => encode(H)}, #{})),
            Want = {
                #{
                    generation => maps:get(generation, H),
                    phase => to_atom(
                        fun chryso_abi_codec:worker_phase_to_atom/1, maps:get(phase, H)
                    ),
                    reason =>
                        to_atom(
                            fun chryso_abi_codec:worker_fail_reason_to_atom/1,
                            maps:get(fail_reason, H)
                        ),
                    progress => maps:get(progress, H),
                    round_echo => maps:get(round_echo, H),
                    heartbeat_ticks => maps:get(heartbeat_ticks, H),
                    identity_crc => maps:get(identity_crc32, H)
                },
                #{
                    reject => none,
                    health => to_atom(
                        fun chryso_abi_codec:worker_health_to_atom/1, maps:get(health, H)
                    ),
                    accepted => maps:get(accepted_count, H),
                    completed => maps:get(completed_count, H),
                    failed => maps:get(failed_count, H),
                    queue_depth => maps:get(queue_depth, H),
                    request_ack => maps:get(request_ack, H),
                    status_seq => maps:get(status_seq, H)
                }
            },
            aggregate(
                [maps:get(phase, element(1, Want))],
                equal(Want, {W, S})
            )
        end
    ).

%% A page of zeros is dormant.
prop_zero_is_dormant() ->
    ?FORALL(
        {Layout, K},
        ?LET(L, layout(), {L, slot_of(L)}),
        equal(dormant, maps:get(worker, slot(K, decode(Layout, #{}, #{}))))
    ).

%% A valid magic and version with an odd or zero sequence is torn,
%% never dormant, whatever else the page holds.
prop_odd_is_torn() ->
    ?FORALL(
        {Layout, K, H, Seq},
        ?LET(
            L,
            layout(),
            ?LET(K, slot_of(L), {L, K, header(K, class(L, K)), oneof([0, 1, ?U64, odd()])})
        ),
        begin
            Got = slot(K, decode(Layout, #{K => encode(H#{status_seq := Seq})}, #{})),
            aggregate([Seq band 1], equal({torn, torn}, {maps:get(worker, Got), reject(Got)}))
        end
    ).

%% A stable page the codec rejects is invalid, with that reject. A
%% reserved byte is set anywhere in any reserved span.
prop_rejected_is_invalid() ->
    ?FORALL(
        {Layout, K, H, Break},
        ?LET(L, layout(), ?LET(K, slot_of(L), {L, K, header(K, class(L, K)), break()})),
        begin
            Got = slot(K, decode(Layout, #{K => apply_break(Break, H)}, #{})),
            aggregate(
                [element(1, Break)],
                equal({invalid, expected_reject(Break)}, {maps:get(worker, Got), reject(Got)})
            )
        end
    ).

%% One slot's bytes never change another slot's result.
prop_slots_are_independent() ->
    ?FORALL(
        {Layout, Pages, Rows, K, Other},
        ?LET(
            L,
            layout(),
            ?LET(
                {Ps, Rs, K},
                {pages(L), rows(L), slot_of(L)},
                {L, Ps, Rs, K, any_page(K, class(L, K))}
            )
        ),
        begin
            Rest = fun(Slots) -> [S || S = #{slot := J} <- Slots, J =/= K] end,
            aggregate(
                [length(maps:get(classes, Layout))],
                equal(
                    Rest(decode(Layout, Pages, Rows)),
                    Rest(decode(Layout, Pages#{K => Other}, Rows))
                )
            )
        end
    ).

%% A stable page naming another window's slot or class is invalid. The
%% other slot is any u16 but this one, built rather than filtered.
prop_foreign_is_invalid() ->
    ?FORALL(
        {Layout, K, H, Which},
        ?LET(
            L,
            layout(),
            ?LET(
                K,
                slot_of(L),
                {L, K, header(K, class(L, K)), oneof([{slot, integer(1, 16#FFFF)}, class])}
            )
        ),
        begin
            Bad =
                case Which of
                    {slot, Shift} -> H#{slot := (K + Shift) rem 16#10000};
                    class -> H#{class := 1 - maps:get(class, H)}
                end,
            Got = slot(K, decode(Layout, #{K => encode(Bad)}, #{})),
            aggregate(
                [element(1, {Which, x})],
                equal({invalid, foreign}, {maps:get(worker, Got), reject(Got)})
            )
        end
    ).

%% Exhaustive: the core's closed sets are the codec's images, so a new
%% wire value fails here rather than as a function_clause on the guest. Each
%% enum is a u32 on the wire: the scan covers every value below 256, and the
%% boundaries above it must map to nothing.
prop_enums_match_the_codec() ->
    Sets = [
        {phase, fun chryso_abi_codec:worker_phase_to_atom/1, [
            unset, booting, scrubbing, reconciling, ready, failed, draining, drained
        ]},
        {reason, fun chryso_abi_codec:worker_fail_reason_to_atom/1, [
            none,
            identity_magic,
            identity_version,
            identity_slot,
            identity_class,
            identity_generation,
            identity_reserved,
            identity_checksum,
            identity_desired,
            journal
        ]},
        {state, fun chryso_abi_codec:root_child_wire_state_to_atom/1, [
            unset, live, stopped, gone, quarantined
        ]}
    ],
    Got = [
        {Name, image(ToAtom), [V || V <- [256, 16#10000, ?U32], ToAtom(V) =/= error]}
     || {Name, ToAtom, _Core} <- Sets
    ],
    Want = [{Name, Core, []} || {Name, _ToAtom, Core} <- Sets],
    ?FORALL(_, exactly(once), equal(Want, Got)).

%% Any bytes at all, of any length, give one result per slot, each from
%% the closed set, and a page the checker accepts in its own window is never
%% invalid. Mutated valid pages reach the accepted case, which the
%% aggregate shows.
prop_any_bytes_give_closed_results() ->
    ?FORALL(
        {Layout, Pool, Root},
        ?LET(
            L,
            layout(),
            {L, oneof([binary(), raw_pool(L), mutated_pool(L)]), oneof([binary(), root_page(L)])}
        ),
        begin
            Got = chryso_pool_page:slots(Pool, Root, Layout),
            N = length(maps:get(classes, Layout)),
            aggregate(
                lists:usort([kind(S) || S <- Got]),
                length(Got) =:= N andalso lists:all(fun closed/1, Got) andalso
                    accepted_not_invalid(Pool, Got, N)
            )
        end
    ).

%% Slot K's Root row is child child_base + K, for any base the page fits.
%% Rows are drawn outside the checker's rules too: an unset row with a
%% nonzero generation makes Root's page invalid, so every slot reads unknown.
prop_root_rows_follow_the_base() ->
    ?FORALL(
        {Layout, Rows},
        ?LET(L, layout(), {L, rows(L)}),
        begin
            Got = [R || #{root := R} <- decode(Layout, #{}, Rows)],
            Valid =
                not lists:any(
                    fun
                        ({unset, G}) -> G =/= 0;
                        (_) -> false
                    end,
                    maps:values(Rows)
                ),
            Want =
                case Valid of
                    false ->
                        [unknown || _ <- Got];
                    true ->
                        [
                            case maps:get(K, Rows, none) of
                                none -> #{state => unset, slot_generation => 0};
                                {State, G} -> #{state => State, slot_generation => G}
                            end
                         || K <- lists:seq(0, length(Got) - 1)
                        ]
                end,
            aggregate([{Valid, maps:get(child_base, Layout)}], equal(Want, Got))
        end
    ).

%% The result keeps no binary, so it never pins the snapshot.
prop_result_holds_no_binary() ->
    ?FORALL(
        {Layout, Pages, Rows},
        ?LET(L, layout(), {L, pages(L), rows(L)}),
        not has_binary(decode(Layout, Pages, Rows))
    ).

%% Every slot's report is a record a frame can carry: unique keys none
%% of the frame's own, integer or atom values, and it encodes. Wants are
%% drawn for any slot, including ones whose page disagrees.
prop_report_is_a_frame_record() ->
    ?FORALL(
        {Layout, Pool, Root, Wants},
        ?LET(
            L,
            layout(),
            {L, oneof([raw_pool(L), mutated_pool(L)]), root_page(L), want_list(L)}
        ),
        begin
            {ok, BySlot} = chryso_pool_page:wants(Wants, length(maps:get(classes, Layout))),
            Records = [
                {slot, chryso_pool_page:report(S, maps:get(K, BySlot, none))}
             || #{slot := K} = S <- chryso_pool_page:slots(Pool, Root, Layout)
            ],
            Bad = [
                F
             || {slot, Fields} <- Records,
                F <- bad_fields(Fields)
            ],
            Encodes =
                try chryso_frame:encode_run(<<"POOL.LAW">>, Records, 0) of
                    _ -> true
                catch
                    _:_ -> false
                end,
            aggregate([maps:size(BySlot) > 0], equal({[], true}, {Bad, Encodes}))
        end
    ).

%% Wants/2 accepts a well-formed list and keeps every entry, and
%% refuses a list with any one entry broken.
prop_wants_accept_exactly_the_well_formed() ->
    ?FORALL(
        {Layout, Wants, Break},
        ?LET(L, layout(), {L, want_list(L), oneof([none, want_break()])}),
        begin
            N = length(maps:get(classes, Layout)),
            Got = chryso_pool_page:wants(apply_want_break(Break, Wants, N), N),
            Want =
                case Break of
                    none ->
                        {ok,
                            maps:from_list([
                                {K, #{generation => G, identity_crc => C}}
                             || {K, G, C} <- Wants
                            ])};
                    _ ->
                        {error, bad_want}
                end,
            aggregate([element(1, {Break, x})], equal(Want, Got))
        end
    ).

%% --- helpers --------------------------------------------------------------

bad_fields(Fields) ->
    Keys = [K || {K, _} <- Fields],
    [{duplicate, Keys} || length(lists:usort(Keys)) =/= length(Keys)] ++
        [{reserved, K} || K <- Keys, lists:member(K, [n, k, len, crc])] ++
        [{value, F} || {_, V} = F <- Fields, not (is_integer(V) orelse is_atom(V))].

apply_want_break(none, Wants, _N) ->
    Wants;
apply_want_break({slot_past, Extra}, Wants, N) ->
    [{N + Extra, 1, 0} | Wants];
apply_want_break(zero_generation, Wants, N) ->
    [{0, 0, 0} | [W || {K, _, _} = W <- Wants, K =/= 0, K < N]];
apply_want_break({generation_over, Extra}, Wants, _N) ->
    [{0, ?U64 + Extra, 0} | [W || {K, _, _} = W <- Wants, K =/= 0]];
apply_want_break({crc_over, Extra}, Wants, _N) ->
    [{0, 1, ?U32 + Extra} | [W || {K, _, _} = W <- Wants, K =/= 0]];
apply_want_break(duplicate, [W | _] = Wants, _N) ->
    [W | Wants];
apply_want_break(duplicate, [], _N) ->
    [{0, 1, 0}, {0, 1, 0}];
apply_want_break(not_a_tuple, Wants, _N) ->
    [slot | Wants];
apply_want_break(negative_slot, Wants, _N) ->
    [{-1, 1, 0} | Wants].

%% Each way one entry can be wrong.
want_break() ->
    oneof([
        {slot_past, integer(0, 100)},
        zero_generation,
        {generation_over, integer(1, 1000)},
        {crc_over, integer(1, 1000)},
        duplicate,
        not_a_tuple,
        negative_slot
    ]).

%% Wants for a random subset of the slots, each slot at most once.
want_list(#{classes := Classes}) ->
    ?LET(
        Picks,
        [{boolean(), integer(1, ?U64), u32()} || _ <- Classes],
        [{K, G, C} || {K, {true, G, C}} <- lists:enumerate(0, Picks)]
    ).

%% A verdict that prints both sides when it fails, rather than a badmatch.
equal(Want, Got) ->
    ?WHENFAIL(io:format("want ~p~ngot  ~p~n", [Want, Got]), Want =:= Got).

decode(#{classes := Classes} = Layout, Pages, Rows) ->
    Pool = iolist_to_binary(
        [maps:get(K, Pages, <<0:(?PAGE * 8)>>) || K <- lists:seq(0, length(Classes) - 1)] ++
            [<<0:(?PAGE * 8)>> || _ <- Classes] ++
            [<<0:(?IDENTITY * 8)>> || _ <- Classes]
    ),
    chryso_pool_page:slots(Pool, root_bytes(Layout, Rows), Layout).

%% Slot K's result. Every slot is present exactly once (the any-bytes law),
%% so a missing one is a failure that law reports with its own
%% counterexample.
slot(K, Slots) ->
    case [S || S = #{slot := J} <- Slots, J =:= K] of
        [S] -> S;
        Other -> #{worker => {missing, Other}, stats => #{reject => none}}
    end.

reject(#{stats := #{reject := R}}) -> R.

class(#{classes := Classes}, K) -> lists:nth(K + 1, Classes).

encode(H) ->
    chryso_abi_codec:worker_status_to_binary(#{header => H}).

to_atom(ToAtom, V) ->
    {ok, A} = ToAtom(V),
    A.

image(ToAtom) ->
    [A || V <- lists:seq(0, 255), {ok, A} <- [ToAtom(V)]].

%% Root's page with the given slot rows at child_base + K, the rest unset.
root_bytes(#{child_base := Base}, Rows) ->
    Zero = chryso_abi_codec:root_status_page_from_binary(<<0:(?CHRYSO_ROOT_STATUS_PAGE_SIZE * 8)>>),
    #{header := Header, children := Children} = Zero,
    Children1 = [
        case maps:get(C - Base, Rows, none) of
            none ->
                R;
            {State, G} ->
                R#{
                    state := chryso_abi_codec:root_child_wire_state_value(State),
                    slot_generation := G
                }
        end
     || {C, R} <- lists:enumerate(0, Children)
    ],
    chryso_abi_codec:root_status_page_to_binary(Zero#{
        header := Header#{
            magic := ?CHRYSO_MAGIC_STATUS,
            abi_version := ?CHRYSO_ABI_VERSION,
            child_count := ?CHRYSO_CHILD_COUNT,
            seq := 2,
            root_generation := 1,
            beam_incarnation := 1,
            cntfrq := 1
        },
        children := Children1
    }).

%% The reserved spans of a WorkerStatus page, from the checker's rules.
reserved_spans() -> [{68, 4}, {112, 16}, {128, ?PAGE - 128}].

apply_break({magic, _}, H) ->
    <<_:8, Rest/binary>> = encode(H),
    <<"X", Rest/binary>>;
apply_break({version, V}, H) ->
    encode(H#{abi_version := V});
apply_break({reserved, At}, H) ->
    <<Head:At/binary, _, Tail/binary>> = encode(H),
    <<Head/binary, 1, Tail/binary>>;
apply_break({phase, _}, H) ->
    encode(H#{phase := 0});
apply_break({range, Reason}, H) ->
    Failed = chryso_abi_codec:worker_phase_value(failed),
    Phase =
        case maps:get(phase, H) of
            Failed -> chryso_abi_codec:worker_phase_value(ready);
            P -> P
        end,
    encode(H#{phase := Phase, fail_reason := Reason}).

expected_reject({magic, _}) -> magic;
expected_reject({version, _}) -> version;
expected_reject({reserved, _}) -> reserved;
expected_reject({phase, _}) -> unknown_kind;
expected_reject({range, _}) -> range.

kind(#{worker := W}) when is_map(W) -> valid;
kind(#{worker := W, stats := #{reject := R}}) -> {W, R}.

closed(#{root := R, worker := W, stats := #{reject := Rej}}) ->
    (R =:= unknown orelse is_map(R)) andalso
        (lists:member(W, [dormant, torn, invalid]) orelse is_map(W)) andalso
        is_atom(Rej).

accepted_not_invalid(Pool, Got, N) when byte_size(Pool) =:= N * (2 * ?PAGE + ?IDENTITY) ->
    lists:all(
        fun(#{slot := K, worker := W, stats := #{reject := R}}) ->
            Page = binary:part(Pool, K * ?PAGE, ?PAGE),
            chryso_abi_codec:check_worker_status(Page) =/= ok orelse W =/= invalid orelse
                R =:= foreign
        end,
        Got
    );
accepted_not_invalid(_Pool, _Got, _N) ->
    true.

has_binary(T) when is_bitstring(T) -> true;
has_binary(T) when is_map(T) -> has_binary(maps:to_list(T));
has_binary(T) when is_list(T) -> lists:any(fun has_binary/1, T);
has_binary(T) when is_tuple(T) -> has_binary(tuple_to_list(T));
has_binary(_) -> false.

%% --- generators -----------------------------------------------------------

%% Slot counts from a menu, the small/large split anywhere, and Root's base
%% anywhere the slots still fit in its 62 children.
layout() ->
    ?LET(
        N,
        oneof([1, 2, 3, 16]),
        ?LET(
            {Small, Base},
            {
                integer(0, N),
                oneof([0, 6, ?CHRYSO_CHILD_COUNT - N, integer(0, ?CHRYSO_CHILD_COUNT - N)])
            },
            #{
                classes => lists:duplicate(Small, 0) ++ lists:duplicate(N - Small, 1),
                child_base => Base
            }
        )
    ).

slot_of(#{classes := Classes}) -> integer(0, length(Classes) - 1).

u64() -> oneof([0, 1, ?U64 - 1, ?U64, integer(0, ?U64)]).
u32() -> oneof([0, ?U32, integer(0, ?U32)]).
odd() -> ?LET(N, integer(0, (?U64 - 1) div 2), 2 * N + 1).
even_seq() -> oneof([2, ?U64 - 1, ?LET(N, integer(1, ?U64 div 2), 2 * N)]).

values(ToAtom, ToValue) -> [ToValue(A) || A <- image(ToAtom)].

%% A valid header for slot K of class C: a nonzero fail reason only with the
%% failed phase, as the checker's range rule requires.
header(K, C) ->
    Phases =
        values(
            fun chryso_abi_codec:worker_phase_to_atom/1, fun chryso_abi_codec:worker_phase_value/1
        ) -- [0],
    Reasons = values(
        fun chryso_abi_codec:worker_fail_reason_to_atom/1,
        fun chryso_abi_codec:worker_fail_reason_value/1
    ),
    Healths = values(
        fun chryso_abi_codec:worker_health_to_atom/1, fun chryso_abi_codec:worker_health_value/1
    ),
    Failed = chryso_abi_codec:worker_phase_value(failed),
    ?LET(
        {Phase, Reason, Health, Gen, Seq, Counters, Progress, Round, Crc, Beat},
        {
            elements(Phases),
            elements(Reasons),
            elements(Healths),
            u64(),
            even_seq(),
            {u64(), u64(), u64(), u64(), u32()},
            u64(),
            u64(),
            u32(),
            u64()
        },
        begin
            {Ack, Accepted, Completed, Lost, Depth} = Counters,
            #{
                magic => ?CHRYSO_MAGIC_WORKER_STATUS,
                abi_version => ?CHRYSO_ABI_VERSION,
                slot => K,
                class => C,
                generation => Gen,
                phase => Phase,
                health => Health,
                request_ack => Ack,
                heartbeat_ticks => Beat,
                accepted_count => Accepted,
                completed_count => Completed,
                queue_depth => Depth,
                failed_count => Lost,
                status_seq => Seq,
                round_echo => Round,
                progress => Progress,
                fail_reason =>
                    case Phase =:= Failed of
                        true -> Reason;
                        false -> 0
                    end,
                identity_crc32 => Crc
            }
        end
    ).

%% Each reject, the reserved byte anywhere in any reserved span, the bad
%% version any but the current one, the range break with any nonzero reason.
break() ->
    Reasons =
        values(
            fun chryso_abi_codec:worker_fail_reason_to_atom/1,
            fun chryso_abi_codec:worker_fail_reason_value/1
        ) -- [0],
    oneof([
        {magic, x},
        {version, ?SUCHTHAT(V, oneof([0, 2, ?U32, u32()]), V =/= ?CHRYSO_ABI_VERSION)},
        {reserved, ?LET({At, Len}, elements(reserved_spans()), integer(At, At + Len - 1))},
        {phase, x},
        {range, elements(Reasons)}
    ]).

%% Any kind of page for slot K: zero, valid, torn, broken or foreign.
any_page(K, C) ->
    ?LET(
        {H, How, B, Shift},
        {
            header(K, C),
            elements([zero, valid, torn, broken, foreign]),
            break(),
            integer(1, 16#FFFF)
        },
        case How of
            zero -> <<0:(?PAGE * 8)>>;
            valid -> encode(H);
            torn -> encode(H#{status_seq := 1});
            broken -> apply_break(B, H);
            foreign -> encode(H#{slot := (K + Shift) rem 16#10000})
        end
    ).

pages(#{classes := Classes}) ->
    ?LET(
        Ps,
        [any_page(K, C) || {K, C} <- lists:enumerate(0, Classes)],
        maps:from_list(lists:enumerate(0, Ps))
    ).

%% Root rows for some slots, every wire state, generations from a menu.
rows(#{classes := Classes}) ->
    ?LET(
        Picks,
        [
            frequency([{1, none}, {3, {elements([unset, live, stopped, gone, quarantined]), u64()}}])
         || _ <- Classes
        ],
        maps:from_list([{K, P} || {K, P} <- lists:enumerate(0, Picks), P =/= none])
    ).

raw_pool(#{classes := Classes}) ->
    binary(length(Classes) * (2 * ?PAGE + ?IDENTITY)).

%% Valid pages with a few bytes overwritten, so the checker sometimes
%% accepts and sometimes rejects in every way.
mutated_pool(#{classes := Classes}) ->
    ?LET(
        {Pages, Edits},
        {
            [?LET(H, header(K, C), encode(H)) || {K, C} <- lists:enumerate(0, Classes)] ++
                [<<0:(?PAGE * 8)>> || _ <- Classes] ++
                [<<0:(?IDENTITY * 8)>> || _ <- Classes],
            list({integer(0, length(Classes) * (2 * ?PAGE + ?IDENTITY) - 1), integer(0, 255)})
        },
        lists:foldl(
            fun({At, Byte}, Bin) ->
                <<Head:At/binary, _, Tail/binary>> = Bin,
                <<Head/binary, Byte, Tail/binary>>
            end,
            iolist_to_binary(Pages),
            Edits
        )
    ).

root_page(L) ->
    ?LET(Rs, rows(L), root_bytes(L, Rs)).

%% --- completion windows ------------------------------------------------------

%% A window as beam_server copies it: the header at generation G with head
%% Head, the entries past Ack up to Head, every other entry zero.
window_case() ->
    ?LET(
        {G, Head},
        {oneof([1, 2, ?U64]), oneof([0, 1, 2, 14, 15, 16, 40, integer(0, 1000)])},
        ?LET(
            {Ack, Specs},
            {
                integer(max(0, Head - 15), Head),
                vector(15, {integer(0, 7), ?LET(N, integer(0, 192), binary(N))})
            },
            #{generation => G, head => Head, ack => Ack, specs => Specs}
        )
    ).

copied_seqs(#{head := Head, ack := Ack}) -> lists:seq(Ack + 1, Head).

spec_of(Specs, Seq) -> lists:nth(((Seq - 1) rem 15) + 1, Specs).

window_entry(G, Seq, {Status, Payload}) ->
    chryso_abi_codec:journal_entry_to_binary(#{
        generation => G,
        sequence => Seq,
        request_id => Seq * 7,
        workload_id => 1,
        deadline_ticks => 0,
        kind => ?CHRYSO_COMPLETION_KIND_WORK,
        status => Status,
        payload_length => byte_size(Payload),
        flags => 0,
        payload => <<Payload/binary, 0:((192 - byte_size(Payload)) * 8)>>
    }).

window_bytes(#{generation := G, head := Head, specs := Specs} = C) ->
    Header = chryso_abi_codec:journal_header_to_binary(#{
        magic => ?CHRYSO_MAGIC_COMPLETION,
        abi_version => ?CHRYSO_ABI_VERSION,
        slot => 0,
        generation => G,
        published_seq => Head,
        capacity => 15,
        entry_size => 256
    }),
    Copied = copied_seqs(C),
    Slots = [
        case [Seq || Seq <- Copied, (Seq - 1) rem 15 =:= I] of
            [Seq] -> window_entry(G, Seq, spec_of(Specs, Seq));
            [] -> <<0:2048>>
        end
     || I <- lists:seq(0, 14)
    ],
    iolist_to_binary([Header | Slots]).

%% The window behind one status page, the only slot.
one_window(Bytes) ->
    [W] = chryso_pool_page:completions(<<0:(4096 * 8), Bytes/binary, 0:(?IDENTITY * 8)>>, 1),
    W.

want_entries(#{specs := Specs} = C) ->
    [
        {Seq, #{
            request_id => Seq * 7,
            workload_id => 1,
            kind => work,
            status => element(2, chryso_abi_codec:completion_status_to_atom(St)),
            payload => P
        }}
     || Seq <- copied_seqs(C),
        {St, P} <- [spec_of(Specs, Seq)]
    ].

%% A window gives exactly the copied entries, in sequence order, each as it
%% was published, and no payload pins the snapshot.
prop_window_takes_exactly_the_copied_entries() ->
    ?FORALL(
        C,
        window_case(),
        begin
            #{generation := G, head := Head} = C,
            Got = one_window(window_bytes(C)),
            Unpinned = lists:all(
                fun
                    ({_, #{payload := P}}) -> binary:referenced_byte_size(P) =:= byte_size(P);
                    (_) -> true
                end,
                maps:get(entries, Got, [])
            ),
            aggregate(
                [length(copied_seqs(C))],
                equal({#{generation => G, head => Head, entries => want_entries(C)}, true}, {
                    Got, Unpinned
                })
            )
        end
    ).

%% An entry the split checker rejects reads corrupt, and every other entry
%% reads as it would alone.
prop_window_corrupt_entry_stays_alone() ->
    ?FORALL(
        {C, Pick},
        {?SUCHTHAT(W, window_case(), copied_seqs(W) =/= []), non_neg_integer()},
        begin
            Seqs = copied_seqs(C),
            Bad = lists:nth(Pick rem length(Seqs) + 1, Seqs),
            %% One byte of the entry's `flags`, which must be zero.
            At = 256 + ((Bad - 1) rem 15) * 256 + 50,
            <<Pre:At/binary, _, Post/binary>> = window_bytes(C),
            Got = one_window(<<Pre/binary, 1, Post/binary>>),
            Want = [
                case Seq of
                    Bad -> {Seq, {corrupt, reserved}};
                    _ -> {Seq, E}
                end
             || {Seq, E} <- want_entries(C)
            ],
            equal(Want, maps:get(entries, Got, none))
        end
    ).

%% A never-written window is dormant; a header the checker rejects is
%% invalid with its reject.
prop_window_zero_is_dormant_bad_header_invalid() ->
    ?FORALL(
        C,
        window_case(),
        begin
            <<_:8/binary, Rest/binary>> = window_bytes(C),
            equal(
                {dormant, {invalid, magic}},
                {one_window(<<0:(4096 * 8)>>), one_window(<<"CHRYREQ1", Rest/binary>>)}
            )
        end
    ).

-module(chryso_slot_table_tests).
-moduledoc """
`chryso_slot_life:transitions/0` is the generated `SlotPhase` table less
the rows it documents as not taken: every row it takes is an ABI row, and
the only ABI rows it leaves out are those through `staging` and
`stopping` and the drain timeout.

| Planted defect | Caught by |
|---|---|
| a row the ABI does not declare (backoff to ready) | rows_are_the_abi_table_test |
| an ABI row dropped without a reason | rows_are_the_abi_table_test |
""".
-include_lib("eunit/include/eunit.hrl").
-compile([nowarn_missing_spec, nowarn_missing_doc]).

rows_are_the_abi_table_test() ->
    Abi = chryso_abi_codec:slot_transitions(),
    Taken = chryso_slot_life:transitions(),
    NotTaken = [
        R
     || {From, Event, To} = R <- Abi,
        From =:= staging orelse To =:= staging orelse From =:= stopping orelse To =:= stopping orelse
            {From, Event} =:= {draining, timeout}
    ],
    ?assertEqual([], Taken -- Abi),
    ?assertEqual(lists:sort(Abi -- NotTaken), lists:sort(Taken)).

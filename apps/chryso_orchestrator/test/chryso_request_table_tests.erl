-module(chryso_request_table_tests).
-moduledoc """
`chryso_request:transitions/0` is the `RequestTransition` table of
`orchestrator_abi.zig`, row for row: the same table the worker is held to in
`suite_exec`. `chryso_core` depends on nothing, so the comparison with the
generated codec lives here, where both applications are in reach. The
table's own rules ((From, Event) unique, no row out of a terminal state) are
enforced where it is declared, by `validateRequestTransitions` in
`orchestrator_abi.zig`.

| Planted defect | Caught by |
|---|---|
| a row dropped from `chryso_request:transitions/0` | the_ledger_table_is_the_abi_table |
| a row added that the ABI does not declare | the_ledger_table_is_the_abi_table |
""".
-include_lib("eunit/include/eunit.hrl").

-compile([nowarn_missing_spec, nowarn_missing_doc]).

the_ledger_table_is_the_abi_table_test() ->
    ?assertEqual(
        lists:sort(chryso_abi_codec:request_transitions()),
        lists:sort(chryso_request:transitions())
    ).

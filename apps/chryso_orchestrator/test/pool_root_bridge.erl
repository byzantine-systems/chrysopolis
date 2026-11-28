-module(pool_root_bridge).
-moduledoc """
A `chryso_root_device` over `chryso_fake_pool`'s Root rows, for tests that
run the slot lifecycle end to end. Root's page is the fake pool's, and a
`START_SLOT` or `STOP_CHILD` moves the fake's row (`start/2` and
`stop_row/1`) and answers `ok`. Every other command is refused. The fence
is not judged: the fake pool's own laws cover the device, and this module
only closes the loop between the lifecycle's two ports.

The pool layout's child base is read from `persistent_term` under
`{pool_root_bridge, child_base}`, set by the test.
""".
-behaviour(chryso_root_device).

-include("orchestrator_abi.hrl").

-export([read_status/0, open_ctl/0, call/2, close/1]).

-doc false.
-spec read_status() -> {ok, binary()} | {error, term()}.
read_status() ->
    chryso_fake_pool:read_root().

-doc false.
-spec open_ctl() -> {ok, bridge}.
open_ctl() ->
    {ok, bridge}.

-doc false.
-spec call(bridge, binary()) -> {ok, binary()}.
call(bridge, Command) ->
    {ok, #{opcode := Op, args := [Child, _RG, _Seq, Gen]}} = chryso_abi_codec:decode_ctl_command(
        Command
    ),
    K = Child - persistent_term:get({?MODULE, child_base}),
    Result =
        case Op of
            ?CHRYSO_PP_OPCODE_START_SLOT ->
                ok = chryso_fake_pool:start(K, Gen),
                ?CHRYSO_CTL_RESULT_OK;
            ?CHRYSO_PP_OPCODE_STOP_CHILD ->
                ok = chryso_fake_pool:stop_row(K),
                ?CHRYSO_CTL_RESULT_OK;
            _ ->
                ?CHRYSO_CTL_RESULT_REFUSED
        end,
    {ok,
        chryso_abi_codec:ctl_reply_to_binary(#{
            magic => ?CHRYSO_MAGIC_REPLY,
            version => ?CHRYSO_ABI_VERSION,
            result => Result,
            values => [Gen, 0, 0, 0]
        })}.

-doc false.
-spec close(bridge) -> ok.
close(bridge) ->
    ok.

-module(chryso_pool_files).
-moduledoc """
`chryso_pool_device` over the guest's virtual files (`AGENTS.md`, "BEAM
devices"): `/dev/chrysopool` read-only for snapshots and read-write for
commands, `/dev/chrysostat` for Root's page. Each read-only open yields one
snapshot, then EOF. A command is one 320-byte record and its 64-byte reply.
""".
-behaviour(chryso_pool_device).

-include("orchestrator_abi.hrl").

-export([read_pool/0, read_root/0, open_cmd/0, call/2, close/1]).

-define(POOL, "/dev/chrysopool").
-define(STAT, "/dev/chrysostat").
%% The snapshot is every slot's page, so its size is the pool's; a read asks
%% for the largest pool the ABI allows and gets the whole snapshot.
%% Status pages, completion windows and identity headers, with room to spare.
-define(SNAPSHOT_MAX, 128 * 4096).

-doc "One snapshot of every slot's status page.".
-spec read_pool() -> {ok, binary()} | {error, term()}.
read_pool() ->
    read_once(?POOL, ?SNAPSHOT_MAX).

-doc "One Root status page.".
-spec read_root() -> {ok, binary()} | {error, term()}.
read_root() ->
    read_once(?STAT, ?CHRYSO_ROOT_STATUS_PAGE_SIZE).

-doc "Open the command channel.".
-spec open_cmd() -> {ok, file:io_device()} | {error, term()}.
open_cmd() ->
    file:open(?POOL, [read, write, raw, binary]).

-doc "One command and its reply.".
-spec call(file:io_device(), binary()) -> {ok, binary()} | {error, term()}.
call(F, Command) ->
    case file:write(F, Command) of
        ok ->
            case file:read(F, ?CHRYSO_POOL_REPLY_SIZE) of
                {ok, Reply} -> {ok, Reply};
                eof -> {error, eof};
                {error, _} = Error -> Error
            end;
        {error, _} = Error ->
            Error
    end.

-doc "Close the command channel.".
-spec close(file:io_device()) -> ok.
close(F) ->
    _ = file:close(F),
    ok.

-spec read_once(string(), pos_integer()) -> {ok, binary()} | {error, term()}.
read_once(Path, Size) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, F} ->
            Result = file:read(F, Size),
            ok = file:close(F),
            case Result of
                {ok, Bytes} -> {ok, Bytes};
                eof -> {error, eof};
                {error, _} = Error -> Error
            end;
        {error, _} = Error ->
            Error
    end.

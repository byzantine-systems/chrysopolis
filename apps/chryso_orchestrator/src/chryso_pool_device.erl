-module(chryso_pool_device).
-moduledoc """
How `chryso_pool_port` reaches the worker pool: one snapshot of every slot's
status page per read, one Root status page per read, and the command channel
(`/dev/chrysopool` opened read-write, one opener), one command record and
its reply per call. `chryso_pool_files` is the guest's implementation. Tests
put a fake in its place.
""".

-export_type([handle/0]).

-doc "An open command channel.".
-type handle() :: term().

-doc "One snapshot of every slot's status page, slot 0 first.".
-callback read_pool() -> {ok, binary()} | {error, term()}.

-doc "One Root status page.".
-callback read_root() -> {ok, binary()} | {error, term()}.

-doc "Open the command channel. beam_server allows one opener.".
-callback open_cmd() -> {ok, handle()} | {error, term()}.

-doc "Send one command record and read its reply record.".
-callback call(handle(), binary()) -> {ok, binary()} | {error, term()}.

-doc "Close the channel, dropping a pending reply.".
-callback close(handle()) -> ok.

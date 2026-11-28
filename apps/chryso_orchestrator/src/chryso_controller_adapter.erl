-module(chryso_controller_adapter).
-moduledoc """
What `chryso_controller` needs to know about one kind of controller beyond
its `chryso_reconciler` callback module: where it reads from, which effects
are requests to another process, how answers, deadlines and reads become the
model's inputs, and how its admitted intents are kept across a restart.
Every callback is pure: the engine sends the requests and owns the timers.
The engine keeps each request's effect and mark (the number of reads it had
requested when it sent it) and hands both back with the answer or the
deadline, so the adapter can name the input the model expects.

`Params` is the adapter's part of the engine's spec, passed back unchanged.
""".

-doc "One read to request: the server and the request, for `gen_server:send_request/2`.".
-callback read(Params :: term()) -> {gen_server:server_ref(), term()}.

-doc """
The inputs to feed for read `N`, after the engine's `{tick, Now}`: from its
reply, or `lost` when the read timed out or its server died. The first is
the `{observed, Obs}` that carries `N`. Any after it are what the read
showed besides (a crash it reports).
""".
-callback observation(
    Answer :: {reply, term()} | lost, N :: pos_integer(), Now :: non_neg_integer(), Params :: term()
) -> [term()].

-doc """
An effect the model planned, other than `{arm, Ref, At}`: a request to send
under `Ref`, or `ok` when the effect only informs (it is logged). `Deadlines`
maps each reference armed in the same plan to its absolute monotonic
millisecond.
""".
-callback perform(Effect :: term(), Deadlines :: #{term() => integer()}, Params :: term()) ->
    {request, Ref :: term(), {gen_server:server_ref(), term()}} | ok.

-doc """
The inputs a request's answer feeds: none when the answer is not an outcome
(never sent, or lost), so the deadline settles it.
""".
-callback outcome(Effect :: term(), Answer :: term(), Mark :: non_neg_integer(), Params :: term()) ->
    [term()].

-doc "The inputs a request's deadline feeds.".
-callback deadline(Effect :: term(), Mark :: non_neg_integer(), Params :: term()) -> [term()].

-doc """
The request that tells how many commands from `Pid` the server has handled,
for the send accounting, or `none`.
""".
-callback sent(Pid :: pid(), Params :: term()) -> {gen_server:server_ref(), term()} | none.

-doc """
Fold an admitted intent and its reply into what is kept across a restart
(`none` before the first).
""".
-callback remember(Intent :: term(), Reply :: term(), Kept :: term()) -> term().

-doc "The inputs that bring a fresh model back to what was kept.".
-callback recall(Kept :: term()) -> [term()].

-module(chryso_live_vectors).
-moduledoc """
Seeded traces of `chryso_heartbeat` inputs, with the window's report after
every step. The testbed's `pool.live_reports` restates the window and must
give the same report after every step of every trace, so the slot liveness
verdicts the guest prints and the ones the judge expects come from one
algebra.

Inputs reach every event: starts of the same and of a new generation,
issued rounds above and below the last, losses, refusals, unknown answers,
answers of the window's generation and another, echoes and ticks around the
round's, and closes. Output is deterministic: the seed is fixed, and no
clock or node enters.
""".

-export([write/1]).

-define(TRACES, 192).
-define(STEPS, 48).

-doc "Write `vectors.jsonl` and `manifest.txt` into `Dir`, which must exist.".
-spec write(file:filename()) -> ok.
write(Dir) ->
    S0 = rand:seed_s(exsss, {7, 11, 13}),
    {Random, _} = lists:mapfoldl(fun(N, S) -> trace(N, S) end, S0, lists:seq(1, ?TRACES)),
    Rows =
        Random ++ [fixed(?TRACES + I, C, Inputs) || {I, {C, Inputs}} <:- lists:enumerate(fixed())],
    ok = file:write_file(filename:join(Dir, "vectors.jsonl"), [[json:encode(R), $\n] || R <:- Rows]),
    Manifest = io_lib:format("chryso-live-vectors 1~ncount ~b~n", [length(Rows)]),
    ok = file:write_file(filename:join(Dir, "manifest.txt"), Manifest).

%% Shapes the random traces reach only by luck: a hang, an unreadable page,
%% and grace spent on answers before a silence.
-spec fixed() -> [{chryso_heartbeat:config(), [chryso_heartbeat:input()]}].
fixed() ->
    Silent = fun(R) -> [{issued, R, R}, {answer, facts(1, R - 1, 0, R)}, close] end,
    Answered = fun(R) -> [{issued, R, R}, {answer, facts(1, R, 0, R)}, close] end,
    Torn = fun(R) -> [{issued, R, R}, {answer, unknown}, close] end,
    [
        {
            #{hang_rounds => 2, grace_rounds => 0},
            [{start, 1}] ++ lists:append([Silent(R) || R <- lists:seq(1, 4)])
        },
        {
            #{hang_rounds => 3, grace_rounds => 0},
            [{start, 1}] ++ lists:append([Torn(R) || R <- lists:seq(1, 4)])
        },
        {
            #{hang_rounds => 2, grace_rounds => 2},
            [{start, 1}] ++ Answered(1) ++ Answered(2) ++
                lists:append([Silent(R) || R <- lists:seq(3, 6)])
        }
    ].

-spec facts(pos_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ->
    chryso_heartbeat:facts().
facts(G, Echo, P, Ticks) ->
    #{generation => G, round_echo => Echo, progress => P, heartbeat_ticks => Ticks}.

-spec fixed(pos_integer(), chryso_heartbeat:config(), [chryso_heartbeat:input()]) -> map().
fixed(N, Config, Inputs) ->
    {ok, W0} = chryso_heartbeat:new(Config),
    {Steps, _} = lists:mapfoldl(
        fun(Input, W) ->
            W1 = chryso_heartbeat:step(Input, W),
            {#{input => encode(Input), report => chryso_heartbeat:report(W1)}, W1}
        end,
        W0,
        Inputs
    ),
    #{trace => N, config => Config, steps => Steps}.

-spec trace(pos_integer(), rand:state()) -> {map(), rand:state()}.
trace(N, S0) ->
    {Hang, S1} = pick([2, 3, 4], S0),
    {Grace, S1a} = pick([0, 1, 2], S1),
    %% A stalled worker's answers never echo the round or move progress; a
    %% switching one answers for half the trace and then stalls, so grace
    %% spent on answers is gone when the silence starts.
    {Mode, S2} = pick([mixed, mixed, stalled, switching], S1a),
    Config = #{hang_rounds => Hang, grace_rounds => Grace},
    {ok, W0} = chryso_heartbeat:new(Config),
    {Steps, {_, _, S3}} = lists:mapfoldl(
        fun(_, {W, Ctx, S}) ->
            {Input, Ctx1, S4} = input(W, Ctx, S),
            W1 = chryso_heartbeat:step(Input, W),
            {#{input => encode(Input), report => chryso_heartbeat:report(W1)}, {W1, Ctx1, S4}}
        end,
        {W0, #{round => 0, ticks => 0, progress => 0, mode => Mode, step => 0}, S2},
        lists:seq(1, ?STEPS)
    ),
    {#{trace => N, config => Config, steps => Steps}, S3}.

%% One input, drawn around the window's state: rounds and ticks near the
%% last ones, answers of the window's generation or another.
-spec input(chryso_heartbeat:window(), map(), rand:state()) ->
    {chryso_heartbeat:input(), map(), rand:state()}.
input(W, #{round := R, ticks := T, progress := P, mode := Mode0, step := Step} = Ctx0, S0) ->
    Mode =
        case Mode0 of
            switching when Step < ?STEPS div 2 -> mixed;
            switching -> stalled;
            Other -> Other
        end,
    Ctx = Ctx0#{step := Step + 1},
    {Kind, S1} = pick(
        [start, issued, issued, lost, refused, answer, answer, answer, unknown, close, close], S0
    ),
    {D, S2} = pick([-1, 0, 1, 2], S1),
    G = max(1, chryso_heartbeat:generation(W)),
    case Kind of
        start ->
            {G1, S3} = pick([G, G + 1], S2),
            {{start, G1}, Ctx#{round := 0}, S3};
        issued ->
            R1 = max(1, R + D),
            {{issued, R1, T + 1}, Ctx#{round := max(R, R1), ticks := T + 1}, S2};
        lost ->
            {issue_lost, Ctx, S2};
        refused ->
            {Why, S3} = pick([stale, dormant, exhausted], S2),
            {{issue_refused, Why}, Ctx, S3};
        unknown ->
            {{answer, unknown}, Ctx, S2};
        answer ->
            {Gen, S3} = pick([G, G, G, G + 1], S2),
            {Echo, S4} =
                case Mode of
                    stalled -> {max(0, R - 1), S3};
                    mixed -> pick([max(0, R - 1), R, R + 1], S3)
                end,
            {Moved, S5} =
                case Mode of
                    stalled -> {0, S4};
                    mixed -> pick([0, 0, 1], S4)
                end,
            {Ticks, S6} = pick([max(0, T - 1), T, T + 1], S5),
            Facts = #{
                generation => Gen,
                round_echo => Echo,
                progress => P + Moved,
                heartbeat_ticks => Ticks
            },
            {{answer, Facts}, Ctx#{progress := P + Moved, ticks := max(T, Ticks)}, S6};
        close ->
            {close, Ctx, S2}
    end.

-spec pick([T], rand:state()) -> {T, rand:state()}.
pick(Choices, S) ->
    {I, S1} = rand:uniform_s(length(Choices), S),
    {lists:nth(I, Choices), S1}.

-spec encode(chryso_heartbeat:input()) -> map().
encode({start, G}) -> #{kind => start, generation => G};
encode({issued, R, T}) -> #{kind => issued, round => R, ticks => T};
encode(issue_lost) -> #{kind => lost};
encode({issue_refused, Why}) -> #{kind => refused, why => Why};
encode({answer, unknown}) -> #{kind => answer, facts => null};
encode({answer, Facts}) -> #{kind => answer, facts => Facts};
encode(close) -> #{kind => close}.

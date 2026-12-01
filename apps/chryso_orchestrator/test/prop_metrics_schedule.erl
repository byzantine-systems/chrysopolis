-module(prop_metrics_schedule).
-moduledoc """
Laws of `chryso_metrics:next_tick/3`, the sampler's fixed schedule, over its
whole domain: any tick time, any read time before or after it, any period.

| Planted defect | Caught by |
|---|---|
| the next deadline taken from now (`Now + P`) | on the schedule |
| always the next point after the tick (`At + P`), so a late tick fires a burst | the first point after now |
""".
-include_lib("proper/include/proper.hrl").

-export([prop_next_tick_keeps_the_schedule/0]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

%% The next deadline is on the schedule (At plus a whole number of periods,
%% at least one), and it is the first such point after Now: the one before
%% it is not after Now, unless it is the tick itself.
prop_next_tick_keeps_the_schedule() ->
    ?FORALL(
        {At, {P, Late}},
        {integer(-10000, 10000), ?LET(P, integer(1, 5000), {P, lateness(P)})},
        begin
            Now = At + Late,
            Next = chryso_metrics:next_tick(At, Now, P),
            K = (Next - At) div P,
            OnSchedule = (Next - At) rem P =:= 0 andalso K >= 1,
            First = Next > Now andalso (K =:= 1 orelse Next - P =< Now),
            Missed =
                case Late >= P of
                    true -> skipped;
                    false when Late < 0 -> early;
                    false -> on_time
                end,
            ?WHENFAIL(
                io:format("at ~p now ~p period ~p next ~p~n", [At, Now, P, Next]),
                collect(Missed, OnSchedule andalso First)
            )
        end
    ).

%% A read before its tick, within its period, or whole periods late, each
%% class drawn often: only the last tells `At + P` from the schedule.
lateness(P) ->
    oneof([
        ?LET(E, integer(1, P), -E),
        integer(0, P - 1),
        ?LET({N, R}, {integer(1, 20), integer(0, P - 1)}, N * P + R)
    ]).

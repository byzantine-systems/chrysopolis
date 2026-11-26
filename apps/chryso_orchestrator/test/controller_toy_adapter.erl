-module(controller_toy_adapter).
-moduledoc "The `chryso_controller_adapter` that runs `toy_reconciler` against `controller_fake_server`.".
-behaviour(chryso_controller_adapter).

-export([read/1, observation/4, perform/3, outcome/4, deadline/3, sent/2, remember/3, recall/1]).
-compile([nowarn_missing_spec, nowarn_missing_doc]).

-define(SERVER, controller_fake_server).

read(_P) -> {?SERVER, read}.

observation({reply, {Stamp, Counts}}, N, _Now, _P) -> [{observed, {counts, Stamp, Counts, N}}];
observation(lost, N, _Now, _P) -> [{observed, {unknown, N}}].

perform({command, Ref, K, {scale, N}}, _Deadlines, _P) -> {request, Ref, {?SERVER, {scale, K, N}}};
perform({publish, _}, _Deadlines, _P) -> ok.

outcome({command, Ref, _, _}, acted, Mark, _P) -> [{reply, Ref, acted, Mark}].

deadline({command, Ref, _, _}, Mark, _P) -> [{deadline, Ref, Mark}].

sent(Pid, _P) -> {?SERVER, {sent, Pid}}.

remember({desire, K, N}, ok, none) -> #{K => N};
remember({desire, K, N}, ok, Kept) -> Kept#{K => N}.

recall(none) -> [];
recall(Kept) -> lists:sort([{desire, K, N} || K := N <- Kept]).

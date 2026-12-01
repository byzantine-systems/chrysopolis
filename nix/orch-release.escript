#!/usr/bin/env escript
%% orch.boot and orch.config for the disk (modules/images.nix).
%%
%% Usage: orch-release.escript [--orch-config FILE] OUT CONFIG RELEASE APP_DIR...
%% CONFIG is the umbrella's rebar.config, and RELEASE names one of its relx
%% releases: the declaration of which applications that role ships. Their
%% closure is resolved here from the .app files, depth first in `applications`
%% order, and every APP_DIR (holding ebin/<app>.app) must be part of it, so
%% the declaration stays the one authority. kernel and stdlib come from this
%% OTP, the one ERTS is cross-built from, so the .rel names the guest's
%% versions.
%%
%% systools orders loading and starting from the .app files. Every
%% application starts permanent: if the orchestrator's top supervisor gives
%% up, init halts the VM, Root counts a BEAM restart, and the boot selector
%% falls back to start.boot near the budget.
%%
%% The disk keeps the chryso applications in unversioned /lib/<app>/ebin, so
%% their script paths are rewritten before the binary boot file is made, and
%% the result is checked against that layout. Any failure logs one report and
%% exits 1. Outputs land in a fresh Nix build directory that is registered
%% only on success, so a partial write is never seen.
%%
%% --orch-config names a JSON document (a Nix attrset through
%% builtins.toJSON) of orchestrator settings. It is decoded by
%% chryso_orch_config and checked by chryso_orchestrator_app:validate/1, the
%% guest's own beams from the APP_DIRs, before anything is written, so a bad
%% setting fails the build instead of the boot and leaves OUT empty. Its
%% overrides land in orch.config's chryso_orchestrator section; a document
%% that sets nothing adds no section, so the file is unchanged.
-mode(compile).

-include_lib("kernel/include/logger.hrl").

main(Args) ->
    argparse:run(Args, cli(), #{progname => "orch-release"}).

cli() ->
    #{
        arguments => [
            #{name => out, type => string, help => "output directory"},
            #{name => config, type => string, help => "the umbrella's rebar.config"},
            #{name => release, type => string, help => "the relx release to build"},
            #{
                name => orch_config,
                long => "-orch-config",
                type => string,
                required => false,
                help => "a JSON document of orchestrator settings"
            },
            #{
                name => apps,
                type => string,
                nargs => nonempty_list,
                help => "application directories"
            }
        ],
        handler => fun(#{out := Out, config := Rebar, release := Release, apps := Apps} = Args) ->
            finish(run(Out, Rebar, Release, Apps, maps:get(orch_config, Args, none)))
        end
    }.

%% A crash in the build is left to crash: escript prints it and exits
%% nonzero, which fails the derivation as surely as a reported error.
run(Out, Rebar, Release, AppDirs, OrchConfig) ->
    build(Out, Rebar, list_to_atom(Release), AppDirs, OrchConfig).

finish(ok) ->
    ok;
finish({error, {Step, Reason}}) ->
    %% A handler's output type cannot change in place, so the report goes to
    %% a stderr handler that replaces the console one.
    ok = logger:remove_handler(default),
    ok = logger:add_handler(stderr, logger_std_h, #{config => #{type => standard_error}}),
    ?LOG_ERROR(#{event => orch_release_failed, step => Step, reason => Reason}),
    %% The handler is asynchronous, and halting first can drop the report.
    ok = logger_std_h:filesync(stderr),
    halt(1).

build(Out, Rebar, Release, AppDirs, OrchConfig) ->
    Rel = filename:join(Out, "orch"),
    ConfigFile = filename:join(Out, "orch.config"),
    maybe
        {ok, Overrides} ?= step(orch_config, overrides(OrchConfig, AppDirs)),
        ok ?= step(outdir, filelib:ensure_path(Out)),
        {ok, Found} ?= step(apps, apps(AppDirs)),
        {ok, {Vsn, Tops}} ?= step(declaration, declared(Rebar, Release)),
        {ok, Apps} ?= step(closure, closure(Tops, Found)),
        ok ?= step(rel, write_term(Rel ++ ".rel", release(Release, Vsn, Apps))),
        ok ?= step(make_script, make_script(Rel, AppDirs)),
        {ok, Script} ?= step(script, consult_one(Rel ++ ".script")),
        Rewritten = rewrite(Script, Apps),
        ok ?= step(layout, check_script(Rewritten, Apps, Tops)),
        ok ?= step(script, write_term(Rel ++ ".script", Rewritten)),
        ok ?= step(boot, systools:script2boot(Rel)),
        {ok, Config} ?= step(config, config(Overrides)),
        ok ?= step(config, write_term(ConfigFile, Config)),
        {ok, Written} ?= step(config, consult_one(ConfigFile)),
        step(config, check_config(Written, Overrides))
    end.

%% The orchestrator settings a document names, decoded and validated over the
%% defaults by the guest's own modules. No document, no overrides.
overrides(none, _AppDirs) ->
    {ok, #{}};
overrides(File, AppDirs) ->
    maybe
        ok ?= add_paths(AppDirs),
        {ok, Text} ?= file:read_file(File),
        {ok, Overrides} ?= chryso_orch_config:decode(json:decode(Text)),
        {ok, _Settings} ?=
            chryso_orchestrator_app:validate(
                maps:merge(chryso_orchestrator_app:config(), Overrides)
            ),
        {ok, Overrides}
    end.

add_paths(AppDirs) ->
    case [Dir || Dir <- AppDirs, code:add_patha(filename:join(Dir, "ebin")) =/= true] of
        [] -> ok;
        Bad -> {error, {bad_code_path, Bad}}
    end.

step(_Name, ok) -> ok;
step(_Name, {ok, _} = Ok) -> Ok;
step(Name, error) -> {error, {Name, error}};
step(Name, {error, Reason}) -> {error, {Name, Reason}}.

%% {Name, Vsn, Deps} for each application directory, from its one .app file.
apps(Dirs) ->
    collect([app_of(Dir) || Dir <- Dirs], []).

collect([], Acc) -> {ok, lists:reverse(Acc)};
collect([{ok, App} | Rest], Acc) -> collect(Rest, [App | Acc]);
collect([{error, _} = Error | _], _Acc) -> Error.

app_of(Dir) ->
    maybe
        [AppFile] ?= filelib:wildcard(filename:join([Dir, "ebin", "*.app"])),
        {ok, [{application, Name, Keys}]} ?= file:consult(AppFile),
        Vsn = proplists:get_value(vsn, Keys),
        true ?= is_list(Vsn) andalso Vsn =/= [] andalso io_lib:printable_latin1_list(Vsn),
        {ok, {Name, Vsn, proplists:get_value(applications, Keys, [])}}
    else
        _ -> {error, {bad_app_dir, Dir}}
    end.

%% The release's version and top applications, from the umbrella's relx
%% section. Only plain application names are accepted.
declared(Rebar, Release) ->
    maybe
        {ok, Terms} ?= file:consult(Rebar),
        {relx, Relx} ?= lists:keyfind(relx, 1, Terms),
        [{Vsn, Tops}] ?= [{V, Ts} || {release, {R, V}, Ts} <- Relx, R =:= Release],
        true ?= is_list(Vsn) andalso Tops =/= [] andalso lists:all(fun is_atom/1, Tops),
        {ok, {Vsn, Tops}}
    else
        {error, _} = Error -> Error;
        _ -> {error, {no_release, Release}}
    end.

%% Every application the tops need, dependencies first in `applications`
%% order, from the supplied directories. kernel and stdlib come from OTP. A
%% dependency nobody supplies, or a supplied application the release does not
%% need, is refused.
closure(Tops, Found) ->
    Base = [kernel, stdlib],
    {Order, Missing} = lists:foldl(
        fun(App, Acc) -> visit(App, Found, Base, Acc) end, {[], []}, Tops
    ),
    Apps = lists:reverse(Order),
    Unused = [Name || {Name, _, _} <- Found, not lists:keymember(Name, 1, Apps)],
    case {lists:usort(Missing), Unused} of
        {[], []} -> {ok, Apps};
        {[], _} -> {error, {unused_applications, Unused}};
        {M, _} -> {error, {missing_dependencies, M}}
    end.

visit(App, Found, Base, {Order, Missing} = Acc) ->
    case {lists:member(App, Base), lists:keymember(App, 1, Order), lists:keyfind(App, 1, Found)} of
        {true, _, _} ->
            Acc;
        {false, true, _} ->
            Acc;
        {false, false, false} ->
            {Order, [App | Missing]};
        {false, false, {App, _Vsn, Deps} = Entry} ->
            {Order1, Missing1} = lists:foldl(
                fun(Dep, A) -> visit(Dep, Found, Base, A) end, {Order, Missing}, Deps
            ),
            {[Entry | Order1], Missing1}
    end.

release(Release, Vsn, Apps) ->
    Erts = erlang:system_info(version),
    Id = Vsn ++ "+otp-" ++ erlang:system_info(otp_release) ++ "+erts-" ++ Erts,
    Base = [{App, otp_vsn(App)} || App <- [kernel, stdlib]],
    Name = "chrysopolis-" ++ atom_to_list(Release),
    {release, {Name, Id}, {erts, Erts}, Base ++ [{N, V} || {N, V, _} <- Apps]}.

otp_vsn(App) ->
    _ = application:load(App),
    {ok, Vsn} = application:get_key(App, vsn),
    Vsn.

%% With silent, make_script returns {ok, Module, Warnings} or
%% {error, Module, Error}. warnings_as_errors makes any warning an error.
make_script(Rel, AppDirs) ->
    Paths = [filename:join(Dir, "ebin") || Dir <- AppDirs],
    Options = [
        {path, Paths}, {outdir, filename:dirname(Rel)}, silent, warnings_as_errors, no_warn_sasl
    ],
    case systools:make_script(Rel, Options) of
        {ok, _Module, []} -> ok;
        {ok, Module, Warnings} -> {error, {warnings, Module:format_warning(Warnings)}};
        {error, Module, Reason} -> {error, Module:format_error(Reason)}
    end.

%% "$ROOT/lib/<app>-<vsn>/ebin" becomes "$ROOT/lib/<app>/ebin" for the
%% chryso applications. kernel and stdlib keep their versioned directories.
rewrite({script, Id, Instructions}, Apps) ->
    {script, Id, [instruction(I, Apps) || I <- Instructions]}.

instruction({path, Dirs}, Apps) -> {path, [unversioned(D, Apps) || D <- Dirs]};
instruction(Other, _Apps) -> Other.

unversioned(Dir, Apps) ->
    Rewrite = fun({Name, Vsn, _Deps}, D) ->
        App = atom_to_list(Name),
        string:replace(D, "/lib/" ++ App ++ "-" ++ Vsn ++ "/", "/lib/" ++ App ++ "/", all)
    end,
    unicode:characters_to_list(lists:foldl(Rewrite, Dir, Apps)).

%% Every path is kernel's or stdlib's versioned directory or a chryso
%% application's unversioned one, and every top application of the release
%% starts permanent. The script repeats paths (one {path, _} per phase), so
%% they compare as sets.
check_script({script, _Id, Instructions}, Apps, Tops) ->
    Allowed = lists:usort(
        [otp_dir(App) || App <- [kernel, stdlib]] ++
            ["$ROOT/lib/" ++ atom_to_list(Name) ++ "/ebin" || {Name, _, _} <- Apps]
    ),
    Paths = lists:usort(lists:append([Dirs || {path, Dirs} <- Instructions])),
    Starts = [{apply, {application, start_boot, [Top, permanent]}} || Top <- Tops],
    case
        {ordsets:subtract(Paths, Allowed), [S || S <- Starts, not lists:member(S, Instructions)]}
    of
        {[], []} -> ok;
        {Stray, []} -> {error, {unexpected_paths, Stray}};
        {_, Missing} -> {error, {missing, Missing}}
    end.

otp_dir(App) ->
    "$ROOT/lib/" ++ atom_to_list(App) ++ "-" ++ otp_vsn(App) ++ "/ebin".

%% Boot-time configuration: the console handler drops the orchestrator's log
%% domain, which could cut into a probe's frame. A handler filter, not a
%% primary one, so another handler would still see those events.
%%
%% Declaring the default handler replaces it (remove, then add), and an added
%% handler's filters default to []. Kernel's default handler has its own
%% (remote_gl, the [otp] domain, no_domain, filter_default stop), which keep
%% progress and SASL reports off the console. They are taken from this OTP's
%% running default handler, the guest's, and kept in order after ours.
config(Overrides) ->
    Quiet = {chryso_orch_quiet, {fun logger_filters:domain/2, {stop, sub, [chryso, orchestrator]}}},
    case logger:get_handler_config(default) of
        {ok, #{filters := Filters, filter_default := Default}} ->
            Handler = #{filter_default => Default, filters => [Quiet | Filters]},
            Kernel = {kernel, [{logger, [{handler, default, logger_std_h, Handler}]}]},
            {ok, [Kernel | orchestrator_env(Overrides)]};
        Other ->
            {error, {no_default_handler, Other}}
    end.

%% The orchestrator's section, in key order, only when it sets something.
orchestrator_env(Overrides) when map_size(Overrides) =:= 0 ->
    [];
orchestrator_env(Overrides) ->
    [{chryso_orchestrator, lists:sort(maps:to_list(Overrides))}].

%% The file as init reads it: one term whose filter funs resolve, and the
%% orchestrator's section exactly the overrides. Logger removes a handler
%% whose filter crashes, so an unresolvable fun would silently drop the
%% console.
check_config(
    [{kernel, [{logger, [{handler, default, logger_std_h, #{filters := Filters}}]}]} | Env],
    Overrides
) ->
    case
        {
            [Id || {Id, {Fun, _Arg}} <- Filters, not resolves(Fun)],
            Env =:= orchestrator_env(Overrides)
        }
    of
        {[], true} -> ok;
        {[], false} -> {error, {orchestrator_env, Env}};
        {Unresolved, _} -> {error, {unresolved_filters, Unresolved}}
    end;
check_config(Other, _Overrides) ->
    {error, {unexpected_config, Other}}.

resolves(Fun) when is_function(Fun) ->
    {module, M} = erlang:fun_info(Fun, module),
    {name, F} = erlang:fun_info(Fun, name),
    {arity, A} = erlang:fun_info(Fun, arity),
    code:ensure_loaded(M) =:= {module, M} andalso erlang:function_exported(M, F, A);
resolves(_) ->
    false.

%% k prints map keys in term order. Without it a small map's atom keys follow
%% atom creation order, which varies between runs, and the file is not
%% reproducible.
write_term(Path, Term) ->
    file:write_file(Path, io_lib:format("~tkp.~n", [Term])).

consult_one(Path) ->
    case file:consult(Path) of
        {ok, [Term]} -> {ok, Term};
        {ok, Terms} -> {error, {expected_one_term, length(Terms)}};
        {error, _} = Error -> Error
    end.

# The BEAM-side artifacts:
#   packages.test-modules
#     - tests/*.erl, the console-driving probes the QEMU checks call, built to
#       BEAM bytecode by rebar3 on the host.
#   packages.beam-zig
#     - Every aarch64 cross artifact from the root build.zig (drivers, libmicrokitco,
#       beam_server/beam_test ELFs), plus the elf/beam-test/sddf-drivers/libmicrokitco
#       aliases.
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      config,
      chryso,
      ...
    }:
    let
      # The root build's Zig package cache (BearSSL, see build.zig.zon).
      # Symlinked into ZIG_GLOBAL_CACHE_DIR/p in the buildPhase, exactly what
      # zigEnv.package does internally, beam-zig can't use that canned
      # builder because of its custom buildPhase (the ERTS llvm-ar merge).
      beamZigDeps = chryso.zigEnv.deriveLockFile ../build.zig.zon2json-lock {
        inherit (chryso.zigEnv) zig;
        name = "chrysopolis-dependencies";
      };
      # The ABI tools package (tools/abi) and its typed inputs. The root build
      # uses it for the -Ddiagnostic probes and tests/host for the ABI suites.
      abiGeneratorFiles = pkgs.lib.fileset.unions [
        ../interfaces/system_abi.zig
        ../interfaces/orchestrator_abi.zig
        # A path dependency of both builds; serde inside it is lazy and never fetched.
        ../tools/abi
      ];
      mkBeamZig =
        {
          diagnostic ? false,
          trace ? false,
          arenaBump ? false,
          poolSkipGeneration ? false,
          poolQuietPublish ? false,
          workerDefect ? "none",
        }:
        pkgs.stdenvNoCC.mkDerivation {
          name =
            if diagnostic then
              "beam-zig-diagnostic"
            else if trace then
              "beam-zig-trace"
            else if arenaBump then
              "beam-zig-arena-bump"
            else if poolSkipGeneration then
              "beam-zig-pool-request-nc"
            else if poolQuietPublish then
              "beam-zig-pool-quiet"
            else if workerDefect == "slot" then
              "beam-zig-pool-nc"
            else if workerDefect != "none" then
              "beam-zig-worker-${workerDefect}"
            else
              "beam-zig";
          # Built only after the committed system JSON matches its generator.
          abiFresh = config.checks.abi-stale;
          src = pkgs.lib.fileset.toSource {
            root = ../.;
            fileset = pkgs.lib.fileset.unions [
              ../build.zig
              ../build.zig.zon
              ../build.zig.zon2json-lock
              ../build
              ../src/pd/beam
              ../src/pd/root
              ../src/pd/test_support
              ../src/pd/worker
              ../src/lib
              ../interfaces/system_abi.zig
              ../interfaces/orchestrator_abi.zig
              ../interfaces/generated/system-abi.json
              abiGeneratorFiles
            ];
          };

          nativeBuildInputs = chryso.lionsToolchain ++ [
            pkgs.bash
            pkgs.util-linux
            chryso.zig
          ];
          hardeningDisable = [ "all" ];
          # The Microkit tool patches setvar_vaddr (beam_heap_start) and
          # objcopy updates the config sections, both via the symbol table.
          dontStrip = true;
          dontFixup = true;

          buildPhase = ''
            runHook preBuild
            # Status payload copies rely on serialized callbacks on one CPU.
            # A multicore image needs a separate atomic-payload contract.
            if grep -Eq '^[[:space:]]*#define[[:space:]]+CONFIG_ENABLE_SMP_SUPPORT' \
              ${chryso.boardDir}/include/kernel/gen_config.h; then
              echo "root_status: SMP image requires a concurrent payload protocol" >&2
              exit 1
            fi
            # The ERTS archives reference each other and libgcc circularly.
            # The Makefile resolved that with `ld --start-group`, the Zig
            # build graph has no group API, so merge them (plus the cross
            # gcc's libgcc.a, which supplies the outline-atomic / 128-bit
            # helpers liberts.a calls) into a single archive whose members
            # lld resolves against one another within the one archive.
            libgccDir=$(dirname "$(find ${chryso.targetPkgs.stdenv.cc.cc}/lib/gcc \
              -name libgcc.a | head -1)")
            # The gcc driver links libatomic as needed, this Zig/lld link does
            # not. ethread's 16-byte __atomic calls resolve to its atomic_16.o
            # (plain LL/SC, no IFUNC); the beam_test.elf gates below keep
            # its lock-based members out.
            libatomic=$(${chryso.targetPkgs.stdenv.cc}/bin/${chryso.targetPkgs.stdenv.cc.targetPrefix}gcc \
              -print-file-name=libatomic.a)
            if [ ! -f "$libatomic" ]; then
              echo "beam-zig: cross gcc did not resolve libatomic.a: $libatomic" >&2
              exit 1
            fi
            {
              echo "create liberts_all.a"
              for a in liberts liberts_internal liberts_internal_r libethread \
                       libz libzstd libepcre libryu micro-openssl; do
                echo "addlib ${config.packages.liberts}/lib/$a.a"
              done
              echo "addlib $libgccDir/libgcc.a"
              echo "addlib $libatomic"
              echo "save"
              echo "end"
            } | llvm-ar -M
            llvm-ranlib liberts_all.a

            # Alias libc.a off Zig's special library name "c" (-Dlibc-dir).
            mkdir -p libalias
            ln -sf ${config.packages.lions-stack}/lib/libc.a libalias/liblionsc.a

            # build.zig owns the cross target/flags (one resolveTargetQuery).
            # -Dwith-erts builds beam_test.elf too, installArtifact emits
            # $out/{lib,bin}.
            mkdir -p $out
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
            # Zig package deps (BearSSL) from the committed lock, so `zig
            # build` resolves build.zig.zon offline (see beamZigDeps above).
            mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
            ln -s ${beamZigDeps} "$ZIG_GLOBAL_CACHE_DIR"/p
            zig build --prefix $out ${pkgs.lib.optionalString diagnostic "-Ddiagnostic=true"} \
              ${pkgs.lib.optionalString trace "-Dtrace=true"} \
              ${pkgs.lib.optionalString arenaBump "-Darena-bump=true"} \
              ${pkgs.lib.optionalString poolSkipGeneration "-Dpool-skip-generation-check=true"} \
              ${pkgs.lib.optionalString poolQuietPublish "-Dpool-quiet-publish=true"} \
              -Dworker-defect=${workerDefect} \
              -Dboard-dir=${chryso.boardDir} \
              -Dboard=${chryso.microkitBoard} \
              -Dsddf=${config.packages.lionsos-src}/dep/sddf \
              -Dlibmicrokitco-src=${inputs.libmicrokitco} \
              -Dlions-libc=${config.packages.lions-stack} \
              -Dlibc-dir="$PWD/libalias" \
              -Dlionsos-src=${config.packages.lionsos-src} \
              -Dwith-erts=true \
              -Dotp-release=${chryso.otpRelease} \
              -Dwith-blk=true \
              -Dwith-fs=true \
              -Dwith-net=true \
              -Dwith-crasher=true \
              -Derts-archive-dir="$PWD"

            # The ERTS link may take libatomic's fixed-width helpers only:
            # nothing unresolved, no generic lock fallback, no IFUNC dispatch.
            # Capture first so a tool failure fails the build.
            beamTest="$out/bin/beam_test.elf"
            undefined=$(llvm-nm -u "$beamTest")
            if grep -E '(^|[[:space:]])__(atomic|aarch64)_' <<<"$undefined"; then
              echo "beam_test.elf: unresolved atomic helper" >&2
              exit 1
            fi
            symbols=$(llvm-nm "$beamTest")
            if grep -E '(^|[[:space:]])libat_(lock|unlock)_' <<<"$symbols"; then
              echo "beam_test.elf: selected libatomic's lock fallback" >&2
              exit 1
            fi
            elfTables=$(llvm-readelf -s -r "$beamTest")
            if grep -E 'IFUNC|R_AARCH64_IRELATIVE' <<<"$elfTables"; then
              echo "beam_test.elf: runtime dispatch" >&2
              exit 1
            fi

            ${pkgs.lib.optionalString diagnostic ''
              # The atomic probe must reference no atomic or outline-atomics
              # helper. Capture first so an llvm-nm failure fails the build.
              undefined=$(llvm-nm -u "$out/bin/abi_atomic_probe.elf")
              if grep -E '__atomic_|__aarch64_' <<<"$undefined"; then
                echo "abi_atomic_probe.elf needs an atomic helper" >&2
                exit 1
              fi
            ''}
            # Headers a downstream consumer of libmicrokitco.a would need, the
            # beam link above already includes them straight from the source.
            mkdir -p $out/include
            cp ${inputs.libmicrokitco}/libmicrokitco.h $out/include/
            cp -r ${inputs.libmicrokitco}/libhostedqueue $out/include/
            runHook postBuild
          '';

          dontInstall = true;
        };
    in
    {
      packages = {
        # The console-driving test probes (tests/*.erl), built on the HOST.
        # BEAM bytecode is platform-independent, the same reason the FAT disk
        # carries host kernel/stdlib beams (see modules/images.nix), so these
        # load unchanged on the cross-built aarch64 ERTS. buildRebar3 compiles
        # with pkgs.beamPackages.erlang, which is not merely convenient:
        # modules/erts.nix builds the guest emulator from that same package's
        # version and src, so compiler, runtime and OTP libs move together.
        #
        # This derivation exists for the COMPILE GATE as much as for the
        # bytecode. The guest runs ERTS -mode embedded with no compiler
        # application on the disk, so guest-side compilation is not available
        # and a typo would otherwise surface as a testbed timeout minutes into a
        # QEMU boot. Here it is a build error in seconds.
        #
        # rebar3 rather than a bare erlc call so that ONE file describes the
        # compile: rebar.config carries the flags (see its header for each) and
        # is also the project model ELP discovers natively in the dev shell, so
        # `rebar3 compile` locally and this build agree by construction. An
        # erlc invocation here would need a second, ELP-specific description of
        # the same thing, and the two would drift.
        #
        # buildRebar3 rather than driving rebar3 by hand: it supplies the
        # standard beam hooks (source copy, `rebar3 bare compile`, and the
        # lib/erlang/lib/<app>-<vsn> install layout every other nixpkgs BEAM
        # package uses) and injects `deterministic` via ERL_COMPILER_OPTIONS.
        # beamDeps is empty because the probes use only kernel and stdlib,
        # which is also why this needs no network in the sandbox.
        test-modules = pkgs.beamPackages.buildRebar3 {
          name = "chryso_test";
          version = "0.1.0";
          # Only the Erlang sources: tests/host holds the C harness below, and
          # editing it must not rebuild the probes.
          src = pkgs.lib.fileset.toSource {
            root = ../.;
            fileset = pkgs.lib.fileset.unions [
              ../rebar.config
              ../rebar.config.script
              (pkgs.lib.fileset.fileFilter (
                file: file.hasExt "erl" || file.name == "chryso_test.app.src"
              ) ../tests)
            ];
          };
          # orchestrator_abi.hrl for chryso_ctl, via rebar.config.script.
          # buildRebar3 forwards only env, not arbitrary attributes.
          env.CHRYSO_ABI_GENERATED = "${config.packages.orchestrator-abi}";
          beamDeps = [ ];
        };

        # apps/chryso_core's pure modules as guest bytecode, for the in-situ
        # audit in tests/chryso_ctl.erl. Built with the same Erlang as the
        # probes and the disk's OTP libraries; no deps, no rebar3.
        # The two library packages below each install ebin/<app>.app from
        # their .app.src, with `modules` set to the sorted beams in ebin, so
        # an embedded-mode loader can load a declared dependency by name.
        core-modules = pkgs.stdenvNoCC.mkDerivation {
          name = "chryso-core-modules";
          src = pkgs.lib.fileset.toSource {
            root = ../apps/chryso_core;
            fileset = ../apps/chryso_core/src;
          };
          nativeBuildInputs = [ pkgs.beamPackages.erlang ];
          dontConfigure = true;
          buildPhase = ''
            runHook preBuild
            mkdir ebin
            # Behaviours first: a callback module checks its -behaviour at compile time.
            erlc -o ebin +deterministic +warnings_as_errors $(grep -l '^-callback' src/*.erl)
            erlc -o ebin -pa ebin +deterministic +warnings_as_errors src/*.erl
            erl -noshell -eval '
              [Src, Ebin] = init:get_plain_arguments(),
              {ok, [{application, Name, Props}]} = file:consult(Src),
              Mods = lists:sort([list_to_atom(filename:basename(F, ".beam"))
                                 || F <- filelib:wildcard(filename:join(Ebin, "*.beam"))]),
              App = {application, Name, [{modules, Mods} | proplists:delete(modules, Props)]},
              ok = file:write_file(filename:join(Ebin, atom_to_list(Name) ++ ".app"),
                                   io_lib:format("~tp.~n", [App])),
              halt().' -extra src/chryso_core.app.src ebin
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            mkdir -p $out
            cp -r ebin $out/
            runHook postInstall
          '';
        };

        # The generated codec as guest bytecode, for apps/chryso_orchestrator.
        # The header comes along for the orchestrator's build.
        abi-modules = pkgs.stdenvNoCC.mkDerivation {
          name = "chryso-abi-modules";
          src = "${config.packages.orchestrator-abi}/erlang";
          nativeBuildInputs = [ pkgs.beamPackages.erlang ];
          dontConfigure = true;
          buildPhase = ''
            runHook preBuild
            mkdir ebin
            erlc -o ebin +deterministic +warnings_as_errors -I include src/*.erl
            erl -noshell -eval '
              [Src, Ebin] = init:get_plain_arguments(),
              {ok, [{application, Name, Props}]} = file:consult(Src),
              Mods = lists:sort([list_to_atom(filename:basename(F, ".beam"))
                                 || F <- filelib:wildcard(filename:join(Ebin, "*.beam"))]),
              App = {application, Name, [{modules, Mods} | proplists:delete(modules, Props)]},
              ok = file:write_file(filename:join(Ebin, atom_to_list(Name) ++ ".app"),
                                   io_lib:format("~tp.~n", [App])),
              halt().' -extra ${../apps/chryso_abi/src/chryso_abi.app.src} ebin
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            mkdir -p $out
            cp -r ebin include $out/
            runHook postInstall
          '';
        };

        # telemetry, the orchestrator's one runtime dependency, as guest
        # bytecode: the locked Hex release (apps/rebar-deps.nix) built by
        # buildRebar3 with this Erlang, flattened to ebin/ as the disk and the
        # release builder expect, like the chryso applications.
        telemetry-modules =
          let
            locked =
              (import ../apps/rebar-deps.nix {
                inherit (pkgs.beamPackages) fetchHex;
                inherit (pkgs) fetchgit fetchFromGitHub;
                builder = pkgs.beamPackages.buildRebar3;
              }).telemetry;
          in
          pkgs.runCommand "chryso-telemetry-modules" { } ''
            mkdir -p $out
            cp -r ${locked}/lib/erlang/lib/telemetry-${locked.version}/ebin $out/
          '';

        # apps/chryso_orchestrator as guest bytecode plus its .app (the
        # .app.src lists its modules, so it is copied as is). Built against
        # the core and codec beams it calls; no rebar3.
        orchestrator-modules = pkgs.stdenvNoCC.mkDerivation {
          name = "chryso-orchestrator-modules";
          src = pkgs.lib.fileset.toSource {
            root = ../apps/chryso_orchestrator;
            fileset = ../apps/chryso_orchestrator/src;
          };
          nativeBuildInputs = [ pkgs.beamPackages.erlang ];
          dontConfigure = true;
          buildPhase = ''
            runHook preBuild
            mkdir ebin
            erlc -o ebin +deterministic +warnings_as_errors +warn_missing_spec +warn_missing_doc \
              -I ${config.packages.abi-modules}/include \
              -pa ebin -pa ${config.packages.core-modules}/ebin -pa ${config.packages.abi-modules}/ebin \
              -pa ${config.packages.telemetry-modules}/ebin \
              src/*.erl
            cp src/chryso_orchestrator.app.src ebin/chryso_orchestrator.app
            # The release and chryso_orch:ensure/0 load only listed modules, and
            # the guest boots embedded, so an unlisted one is an undef at run time.
            erl -noshell -eval '
              {ok, [{application, _, Props}]} = file:consult("ebin/chryso_orchestrator.app"),
              Listed = lists:sort(proplists:get_value(modules, Props)),
              Built = lists:sort([list_to_atom(filename:basename(F, ".beam"))
                                  || F <- filelib:wildcard("ebin/*.beam")]),
              case Listed =:= Built of
                  true -> halt(0);
                  false -> io:format("modules list ~p, built ~p~n", [Listed -- Built, Built -- Listed]), halt(1)
              end.'
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            mkdir -p $out
            cp -r ebin $out/
            runHook postInstall
          '';
        };

        # Host tests for the pure runtime units (tests/host). Native build with
        # the same Zig, and therefore the same clang, as the cross build; no
        # Microkit, sDDF or LionsOS input, so it runs on every platform in
        # seconds. The derivation succeeds only if every suite passes in every
        # variant (see tests/host/build.zig).
        # Root's differential traces from the fallback suite's harness, the
        # input of apps/chryso_core's trace replay. Generated twice with
        # separate Zig caches and compared, so nondeterminism fails here.
        # Every suite's differential traces, emitted twice from separate
        # caches and diffed, so a trace that depends on anything but its seed
        # fails here. root-traces, journal-traces and liveness-traces are its
        # parts.
        host-traces = config.packages.runtime-host-tests.overrideAttrs (_: {
          name = "chrysopolis-host-traces";
          buildPhase = ''
            runHook preBuild
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
            cd tests/host
            zig build traces --prefix "$TMPDIR/first" --cache-dir "$TMPDIR/cache-first"
            zig build traces --prefix "$TMPDIR/second" --cache-dir "$TMPDIR/cache-second"
            diff -r "$TMPDIR/first" "$TMPDIR/second"
            mkdir -p $out
            cp -r "$TMPDIR/first/." $out/
            runHook postBuild
          '';
        });
        root-traces = pkgs.runCommand "chrysopolis-root-traces" { } ''
          cp -r ${config.packages.host-traces}/root-traces $out
        '';
        journal-traces = pkgs.runCommand "chrysopolis-journal-traces" { } ''
          cp -r ${config.packages.host-traces}/journal-traces $out
        '';
        # One slot's rounds, from the BEAM's bump to the worker's answer
        # (suite_liveness.c), replayed by prop_liveness_traces.
        liveness-traces = pkgs.runCommand "chrysopolis-liveness-traces" { } ''
          cp -r ${config.packages.host-traces}/liveness-traces $out
        '';

        # Hegel's engine, from source: the flake's builder installs the cdylib
        # and hegel.h, and the staticlib is added here so the host suites link
        # the engine into themselves. It targets glibc, so those suites run
        # through glibc's loader (tests/host/build.zig).
        libhegel = (inputs.hegel.lib.mkLibhegel { inherit pkgs; }).overrideAttrs (old: {
          postInstall = old.postInstall + ''
            cp "$(find target -name libhegel_c.a -path '*/release/*' | head -n1)" $out/lib/libhegel_c.a
          '';
        });

        runtime-host-tests = pkgs.stdenvNoCC.mkDerivation {
          name = "chrysopolis-runtime-host-tests";
          abiFresh = config.checks.abi-stale;
          src = pkgs.lib.fileset.toSource {
            root = ../.;
            fileset = pkgs.lib.fileset.unions [
              ../tests/host
              ../src/pd/beam
              ../src/pd/worker
              ../src/pd/root/policy
              ../src/pd/root/status.c
              ../src/pd/root/status.h
              ../src/pd/root/spec.c
              ../src/pd/root/spec.h
              ../src/pd/root/command.c
              ../src/pd/root/command.h
              ../src/pd/root/restart_plan.c
              ../src/pd/root/restart_plan.h
              ../src/lib/abi/spec_writer.c
              ../src/lib/abi/spec_writer.h
              ../src/lib/abi/root_status_reader.c
              ../src/lib/abi/root_status_reader.h
              ../src/lib/abi/exit_cause.h
              ../src/lib/abi/worker_status_reader.c
              ../src/lib/abi/worker_status_reader.h
              ../src/lib/abi/identity_writer.c
              ../src/lib/abi/identity_writer.h
              ../src/lib/journal
              ../src/lib/measure
              abiGeneratorFiles
            ];
          };
          nativeBuildInputs = [ chryso.zig ];
          dontConfigure = true;
          dontInstall = true;
          dontFixup = true;
          buildPhase = ''
            runHook preBuild
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
            cd tests/host
            # The pinned LionsOS tree, for the suites over its pure FAT headers,
            # and libhegel with the glibc whose loader runs the Hegel suites.
            zig build test --summary all -Dlionsos-src=${config.packages.lionsos-src} \
              -Dhegel=${config.packages.libhegel} -Dglibc=${pkgs.glibc}
            touch $out
            runHook postBuild
          '';
        };

        # Every aarch64 cross artifact, built by the one root build.zig:
        # libmicrokitco.a (the cothread runtime), the sDDF driver/virtualiser
        # PDs, and the beam_server PD lifecycle + bring-up shims linked
        # against the LionsOS libc.a + libmicrokit. -Dwith-erts also produces
        # beam_test.elf, the same glue with the static ERTS archive linked in:
        # bin/beam_server.elf boots in bring-up mode (console + clock + heap),
        # bin/beam_test.elf hands off to erl_start.
        beam-zig = mkBeamZig { };
        beam-zig-diagnostic = mkBeamZig { diagnostic = true; };
        # The wake-path trace and /dev/chrysotrace (runtime_trace.h); never
        # shipped, built in CI so the hooks cannot rot.
        beam-zig-trace = mkBeamZig { trace = true; };
        # The arena's negative control (runtime_arena.h, CHRYSO_ARENA_BUMP):
        # freed pages are never reused. Only arena-bump-image uses it.
        beam-zig-arena-bump = mkBeamZig { arenaBump = true; };
        # The readiness smoke's negative control (WORKER_SKIP_SLOT_CHECK): a
        # worker.elf that accepts an identity naming another slot. Only
        # pool-image-nc stages it.
        beam-zig-pool-nc = mkBeamZig { workerDefect = "slot"; };
        # The request smoke's negative control (CHRYSO_POOL_SKIP_GENERATION):
        # a beam_server whose /dev/chrysopool publishes to a slot whatever
        # generation the command names. Only pool-request-image-nc stages it.
        beam-zig-pool-request-nc = mkBeamZig { poolSkipGeneration = true; };
        # The notification smoke's fault injector (CHRYSO_POOL_QUIET_PUBLISH):
        # a beam_server whose publish skips its notification, so only the
        # port's scan tick wakes the worker. Only pool-quiet-image stages it.
        beam-zig-pool-quiet = mkBeamZig { poolQuietPublish = true; };
        # The liveness smoke's negative controls (liveness.c): a worker.elf
        # that answers through a stall, and one that never answers while idle.
        beam-zig-worker-stall_echo = mkBeamZig { workerDefect = "stall_echo"; };
        beam-zig-worker-idle_silent = mkBeamZig { workerDefect = "idle_silent"; };
        # The fault matrix's injector (WORKER_DEFECT_CRASH): a worker.elf whose
        # workload 0xC0 traps when run and 0xC1 when offered. Only
        # pool-crash-image stages it.
        beam-zig-worker-crash = mkBeamZig { workerDefect = "crash"; };

        # Aliases kept so existing `nix build .#<attr>` invocations resolve.
        elf = config.packages.beam-zig;
        beam-test = config.packages.beam-zig;
        sddf-drivers = config.packages.beam-zig;
        libmicrokitco = config.packages.beam-zig;
      };
    };
}

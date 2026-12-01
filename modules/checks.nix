# Pure checks run by `nix flake check` and CI: the generated ABI, host
# tests, topology and the phase-zero baseline, including that restart-test
# affordances stay out of the production topology. The QEMU checks are the
# testbed groups in modules/testbed.nix.
{
  perSystem =
    {
      pkgs,
      config,
      chryso,
      ...
    }:
    let
      runtimeAbi = builtins.fromJSON (builtins.readFile ../interfaces/generated/system-abi.json);
      drivers = runtimeAbi.drivers;
      abiToolDeps = chryso.zigEnv.deriveLockFile ../tools/abi/build.zig.zon2json-lock {
        inherit (chryso.zigEnv) zig;
        name = "chrysopolis-abi-dependencies";
      };
      hex = value: "0x${pkgs.lib.toHexString value}";

      # The comparisons behind abi-stale and orchestrator-abi, shared with
      # abi-negative so it plants failures in the code the gates run.
      sameBytes = a: b: "cmp ${a} ${b}";
      sameTree = a: b: "diff -r --no-dereference ${a} ${b}";
      generateOrchestratorAbi = dir: ''
        ${config.packages.abi-tool}/bin/gen-orchestrator-abi c ${dir}/c
        ${config.packages.abi-tool}/bin/gen-orchestrator-abi erlang ${dir}/erlang
        ${config.packages.abi-tool}/bin/gen-orchestrator-abi vectors ${dir}/vectors
      '';
      # The orchestrator umbrella's deps (telemetry, and PropEr and Snabbkaffe for
      # tests), exported by the
      # rebar3_nix plugin (`rebar3 as test nix lock -o rebar-deps.nix` in apps/), so
      # nothing comes from Hex at build time.
      chrysoAppsDeps = import ../apps/rebar-deps.nix {
        inherit (pkgs.beamPackages) fetchHex;
        inherit (pkgs) fetchgit fetchFromGitHub;
        builder = pkgs.beamPackages.buildRebar3;
      };
      # One rebar3 run over the umbrella (apps/rebar.config), hermetic:
      # buildRebar3 puts the locked deps on ERL_LIBS and REBAR_IGNORE_DEPS stops
      # rebar3 resolving them, and its patched rebar3 loads plugins only from
      # the code path (rebar3_proper from nixpkgs), so neither Hex nor git is
      # reached. Each check runs its own app's part.
      umbrellaCheck =
        { name, script }:
        pkgs.beamPackages.buildRebar3 {
          inherit name;
          version = "0.1.0";
          src = pkgs.lib.fileset.toSource {
            root = ../apps;
            fileset = pkgs.lib.fileset.unions [
              ../apps/rebar.config
              ../apps/rebar.config.script
              ../apps/rebar.lock
              ../apps/chryso_abi/rebar.config.script
              ../apps/chryso_abi/src
              ../apps/chryso_abi/test
              ../apps/chryso_core/src
              ../apps/chryso_core/test
              ../apps/chryso_orchestrator/rebar.config.script
              ../apps/chryso_orchestrator/src
              ../apps/chryso_orchestrator/test
            ];
          };
          beamDeps = [
            chrysoAppsDeps.telemetry
            chrysoAppsDeps.proper
            chrysoAppsDeps.snabbkaffe
          ];
          buildPlugins = [ pkgs.beamPackages.rebar3-proper ];
          env = {
            REBAR_IGNORE_DEPS = "true";
            CHRYSO_ABI_GENERATED = "${config.packages.orchestrator-abi}";
            CHRYSO_ROOT_TRACES = "${config.packages.root-traces}";
            CHRYSO_JOURNAL_TRACES = "${config.packages.journal-traces}";
            CHRYSO_LIVENESS_TRACES = "${config.packages.liveness-traces}";
          };
          buildPhase = ''
            runHook preBuild
            export HOME=$TMPDIR
            ${script}
            runHook postBuild
          '';
          installPhase = ''
            touch $out
          '';
        };
      # check-contracts holds every check visible in the final flake output,
      # including treefmt from devshell.nix, to a contract. Only the attribute
      # names are forced here, so no check depends on the values it lists.
      checkNames = pkgs.writeText "chrysopolis-check-names.json" (
        builtins.toJSON (
          pkgs.lib.subtractLists [ "abi-stale" "project-structure" ] (builtins.attrNames config.checks)
        )
      );

      capturePhaseZeroBaseline = output: ''
        ${pkgs.python3}/bin/python ${../nix/capture-phase-zero-baseline.py} \
          --abi ${../interfaces/generated/system-abi.json} \
          --flake-lock ${../flake.lock} \
          --production-sdf ${config.packages.sdf} \
          --restart-sdf ${config.packages.sdf-restart} \
          --beam-zig ${config.packages.beam-zig} \
          --production-image ${config.packages.default} \
          --test-image ${config.packages.test-image} \
          --restart-image ${config.packages.restart-image} \
          --disk ${config.packages.disk} \
          --readelf ${chryso.llvm.libllvm}/bin/llvm-readelf \
          --mtools ${pkgs.mtools}/bin \
          --microkit-version ${chryso.microkitVersion} \
          --microkit-board ${chryso.microkitBoard} \
          --microkit-config ${chryso.microkitConfig} \
          --zig-version 0.15.2 \
          --llvm-version ${chryso.llvm.release_version} \
          --otp-version ${pkgs.beamPackages.erlang.version} \
          --output ${output}
      '';

      # Runs one image's report.txt through the topology checker, against the
      # SDF that image was synthesised from (each image carries it).
      checkTopology = mode: image: sdf: ''
        ${pkgs.lib.getExe config.packages.check-restart-topology} \
          ${image}/report.txt ${sdf}/system.sdf \
          ${chryso.boardDir}/include/microkit.h ${../interfaces/generated/system-abi.json} \
          ${mode}
      '';
    in
    {
      # The report.txt parser behind the restart-topology check, exposed so it
      # can be run by hand against a modified report or SDF.
      packages = {
        abi-tool =
          let
            source = pkgs.lib.fileset.toSource {
              root = ../.;
              fileset = pkgs.lib.fileset.unions [
                ../tools/abi
                ../interfaces/system_abi.zig
                ../interfaces/orchestrator_abi.zig
              ];
            };
          in
          pkgs.stdenvNoCC.mkDerivation {
            name = "chrysopolis-abi-tool";
            src = source;
            nativeBuildInputs = [ chryso.zig ];
            buildPhase = ''
              runHook preBuild
              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
              mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
              ln -s ${abiToolDeps} "$ZIG_GLOBAL_CACHE_DIR"/p
              cd tools/abi
              # Other derivations run gen-abi, possibly on another machine
              # through the store cache, so it is built for the baseline CPU,
              # never the builder's native one.
              zig build test --summary all -Dcpu=baseline
              zig build --prefix $out -Doptimize=ReleaseSafe -Dcpu=baseline
              runHook postBuild
            '';
            dontInstall = true;
          };
        # Both projections of the orchestration ABI, C headers under c/ and the
        # Erlang codec under erlang/, plus the golden vectors both must agree
        # on under vectors/. All three carry the same layout digest. A second
        # run from another directory, into a relative path, with a different
        # time zone, locale and umask must produce the same tree.
        orchestrator-abi =
          pkgs.runCommand "chrysopolis-orchestrator-abi" { abiFresh = config.checks.abi-stale; }
            ''
              ${generateOrchestratorAbi "$out"}
              mkdir -p "$TMPDIR/again"
              (
                cd "$TMPDIR/again"
                umask 077
                export TZ=XYZ-14 LC_ALL=C.UTF-8
                ${generateOrchestratorAbi "tree"}
              )
              ${sameTree "$out" "$TMPDIR/again/tree"}
              c=$(sed -n 's/.*chryso_abi_layout_digest = 0x\([0-9a-f]*\)u;.*/\1/p' $out/c/chrysopolis/orchestrator_abi.h)
              erl=$(sed -n 's/.*CHRYSO_ABI_LAYOUT_DIGEST, 16#\([0-9a-f]*\)).*/\1/p' $out/erlang/include/orchestrator_abi.hrl)
              vec=$(sed -n '1s/^chryso-abi-vectors [0-9]* [0-9]* \([0-9a-f]*\)$/\1/p' $out/vectors/manifest.txt)
              if [ -z "$c" ] || [ "$c" != "$erl" ] || [ "$c" != "$vec" ]; then
                echo "layout digest differs: C '$c', Erlang '$erl', vectors '$vec'" >&2
                exit 1
              fi
            '';
        check-restart-topology = pkgs.writeShellApplication {
          name = "check-restart-topology";
          runtimeInputs = [
            pkgs.gawk
            pkgs.gnugrep
            pkgs.jq
            pkgs.coreutils
          ];
          text = builtins.readFile ../nix/check-restart-topology.sh;
        };
      }
      // pkgs.lib.optionalAttrs pkgs.stdenv.isLinux {
        # A reviewable snapshot of all phase-zero facts. Generate it twice in
        # one derivation and compare the results so accidental iteration or
        # path ordering cannot produce a baseline that changes between runs.
        phase-zero-baseline-current = pkgs.runCommand "chrysopolis-phase-zero-baseline-current" { } ''
          mkdir -p $out
          ${capturePhaseZeroBaseline "$out/current-a.json"}
          ${capturePhaseZeroBaseline "$out/current-b.json"}
          cmp "$out/current-a.json" "$out/current-b.json"
          mv "$out/current-a.json" "$out/baseline.json"
          rm "$out/current-b.json"
        '';
      };

      checks = {
        # One contract per check, each naming what it protects.
        check-contracts = pkgs.runCommand "chrysopolis-check-contracts" { } ''
          ${pkgs.python3}/bin/python ${../nix/check-contracts.py} \
            ${../baselines/phase-zero/contracts.json} ${checkNames} | tee $out
        '';

        # Dependency direction, explicit first-party source membership,
        # public header isolation and the vendored TCP formatting boundary.
        project-structure = pkgs.stdenvNoCC.mkDerivation {
          name = "chrysopolis-project-structure";
          src = pkgs.lib.fileset.toSource {
            root = ../.;
            fileset = pkgs.lib.fileset.unions [
              ../build.zig
              ../build.zig.zon
              ../build
              ../src
              ../include
              ../interfaces
              ../modules
              # Scanned for generated ABI files that must not be committed.
              ../tools
              ../tests
              (pkgs.lib.fileset.maybeMissing ../apps)
              ../nix/check-project-structure.py
              ../nix/test-project-structure.py
            ];
          };
          nativeBuildInputs = [
            pkgs.python3
            chryso.llvm.clang
          ];
          dontConfigure = true;
          dontInstall = true;
          buildPhase = ''
            runHook preBuild
            python nix/test-project-structure.py
            python nix/check-project-structure.py .
            touch $out
            runHook postBuild
          '';
        };
        abi-stale = pkgs.runCommand "chrysopolis-abi-stale" { } ''
          ${config.packages.abi-tool}/bin/gen-abi first-system.json first-orchestrator.json
          ${config.packages.abi-tool}/bin/gen-abi second-system.json second-orchestrator.json
          ${sameBytes "first-system.json" "second-system.json"}
          ${sameBytes "first-orchestrator.json" "second-orchestrator.json"}
          ${sameBytes "first-system.json" "${../interfaces/generated/system-abi.json}"}
          touch $out
        '';
        # The typed contracts, generators and every negative fixture under
        # tools/abi: the package fails when `zig build test` does.
        abi-tool = config.packages.abi-tool;

        # Proves the ABI gates can fail. Each half runs a positive control, then
        # plants one difference: a changed value in a copy of the committed
        # system JSON (formatting kept, so only the value differs), and one
        # flipped byte in a copy of the generated tree.
        abi-negative = pkgs.runCommand "chrysopolis-abi-negative" { } ''
          ${config.packages.abi-tool}/bin/gen-abi system.json orchestrator.json
          cp ${../interfaces/generated/system-abi.json} committed.json
          ${sameBytes "system.json" "committed.json"}
          ${pkgs.python3}/bin/python - <<'EOF'
          import pathlib, re
          text = pathlib.Path("committed.json").read_text()
          stale, count = re.subn(r'("driver_budget":)([0-9]+)', lambda m: m[1] + str(int(m[2]) + 1), text)
          assert count == 1, count
          pathlib.Path("stale.json").write_text(stale)
          EOF
          if ${sameBytes "system.json" "stale.json"}; then
            echo "abi-negative: a stale system projection passed" >&2
            exit 1
          fi

          cp -r ${config.packages.orchestrator-abi} tree
          chmod -R u+w tree
          ${sameTree "${config.packages.orchestrator-abi}" "tree"}
          bin=$(find tree/vectors -name '*.bin' | sort | sed -n 1p)
          ${pkgs.python3}/bin/python -c 'import sys; p = sys.argv[1]; b = bytearray(open(p, "rb").read()); b[0] ^= 1; open(p, "wb").write(b)' "$bin"
          if ${sameTree "${config.packages.orchestrator-abi}" "tree"} >/dev/null; then
            echo "abi-negative: a changed generated tree passed" >&2
            exit 1
          fi
          touch $out
        '';

        # Compile gate for the console-driving probes in tests/. Exposed as a
        # named check, not left as a transitive dependency of .#disk, so that a
        # typo in an .erl file fails in seconds instead of behind a multi-minute
        # cross build, and so it gates on darwin too, where the QEMU checks are
        # skipped. rebar.config sets warnings_as_errors, so a warning fails here.
        test-modules = config.packages.test-modules;

        # Host tests for the pure runtime logic: ID and range checks, timeout
        # arithmetic, ownership rollback and state transitions that the QEMU
        # checks cannot drive into their invalid or boundary cases. Seconds to
        # run and platform-independent, like test-modules above.
        runtime-host-tests = config.packages.runtime-host-tests;

        # EUnit, PropEr and the shared golden vectors over the generated Erlang
        # codec, as the chryso_abi app of the umbrella. Every module in its test
        # directory: `--app` would run only tests named after a source module,
        # which skips the property and vector suites.
        abi-erlang = umbrellaCheck {
          name = "chrysopolis-abi-erlang";
          script = "rebar3 eunit --dir chryso_abi/test";
        };

        # The orchestrator's pure semantics (apps/chryso_core), plus the static
        # analysis of the whole umbrella: xref, then Dialyzer twice (src with
        # every warning, opaque types included, and the suites with the test
        # profile's settings). Then every core PropEr law, including the
        # differential laws against the C units' traces, and the cross-node
        # fence law under Common Test.
        core-erlang = umbrellaCheck {
          name = "chrysopolis-core-erlang";
          script = ''
            rebar3 do compile, xref, dialyzer
            rebar3 as test dialyzer
            rebar3 as test proper --dir chryso_core/test -n 300
            # The cluster suite needs distribution on loopback, and rebar3 ct
            # does not start EPMD.
            epmd -daemon
            rebar3 as test ct --dir chryso_core/test --suite chryso_core_cluster_SUITE \
              --name ct@127.0.0.1 --setcookie chryso_core_ct
            epmd -kill >/dev/null 2>&1 || true
          '';
        };

        # apps/chryso_orchestrator on the host: EUnit and the PropEr suites
        # against a fake device that wraps chryso_root. Its static analysis
        # runs with the whole umbrella's in core-erlang.
        orchestrator-erlang = umbrellaCheck {
          name = "chrysopolis-orchestrator-erlang";
          script = ''
            rebar3 eunit --dir chryso_orchestrator/test
            rebar3 as test proper --dir chryso_orchestrator/test -n 200
          '';
        };

        # The Zig parser rejects malformed, overlapping and out-of-range ABI
        # values while producing both SDF variants. This check then verifies
        # that the rendered topology and config-blob set reflect those values.
        # C layout and ELF section sizes are checked by c23-diagnostic and the
        # image builders respectively.
        abi-contract = pkgs.runCommand "chrysopolis-abi-contract" { } ''
          production=${config.packages.sdf}
          restart=${config.packages.sdf-restart}

          require_line() {
            local file=$1 text=$2
            grep -Fq "$text" "$file" || {
              echo "ABI contract missing from $file: $text" >&2
              exit 1
            }
          }
          require_channel() {
            local file=$1 a=$2 b=$3
            awk -v a="$a" -v b="$b" '
              /<channel>/   { inside = 1; block = "" }
              inside        { block = block $0 }
              /<\/channel>/ { inside = 0
                               if (index(block, a) && index(block, b)) found = 1 }
              END           { exit(found ? 0 : 1) }
            ' "$file" || {
              echo "ABI channel missing from $file: $a <-> $b" >&2
              exit 1
            }
          }

          for sdf in "$production/system.sdf" "$restart/system.sdf"; do
            require_line "$sdf" '<memory_region name="beam_heap" size="${hex runtimeAbi.memory.heap.size}"'
            require_line "$sdf" '<memory_region name="beam_snapshot" size="${hex runtimeAbi.memory.snapshot.size}"'
            require_line "$sdf" '<map mr="beam_heap" vaddr="${hex runtimeAbi.memory.heap.vaddr}" perms="rw" setvar_vaddr="${runtimeAbi.memory.heap.setvar}" />'
            require_line "$sdf" '<map mr="beam_snapshot" vaddr="${hex runtimeAbi.memory.snapshot.vaddr}" perms="rw" setvar_vaddr="${runtimeAbi.memory.snapshot.setvar}" />'
            require_line "$sdf" '<protection_domain name="beam_server" id="${toString runtimeAbi.children.beam}"'
            # Root control plane: both regions in every image, with the exact
            # one-writer rights and setvar symbols from the ABI.
            require_line "$sdf" '<memory_region name="root_status" size="${hex runtimeAbi.control.status.size}"'
            require_line "$sdf" '<memory_region name="orchestrator_spec" size="${hex runtimeAbi.control.spec.size}"'
            require_line "$sdf" '<map mr="root_status" vaddr="${hex runtimeAbi.control.status.root_vaddr}" perms="rw" setvar_vaddr="${runtimeAbi.control.status.root_setvar}" />'
            require_line "$sdf" '<map mr="root_status" vaddr="${hex runtimeAbi.control.status.beam_vaddr}" perms="r" setvar_vaddr="${runtimeAbi.control.status.beam_setvar}" />'
            require_line "$sdf" '<map mr="orchestrator_spec" vaddr="${hex runtimeAbi.control.spec.beam_vaddr}" perms="rw" setvar_vaddr="${runtimeAbi.control.spec.beam_setvar}" />'
            require_line "$sdf" '<map mr="orchestrator_spec" vaddr="${hex runtimeAbi.control.spec.root_vaddr}" perms="r" setvar_vaddr="${runtimeAbi.control.spec.root_setvar}" />'
            require_channel "$sdf" 'pd="beam_server" id="${toString runtimeAbi.control.pp_channel.beam}" notify="false" pp="true"' \
                                   'pd="root" id="${toString runtimeAbi.control.pp_channel.root}" notify="false"'
            ${pkgs.lib.concatMapStringsSep "\n            " (driver: ''
              require_line "$sdf" '<protection_domain name="${driver.name}_driver" id="${toString driver.child}"'
            '') drivers}
            require_channel "$sdf" 'pd="root" id="${toString runtimeAbi.giveup.root_blk_channel}"' \
                                   'pd="blk_virt" id="${toString runtimeAbi.giveup.blk_virt_channel}"'
          done

          require_line "$restart/system.sdf" '<protection_domain name="crasher" id="${toString runtimeAbi.children.crasher}"'
          ${pkgs.lib.concatMapStringsSep "\n          " (driver: ''
            require_channel "$restart/system.sdf" \
              'pd="root" id="${toString driver.root_debug_channel}"' \
              'pd="beam_server" id="${toString driver.beam_debug_channel}"'
            require_channel "$restart/system.sdf" \
              'pd="root" id="${toString driver.root_fault_channel}"' \
              'pd="beam_server" id="${toString driver.beam_fault_channel}"'
          '') drivers}

          for output in "$production" "$restart"; do
            ${pkgs.lib.concatMapStringsSep "\n            " (mapping: ''
              test -f "$output/${mapping.blob}" || {
                echo "ABI config blob missing from $output: ${mapping.blob}" >&2
                exit 1
              }
            '') runtimeAbi.config_sections}
          done

          touch $out
        '';

        # Regression guard for the restart-test gating, kept separate from the
        # QEMU checks because it is a pure grep over the generated system
        # description: seconds to run, and it gates on every platform.
        #
        # The debug restart/fault-injection channels and the deliberately
        # faulting crasher PD are test-only affordances. If either leaked into
        # the production topology, beam_server could restart or fault a driver
        # at will, and a PD whose whole purpose is to fault would be in the
        # shipped system. Both are gated behind gen-sdf flags that only the
        # restart SDF passes, so this asserts the gate actually holds rather
        # than trusting it.
        production-sdf-gate = pkgs.runCommand "chrysopolis-production-sdf-gate" { } ''
          sdf=${config.packages.sdf}/system.sdf

          # Matched per <channel> element rather than per line: the two ends are
          # on separate lines, so a file-wide grep for each PD name would also
          # match root's give-up channel and beam_server's unrelated ones and
          # report a pairing that does not exist.
          channel_pair() {
            awk -v a="pd=\"$1\"" -v b="pd=\"$2\"" '
              /<channel>/       { inside = 1; block = "" }
              inside            { block = block $0 }
              /<\/channel>/     { inside = 0
                                  if (index(block, a) && index(block, b)) {
                                    print block; found = 1
                                  } }
              END               { exit(found ? 0 : 1) }
            ' "$3"
          }

          # root <-> beam_server channels: exactly one is allowed, the
          # protected procedure call, and it must carry the ABI's pinned ids
          # with pp on the beam end. Anything else between the two PDs is a
          # notification edge: beam_server could poke root's notified(), which
          # production must keep unreachable (the restart/fault-injection
          # channels are the restart image's test affordance, and a stray
          # notification would be exactly that leak).
          ppc_seen=0
          while IFS= read -r block; do
            if grep -q 'pp="true"' <<<"$block"; then
              ppc_seen=$((ppc_seen + 1))
              grep -q "pd=\"beam_server\" id=\"${toString runtimeAbi.control.pp_channel.beam}\"" <<<"$block" || {
                  echo "production PPC channel does not use ABI beam id ${toString runtimeAbi.control.pp_channel.beam}" >&2
                  exit 1
                }
              grep -q "pd=\"root\" id=\"${toString runtimeAbi.control.pp_channel.root}\"" <<<"$block" || {
                  echo "production PPC channel does not use ABI root id ${toString runtimeAbi.control.pp_channel.root}" >&2
                  exit 1
                }
            else
              echo "production SDF has a root <-> beam_server channel without pp (notification leak):" >&2
              printf '%s\n' "$block" >&2
              exit 1
            fi
          done < <(channel_pair root beam_server "$sdf")
          if [ "$ppc_seen" -ne 1 ]; then
            echo "production SDF has $ppc_seen root <-> beam_server pp channels, expected exactly 1" >&2
            exit 1
          fi

          # The give-up channel is important in production: without it a
          # permanently stopped blk_driver leaves blk_virt holding every
          # outstanding request forever. Asserted positively so a refactor cannot
          # quietly drop it and leave only the negative checks passing.
          if ! channel_pair root blk_virt "$sdf" > /dev/null; then
            echo "production SDF is missing the root -> blk_virt give-up channel" >&2
            exit 1
          fi

          # The crasher PD must not be instantiated. Its ELF may exist in the
          # build output (one shared beam-zig derivation builds it for the
          # restart image); what must not happen is the SDF referencing it.
          if grep -q 'crasher' "$sdf"; then
            echo "production SDF references the crasher PD:" >&2
            grep -n 'crasher' "$sdf" >&2
            exit 1
          fi

          # beam_server must be a CHILD of root, asserted positively for the
          # same reason as the give-up channel above. Its whole restart path
          # depends on this one structural fact: Microkit delivers a PD's fault
          # to its PARENT, so a top-level beam_server sends its faults to the
          # monitor, root never sees them, and an ERTS crash goes back to being
          # terminal. Nothing else in the build would notice, because every
          # other check passes on a system that simply never restarts.
          #
          # Matched on the nesting rather than on a name: the child element sits
          # inside root's, so the test is that beam_server's tag appears at a
          # greater depth than root's. Real depth counting, not "any close tag
          # ends root": root has several children, and the first of THEM to
          # close would otherwise end the search before beam_server was reached
          # if it were ever reordered later in the list.
          awk '
            /<protection_domain / {
              depth++
              if ($0 ~ /name="root"/) { root_depth = depth }
              else if (root_depth && depth > root_depth && $0 ~ /name="beam_server"/) { found = 1 }
              next
            }
            /<\/protection_domain>/ {
              if (depth == root_depth) { root_depth = 0 }
              depth--
            }
            END { exit(found ? 0 : 1) }
          ' "$sdf" || {
            echo "production SDF does not nest beam_server inside root:" \
                 "its faults would go to the monitor and it would never be restarted" >&2
            exit 1
          }

          # Sanity: fail loudly if the SDF is empty or unparseable, so the
          # greps above cannot pass vacuously.
          grep -q '<protection_domain name="beam_server"' "$sdf" \
            || { echo "production SDF looks malformed (no beam_server PD)" >&2; exit 1; }

          touch $out
        '';

      }
      // pkgs.lib.optionalAttrs pkgs.stdenv.isLinux ({
        c23-diagnostic = config.packages.beam-zig-diagnostic;

        # The trace is built and linked here so its hooks cannot rot, and
        # shipped ELFs must carry none of its storage. The traced ELF is the
        # control that proves the symbol test can see it.
        # The capacity and profile laws (tools/sdf/capacity_test.zig and
        # profiles.zig), in Debug and ReleaseSafe. The pure core imports
        # nothing but std, so plain `zig test` runs it with no dependency cache.
        tools-sdf-test =
          pkgs.runCommand "chrysopolis-tools-sdf-test" { nativeBuildInputs = [ chryso.zig ]; }
            ''
              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache" ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
              cp -r ${../tools/sdf}/. sdf
              chmod -R u+w sdf
              cd sdf
              for mode in Debug ReleaseSafe; do
                zig test -O"$mode" capacity_test.zig
                zig test -O"$mode" profiles.zig
              done
              touch $out
            '';

        # Every profile's capacity.json against the SDF it describes, by an
        # independent parse (nix/check-capacity-manifest.py over the
        # phase-zero parser). Also: a second generation from another directory,
        # time zone, locale and umask is byte-identical, each test profile is
        # production plus exactly its affordances, pool is production plus
        # exactly the 16 slots with base plus reserved unchanged, the board is
        # the SDK's memory and the testbed's QEMU covers it with one CPU, and each
        # rejection fires for its own reason after a passing control.
        check-capacity-manifest =
          let
            profiles = {
              production = config.packages.sdf;
              restart = config.packages.sdf-restart;
              fallback = config.packages.sdf-fallback;
              nomap = config.packages.sdf-nomap;
              pool = config.packages.sdf-pool;
            };
            genSdf = tool: out: profile: ''
              ${tool}/bin/gen-sdf \
                ${config.packages.lions-stack}/${chryso.microkitBoard}.dtb \
                ${config.packages.lionsos-src}/dep/sddf \
                ${out} --profile ${profile}
            '';
            platformGen = "${chryso.boardDir}/platform_gen.json";
            # Run from the build directory, beside the phase-zero parser it imports.
            oracle = "${pkgs.python3}/bin/python ./check-capacity-manifest.py";
            # Runs a command that must fail with the given status and message.
            mustFail = status: message: command: ''
              set +e
              {
                ${command}
              } 2> err.txt
              got=$?
              set -e
              cat err.txt
              if [ "$got" != ${toString status} ] || ! grep -q -- ${pkgs.lib.escapeShellArg message} err.txt; then
                echo "expected exit ${toString status} with '${message}', got $got" >&2
                exit 1
              fi
            '';
          in
          pkgs.runCommand "chrysopolis-check-capacity-manifest" { } ''
            set -euo pipefail
            cp ${../nix/capture-phase-zero-baseline.py} capture-phase-zero-baseline.py
            cp ${../nix/check-capacity-manifest.py} check-capacity-manifest.py
            ${pkgs.lib.concatStrings (
              pkgs.lib.mapAttrsToList (profile: sdf: ''
                ${oracle} oracle ${sdf} ${chryso.microkitVersion} ${pkgs.lib.fileContents ../tools/sdf/VERSION}
                mkdir -p "$TMPDIR/again/${profile}" "$TMPDIR/elsewhere"
                (
                  cd "$TMPDIR/elsewhere"
                  umask 077
                  export TZ=Pacific/Kiritimati LC_ALL=C.UTF-8
                  ${genSdf config.packages.sdf-tool "$TMPDIR/again/${profile}" profile}
                )
                ${sameTree sdf "$TMPDIR/again/${profile}"}
              '') profiles
            )}
            ${pkgs.lib.concatStrings (
              map
                (profile: ''
                  ${oracle} delta ${config.packages.sdf} ${profiles.${profile}} ${profile}
                '')
                [
                  "restart"
                  "fallback"
                  "nomap"
                ]
            )}
            # pool is production plus the slots, each costing its reserved tier.
            ${oracle} pool-delta ${config.packages.sdf} ${config.packages.sdf-pool} 16
            ${oracle} ram ${../tools/testbed/src/chryso_testbed/machine.py} ${config.packages.sdf} ${platformGen}

            # The oracle can fail: one page more in a copy of the manifest,
            # production read as a test profile, a smaller QEMU, a second CPU,
            # and the SDK's memory moved.
            cp -r ${config.packages.sdf} drift
            chmod -R u+w drift
            ${pkgs.python3}/bin/python - <<'EOF'
            import json, pathlib
            p = pathlib.Path("drift/capacity.json")
            m = json.loads(p.read_text())
            m["memory"]["mr_bytes"] += 4096
            p.write_text(json.dumps(m))
            EOF
            ${mustFail 1 "RAM region bytes"
              "${oracle} oracle drift ${chryso.microkitVersion} ${pkgs.lib.fileContents ../tools/sdf/VERSION}"
            }
            ${mustFail 1 "added PDs" "${oracle} delta ${config.packages.sdf} ${config.packages.sdf} restart"}
            ${mustFail 1 "pool added PDs"
              "${oracle} pool-delta ${config.packages.sdf} ${config.packages.sdf} 16"
            }
            ${mustFail 1 "pool added PDs"
              "${oracle} pool-delta ${config.packages.sdf} ${config.packages.sdf-pool} 15"
            }
            sed 's/size=2G/size=1G/' ${../tools/testbed/src/chryso_testbed/machine.py} > machine.py
            ${mustFail 1 "does not cover" "${oracle} ram machine.py ${config.packages.sdf} ${platformGen}"}
            sed 's/"-m", "size=2G",/"-m", "size=2G", "-smp", "2",/' \
              ${../tools/testbed/src/chryso_testbed/machine.py} > machine-smp.py
            grep -q '"-smp", "2"' machine-smp.py
            ${mustFail 1 "exceeds the board"
              "${oracle} ram machine-smp.py ${config.packages.sdf} ${platformGen}"
            }
            sed 's/"start": 1610612736/"start": 1073741824/' ${platformGen} > platform_gen.json
            ${mustFail 1 "board memory"
              "${oracle} ram ${../tools/testbed/src/chryso_testbed/machine.py} ${config.packages.sdf} platform_gen.json"
            }

            # The generator refuses: an old flag, an unknown profile, and the
            # two planted capacity violations.
            mkdir -p refused
            ${mustFail 2 "usage: gen-sdf"
              "${config.packages.sdf-tool}/bin/gen-sdf ${config.packages.lions-stack}/${chryso.microkitBoard}.dtb ${config.packages.lionsos-src}/dep/sddf refused --with-crasher"
            }
            ${mustFail 2 "usage: gen-sdf" (genSdf config.packages.sdf-tool "refused" "smp")}
            ${mustFail 1 "capacity rule memory_overflow" (
              genSdf config.packages.sdf-tool-capacity-overflow "refused" "production"
            )}
            ${mustFail 1 "capacity rule reserved_id at pool channels" (
              genSdf config.packages.sdf-tool-capacity-collision "refused" "production"
            )}
            if [ -e refused/system.sdf ] || [ -e refused/capacity.json ]; then
              echo "a refused run wrote system.sdf or capacity.json" >&2
              exit 1
            fi
            touch $out
          '';

        trace-build = config.packages.trace-image;
        trace-absent = pkgs.runCommand "chrysopolis-trace-absent" { } ''
          nm=${chryso.llvm.libllvm}/bin/llvm-nm
          $nm ${config.packages.beam-zig-trace}/bin/beam_test.elf | grep ' trace_records$' >/dev/null ||
            { echo "trace-absent: control ELF has no trace_records" >&2; exit 1; }
          for elf in ${config.packages.beam-zig}/bin/beam_server.elf ${config.packages.beam-zig}/bin/beam_test.elf; do
            if $nm "$elf" | grep ' trace_records$' >/dev/null; then
              echo "trace-absent: $elf carries trace storage" >&2
              exit 1
            fi
          done
          touch $out
        '';

        # The arena's bump control is a build of its own. Its marker symbol
        # must be in the control ELF and in no shipped or traced one.
        arena-bump-absent = pkgs.runCommand "chrysopolis-arena-bump-absent" { } ''
          nm=${chryso.llvm.libllvm}/bin/llvm-nm
          $nm ${config.packages.beam-zig-arena-bump}/bin/beam_test.elf | grep ' chryso_arena_bump$' >/dev/null ||
            { echo "arena-bump-absent: control ELF has no chryso_arena_bump" >&2; exit 1; }
          for elf in ${config.packages.beam-zig}/bin/beam_server.elf ${config.packages.beam-zig}/bin/beam_test.elf \
            ${config.packages.beam-zig-trace}/bin/beam_test.elf; do
            if $nm "$elf" | grep ' chryso_arena_bump$' >/dev/null; then
              echo "arena-bump-absent: $elf carries the bump control" >&2
              exit 1
            fi
          done
          touch $out
        '';

        # The clock fixture (B6.11) is in beam_test.elf, where images enable it
        # by its magic, and in no shipped ELF: its section and storage must be
        # absent from beam_server.elf and worker.elf. An image that does not
        # patch it keeps the section zero (check-image.py untouched-sections).
        clock-fixture-absent = pkgs.runCommand "chrysopolis-clock-fixture-absent" { } ''
          nm=${chryso.llvm.libllvm}/bin/llvm-nm
          $nm --defined-only ${config.packages.beam-zig}/bin/beam_test.elf | grep ' clock_fixture_config$' >/dev/null ||
            { echo "clock-fixture-absent: beam_test.elf has no clock_fixture_config" >&2; exit 1; }
          for elf in ${config.packages.beam-zig}/bin/beam_server.elf ${config.packages.beam-zig}/bin/worker.elf; do
            # Defined symbols only: every beam_server carries the lifecycle's weak,
            # undefined reference to clock_fixture_run, as for every fixture.
            if $nm --defined-only "$elf" | grep -E ' (clock_fixture_config|clock_fixture_run)$' >/dev/null; then
              echo "clock-fixture-absent: $elf carries the clock fixture" >&2
              exit 1
            fi
          done
          touch $out
        '';

        # The worker negative controls stay out of every shipped worker.elf:
        # each flavour's marker is in its own worker and in no other build's.
        pool-nc-absent = pkgs.runCommand "chrysopolis-pool-nc-absent" { } ''
          nm=${chryso.llvm.libllvm}/bin/llvm-nm
          markers='chryso_worker_skip_slot_check|chryso_worker_defect_stall_echo|chryso_worker_defect_idle_silent|chryso_worker_defect_crash'
          for pair in \
            ${config.packages.beam-zig-pool-nc}:chryso_worker_skip_slot_check \
            ${config.packages.beam-zig-worker-stall_echo}:chryso_worker_defect_stall_echo \
            ${config.packages.beam-zig-worker-idle_silent}:chryso_worker_defect_idle_silent \
            ${config.packages.beam-zig-worker-crash}:chryso_worker_defect_crash; do
            got=$($nm "''${pair%%:*}/bin/worker.elf" | grep -Eo " ($markers)$" | tr -d ' ' | sort | tr '\n' ' ')
            if [ "$got" != "''${pair##*:} " ]; then
              echo "pool-nc-absent: ''${pair%%:*} carries '$got', wanted ''${pair##*:}" >&2
              exit 1
            fi
          done
          for elf in ${config.packages.beam-zig}/bin/worker.elf ${config.packages.beam-zig-trace}/bin/worker.elf \
            ${config.packages.beam-zig-arena-bump}/bin/worker.elf; do
            if $nm "$elf" | grep -E " ($markers)$" >/dev/null; then
              echo "pool-nc-absent: $elf carries a negative control's marker" >&2
              exit 1
            fi
          done
          touch $out
        '';

        # The request smoke's negative control stays out of every shipped
        # beam_server and beam_test: its marker is in the control's beam_test
        # and in no other build's.
        pool-request-nc-absent = pkgs.runCommand "chrysopolis-pool-request-nc-absent" { } ''
          nm=${chryso.llvm.libllvm}/bin/llvm-nm
          $nm ${config.packages.beam-zig-pool-request-nc}/bin/beam_test.elf |
            grep ' chryso_pool_skip_generation_check$' >/dev/null ||
            { echo "pool-request-nc-absent: control ELF has no chryso_pool_skip_generation_check" >&2; exit 1; }
          for elf in ${config.packages.beam-zig}/bin/beam_server.elf ${config.packages.beam-zig}/bin/beam_test.elf \
            ${config.packages.beam-zig-trace}/bin/beam_test.elf ${config.packages.beam-zig-arena-bump}/bin/beam_test.elf; do
            if $nm "$elf" | grep ' chryso_pool_skip_generation_check$' >/dev/null; then
              echo "pool-request-nc-absent: $elf carries the request control" >&2
              exit 1
            fi
          done
          touch $out
        '';

        # The notification smoke's fault injector stays out of every shipped
        # beam_server and beam_test.
        pool-quiet-absent = pkgs.runCommand "chrysopolis-pool-quiet-absent" { } ''
          nm=${chryso.llvm.libllvm}/bin/llvm-nm
          $nm ${config.packages.beam-zig-pool-quiet}/bin/beam_test.elf |
            grep ' chryso_pool_quiet_publish$' >/dev/null ||
            { echo "pool-quiet-absent: injector ELF has no chryso_pool_quiet_publish" >&2; exit 1; }
          for elf in ${config.packages.beam-zig}/bin/beam_server.elf ${config.packages.beam-zig}/bin/beam_test.elf \
            ${config.packages.beam-zig-trace}/bin/beam_test.elf ${config.packages.beam-zig-arena-bump}/bin/beam_test.elf \
            ${config.packages.beam-zig-pool-request-nc}/bin/beam_test.elf; do
            if $nm "$elf" | grep ' chryso_pool_quiet_publish$' >/dev/null; then
              echo "pool-quiet-absent: $elf carries the quiet publish" >&2
              exit 1
            fi
          done
          touch $out
        '';

        # The injector image differs from pool-image only by its beam_test.
        pool-quiet-equivalence = pkgs.runCommand "chrysopolis-pool-quiet-equivalence" { } ''
          set -euo pipefail
          real=${config.packages.pool-image}
          injector=${config.packages.pool-quiet-image}
          for file in system.sdf capacity.json; do
            cmp -s "$real/$file" "$injector/$file" ||
              { echo "pool-quiet-equivalence: $file differs between pool-image and pool-quiet-image" >&2; exit 1; }
          done
          nm=${chryso.llvm.libllvm}/bin/llvm-nm
          $nm -j ${config.packages.beam-zig}/bin/beam_test.elf | sort > real.sym
          $nm -j ${config.packages.beam-zig-pool-quiet}/bin/beam_test.elf | sort > injector.sym
          extra=$(comm -13 real.sym injector.sym)
          missing=$(comm -23 real.sym injector.sym)
          if [ "$extra" != chryso_pool_quiet_publish ] || [ -n "$missing" ]; then
            echo "pool-quiet-equivalence: beam_test symbols differ by '$extra' added and '$missing' missing" >&2
            exit 1
          fi
          touch $out
        '';

        # The request control proves the smoke only if it differs from
        # pool-image in the one way intended: the same SDF and capacity
        # manifest, and a beam_test whose symbols differ by the marker alone.
        pool-request-nc-equivalence = pkgs.runCommand "chrysopolis-pool-request-nc-equivalence" { } ''
          set -euo pipefail
          real=${config.packages.pool-image}
          control=${config.packages.pool-request-image-nc}
          for file in system.sdf capacity.json; do
            cmp -s "$real/$file" "$control/$file" ||
              { echo "pool-request-nc-equivalence: $file differs between pool-image and pool-request-image-nc" >&2; exit 1; }
          done
          nm=${chryso.llvm.libllvm}/bin/llvm-nm
          $nm -j ${config.packages.beam-zig}/bin/beam_test.elf | sort > real.sym
          $nm -j ${config.packages.beam-zig-pool-request-nc}/bin/beam_test.elf | sort > control.sym
          extra=$(comm -13 real.sym control.sym)
          missing=$(comm -23 real.sym control.sym)
          if [ "$extra" != chryso_pool_skip_generation_check ] || [ -n "$missing" ]; then
            echo "pool-request-nc-equivalence: beam_test symbols differ by '$extra' added and '$missing' missing" >&2
            exit 1
          fi
          touch $out
        '';

        # The pool gate's rules over their whole domain on the real files:
        # every slot, page, mapper and allowlisted symbol (nix/test-pool-gate.py).
        pool-gate-laws =
          pkgs.runCommand "chrysopolis-pool-gate-laws" { nativeBuildInputs = [ pkgs.python3 ]; }
            ''
              python3 ${../nix/test-pool-gate.py} ${../nix/check-image.py} \
                ${config.packages.pool-image}/capdl.json ${config.packages.pool-image}/capacity.json \
                ${../interfaces/generated/system-abi.json} ${chryso.boardDir} \
                ${config.packages.beam-zig}/bin/worker.elf
              touch $out
            '';

        # The orchestrator's config gate through its command line: the release
        # escript with --orch-config, judged by what it leaves behind, over
        # Hypothesis-drawn documents (nix/test-orch-config.py). The decoder
        # and validate/1 themselves are prop_orch_config's.
        orch-config-gate =
          pkgs.runCommand "chrysopolis-orch-config-gate"
            {
              nativeBuildInputs = [
                (pkgs.python3.withPackages (ps: [ ps.hypothesis ]))
                pkgs.beamPackages.erlang
              ];
            }
            ''
              export HOME=$TMPDIR
              python3 ${../nix/test-orch-config.py} ${../nix/orch-release.escript} ${../apps/rebar.config} \
                ${config.packages.orchestrator-modules}/ebin \
                ${config.packages.telemetry-modules} ${config.packages.core-modules} \
                ${config.packages.abi-modules} ${config.packages.orchestrator-modules}
              touch $out
            '';

        # The negative control proves the smoke only if it differs from
        # pool-image in the one way intended: the same SDF, capacity manifest
        # and patched sections, and a worker.elf whose symbols differ by the
        # control's marker alone.
        pool-nc-equivalence = pkgs.runCommand "chrysopolis-pool-nc-equivalence" { } ''
          set -euo pipefail
          real=${config.packages.pool-image}
          control=${config.packages.pool-image-nc}
          for file in system.sdf capacity.json image.json; do
            cmp -s "$real/$file" "$control/$file" ||
              { echo "pool-nc-equivalence: $file differs between pool-image and pool-image-nc" >&2; exit 1; }
          done
          nm=${chryso.llvm.libllvm}/bin/llvm-nm
          $nm -j ${config.packages.beam-zig}/bin/worker.elf | sort > real.sym
          $nm -j ${config.packages.beam-zig-pool-nc}/bin/worker.elf | sort > control.sym
          extra=$(comm -13 real.sym control.sym)
          missing=$(comm -23 real.sym control.sym)
          if [ "$extra" != chryso_worker_skip_slot_check ] || [ -n "$missing" ]; then
            echo "pool-nc-equivalence: worker symbols differ by '$extra' added and '$missing' missing" >&2
            exit 1
          fi
          touch $out
        '';

        # The fault matrix's image differs from pool-image only by its worker:
        # the same SDF, capacity manifest and image record, and a worker.elf
        # whose symbols differ by the injector's marker alone.
        pool-crash-equivalence = pkgs.runCommand "chrysopolis-pool-crash-equivalence" { } ''
          set -euo pipefail
          real=${config.packages.pool-image}
          injector=${config.packages.pool-crash-image}
          for file in system.sdf capacity.json image.json; do
            cmp -s "$real/$file" "$injector/$file" ||
              { echo "pool-crash-equivalence: $file differs between pool-image and pool-crash-image" >&2; exit 1; }
          done
          nm=${chryso.llvm.libllvm}/bin/llvm-nm
          $nm -j ${config.packages.beam-zig}/bin/worker.elf | sort > real.sym
          $nm -j ${config.packages.beam-zig-worker-crash}/bin/worker.elf | sort > injector.sym
          extra=$(comm -13 real.sym injector.sym)
          missing=$(comm -23 real.sym injector.sym)
          if [ "$extra" != chryso_worker_defect_crash ] || [ -n "$missing" ]; then
            echo "pool-crash-equivalence: worker symbols differ by '$extra' added and '$missing' missing" >&2
            exit 1
          fi
          touch $out
        '';

        # Root's restart topology as the Microkit tool actually built it:
        # which PDs fault to Root, their entry and priority, Root's TCB caps
        # and the notification caps between Root and its peers, read from
        # report.txt and cross-checked against the generated SDF and
        # system-abi.json. Every image that records a profile is checked, in
        # that profile's mode and against the system.sdf it carries: production
        # images, the restart images with the crasher and debug channels, the
        # fallback image with the peer in the crasher's place, and the no-map
        # image without the crasher or either control page.
        restart-topology =
          let
            images = pkgs.lib.filterAttrs (_: v: (v.chrysoProfile or null) != null) config.packages;
          in
          pkgs.runCommand "chrysopolis-restart-topology" { } ''
            ${pkgs.lib.concatStrings (
              pkgs.lib.mapAttrsToList (_: image: checkTopology image.chrysoProfile image image) images
            )}
            touch $out
          '';

        # Proves the control-plane half of restart-topology can fail. For each
        # checker mode, takes that mode's report and SDF, passes them through
        # the checker untouched (the control), then plants one difference per
        # case. Production: a wrong or deleted PPC badge, a signaling or PPC
        # cap in Root's CNode, a drifted fault badge, a one-writer rights flip,
        # a cache-attribute alias mismatch and a moved control window.
        # Fallback: the peer given a write map or a PPC cap, and the timer
        # inject end left on beam_server. Nomap: a control map left in place.
        # Each planted case must be rejected for its stated reason; a vacuous
        # mutation aborts the fixture generator.
        restart-topology-negative = pkgs.runCommand "chrysopolis-restart-topology-negative" { } ''
          define_of() {
            awk -v name="$1" '$1 == "#define" && $2 == name { print $3; exit }' \
              ${chryso.boardDir}/include/microkit.h
          }
          base_endpoint=$(define_of BASE_ENDPOINT_CAP)
          base_notify=$(define_of BASE_OUTPUT_NOTIFICATION_CAP)
          pp_beam=${toString runtimeAbi.control.pp_channel.beam}
          pp_root=${toString runtimeAbi.control.pp_channel.root}
          ppc_badge=$(printf '0x%x' $((0x8000000000000000 | pp_root)))
          fault_badge=$(printf '0x%x' $((0x4000000000000000 | ${toString runtimeAbi.children.beam})))

          negative() {
            local mode=$1 report=$2 sdf=$3 fixtures=$TMPDIR/fixtures-$1
            ${pkgs.python3}/bin/python -I ${../nix/mutate-topology-fixtures.py} \
              "$report" "$sdf" "$fixtures" \
              --mode "$mode" \
              --ppc-slot $((base_endpoint + pp_beam)) \
              --ppc-badge "$ppc_badge" \
              --fault-badge "$fault_badge" \
              --base-notify "$base_notify" \
              --abi ${../interfaces/generated/system-abi.json}
            ${pkgs.lib.getExe config.packages.check-restart-topology} \
              "$fixtures/control/report.txt" "$fixtures/control/system.sdf" \
              ${chryso.boardDir}/include/microkit.h \
              ${../interfaces/generated/system-abi.json} "$mode"
            for case_dir in "$fixtures"/fail-*; do
              if ${pkgs.lib.getExe config.packages.check-restart-topology} \
                   "$case_dir/report.txt" "$case_dir/system.sdf" \
                   ${chryso.boardDir}/include/microkit.h \
                   ${../interfaces/generated/system-abi.json} "$mode" \
                   >/dev/null 2>"$TMPDIR/err"; then
                echo "restart-topology-negative: $mode/$(basename "$case_dir") passed a planted failure" >&2
                exit 1
              fi
              case $mode/$(basename "$case_dir") in
                production/fail-ppc-badge) expected='PPC badge' ;;
                production/fail-ppc-cap-removed) expected='does not hold exactly 2 ep_root cap' ;;
                production/fail-root-signal) expected='signaling cap to beam_server' ;;
                production/fail-ppc-in-root) expected='carries the PPC badge' ;;
                production/fail-second-ppc-caller) expected='unauthorized PPC cap to Root' ;;
                production/fail-fault-badge) expected='no fault-badged ep_root cap' ;;
                production/fail-status-write | production/fail-spec-write) expected='maps .* with perms' ;;
                production/fail-alias-attribute) expected='sets a cache attribute' ;;
                production/fail-vaddr) expected='maps root_status at' ;;
                fallback/fail-peer-write-map) expected='fallback_peer must map only root_status, read-only' ;;
                fallback/fail-peer-ppc) expected='fallback_peer holds 2 signaling caps' ;;
                fallback/fail-timer-inject-on-beam) expected='beam_server still holds the timer fault channel' ;;
                nomap/fail-nomap-control-map) expected='nomap SDF still declares or maps a control page' ;;
                pool/fail-pool-tcb-missing) expected="cnode_root slot [0-9]+ holds 'nothing', not tcb_worker3" ;;
                pool/fail-pool-wrong-id) expected='worker3 has id 40 in the SDF, 9 in the ABI' ;;
                pool/fail-pool-identity-rw) expected="worker0 maps worker0_identity with perms 'rw'" ;;
                *) echo "restart-topology-negative: unexpected fixture $mode/$case_dir" >&2; exit 1 ;;
              esac
              if ! grep -Eq "$expected" "$TMPDIR/err"; then
                echo "restart-topology-negative: $mode/$(basename "$case_dir") failed for the wrong reason:" >&2
                cat "$TMPDIR/err" >&2
                exit 1
              fi
            done
          }

          negative production ${config.packages.default}/report.txt ${config.packages.sdf}/system.sdf
          negative fallback ${config.packages.fallback-image}/report.txt ${config.packages.sdf-fallback}/system.sdf
          negative nomap ${config.packages.fallback-nomap-image}/report.txt ${config.packages.sdf-nomap}/system.sdf
          negative pool ${config.packages.pool-image}/report.txt ${config.packages.sdf-pool}/system.sdf
          touch $out
        '';

        # The product's artifact reference, with no test facts in it. The JSON
        # is generated during the build and its fingerprint is updated only
        # after reviewing changes to the captured facts.
        phase-zero-baseline = pkgs.runCommand "chrysopolis-phase-zero-baseline" { } ''
          cd ${config.packages.phase-zero-baseline-current}
          sha256sum -c ${../baselines/phase-zero/expected.sha256}
          cp ${config.packages.phase-zero-baseline-current}/baseline.json $out
        '';
      });
    };
}

# tools/testbed: runs scenarios against the Nix-built images under QEMU.
# Python dependencies come only from the pinned nixpkgs.
{
  perSystem =
    { pkgs, config, ... }:
    let
      python = pkgs.python3;
      lib = pkgs.lib;

      # Probe modules the shell loads, derived from the directories as the
      # NixOS-driver checks derive them. chryso_test loads the rest.
      erlModules =
        dir:
        map (lib.removeSuffix ".erl") (
          lib.filter (lib.hasSuffix ".erl") (builtins.attrNames (builtins.readDir dir))
        );
      testModules =
        lib.filter (m: m != "chryso_test") (erlModules ../tests) ++ erlModules ../apps/chryso_core/src;

      images = [
        "default"
        "test-image"
        "restart-image"
        "budget-decay-image"
        "cothread-probe-image"
        "lifecycle-failure-image"
        "spec-commit-image"
        "command-image"
        "orch-image"
        "orch-image-nc"
        "fallback-image"
        "fallback-nomap-image"
        "arena-zero-image"
        "clock-measure-image"
        "arena-dump-image"
        "arena-mcs0-image"
        "arena-sbc-image"
        "arena-bump-image"
        "pool-image"
        "pool-image-nc"
        "pool-request-image-nc"
        "pool-quiet-image"
        "pool-crash-image"
      ];

      manifest = pkgs.writeText "testbed-manifest.json" (
        builtins.toJSON {
          images = lib.genAttrs images (name: "${config.packages.${name}}");
          disk = "${config.packages.disk}";
          disks = {
            nc-gone = "${config.packages.disk-nc-gone}";
            nc-twice = "${config.packages.disk-nc-twice}";
            nc-early-ready = "${config.packages.disk-nc-early-ready}";
            nc-drain-fence-only = "${config.packages.disk-nc-drain-fence-only}";
            nc-settle-skip = "${config.packages.disk-nc-settle-skip}";
            nc-reset-no-adopt = "${config.packages.disk-nc-reset-no-adopt}";
            nc-hang-ignored = "${config.packages.disk-nc-hang-ignored}";
          };
          abi = "${../interfaces/generated/system-abi.json}";
          qemu = "${pkgs.qemu}/bin/qemu-system-aarch64";
          qemu_img = "${pkgs.qemu}/bin/qemu-img";
          test_modules = testModules;
          fallback_bound_us =
            (builtins.fromJSON (builtins.readFile ../baselines/fallback/latency.json)).bound_us;
        }
      );

      runner = python.withPackages (_: [ config.packages.testbed ]);

      # The interpreter testbed-unit runs: the testbed's dependencies plus its
      # test and lint tools. The dev shell puts the same one on PATH, so a bare
      # `python3 -m pytest` in tools/testbed runs as the gate does.
      testPython = python.withPackages (p: [
        p.pytest
        p.pytest-xdist
        p.hypothesis
        p.hypothesis-jsonschema
        p.pytest-asyncio
        p.pydantic
        p.qemu-qmp
        p.typer
        p.mypy
        p.pyfatfs
        p.python-statemachine
        p.structlog
      ]);

      # One derivation per group. Scenarios run concurrently up to the build's
      # cores. Reports land in the build directory first, so a failed run
      # kept with --keep-failed still has its consoles. Then they move to $out.
      # fsck.fat checks the crash states the crash smokes replay.
      group =
        name:
        pkgs.runCommand "chrysopolis-testbed-${name}"
          {
            nativeBuildInputs = [
              runner
              pkgs.dosfstools
            ];
          }
          ''
            jobs=''${NIX_BUILD_CORES:-1}
            [ "$jobs" -gt 0 ] || jobs=$(nproc)
            reports="$NIX_BUILD_TOP/reports"
            chryso-testbed run --manifest ${manifest} --group ${name} --out "$reports" --jobs "$jobs"
            cp -r "$reports" $out
          '';
      # Lint, strict types and tests. The Python reader must match every
      # Erlang vector.
      unit = pkgs.stdenvNoCC.mkDerivation {
        name = "chrysopolis-testbed-unit";
        src = pkgs.lib.fileset.toSource {
          root = ../tools/testbed;
          fileset = pkgs.lib.fileset.unions [
            ../tools/testbed/pyproject.toml
            ../tools/testbed/src
            ../tools/testbed/tests
            ../tools/testbed/fuzz
          ];
        };
        nativeBuildInputs = [
          testPython
          pkgs.ruff
          # Build FAT32 volumes for the layout reader's oracle.
          pkgs.dosfstools
          pkgs.mtools
        ];
        dontConfigure = true;
        dontInstall = true;
        env.CHRYSO_FRAME_VECTORS = "${config.packages.frame-vectors}";
        env.CHRYSO_CONDITION_VECTORS = "${config.packages.condition-vectors}";
        env.CHRYSO_SLOT_VECTORS = "${config.packages.slot-vectors}";
        env.CHRYSO_LIVE_VECTORS = "${config.packages.live-vectors}";
        buildPhase = ''
          runHook preBuild
          export HOME=$TMPDIR PYTHONPATH=$PWD/src
          ruff check --no-cache .
          ruff format --check --no-cache .
          mypy --cache-dir=$TMPDIR/mypy
          python -m pytest -n "$NIX_BUILD_CORES" --hypothesis-profile=gate
          touch $out
          runHook postBuild
        '';
      };

      # A vectors package: the named core modules and the writer, compiled
      # deterministically, written twice (the second time under another
      # umask and time zone) and compared, so nondeterminism fails the build.
      vectors =
        {
          name,
          modules,
          writer,
        }:
        pkgs.stdenvNoCC.mkDerivation {
          name = "chrysopolis-${name}-vectors";
          src = lib.fileset.toSource {
            root = ../apps/chryso_core;
            fileset = lib.fileset.unions (
              map (m: ../apps/chryso_core/src + "/${m}.erl") modules
              ++ [ (../apps/chryso_core/test + "/${writer}.erl") ]
            );
          };
          nativeBuildInputs = [ pkgs.beamPackages.erlang ];
          dontConfigure = true;
          buildPhase = ''
            runHook preBuild
            mkdir ebin first second
            erlc -o ebin +deterministic +warnings_as_errors src/*.erl test/${writer}.erl
            erl -noshell -pa ebin -eval 'ok = ${writer}:write("first"), halt().'
            (cd second && umask 077 && TZ=Pacific/Kiritimati \
              erl -noshell -pa ../ebin -eval 'ok = ${writer}:write("."), halt().')
            diff -r first second
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            cp -r first $out
            runHook postInstall
          '';
        };
    in
    {
      packages.testbed-manifest = manifest;
      packages.testbed-python = testPython;

      # nix run .#testbed -- shell test-image, or -- run -k <scenario>.
      apps.testbed = {
        type = "app";
        program = lib.getExe (
          pkgs.writeShellApplication {
            name = "chryso-testbed";
            runtimeInputs = [
              runner
              pkgs.dosfstools
            ];
            text = ''
              export CHRYSO_TESTBED_MANIFEST=''${CHRYSO_TESTBED_MANIFEST:-${manifest}}
              exec chryso-testbed "$@"
            '';
          }
        );
      };

      # nix run .#testbed-fuzz: Hypothesis draws blkdebug plans and boots the
      # image once per example. On demand only, since each example is a boot.
      apps.testbed-fuzz = {
        type = "app";
        program = lib.getExe (
          pkgs.writeShellApplication {
            name = "chryso-testbed-fuzz";
            # fsck.fat checks the crash images the fuzz replays.
            runtimeInputs = [
              pkgs.dosfstools
              (python.withPackages (p: [
                config.packages.testbed
                p.pytest
                p.pytest-asyncio
                p.hypothesis
                p.hypothesis-jsonschema
              ]))
            ];
            text = ''
              export CHRYSO_TESTBED_MANIFEST=''${CHRYSO_TESTBED_MANIFEST:-${manifest}}
              # CHRYSO_FUZZ_WORKERS=N runs N pytest workers in parallel (chryso_testbed.swarm).
              exec python -m chryso_testbed.swarm -p no:cacheprovider -p chryso_testbed.fuzzing --rootdir . ${../tools/testbed/fuzz} "$@"
            '';
          }
        );
      };

      checks = {
        testbed-unit = unit;
      }
      // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        testbed-boot = group "boot";
        testbed-restart = group "restart";
        testbed-orch = group "orch";
      };

      packages.testbed = python.pkgs.buildPythonPackage {
        pname = "chryso-testbed";
        version = "0.1.0";
        pyproject = true;
        src = pkgs.lib.fileset.toSource {
          root = ../tools/testbed;
          fileset = pkgs.lib.fileset.unions [
            ../tools/testbed/pyproject.toml
            ../tools/testbed/src
          ];
        };
        build-system = [ python.pkgs.setuptools ];
        dependencies = [
          python.pkgs.pydantic
          python.pkgs.pyfatfs
          python.pkgs.python-statemachine
          python.pkgs.qemu-qmp
          python.pkgs.structlog
          python.pkgs.typer
        ];
        pythonImportsCheck = [ "chryso_testbed" ];
      };

      # Driver conditions from apps/chryso_core's classifier, for the fault
      # model's table. Generated twice and compared, as the frame vectors.
      packages.condition-vectors = pkgs.stdenvNoCC.mkDerivation {
        name = "chrysopolis-condition-vectors";
        src = pkgs.lib.fileset.toSource {
          root = ../apps/chryso_core;
          fileset = pkgs.lib.fileset.unions [
            ../apps/chryso_core/src/chryso_condition.erl
            ../apps/chryso_core/src/chryso_observe.erl
            ../apps/chryso_core/src/chryso_stamp.erl
            ../apps/chryso_core/test/chryso_condition_vectors.erl
          ];
        };
        nativeBuildInputs = [ pkgs.beamPackages.erlang ];
        dontConfigure = true;
        buildPhase = ''
          runHook preBuild
          mkdir ebin first second
          erlc -o ebin +deterministic +warnings_as_errors \
            src/chryso_stamp.erl src/chryso_observe.erl src/chryso_condition.erl \
            test/chryso_condition_vectors.erl
          erl -noshell -pa ebin -eval 'ok = chryso_condition_vectors:write("first"), halt().'
          (cd second && umask 077 && TZ=Pacific/Kiritimati \
            erl -noshell -pa ../ebin -eval 'ok = chryso_condition_vectors:write("."), halt().')
          diff -r first second
          runHook postBuild
        '';
        installPhase = ''
          runHook preInstall
          cp -r first $out
          runHook postInstall
        '';
      };

      # Slot conditions from chryso_slot_observe, as chryso_pool_page prints
      # them, for pool.derive. Generated twice and compared.
      packages.slot-vectors = vectors {
        name = "slot";
        modules = [ "chryso_slot_observe" ];
        writer = "chryso_slot_vectors";
      };

      # Seeded chryso_heartbeat traces with the report after every step, for
      # pool.live_reports. Generated twice and compared.
      packages.live-vectors = vectors {
        name = "live";
        modules = [ "chryso_heartbeat" ];
        writer = "chryso_live_vectors";
      };

      # Console-frame vectors from the Erlang reader. Generated twice and
      # compared, so nondeterminism fails the build.
      packages.frame-vectors = pkgs.stdenvNoCC.mkDerivation {
        name = "chrysopolis-frame-vectors";
        src = pkgs.lib.fileset.toSource {
          root = ../apps/chryso_core;
          fileset = pkgs.lib.fileset.unions [
            ../apps/chryso_core/src/chryso_frame.erl
            ../apps/chryso_core/test/chryso_frame_vectors.erl
          ];
        };
        nativeBuildInputs = [ pkgs.beamPackages.erlang ];
        dontConfigure = true;
        buildPhase = ''
          runHook preBuild
          mkdir ebin first second
          erlc -o ebin +deterministic +warnings_as_errors \
            src/chryso_frame.erl test/chryso_frame_vectors.erl
          erl -noshell -pa ebin -eval 'ok = chryso_frame_vectors:write("first"), halt().'
          # Second run from another directory, time zone and umask.
          (cd second && umask 077 && TZ=Pacific/Kiritimati \
            erl -noshell -pa ../ebin -eval 'ok = chryso_frame_vectors:write("."), halt().')
          diff -r first second
          runHook postBuild
        '';
        installPhase = ''
          runHook preInstall
          cp -r first $out
          runHook postInstall
        '';
      };

    };
}

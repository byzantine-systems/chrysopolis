# Developer surface: the treefmt config (nix fmt + the formatting flake
# check) and the devenv shell with the run-sel4 helper.
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      inputs',
      config,
      chryso,
      ...
    }:
    {
      # nix fmt + nix flake check (auto-wired by flakeModule)
      treefmt = {
        projectRootFile = "flake.nix";
        # tcp.c is vendored from LionsOS lib/sock/tcp.c with local patches;
        # keep upstream's formatting so the diff stays upstreamable.
        settings.global.excludes = [ "src/pd/beam/io/tcp.c" ];
        programs.clang-format.enable = true;
        programs.erlfmt.enable = true;
        programs.nixfmt.enable = true;
        programs.ruff-check.enable = true;
        programs.ruff-format.enable = true;
        programs.zig = {
          enable = true;
          package = chryso.zig;
        };
      };

      devenv.shells.default = {
        devenv.root =
          let
            r = builtins.getEnv "PWD";
          in
          if r != "" then r else builtins.toString ../.;

        packages = with pkgs; [
          erlfmt
          erlang-language-platform
          gnumake
          qemu
          cpio
          # The testbed's interpreter, as testbed-unit has it (pytest,
          # Hypothesis, mypy and the testbed's dependencies).
          config.packages.testbed-python
          # cross-gcc for poking at the PD build by hand
          chryso.targetPkgs.stdenv.cc
        ];

        env = {
          MICROKIT_SDK = "${chryso.microkitSdk}";
          MICROKIT_BOARD = chryso.microkitBoard;
          MICROKIT_CONFIG = chryso.microkitConfig;
          LIONSOS_SRC = "${inputs.lionsos}";
        };

        languages.c = {
          enable = true;
        };

        languages.erlang = {
          enable = true;
        };

        # The build's compiler and its ZLS, not nixpkgs' default Zig.
        languages.zig = {
          enable = true;
          package = chryso.zig;
          lsp.package = inputs'.zig2nix.packages."zls-0_15_2";
        };

        scripts.run-sel4.exec = ''
          set -e
          # The interactive Erlang shell lives in the ERTS-linked image
          # (.#test-image); the default package is a bring-up image with no
          # liberts.a. Build test-image into its own out-link so a stray
          # `nix build` (default package) can't shadow it, and let $1
          # override with an explicit image path.
          if [ -n "''${1:-}" ]; then
            img="$1"
          else
            nix build .#test-image --out-link result-test
            img="result-test/sel4-beam.img"
          fi
          # The FAT volume mounts read-write (ERTS opens /dev/null; the
          # filesystem must accept writes). The store image is read-only, so
          # keep a writable working copy that persists across reboots.
          disk="''${CHRYSO_DISK:-./chrysopolis-disk.img}"
          if [ ! -f "$disk" ]; then
            cp --no-preserve=mode ${config.packages.disk} "$disk"
          fi
          exec qemu-system-aarch64 \
            -machine virt,virtualization=on \
            -cpu cortex-a53 \
            -m size=2G \
            -serial mon:stdio \
            -nographic \
            -device loader,file="$img",addr=0x70000000,cpu-num=0 \
            -global virtio-mmio.force-legacy=false \
            -drive file="$disk",if=none,format=raw,id=hd \
            -device virtio-blk-device,drive=hd,bus=virtio-mmio-bus.1 \
            -device virtio-net-device,netdev=net0,bus=virtio-mmio-bus.0 \
            -netdev user,id=net0,hostfwd=tcp::8080-:8080
        '';

        # rebar3 in the orchestrator umbrella (apps/), the one local path: it
        # rebuilds the generated codec and the C units' traces first (a cache
        # hit when nothing changed), so rebar3 never runs against an old store
        # path. Arguments go to rebar3.
        scripts.chryso-rebar3.exec = ''
          set -e
          generated=$(nix build --no-link --print-out-paths "$DEVENV_ROOT#orchestrator-abi")
          root=$(nix build --no-link --print-out-paths "$DEVENV_ROOT#root-traces")
          journal=$(nix build --no-link --print-out-paths "$DEVENV_ROOT#journal-traces")
          liveness=$(nix build --no-link --print-out-paths "$DEVENV_ROOT#liveness-traces")
          cd "$DEVENV_ROOT/apps"
          CHRYSO_ABI_GENERATED="$generated" CHRYSO_ROOT_TRACES="$root" \
            CHRYSO_JOURNAL_TRACES="$journal" CHRYSO_LIVENESS_TRACES="$liveness" \
            exec rebar3 "$@"
        '';

        enterShell = ''
          # The generated orchestrator_abi.hrl the probes in tests/ include, so a
          # bare `rebar3 compile` at the root works (rebar.config.script). A cache
          # hit when the ABI is unchanged. A failed build only warns.
          if generated=$(nix build --no-link --print-out-paths "$DEVENV_ROOT#orchestrator-abi" 2>/dev/null); then
            export CHRYSO_ABI_GENERATED="$generated"
          else
            echo "warning: orchestrator-abi did not build; CHRYSO_ABI_GENERATED is unset" >&2
          fi
          echo "========================================================="
          echo " Chrysopolis: BEAM on seL4 Microkit ${chryso.microkitVersion}"
          echo " MICROKIT_SDK=$MICROKIT_SDK"
          echo " Execute 'run-sel4' to boot the synthesized image in QEMU"
          echo "========================================================="
        '';
      };
    };
}

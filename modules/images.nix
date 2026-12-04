# System assembly:
#   packages.sdf
#     - The generated Microkit system description + per-PD config
#       blobs (gen-sdf, tools/sdf).
#   packages.disk
#     - The FAT disk image the fs_server serves to ERTS.
#   packages.default
#     - The bring-up image (console + clock + heap, no ERTS).
#   packages.test-image
#     - the ERTS-linked image (erl_start handoff).
#   packages.cothread-probe-image
#     - diagnostic bring-up image with native pthread checks.
#   packages.budget-decay-image
#     - restart topology with a test Root that enables timed fault budgets.
#   packages.spec-commit-image
#     - the ERTS image with the spec commit fixture that drives Root's
#       spec consumer across a BEAM restart.
#   packages.command-image
#     - the ERTS image with the command fixture that drives Root's PPC
#       commands before ERTS starts.
#   packages.orch-image, packages.orch-image-nc
#     - the ERTS image booting the orchestrator release, and the same with a
#       boot config version the C refuses.
#   packages.fallback-image
#     - the restart topology plus the fallback peer and the spec fixture
#       (BEAM budget 1), so the BEAM can be made gone and driver recovery
#       checked without it.
#   packages.fallback-nomap-image
#     - the restart topology with root_status and orchestrator_spec unmapped.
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
      inherit (runtimeAbi) config_sections;
      drivers = runtimeAbi.drivers;

      # Generate the Microkit system description with sdfgen instead
      # of hand-writing it. The generator (tools/sdf) builds the topology
      # with the LionsOS sdfgen Zig library and renders system.sdf, so
      # adding PDs/regions/channels later is a code change, not XML
      # surgery. zig-overlay supplies the toolchain, the locked sdfgen
      # input supplies the library.
      # Built with zig2nix's canned builder: it reads tools/sdf's
      # build.zig.zon + committed build.zig.zon2json-lock and fetches the
      # sdfgen/dtb/sddf Zig packages through Nix, so `zig build` runs
      # offline. A host tool (we run it at build time to emit the SDF).
      # abiFresh orders it after abi-stale, so the SDF never builds from a stale
      # system JSON.
      sdfToolSource =
        pkgs.runCommand "chrysopolis-sdf-tool-source"
          {
            abiFresh = config.checks.abi-stale;
          }
          ''
            mkdir -p $out
            cp -r ${../tools/sdf}/. $out/
            cp ${../interfaces/system_abi.zig} $out/system_abi.zig
            cp ${../interfaces/generated/system-abi.json} $out/system-abi.json
          '';
      zigSdfTool = chryso.zigEnv.package { src = sdfToolSource; };

      # One profile's system description, under the derivation name it has
      # always had.
      sdfNames = {
        production = "chrysopolis-system-sdf";
        restart = "chrysopolis-system-sdf-restart";
        fallback = "chrysopolis-system-sdf-fallback";
        nomap = "chrysopolis-system-sdf-nomap";
        pool = "chrysopolis-system-sdf-pool";
      };
      runGenSdf = tool: profile: out: ''
        ${tool}/bin/gen-sdf \
          ${config.packages.lions-stack}/${chryso.microkitBoard}.dtb \
          ${config.packages.lionsos-src}/dep/sddf \
          ${out} \
          --profile ${profile}
      '';
      mkSdfTestTool =
        plant:
        chryso.zigEnv.package {
          src = sdfToolSource;
          zigBuildFlags = [
            "-Doptimize=ReleaseSafe"
            "-Dcapacity-test=${plant}"
          ];
        };
      mkSdf =
        profile:
        pkgs.runCommand sdfNames.${profile} { } ''
          mkdir -p $out
          ${runGenSdf zigSdfTool profile "$out"}
        '';

      # What each profile stages beside its SDF: the crasher, the beam_server
      # -> Root debug channel ids, and the fallback peer. An image names only
      # its profile, so the SDF, the staged ELFs and the patched channel ids
      # cannot disagree (LionsOS needs each optional feature in three places,
      # and a missed one fails at boot). check-image.py holds the result to
      # the affordances gen-sdf wrote into capacity.json.
      imageProfiles =
        let
          table = {
            production = {
              sdf = config.packages.sdf;
              crasher = false;
              restartDebug = false;
              fallbackPeer = false;
              pool = false;
            };
            restart = {
              sdf = config.packages.sdf-restart;
              crasher = true;
              restartDebug = true;
              fallbackPeer = false;
              pool = false;
            };
            fallback = {
              sdf = config.packages.sdf-fallback;
              crasher = false;
              restartDebug = true;
              fallbackPeer = true;
              pool = false;
            };
            nomap = {
              sdf = config.packages.sdf-nomap;
              crasher = false;
              restartDebug = true;
              fallbackPeer = false;
              pool = false;
            };
            # Production plus the 16 worker slots: worker.elf staged once, which
            # the Microkit tool instantiates as every worker<k> PD.
            pool = {
              sdf = config.packages.sdf-pool;
              crasher = false;
              restartDebug = false;
              fallbackPeer = false;
              pool = true;
            };
          };
        in
        assert pkgs.lib.assertMsg (
          builtins.attrNames table == builtins.attrNames sdfNames
        ) "imageProfiles and sdfNames must name the same profiles";
        table;

      # Which gen-sdf config blob lands in which ELF section, as data rather
      # than as twenty near-identical shell lines. The objcopy loop below is
      # generated from the typed system ABI, which keeps the mapping readable and
      # makes an addition one manifest edit.
      #
      # Worth knowing when this list changes: sdfgen writes the blob and an
      # sDDF/LionsOS C header declares the struct the PD reads it into. If they
      # disagree, a blob LARGER than its section is a hard objcopy error (that
      # is how the sdfgen 0.35.0 bump surfaced: net_virt_rx grew 3168 -> 27744
      # while the consuming sDDF was still at the old pin), but a smaller or
      # merely reordered one would normally be silent. mkSel4Image therefore
      # also requires every blob and target section to have the exact same
      # size. Keeping sdfgen, sDDF and LionsOS on mutually compatible pins is
      # still required because equal sizes cannot detect reordered fields.
      #
      # `elf` is the name in build/, so "beam_server.elf" is whichever ELF the
      # mkSel4Image caller passed as beamElf (beam_server for the ERTS image,
      # beam_test for bring-up).
      configSections =
        assert runtimeAbi.version == 1;
        assert builtins.length drivers == 4;
        assert runtimeAbi.microkit.id_count == 62;
        config_sections;

      # Patch bytes into one of beam_server.elf's config sections. `emit` is
      # shell that appends the blob to $blob, and `owner` names the writer in
      # the image's section record. The section's absence, size, alignment, a
      # blob of the wrong length or a lost write fails the image rather than
      # leaving the feature silently off.
      patchSection =
        {
          owner,
          section,
          size,
          align,
          emit,
        }:
        let
          blob = "${builtins.substring 1 64 section}.bin";
        in
        ''
          blob=${blob}
          : > $blob
          ${emit}
          if [ "$(stat -c %s $blob)" -ne ${toString size} ]; then
            echo "patch: ${section} blob is $(stat -c %s $blob) bytes, expected ${toString size}" >&2
            exit 1
          fi
          patch_section ${owner} beam_server.elf ${section} $blob ${toString align}
        '';

      # A beam_test-only fixture's enabling magic in its 8-byte section.
      patchFixture =
        {
          owner,
          section,
          magic,
        }:
        patchSection {
          inherit owner section;
          size = 8;
          align = 8;
          emit = "emit_u64 $blob ${magic}";
        };

      # The boot profile (src/pd/beam/payload/runtime_boot_select.h): the magic
      # as text, the very bytes the C compares, then version, profile and
      # safe_below as little-endian u32, then 12 zero bytes.
      bootProfiles = {
        start = 0;
        orch = 1;
      };
      patchOrchBoot =
        {
          profile,
          safeBelow,
          version ? 1,
        }:
        patchSection {
          owner = "fixture:orch_boot";
          section = ".orchestrator_boot_config";
          size = 32;
          align = 8;
          emit = ''
            printf 'ORCHBOOT' >> $blob
            emit_u32 $blob ${toString version}
            emit_u32 $blob ${toString bootProfiles.${profile}}
            emit_u32 $blob ${toString safeBelow}
            head -c 12 /dev/zero >> $blob
          '';
        };

      # Extra ERTS flags (src/pd/beam/payload/runtime_erts_args.h), as an
      # attrset of ErtsFlag tags such as { mm_mcs = 0; }. The bytes come from
      # the ABI tool, which writes the canonical record and refuses anything
      # beam_server would refuse, so no layout is written here by hand.
      patchErtsArgs =
        flags:
        patchSection {
          owner = "fixture:erts_args";
          section = ".erts_args_config";
          size = 128;
          align = 8;
          emit = "${config.packages.abi-tool}/bin/gen-orchestrator-abi erts-args $blob ${
            pkgs.lib.concatStringsSep " " (
              pkgs.lib.mapAttrsToList (flag: value: "${flag}=${toString value}") flags
            )
          }";
        };

      # The image's ELFs, staged and patched: gather every PD ELF into build/,
      # embed the per-PD config blobs the metaprogram emitted into the
      # matching ELF sections (the LionsOS examples' objcopy step), patch the
      # restart entries, the profile's channel ids and any test fixture, then
      # hold every patched section to an independent source
      # (check-image.py sections), writing $stage_out/image.json. beamElf is
      # copied in as beam_server.elf (the name the generated SDF uses), so the
      # same topology serves both the bring-up and ERTS-linked PDs.
      #
      # Every write goes through patch_section, which reads the section back
      # and records its owner. `plant` is for image-gates-negative only: one
      # deliberate assembly mistake, which the section laws must name.
      defaultRootElf = "${config.packages.beam-zig}/bin/root.elf";
      stageElfs =
        plant:
        {
          imgName,
          beamElf,
          rootElf ? defaultRootElf,
          # The topology: production, or a test profile that adds affordances
          # (imageProfiles). Everything else about the image follows from it.
          profile ? "production",
          # Test-only config corruption applied after normal section injection.
          # Used to prove ReleaseFast rejects malformed blobs explicitly.
          corruptConfig ? null,
          # Enable the beam_test-only spec commit fixture
          # (src/pd/test_support/spec_fixture.c) by patching its magic.
          specFixture ? false,
          # Enable the beam_test-only PPC command fixture
          # (src/pd/test_support/command_fixture.c) by patching its magic.
          commandFixture ? false,
          # Patch the boot profile beam_server's selector reads, as
          # { profile = "orch"; safeBelow = N; } (version for negative controls).
          # null leaves the section zero, so the BEAM boots start.boot.
          orchBoot ? null,
          # Extra ERTS flags for one measurement arm, as { mm_mcs = 0; }. Test
          # images only, and exactly one flag, so each arm changes one variable.
          ertsArgs ? null,
          # The beam_test-only arena fixture (src/pd/test_support/arena_fixture.c):
          # "zero" runs the calloc zero probe, "dump" turns crash dumps back on
          # for the out-of-memory negative control. null leaves it off.
          arenaFixture ? null,
          # Enable the beam_test-only pool readiness fixture
          # (src/pd/test_support/pool_fixture.c) by patching its magic.
          poolFixture ? false,
          # Enable the beam_test-only clock cost fixture
          # (src/pd/test_support/clock_fixture.c) by patching its magic. Any
          # profile: the timer PPC it times is in every topology.
          clockFixture ? false,
          # Stage this worker.elf in place of beam-zig's, for the negative
          # control built without the worker's slot check. null stages the
          # shipped one.
          workerElf ? null,
        }:
        assert pkgs.lib.assertMsg (
          (poolFixture || workerElf != null) -> profile == "pool"
        ) "${imgName}: poolFixture and workerElf are for the pool profile only";
        assert pkgs.lib.assertMsg (
          poolFixture -> pkgs.lib.hasSuffix "/beam_test.elf" beamElf
        ) "${imgName}: poolFixture is for test images (beam_test.elf) only";
        assert pkgs.lib.assertMsg (
          clockFixture -> pkgs.lib.hasSuffix "/beam_test.elf" beamElf
        ) "${imgName}: clockFixture is for test images (beam_test.elf) only";
        assert pkgs.lib.assertMsg (
          (ertsArgs != null || arenaFixture != null) -> pkgs.lib.hasSuffix "/beam_test.elf" beamElf
        ) "${imgName}: ertsArgs and arenaFixture are for test images (beam_test.elf) only";
        assert pkgs.lib.assertMsg (
          ertsArgs == null || builtins.length (builtins.attrNames ertsArgs) == 1
        ) "${imgName}: an arm sets exactly one ERTS flag";
        assert pkgs.lib.assertMsg (builtins.hasAttr profile imageProfiles)
          "${imgName}: unknown profile ${profile}, expected one of ${toString (builtins.attrNames imageProfiles)}";
        assert pkgs.lib.assertMsg (
          rootElf != defaultRootElf -> profile == "restart"
        ) "${imgName}: a test Root ELF is for the restart profile only";
        let
          p = imageProfiles.${profile};
          firstRow = builtins.head configSections;
          rows = if plant == "skip-row" then builtins.tail configSections else configSections;
          fixtures = builtins.toJSON {
            spec = specFixture;
            command = commandFixture;
            pool = poolFixture;
            clock = clockFixture;
            arena = arenaFixture;
            orch_boot =
              if orchBoot == null then
                null
              else
                {
                  inherit (orchBoot) profile safeBelow;
                  version = orchBoot.version or 1;
                };
            erts_args = ertsArgs;
            corrupt = if corruptConfig == null then null else { inherit (corruptConfig) elf section; };
          };
        in
        ''
          mkdir -p build
          cp ${beamElf} build/beam_server.elf
          ${pkgs.lib.optionalString p.crasher "cp ${config.packages.beam-zig}/bin/crasher.elf build/"}
          # Driver/virtualiser PDs from the root build.zig (beamZig), the
          # serial/timer client PDs (beam_server) come from beamElf above.
          cp ${rootElf} build/root.elf
          cp ${config.packages.beam-zig}/bin/serial_driver.elf \
             ${config.packages.beam-zig}/bin/timer_driver.elf \
             ${config.packages.beam-zig}/bin/serial_virt_tx.elf \
             ${config.packages.beam-zig}/bin/serial_virt_rx.elf \
             ${config.packages.beam-zig}/bin/blk_driver.elf \
             ${config.packages.beam-zig}/bin/blk_virt.elf \
             ${config.packages.beam-zig}/bin/eth_driver.elf \
             ${config.packages.beam-zig}/bin/net_virt_rx.elf \
             ${config.packages.beam-zig}/bin/net_virt_tx.elf \
             ${config.packages.beam-zig}/bin/net_copy.elf \
             ${config.packages.beam-zig}/bin/fat.elf build/
          ${pkgs.lib.optionalString p.fallbackPeer "cp ${config.packages.beam-zig}/bin/fallback_peer.elf build/"}
          ${pkgs.lib.optionalString p.pool "cp ${
            if workerElf == null then "${config.packages.beam-zig}/bin/${runtimeAbi.pool.elf}" else workerElf
          } build/${runtimeAbi.pool.elf}"}
          chmod -R u+w build
          # The input ELFs, for the check that no unowned section moved.
          cp -r build pristine
          : > sections.tsv

          cfg=${p.sdf}

          # Read a property relative to a named ELF section from readelf's
          # wide table. Relative columns avoid the variable-width [ N]
          # index at the start of each row.
          section_property() {
            llvm-readelf -SW "$1" | awk -v section="$2" -v offset="$3" '
              {
                for (i = 1; i <= NF; i++) {
                  if (!found && $i == section) {
                    print $(i + offset)
                    found = 1
                  }
                }
              }
              END { exit(found ? 0 : 1) }
            '
          }
          section_size() { section_property "$1" "$2" 4; }
          section_align() { section_property "$1" "$2" 9; }
          check_section_layout() {
            local elf=$1 section=$2 expected_size=$3 expected_align=$4
            local size_hex align
            if ! size_hex=$(section_size "$elf" "$section"); then
              echo "abi: $elf has no $section section" >&2
              exit 1
            fi
            align=$(section_align "$elf" "$section")
            if [ "$((0x$size_hex))" -ne "$expected_size" ]; then
              echo "abi: $elf $section is $((0x$size_hex)) bytes," \
                   "expected $expected_size" >&2
              exit 1
            fi
            if [ "$align" -ne "$expected_align" ]; then
              echo "abi: $elf $section alignment is $align," \
                   "expected $expected_align" >&2
              exit 1
            fi
          }
          # The one way a section is written: the blob must fill the
          # section exactly (and match its alignment when given), the write
          # is read back, and the owner is recorded for check-image.py.
          patch_section() {
            local owner=$1 name=$2 section=$3 blob=$4 align=''${5:-}
            local elf="build/$name" size_hex blob_size
            if ! size_hex=$(section_size "$elf" "$section"); then
              echo "abi: $elf has no $section section for $owner" >&2
              exit 1
            fi
            blob_size=$(stat -c %s "$blob")
            if [ "$((0x$size_hex))" -ne "$blob_size" ]; then
              echo "abi: $blob is $blob_size bytes but $elf $section is" \
                   "$((0x$size_hex)) bytes" >&2
              exit 1
            fi
            if [ -n "$align" ] && [ "$(section_align "$elf" "$section")" -ne "$align" ]; then
              echo "abi: $elf $section alignment is" \
                   "$(section_align "$elf" "$section"), expected $align" >&2
              exit 1
            fi
            llvm-objcopy --update-section "$section"="$blob" "$elf"
            llvm-objcopy --dump-section "$section"=patch.readback "$elf" patch.readback.elf
            if ! cmp -s "$blob" patch.readback; then
              echo "patch: $elf $section does not hold the patched bytes" >&2
              exit 1
            fi
            rm patch.readback patch.readback.elf
            printf '%s\t%s\t%s\n' "$owner" "$name" "$section" >> sections.tsv
          }
          oc() {
            local section=$1 blob=$2 elf=$3
            if [ ! -f "$cfg/$blob" ]; then
              echo "abi: generated config blob $blob is missing" >&2
              exit 1
            fi
            patch_section sdfgen "$elf" "$section" "$cfg/$blob"
          }

          # Restart entry points for the Root PD: the child ELF's e_entry
          # (== _start) is a property of the board's microkit.ld, not a
          # universal constant, so derive it from the linked child ELFs rather
          # than hardcoding it. Assert it is uniform across the restartable
          # children (they share microkit.ld, so it must be), then patch it
          # into root.elf's .restart_config section (src/pd/root/main.c reads it there).
          # Every child of root is checked, not just a representative pair:
          # root restarts them all to the same address, so a divergent entry
          # anywhere means a silent restart into garbage. beam_server is
          # included because it is a child of root too, and any extra staged
          # PD ELFs (the crasher) are children as well.
          entry_of() { llvm-readelf -h "build/$1" | sed -n 's/.*Entry point address: *//p'; }
          # First match only: a second line would turn the caller's $(( ))
          # into a syntax error rather than an obvious "ambiguous symbol".
          sym_of() {
            llvm-nm "build/$1" \
              | awk -v s="$2" '$3 == s && !found { print "0x" $1; found = 1 }
                               END { exit(found ? 0 : 1) }'
          }
          # Emit a value as an 8-byte little-endian blob, appended to $1.
          emit_u64() {
            local out=$1 v=$(( $2 )) i byte
            for i in 0 1 2 3 4 5 6 7; do
              byte=$(( (v >> (i * 8)) & 0xff ))
              printf "\\$(printf '%03o' "$byte")" >> "$out"
            done
          }
          emit_u32() {
            local out=$1 v=$(( $2 )) i byte
            for i in 0 1 2 3; do
              byte=$(( (v >> (i * 8)) & 0xff ))
              printf "\\$(printf '%03o' "$byte")" >> "$out"
            done
          }
          emit_u8() {
            local out=$1 v=$(( $2 ))
            printf "\\$(printf '%03o' "$v")" >> "$out"
          }

          ref_elf=serial_driver.elf
          se=$(entry_of "$ref_elf")
          for child in timer_driver.elf blk_driver.elf eth_driver.elf beam_server.elf \
                       ${pkgs.lib.optionalString p.crasher "crasher.elf"} \
                       ${pkgs.lib.optionalString p.pool runtimeAbi.pool.elf}; do
            ce=$(entry_of "$child")
            if [ "$se" != "$ce" ]; then
              echo "restart-entry: child ELF entry points differ" \
                   "($ref_elf=$se $child=$ce); the Root PD assumes a uniform" \
                   "per-board entry" >&2
              exit 1
            fi
          done

          # beam_server is resumed at its own _reset symbol, NOT at e_entry.
          # A Microkit restart re-zeroes no memory, and beam_server carries
          # tens of megabytes of ERTS/libc state that has to be pristine
          # before the emulator can boot again, so _reset restores its
          # writable segment first and only then enters the normal boot (see
          # src/pd/beam/restart/restart.c). Resolve the symbol rather than hardcoding
          # it: unlike _start it has no fixed address.
          if ! beam_reset=$(sym_of beam_server.elf _reset); then
            echo "restart-entry: beam_server.elf exports no _reset symbol;" \
                 "src/pd/beam/restart/restart.c must be linked into the beam glue" >&2
            exit 1
          fi

          # Capacity gate for the restart snapshot. restart.c copies
          # [__init_array_start, _bss) into the beam_snapshot region at first
          # boot; the region and the offsets within it are fixed constants
          # shared with tools/sdf/system.zig, so assert HERE that the ELF
          # actually linked still fits. Growing ERTS or libc past the region
          # then fails the build instead of corrupting memory at runtime.
          # Offsets mirror BEAM_DATA_OFF / BEAM_SNAPSHOT_SIZE in restart.c.
          snapshot_size=$((${toString runtimeAbi.memory.snapshot.size}))
          data_off=$((${toString runtimeAbi.memory.snapshot.data_offset}))
          data_capacity=$((snapshot_size - data_off))
          # Checked explicitly rather than left to fail inside the $(( ))
          # below: an unresolved symbol yields an empty string there, and
          # "syntax error in expression" says nothing about which linker
          # symbol microkit.ld stopped providing.
          for sym in __init_array_start _bss; do
            sym_of beam_server.elf "$sym" > /dev/null || {
              echo "restart-snapshot: beam_server.elf has no $sym symbol;" \
                   "src/pd/beam/restart/restart.c reads the writable-segment bounds" \
                   "from the board's microkit.ld" >&2
              exit 1
            }
          done
          seg_start=$(sym_of beam_server.elf __init_array_start)
          bss_start=$(sym_of beam_server.elf _bss)
          data_len=$(( bss_start - seg_start ))
          if [ "$data_len" -gt "$data_capacity" ]; then
            echo "restart-snapshot: beam_server's writable data is $data_len bytes," \
                 "which exceeds the $data_capacity byte snapshot data area;" \
                 "raise the snapshot size in interfaces/system_abi.zig" >&2
            exit 1
          fi
          echo "restart-snapshot: data=$data_len/$data_capacity bytes"

          # Layout gates for the restart mechanism, taken from the linked ELF
          # rather than trusted from the runtime's own constants. restart.c
          # checks the same layout again at boot before it writes anything;
          # these catch a bad link before an image exists at all.
          #
          # PT_LOAD rows as "vaddr memsz flags" in hex, flags squeezed so
          # "R E" reads RE. Relative to LOAD, like section_property above.
          load_segments() {
            llvm-readelf -lW "build/$1" | awk '
              $1 == "LOAD" {
                flags = ""
                for (i = 7; i < NF; i++) flags = flags $i
                print $3, $6, flags
              }
            '
          }
          if ! bss_end=$(sym_of beam_server.elf _bss_end); then
            echo "restart-layout: beam_server.elf has no _bss_end symbol" >&2
            exit 1
          fi
          if [ $(( bss_end - bss_start )) -gt 4294967295 ]; then
            echo "restart-layout: beam_server's .bss is $(( bss_end - bss_start ))" \
                 "bytes, past the 32-bit survivor record offsets" >&2
            exit 1
          fi

          reset_executable=0
          segment_writable=0
          loads=$(load_segments beam_server.elf)
          if [ -z "$loads" ]; then
            echo "restart-layout: beam_server.elf has no PT_LOAD segments" >&2
            exit 1
          fi
          while read -r load_start load_size load_flags; do
            load_end=$(( load_start + load_size ))
            case $load_flags in
              *E*)
                if [ $(( beam_reset >= load_start && beam_reset < load_end )) -eq 1 ]; then
                  reset_executable=1
                fi
                ;;
            esac
            case $load_flags in
              *W*)
                if [ $(( seg_start >= load_start && bss_end <= load_end )) -eq 1 ]; then
                  segment_writable=1
                fi
                ;;
            esac
            # The heap, snapshot and control windows are SDF maps, and the
            # exit-fault range must stay unmapped: none of them may land on
            # the ELF image. The control windows (root_status,
            # orchestrator_spec) are mapped into beam_server by the
            # generated topology, so an ELF segment over them would alias
            # code or data with a shared page.
            for range in \
              "heap ${toString runtimeAbi.memory.heap.vaddr} ${toString runtimeAbi.memory.heap.size}" \
              "snapshot ${toString runtimeAbi.memory.snapshot.vaddr} ${toString runtimeAbi.memory.snapshot.size}" \
              "control-status ${toString runtimeAbi.control.status.beam_vaddr} ${toString runtimeAbi.control.status.size}" \
              "control-spec ${toString runtimeAbi.control.spec.beam_vaddr} ${toString runtimeAbi.control.spec.size}" \
              "exit-fault ${toString runtimeAbi.restart.exit_fault_base} ${toString runtimeAbi.restart.exit_fault_size}"; do
              read -r range_name range_start range_size <<< "$range"
              if [ $(( range_start < load_end && load_start < range_start + range_size )) -eq 1 ]; then
                echo "restart-layout: beam_server.elf PT_LOAD $load_start+$load_size" \
                     "overlaps the $range_name range at $range_start" >&2
                exit 1
              fi
            done
          done <<< "$loads"
          if [ "$reset_executable" -ne 1 ]; then
            echo "restart-layout: _reset ($beam_reset) is not inside an" \
                 "executable PT_LOAD of beam_server.elf" >&2
            exit 1
          fi
          if [ "$segment_writable" -ne 1 ]; then
            echo "restart-layout: [__init_array_start, _bss_end) is not inside" \
                 "one writable PT_LOAD of beam_server.elf" >&2
            exit 1
          fi
          echo "restart-layout: _reset=$beam_reset executable," \
               "writable segment $seg_start..$bss_end"

          # Root's control windows (root_status rw, orchestrator_spec r)
          # are SDF maps at fixed ABI addresses; no root.elf segment may
          # cover them, or Root's image would alias its shared pages.
          root_loads=$(load_segments root.elf)
          if [ -z "$root_loads" ]; then
            echo "root-layout: root.elf has no PT_LOAD segments" >&2
            exit 1
          fi
          while read -r load_start load_size load_flags; do
            load_end=$(( load_start + load_size ))
            for range in \
              "control-status ${toString runtimeAbi.control.status.root_vaddr} ${toString runtimeAbi.control.status.size}" \
              "control-spec ${toString runtimeAbi.control.spec.root_vaddr} ${toString runtimeAbi.control.spec.size}"; do
              read -r range_name range_start range_size <<< "$range"
              if [ $(( range_start < load_end && load_start < range_start + range_size )) -eq 1 ]; then
                echo "root-layout: root.elf PT_LOAD $load_start+$load_size" \
                     "overlaps the $range_name range at $range_start" >&2
                exit 1
              fi
            done
          done <<< "$root_loads"

          : > restart_entry.bin
          emit_u64 restart_entry.bin "$se"          # shared child _start
          emit_u64 restart_entry.bin "$beam_reset"  # beam_server _reset
          emit_u64 restart_entry.bin "$((
            ${pkgs.lib.concatMapStrings (d: "(1 << ${toString d.child}) | ") drivers}
            (1 << ${toString runtimeAbi.children.beam}) |
            (${if p.crasher then "1" else "0"} << ${toString runtimeAbi.children.crasher}) |
            (${
              if p.pool then "((1 << ${toString runtimeAbi.pool.slots}) - 1)" else "0"
            } << ${toString runtimeAbi.pool.child_base})
          ))" # actual Root children in this image, every slot or none
          # Read back by patch_section: Root trusts these two words as the
          # only places it will ever resume a child.
          patch_section restart-entry root.elf ${runtimeAbi.restart.config_section} \
            restart_entry.bin ${toString runtimeAbi.restart.word_bytes}

          ${pkgs.lib.optionalString (p.restartDebug || plant == "foreign-profile") ''
            # Test-only /dev/pd-restart trigger: patch the beam_server-side
            # channel ids of the beam_server -> root debug channels
            # into beam_server.elf's .pd_restart_config (src/pd/beam/restart/runtime_pd_restart.c
            # reads them there). The first four bytes are healthy restart
            # channels in serial, timer, blk, eth order; the next four are
            # fault-injection channels in the same class order. This matches
            # BOTH the manifest-driven SDF channels and the
            # pd_restart_channels[][] array.
            #
            # The shim is compiled into every beam_server (production images
            # reuse the same ELF), so this patch is what ENABLES it: without
            # it the array keeps its 0xff "not wired" initialiser and
            # /dev/pd-restart reports ENOENT. That is why the ids live in data
            # rather than behind a build flag.
            : > pd_restart_channels.bin
            for ch in ${pkgs.lib.concatMapStringsSep " " (d: toString d.beam_debug_channel) drivers} \
                      ${
                        pkgs.lib.concatMapStringsSep " " (
                          d:
                          toString (
                            if p.fallbackPeer && d.name == "timer" then runtimeAbi.microkit.absent_id else d.beam_fault_channel
                          )
                        ) drivers
                      }; do
              emit_u8 pd_restart_channels.bin "$ch"
            done
            if [ "$(stat -c %s pd_restart_channels.bin)" -ne \
                 $((${toString runtimeAbi.restart.pd_modes} * ${toString (builtins.length drivers)})) ]; then
              echo "pd-restart: channel blob does not hold every mode of every driver" >&2
              exit 1
            fi
            patch_section profile:restart_debug beam_server.elf \
              ${runtimeAbi.restart.pd_config_section} pd_restart_channels.bin 1
          ''}
          # "SPECFIX1" and "CMDFIX01" little-endian, the values the
          # fixtures check. Both sections exist only in beam_test.elf.
          ${pkgs.lib.optionalString specFixture (patchFixture {
            owner = "fixture:spec";
            section = ".spec_fixture_config";
            magic = "0x3158494643455053";
          })}
          ${pkgs.lib.optionalString commandFixture (patchFixture {
            owner = "fixture:command";
            section = ".command_fixture_config";
            magic = "0x3130584946444d43";
          })}
          # "POOLFIX1" little-endian. The section exists only in beam_test.elf.
          ${pkgs.lib.optionalString poolFixture (patchFixture {
            owner = "fixture:pool";
            section = ".pool_fixture_config";
            magic = "0x315849464c4f4f50";
          })}
          # "CLOCKFX1" little-endian. The section exists only in beam_test.elf.
          ${pkgs.lib.optionalString clockFixture (patchFixture {
            owner = "fixture:clock";
            section = ".clock_fixture_config";
            magic = "0x3158464b434f4c43";
          })}
          ${pkgs.lib.optionalString (orchBoot != null) (patchOrchBoot orchBoot)}
          ${pkgs.lib.optionalString (ertsArgs != null) (patchErtsArgs ertsArgs)}
          # "ARENAFX1" or "ARENADMP" little-endian. The section exists only in
          # beam_test.elf.
          ${pkgs.lib.optionalString (arenaFixture != null) (patchFixture {
            owner = "fixture:arena";
            section = ".arena_fixture_config";
            magic =
              {
                zero = "0x315846414e455241";
                dump = "0x504d44414e455241";
              }
              .${arenaFixture};
          })}
          # Generated from the configSections list above.
          ${pkgs.lib.concatMapStringsSep "\n            " (c: "oc ${c.section} ${c.blob} ${c.elf}") rows}

          ${pkgs.lib.optionalString (corruptConfig != null) ''
            cp "$cfg/${corruptConfig.blob}" corrupt-config.bin
            chmod u+w corrupt-config.bin
            dd if=/dev/zero of=corrupt-config.bin bs=1 count=1 \
              conv=notrunc status=none
            patch_section corrupt-fixture ${corruptConfig.elf} ${corruptConfig.section} corrupt-config.bin
          ''}

          ${
            {
              null = "";
              skip-row = "";
              foreign-profile = "";
              twice = "oc ${firstRow.section} ${firstRow.blob} ${firstRow.elf}";
              stale = ''
                cp "$cfg/${firstRow.blob}" stale.bin
                chmod u+w stale.bin
                python3 -c 'import pathlib; p = pathlib.Path("stale.bin"); b = bytearray(p.read_bytes()); b[0] ^= 0xFF; p.write_bytes(b)'
                llvm-objcopy --update-section ${firstRow.section}=stale.bin build/${firstRow.elf}
              '';
              unrecorded = ''
                head -c 32 /dev/zero | tr '\0' '\1' > unrecorded.bin
                llvm-objcopy --update-section .orchestrator_boot_config=unrecorded.bin build/beam_server.elf
              '';
            }
            .${if plant == null then "null" else plant}
          }

          cp ${../nix/check-image.py} check-image.py
          cp ${../nix/capture-phase-zero-baseline.py} capture-phase-zero-baseline.py
          python3 ./check-image.py sections \
            --build build --pristine pristine --cfg "$cfg" \
            --abi ${../interfaces/generated/system-abi.json} \
            --record sections.tsv --profile ${profile} \
            --sdk-version ${chryso.microkitVersion} \
            --fixtures ${pkgs.lib.escapeShellArg fixtures} \
            ${
              pkgs.lib.optionalString (
                ertsArgs != null
              ) "--abi-tool ${config.packages.abi-tool}/bin/gen-orchestrator-abi"
            } \
            --out "$stage_out/image.json"
        '';

      # A bootable image: the staged ELFs, the Microkit tool, and the rendered
      # inputs beside the result (system.sdf, capacity.json, image.json). The
      # report gate (check-image.py report) then holds report.txt to
      # capacity.json: the frames it counts exactly, its declared kernel and
      # image figures as bounds, inside the SDK's memory, writing
      # capacity-measured.json. An image that fails either gate does not exist.
      mkSel4Image =
        args:
        let
          # stageElfs's formal arguments are the image's whole vocabulary. An
          # unknown name, such as an old topology flag, is refused here, where
          # tryEval can see it: a closed function's own error is not catchable.
          unknown = builtins.filter (name: !(builtins.functionArgs (stageElfs null) ? ${name})) (
            builtins.attrNames args
          );
          profile = args.profile or "production";
          cfg =
            (imageProfiles.${profile}
              or (throw "${args.imgName}: unknown profile ${profile}, expected one of ${toString (builtins.attrNames imageProfiles)}")
            ).sdf;
        in
        assert pkgs.lib.assertMsg (
          unknown == [ ]
        ) "${args.imgName}: unknown image arguments ${toString unknown}; the topology is the profile";
        pkgs.stdenvNoCC.mkDerivation {
          name = args.imgName;
          dontUnpack = true;
          nativeBuildInputs = [
            chryso.llvm.libllvm
            pkgs.python3
          ];
          passthru.chrysoProfile = profile;
          buildCommand = ''
            set -ex  # Exit on error, print commands
            mkdir -p $out
            stage_out=$out
            ${stageElfs null args}

            ${chryso.microkitSdk}/bin/microkit ${cfg}/system.sdf \
              --search-path build \
              --board ${chryso.microkitBoard} \
              --config ${chryso.microkitConfig} \
              -o $out/sel4-beam.img \
              -r $out/report.txt \
              --capdl-json $out/capdl.json

            cp ${cfg}/system.sdf ${cfg}/capacity.json $out/
            python3 ./check-image.py report \
              --report $out/report.txt --capacity ${cfg}/capacity.json \
              --image $out/sel4-beam.img --sizes ${chryso.boardDir}/object_sizes.json \
              --sdf ${cfg}/system.sdf --out $out/capacity-measured.json
            # The pool as the loader builds it (pool-writer to worker-elf). An image without a
            # pool passes; build/worker.elf exists only when one is staged.
            python3 ./check-image.py pool \
              --capdl $out/capdl.json --capacity ${cfg}/capacity.json \
              --abi ${../interfaces/generated/system-abi.json} \
              --board-dir ${chryso.boardDir} --worker build/${runtimeAbi.pool.elf}
          '';
        };

      # passthru.tests names the testbed groups that boot each image. This
      # metadata does not change an image's build inputs.
      withImageTests =
        image: names:
        image.overrideAttrs (old: {
          passthru =
            (old.passthru or { })
            // pkgs.lib.optionalAttrs pkgs.stdenv.isLinux {
              tests = builtins.listToAttrs (
                map (name: {
                  inherit name;
                  value = config.checks.${name};
                }) names
              );
            };
        });

      # orch.boot and orch.config: the orchestrator release, built by systools
      # from the same beams the disk carries (nix/orch-release.escript). Host
      # OTP is the OTP ERTS is cross-built from, so its kernel and stdlib are
      # the guest's.
      # orchConfig is the orchestrator's settings as an attrset, rendered with
      # builtins.toJSON and checked by the guest's own decoder and validate/1
      # inside the escript, so a bad setting fails this build. An empty set
      # passes no document, and orch.config is unchanged.
      mkOrchRelease =
        {
          core,
          orchestrator,
          orchConfig ? { },
        }:
        let
          document = pkgs.writeText "orch-config.json" (builtins.toJSON orchConfig);
          flag = pkgs.lib.optionalString (orchConfig != { }) "--orch-config ${document}";
        in
        pkgs.runCommand "chrysopolis-orch-release" { nativeBuildInputs = [ pkgs.beamPackages.erlang ]; } ''
          export HOME=$TMPDIR
          # The umbrella's relx declaration names what the orch role ships.
          escript ${../nix/orch-release.escript} ${flag} $out ${../apps/rebar.config} orch \
            ${config.packages.telemetry-modules} ${core} ${config.packages.abi-modules} ${orchestrator}
        '';

      # The FAT disk, as a function of the orchestrator's guest beams, so a
      # negative control can boot a mutated build on the same images.
      mkDisk =
        {
          name ? "chrysopolis-fat.img",
          core ? config.packages.core-modules,
          orchestrator ? config.packages.orchestrator-modules,
          orchConfig ? { },
        }:
        let
          otp = "${pkgs.beamPackages.erlang}/lib/erlang";
          release = mkOrchRelease { inherit core orchestrator orchConfig; };
        in
        pkgs.runCommand name
          {
            nativeBuildInputs = [
              pkgs.dosfstools
              pkgs.mtools
              pkgs.util-linux
            ];
          }
          ''
            otp=${otp}
            rel=$(ls $otp/releases | grep -E '^[0-9]+$' | head -1)
            # beam_server's boot table names /releases/${chryso.otpRelease}.
            if [ "$rel" != "${chryso.otpRelease}" ]; then
              echo "disk: OTP release $rel, beam_server boots ${chryso.otpRelease}" >&2
              exit 1
            fi

            # FAT stores local timestamps. Pin the clock, zone and generated
            # identifiers so identical derivations produce identical bytes.
            export SOURCE_DATE_EPOCH=315532800 TZ=UTC

            # Build a populated FAT32 partition image.
            part=part.fat
            # 4 KiB sectors and clusters, one sDDF transfer block each, so the
            # FAT server (built with FAT_SECTOR_SIZE=4096) never writes part of a
            # block. FAT32 needs 65525 clusters, hence 316 MiB.
            truncate -s 316M $part
            # One FAT: a crash between FatFs's two unordered copy writes would
            # leave them different, and FatFs only reads the first.
            mkfs.fat --invariant -F 32 -S 4096 -s 1 -f 1 -n CHRYSO $part
            sector=$(od -An -tu2 -j11 -N2 $part | tr -d ' ')
            fats=$(od -An -tu1 -j16 -N1 $part | tr -d ' ')
            if [ "$sector" != 4096 ] || [ "$fats" != 1 ]; then
              echo "disk: BPB_BytsPerSec $sector, BPB_NumFATs $fats, expected 4096 and 1" >&2
              exit 1
            fi
            # The fork's FatFs keeps its rename record in the last reserved
            # sector, clear of the boot sector, FSInfo and their backups at 0,
            # 1, 6 and 7. It must start zero, or a mount reads it as foreign.
            reserved=$(od -An -tu2 -j14 -N2 $part | tr -d ' ')
            if [ "$reserved" -lt 9 ]; then
              echo "disk: BPB_RsvdSecCnt $reserved, the rename record needs at least 9" >&2
              exit 1
            fi
            if ! cmp -s -n 4096 -i "$(((reserved - 1) * 4096)):0" "$part" /dev/zero; then
              echo "disk: reserved sector $((reserved - 1)), the rename record's, is not zero" >&2
              exit 1
            fi
            export MTOOLS_SKIP_CHECK=1

            mmd -i $part ::/dev ::/bin ::/lib ::/releases "::/releases/$rel"

            for app in $otp/lib/kernel-* $otp/lib/stdlib-*; do
              base=$(basename "$app")
              mmd -i $part "::/lib/$base" "::/lib/$base/ebin"
              mcopy -i $part "$app"/ebin/*.beam "::/lib/$base/ebin/"
            done

            # The console-driving test probes (tests/*.erl, built by rebar3 in
            # modules/beam.nix). Nothing ever starts this application: ERTS
            # boots -mode embedded and start_clean's path covers only kernel
            # and stdlib, so these beams are inert unless a test script asks
            # for them by name (load_test_modules in tools/testbed). They ride
            # the one shared disk rather than a test-only variant because,
            # unlike the debug-restart channels and crasher PD that
            # production-sdf-gate keeps out of the shipped topology, bytecode
            # nothing loads grants no capability to anything.
            #
            # Landed UNVERSIONED even though buildRebar3 emits the usual
            # <app>-<vsn> directory: the guest path is hard-coded in the
            # loader (code:add_patha) and in chryso_test itself, and a version
            # bump should not have to be chased through both.
            mmd -i $part ::/lib/chryso_test ::/lib/chryso_test/ebin
            mcopy -i $part \
              ${config.packages.test-modules}/lib/erlang/lib/chryso_test-*/ebin/* \
              ::/lib/chryso_test/ebin/

            # apps/chryso_core's pure model, for the probes' in-situ audit.
            # Inert for the same reason: only the test loader asks for it.
            mmd -i $part ::/lib/chryso_core ::/lib/chryso_core/ebin
            mcopy -i $part ${core}/ebin/* ::/lib/chryso_core/ebin/

            # apps/chryso_orchestrator and the codec it decodes Root with.
            # Nothing starts the application yet.
            mmd -i $part ::/lib/chryso_abi ::/lib/chryso_abi/ebin
            mcopy -i $part ${config.packages.abi-modules}/ebin/* ::/lib/chryso_abi/ebin/
            mmd -i $part ::/lib/chryso_orchestrator ::/lib/chryso_orchestrator/ebin
            mcopy -i $part ${orchestrator}/ebin/* ::/lib/chryso_orchestrator/ebin/
            # telemetry, the orchestrator's one runtime dependency.
            mmd -i $part ::/lib/telemetry ::/lib/telemetry/ebin
            mcopy -i $part ${config.packages.telemetry-modules}/ebin/* ::/lib/telemetry/ebin/

            # A large inert read target for blk-fault-smoke. Small BEAM files
            # can cross the virtio block path before the coordinated fault
            # worker gets scheduled, leaving no driver request to reconcile.
            # This file keeps the guest client read pending long enough for
            # the injected fault to land, and is never loaded or executed.
            truncate -s 16M fault-inflight.bin
            mcopy -i $part fault-inflight.bin ::/fault-inflight.bin

            # Boot script: the clean boot (kernel + stdlib) as start.boot.
            cp "$otp/releases/$rel/start_clean.boot" start.boot
            mcopy -i $part start.boot "::/releases/$rel/start.boot"
            # The orchestrator release, chosen by beam_server's boot selector
            # only on an image patched for the orch profile.
            mcopy -i $part ${release}/orch.boot "::/releases/$rel/orch.boot"
            mcopy -i $part ${release}/orch.config "::/releases/$rel/orch.config"

            # Device files ERTS opens (empty: reads EOF, /dev/null sink).
            # NOT /dev/urandom or /dev/random: runtime_sys_devices.c's openat backs
            # those with the DRBG (an empty FAT file would just read EOF).
            : > empty
            mcopy -i $part empty ::/dev/null
            mcopy -i $part empty ::/dev/zero

            # Wrap the FAT image in an MBR table, partition 1 (the blk
            # virt's partition 0) starts at sector 2048 (1 MiB aligned).
            off=2048
            truncate -s 320M $out
            echo "label: dos
            label-id: 0x43485259
            start=$off, type=c" | sfdisk $out
            dd if=$part of=$out bs=512 seek=$off conv=notrunc status=none
          '';
    in
    {
      packages = {
        # gen-sdf emits system.sdf, capacity.json and the per-PD config .data
        # blobs for one named profile (tools/sdf/profiles.zig). It parses the
        # board DTB (from lions-stack), probes the sDDF source tree for driver
        # metadata, and refuses a topology that fails its capacity check.
        #   production  the shipped topology
        #   restart     plus the faulting child of root (fault DETECTION) and
        #               the beam_server -> root channels that let a test restart
        #               a healthy driver or fault a real one
        #   fallback    the restart channels plus the fallback peer, without the
        #               crasher, whose boot-time faults would only add noise to
        #               the latency samples
        #   nomap       the restart channels with Root's control pages unmapped
        #   pool        production plus the 16 worker slots
        # gen-sdf itself, and two test-only builds whose topology must fail the
        # capacity check (check-capacity-manifest). The shipped SDFs use the
        # plain build, which plants nothing.
        sdf-tool = zigSdfTool;
        sdf-tool-capacity-overflow = mkSdfTestTool "overflow";
        sdf-tool-capacity-collision = mkSdfTestTool "collision";
        sdf = mkSdf "production";
        sdf-restart = mkSdf "restart";
        sdf-fallback = mkSdf "fallback";
        sdf-nomap = mkSdf "nomap";
        sdf-pool = mkSdf "pool";

        # FAT disk image the fat fs_server serves to beam_server. Carries a
        # minimal OTP release (kernel + stdlib + the clean boot script) under
        # the -root layout ERTS expects, plus the device files ERTS opens and
        # the Erlang test probes. Populated with mtools, then wrapped in an MBR
        # partition table (the blk virtualiser reads partition 0). BEAM
        # bytecode is platform-independent, so the host pkgs.erlang .beam
        # files load directly on the cross-built aarch64 ERTS.
        disk = mkDisk { };

        # Negative controls for orch-driver-smoke. Each mutates one rule, and
        # --replace-fail stops the build if the source no longer matches.
        # nc-gone: the plan no longer skips drivers Root gave up on.
        disk-nc-gone = mkDisk {
          name = "chrysopolis-fat-nc-gone.img";
          core = config.packages.core-modules.overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/chryso_plan.erl --replace-fail \
                '#{state := live, last_restart := Last} = Row <- [' \
                '#{last_restart := Last} = Row <- ['
            '';
          });
        };
        # nc-twice: the controller sends every command twice. Its log, written
        # before the effects, still replays, so the send accounting catches it.
        disk-nc-twice = mkDisk {
          name = "chrysopolis-fat-nc-twice.img";
          orchestrator = config.packages.orchestrator-modules.overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/chryso_controller.erl \
                --replace-fail \
                'Rs1 = gen_server:send_request(Server, Request, {command, Ref, Asked}, Rs),' \
                'Rs0 = gen_server:send_request(Server, Request, {command, Ref, Asked}, Rs), Rs1 = gen_server:send_request(Server, Request, {command, Ref, Asked}, Rs0),'
            '';
          });
        };

        # Negative control for pool-lifecycle-smoke: the slot lifecycle calls a
        # starting slot ready as soon as Root accepts its START, before the
        # worker's page shows the committed identity ready.
        disk-nc-early-ready = mkDisk {
          name = "chrysopolis-fat-nc-early-ready.img";
          core = config.packages.core-modules.overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/chryso_slot_life.erl --replace-fail \
                'take({root_reply, Ref, _Class}, #{out := {_, Ref, _}} = L) ->' \
                'take({root_reply, Ref, acted}, #{out := {start, Ref, _}, phase := starting} = L) -> move(matching_readiness, ready, L#{out := none, await := true}); take({root_reply, Ref, _Class}, #{out := {_, Ref, _}} = L) ->'
            '';
          });
        };

        # Negative control for pool-drain-smoke: the drain gate opens on the
        # fence alone (the worker took the DRAIN), not waiting for drained
        # or an empty ledger, so the slot stops while its work still runs.
        disk-nc-drain-fence-only = mkDisk {
          name = "chrysopolis-fat-nc-drain-fence-only.img";
          core = config.packages.core-modules.overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/chryso_drain.erl --replace-fail \
                '[F || F <- [fence, drained, ledger], maps:get(F, D) =/= known]' \
                '[F || F <- [fence], maps:get(F, D) =/= known]'
            '';
          });
        };

        # Negative control for pool-fault-matrix-smoke: a faulted slot never
        # asks the dispatcher to settle, so it commits a newer generation and
        # the dispatcher learns of the fault only from the move, which answers
        # a completion it had not read yet as unknown.
        disk-nc-settle-skip = mkDisk {
          name = "chrysopolis-fat-nc-settle-skip.img";
          core = config.packages.core-modules.overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/chryso_slot_life.erl --replace-fail \
                'case Event =:= fault andalso (From =:= ready orelse From =:= draining) of' \
                'case Event =:= never andalso (From =:= ready orelse From =:= draining) of'
            '';
          });
        };

        # Negative control for pool-reset-smoke: a restarted fleet adopts no
        # slot, so the old incarnation is stopped and the workload forgotten.
        disk-nc-reset-no-adopt = mkDisk {
          name = "chrysopolis-fat-nc-reset-no-adopt.img";
          core = config.packages.core-modules.overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/chryso_slot_fleet.erl --replace-fail \
                '    State =:= live orelse State =:= quarantined;' \
                '    State =:= live andalso State =:= quarantined;'
            '';
          });
        };

        # Negative control for pool-hang-smoke: the slot lifecycle drops the
        # operator's hang report, so the hung worker is never stopped.
        disk-nc-hang-ignored = mkDisk {
          name = "chrysopolis-fat-nc-hang-ignored.img";
          core = config.packages.core-modules.overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/chryso_slot_life.erl --replace-fail \
                'L#{hung := true};' 'L;'
            '';
          });
        };

        # Bring-up image (console + clock + heap, no ERTS).
        default = withImageTests (mkSel4Image {
          imgName = "sel4-beam-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_server.elf";
        }) [ "testbed-boot" ];

        # ERTS-linked image: the same PD topology with liberts.a linked in,
        # so beam_server's init() hands off to erl_start.
        test-image =
          withImageTests
            (mkSel4Image {
              imgName = "sel4-beam-test-image";
              beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
            })
            [
              "testbed-boot"
              "testbed-orch"
            ];

        # The ERTS test topology with the spec commit fixture enabled: the
        # BEAM leaves a commit half written across a restart and then stages
        # a conflicting generation, so Root's spec consumer decides a real
        # fault. Its own image, because the fixture lowers the BEAM's budget.
        spec-commit-image = withImageTests (mkSel4Image {
          imgName = "sel4-beam-spec-commit-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          specFixture = true;
        }) [ "testbed-orch" ];

        # The ERTS test topology with the command fixture enabled: before ERTS
        # starts, the BEAM sends Root every rejection class, one timer restart,
        # its lost-reply retry and a SYNC flood. Its own image, because the
        # restart spends one timer budget slot.
        command-image = withImageTests (mkSel4Image {
          imgName = "sel4-beam-command-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          commandFixture = true;
        }) [ "testbed-orch" ];

        # The production topology plus the 16 worker slots (the pool profile).
        # Root stops every slot at init, so every slot reads dormant until the
        # BEAM writes an identity and sends START_SLOT.
        # The pool profile with the readiness fixture: slots 0 and 12 are
        # assigned and started before ERTS, slot 1 with an identity naming
        # slot 2 (src/pd/test_support/pool_fixture.c).
        pool-image = withImageTests (mkSel4Image {
          imgName = "sel4-beam-pool-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          profile = "pool";
          poolFixture = true;
        }) [ "testbed-restart" ];

        # The readiness smoke's negative control: pool-image with a worker.elf
        # built without the slot check, so slot 1 comes up ready and
        # pool-readiness-negative must see the smoke fail for that reason.
        pool-image-nc = mkSel4Image {
          imgName = "sel4-beam-pool-image-nc";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          profile = "pool";
          poolFixture = true;
          workerElf = "${config.packages.beam-zig-pool-nc}/bin/worker.elf";
        };

        # The fault matrix's image: pool-image with a worker.elf whose workload
        # 0xC0 traps when run and 0xC1 when offered (WORKER_DEFECT_CRASH), so
        # pool-fault-matrix-smoke faults a slot at the point it names.
        pool-crash-image = mkSel4Image {
          imgName = "sel4-beam-pool-crash-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          profile = "pool";
          poolFixture = true;
          workerElf = "${config.packages.beam-zig-worker-crash}/bin/worker.elf";
        };

        # The request smoke's negative control: pool-image with a beam_server
        # whose /dev/chrysopool publishes whatever generation a command names,
        # so pool-request-negative must see the stale publish answered ok.
        pool-request-image-nc = mkSel4Image {
          imgName = "sel4-beam-pool-request-image-nc";
          beamElf = "${config.packages.beam-zig-pool-request-nc}/bin/beam_test.elf";
          profile = "pool";
          poolFixture = true;
        };

        # The notification smoke's image: pool-image with a beam_server whose
        # publish loses its notification, so a request reaches the worker only
        # through the port's scan tick (pool-notification-smoke), and never
        # with the tick off (pool-notification-negative).
        pool-quiet-image = mkSel4Image {
          imgName = "sel4-beam-pool-quiet-image";
          beamElf = "${config.packages.beam-zig-pool-quiet}/bin/beam_test.elf";
          profile = "pool";
          poolFixture = true;
        };

        # The production topology booting the orchestrator release. The third
        # incarnation has 62 of the BEAM's 64 restarts left, so with
        # safeBelow 62 it boots start.boot (safe mode), which the smoke checks.
        orch-image = withImageTests (mkSel4Image {
          imgName = "sel4-beam-orch-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          orchBoot = {
            profile = "orch";
            safeBelow = 62;
          };
        }) [ "testbed-orch" ];

        # orch-image with a layout version the C does not know: the BEAM must
        # boot start.boot with reason bad-version (orch-restart-negative).
        orch-image-nc = mkSel4Image {
          imgName = "sel4-beam-orch-image-nc";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          orchBoot = {
            profile = "orch";
            safeBelow = 62;
            version = 2;
          };
        };

        # The clock cost measurement (B6.11): test-image with the clock fixture,
        # which times the timer PPC against the counter before ERTS starts.
        clock-measure-image = mkSel4Image {
          imgName = "sel4-beam-clock-measure-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          clockFixture = true;
        };

        # The arena measurement. arena-zero-image runs the zero fixture, which
        # asks whether calloc hands a warm incarnation dirty memory.
        # The two arms add one allocator flag each to the default topology:
        # no mseg cache, so cached carriers cannot hide munmap churn, and binary
        # single-block carriers from sys_alloc, so oldmalloc is exercised.
        arena-zero-image = mkSel4Image {
          imgName = "sel4-beam-arena-zero-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          arenaFixture = "zero";
        };
        # The out-of-memory negative control: crash dumps on, as images had
        # before ERL_CRASH_DUMP_SECONDS=0.
        arena-dump-image = mkSel4Image {
          imgName = "sel4-beam-arena-dump-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          arenaFixture = "dump";
        };
        arena-mcs0-image = mkSel4Image {
          imgName = "sel4-beam-arena-mcs0-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          ertsArgs = {
            mm_mcs = 0;
          };
        };
        arena-sbc-image = mkSel4Image {
          imgName = "sel4-beam-arena-sbc-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          ertsArgs = {
            mb_mmsbc = 0;
          };
        };

        # The arena's negative control: the sbc arm on a beam_server built with
        # -Darena-bump, so freed pages are never reused and the churn smoke's
        # workload must exhaust the arena. The zero fixture reports same=0.
        arena-bump-image = mkSel4Image {
          imgName = "sel4-beam-arena-bump-image";
          beamElf = "${config.packages.beam-zig-arena-bump}/bin/beam_test.elf";
          arenaFixture = "zero";
          ertsArgs = {
            mb_mmsbc = 0;
          };
        };

        # The ERTS test topology with the wake-path trace built in. For
        # debugging the cothread and poll paths; see runtime_trace.h.
        trace-image = mkSel4Image {
          imgName = "sel4-beam-trace-image";
          beamElf = "${config.packages.beam-zig-trace}/bin/beam_test.elf";
        };

        # Diagnostic C pthread probe on the bring-up topology. The probe code
        # is compiled only by beam-zig-diagnostic and is absent from shipped
        # beam_server and ERTS-linked images.
        cothread-probe-image = withImageTests (mkSel4Image {
          imgName = "sel4-beam-cothread-probe-image";
          beamElf = "${config.packages.beam-zig-diagnostic}/bin/beam_server.elf";
        }) [ "testbed-boot" ];

        # Test-only image with a correctly sized but invalid required config.
        # The runtime must catch this before following any patched address.
        lifecycle-failure-image = withImageTests (mkSel4Image {
          imgName = "sel4-beam-lifecycle-failure-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_server.elf";
          corruptConfig = {
            blob = "serial_client_beam_server.data";
            section = runtimeAbi.sections.serial_client;
            elf = "beam_server.elf";
          };
        }) [ "testbed-boot" ];

        # ERTS image plus test-only control channels and the crasher child of
        # root. The restart/fault checks share this image so each boots the same
        # topology while selecting how the target driver goes down.
        restart-image = withImageTests (mkSel4Image {
          imgName = "sel4-beam-restart-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          profile = "restart";
        }) [ "testbed-restart" ];

        # Same restart SDF, but Root selects a short test-only fault window.
        # The normal root.elf remains the sole Root in shipped images.
        fallback-image = withImageTests (mkSel4Image {
          imgName = "sel4-beam-fallback-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          profile = "fallback";
          specFixture = true;
        }) [ "testbed-orch" ];

        fallback-nomap-image = withImageTests (mkSel4Image {
          imgName = "sel4-beam-fallback-nomap-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          profile = "nomap";
        }) [ "testbed-orch" ];

        budget-decay-image = withImageTests (mkSel4Image {
          imgName = "sel4-beam-budget-decay-image";
          beamElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          rootElf = "${config.packages.beam-zig}/bin/root_budget_test.elf";
          profile = "restart";
        }) [ "testbed-restart" ];
      };

      # Test-only patches stay test-only: a production image (beam_server.elf)
      # carrying ERTS flags or the zero fixture must fail to evaluate, and so
      # must an arm that changes two flags. Each refusal is checked after the
      # passing control evaluates.
      checks.test-only-patches =
        let
          refused =
            args: !(builtins.tryEval (mkSel4Image ({ imgName = "refused"; } // args)).drvPath).success;
          production = "${config.packages.beam-zig}/bin/beam_server.elf";
          testElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          control = mkSel4Image {
            imgName = "control";
            beamElf = testElf;
            ertsArgs = {
              mm_mcs = 0;
            };
          };
        in
        assert builtins.isString control.drvPath;
        assert refused {
          beamElf = production;
          ertsArgs = {
            mm_mcs = 0;
          };
        };
        assert refused {
          beamElf = production;
          arenaFixture = "zero";
        };
        assert refused {
          beamElf = testElf;
          ertsArgs = {
            mm_mcs = 0;
            mm_sco = 1;
          };
        };
        # The profile is the only topology knob: an unknown one, a stale
        # topology argument and a test Root under production are refused.
        assert refused {
          beamElf = testElf;
          profile = "smp";
        };
        assert refused {
          beamElf = testElf;
          restartDebug = true;
        };
        assert refused {
          beamElf = testElf;
          rootElf = "${config.packages.beam-zig}/bin/root_budget_test.elf";
        };
        # The pool fixture and a substitute worker are pool-profile test
        # affordances: never on production, never on beam_server.elf.
        assert refused {
          beamElf = testElf;
          poolFixture = true;
        };
        assert refused {
          beamElf = testElf;
          workerElf = "${config.packages.beam-zig-pool-nc}/bin/worker.elf";
        };
        assert refused {
          beamElf = production;
          profile = "pool";
          poolFixture = true;
        };
        # The clock fixture is a beam_test.elf affordance on any profile.
        assert refused {
          beamElf = production;
          clockFixture = true;
        };
        assert builtins.isString
          (mkSel4Image {
            imgName = "control-clock";
            beamElf = testElf;
            clockFixture = true;
          }).drvPath;
        assert builtins.isString
          (mkSel4Image {
            imgName = "control-pool";
            beamElf = testElf;
            profile = "pool";
            poolFixture = true;
          }).drvPath;
        assert builtins.isString
          (mkSel4Image {
            imgName = "control-restart";
            beamElf = testElf;
            profile = "restart";
            rootElf = "${config.packages.beam-zig}/bin/root_budget_test.elf";
          }).drvPath;
        pkgs.runCommand "chrysopolis-test-only-patches" { } "touch $out";

      # The image gates can fail, each for its own law, after a passing
      # control. The report laws run on mutated copies of test-image's real
      # report and manifest (nix/mutate-image-fixtures.py), the section laws
      # on the real assembly (stageElfs) with one planted mistake each:
      #   skip-row         one sdfgen blob never patched            sdfgen-complete
      #   twice            one sdfgen blob patched twice            section-owners
      #   stale            a blob changed after its recorded patch  section-bytes
      #   foreign-profile  the restart channels under production    profile-elfs
      #   unrecorded       a fixture section written with no owner  untouched-sections
      checks.image-gates-negative =
        let
          image = config.packages.test-image;
          testElf = "${config.packages.beam-zig}/bin/beam_test.elf";
          plants = {
            skip-row = "sdfgen-complete";
            twice = "section-owners";
            stale = "section-bytes";
            foreign-profile = "profile-elfs";
            unrecorded = "untouched-sections";
          };
          pool = config.packages.pool-image;
          worker = "${config.packages.beam-zig}/bin/worker.elf";
          poolModes = {
            worker-writes = "pool-writer";
            beam-grant = "pool-rights";
            swap-tcbs = "pool-identity";
            index-range = "capdl";
            duplicate-name = "capdl";
            wx-segment = "worker-elf";
            data-byte = "worker-elf";
            rename-symbol = "worker-elf";
            resize-setvar = "worker-elf";
          };
          checkPool = dir: ''
            python3 ./check-image.py pool \
              --capdl ${dir}/capdl.json --capacity ${pool}/capacity.json \
              --abi ${../interfaces/generated/system-abi.json} \
              --board-dir ${chryso.boardDir} --worker ${dir}/worker.elf
          '';
          reportModes = {
            extra-mr-frame = "frames-exact";
            kernel-16k = "kernel-objects";
            reserve-32m = "image-reserve";
            drop-tcb = "tcb-counts";
            past-end = "ram-placement";
            tiers-inflated = "base-total";
            tcb-understated = "report";
            unknown-type = "report";
            heading = "report";
          };
          stage =
            name: plant:
            stageElfs plant {
              imgName = "gate-${name}";
              beamElf = testElf;
            };
          # Runs in its own directory and must fail naming the law.
          mustFailWith = name: law: script: ''
            mkdir "$TMPDIR/${name}"
            set +e
            ( set -e; cd "$TMPDIR/${name}"; stage_out=$PWD; ${script} ) > "$TMPDIR/${name}.log" 2>&1
            got=$?
            set -e
            if [ "$got" = 0 ] || ! grep -q "check-image: ${law}:" "$TMPDIR/${name}.log"; then
              tail -20 "$TMPDIR/${name}.log" >&2
              echo "image-gates-negative: ${name} was not killed by ${law} (exit $got)" >&2
              exit 1
            fi
            echo "${name}: killed by $(grep -m1 "check-image: ${law}:" "$TMPDIR/${name}.log")"
          '';
          checkReport = dir: ''
            python3 ./check-image.py report \
              --report ${dir}/report.txt --capacity ${dir}/capacity.json \
              --image ${image}/sel4-beam.img --sizes ${dir}/object_sizes.json \
              --sdf ${image}/system.sdf --out ${dir}/measured.json
          '';
        in
        pkgs.runCommand "chrysopolis-image-gates-negative"
          {
            nativeBuildInputs = [
              chryso.llvm.libllvm
              pkgs.python3
            ];
          }
          ''
            set -euo pipefail
            cp ${../nix/check-image.py} check-image.py
            cp ${../nix/capture-phase-zero-baseline.py} capture-phase-zero-baseline.py
            mutate="python3 ${../nix/mutate-image-fixtures.py}"

            # The report laws: the control passes, then each mutant fails.
            $mutate control ${image}/report.txt ${image}/capacity.json \
              ${chryso.boardDir}/object_sizes.json "$TMPDIR/report-control"
            ${checkReport "$TMPDIR/report-control"}
            ${pkgs.lib.concatStrings (
              pkgs.lib.mapAttrsToList (
                mode: law:
                mustFailWith "report-${mode}" law ''
                  $mutate ${mode} ${image}/report.txt ${image}/capacity.json \
                    ${chryso.boardDir}/object_sizes.json "$PWD/in"
                  cp "$OLDPWD"/check-image.py "$OLDPWD"/capture-phase-zero-baseline.py .
                  ${checkReport "$PWD/in"}
                ''
              ) reportModes
            )}

            # The section laws: the real assembly passes, then each plant fails.
            mkdir "$TMPDIR/stage-control"
            ( set -e; cd "$TMPDIR/stage-control"; stage_out=$PWD; ${stage "control" null} )
            # An SDK other than the one capacity.json was made for.
            ${mustFailWith "stage-sdk-version" "profile-elfs" ''
              cd "$TMPDIR/stage-control"
              python3 ./check-image.py sections \
                --build build --pristine pristine --cfg ${config.packages.sdf} \
                --abi ${../interfaces/generated/system-abi.json} --record sections.tsv \
                --profile production --sdk-version 9.9.9 --fixtures '{}' --out sdk.json
            ''}
            ${pkgs.lib.concatStrings (
              pkgs.lib.mapAttrsToList (plant: law: mustFailWith "stage-${plant}" law (stage plant plant)) plants
            )}

            # The pool laws: pool-image's real capDL and the shipped worker
            # pass, then each mutant of them fails, malformed input with exit 2.
            pool_mutate="python3 ${../nix/mutate-pool-fixtures.py}"
            $pool_mutate control ${pool}/capdl.json ${worker} "$TMPDIR/pool-control"
            ${checkPool "$TMPDIR/pool-control"}
            ${pkgs.lib.concatStrings (
              pkgs.lib.mapAttrsToList (
                mode: law:
                mustFailWith "pool-${mode}" law ''
                  $pool_mutate ${mode} ${pool}/capdl.json ${worker} "$PWD/in"
                  cp "$OLDPWD"/check-image.py .
                  ${checkPool "$PWD/in"}
                ''
              ) poolModes
            )}
            touch $out
          '';

      # Every image carries one validated profile and its manifest: the
      # profile it was built with, the very system.sdf and capacity.json that
      # profile's gen-sdf output holds (the drift check), each profile used by
      # at least one image, and production as the default. Then the scorecard
      # of measured against declared capacity. The registry is every package
      # that records a profile, so a new image cannot be left out.
      checks.image-profiles =
        let
          images = pkgs.lib.filterAttrs (_: v: (v.chrysoProfile or null) != null) config.packages;
          used = pkgs.lib.unique (pkgs.lib.mapAttrsToList (_: v: v.chrysoProfile) images);
        in
        assert pkgs.lib.assertMsg (
          pkgs.lib.sort builtins.lessThan used == builtins.attrNames imageProfiles
        ) "every profile needs an image, and no image may use another: ${toString used}";
        assert pkgs.lib.assertMsg (
          config.packages.default.chrysoProfile == "production"
          && config.packages.test-image.chrysoProfile == "production"
        ) "the default images must be production";
        pkgs.runCommand "chrysopolis-image-profiles" { nativeBuildInputs = [ pkgs.python3 ]; } ''
          set -euo pipefail
          ${pkgs.lib.concatStrings (
            pkgs.lib.mapAttrsToList (name: image: ''
                  sdf=${imageProfiles.${image.chrysoProfile}.sdf}
                  for f in system.sdf capacity.json; do
                    cmp -s ${image}/$f $sdf/$f || {
                      echo "image-profiles: ${name}'s $f is not its profile's" >&2
                      exit 1
                    }
                  done
                  python3 - ${name} ${image.chrysoProfile} ${image} <<'EOF'
              import hashlib, json, pathlib, sys
              name, profile, out = sys.argv[1], sys.argv[2], pathlib.Path(sys.argv[3])
              record = json.loads((out / "image.json").read_text())
              manifest = json.loads((out / "capacity.json").read_text())
              for field, value in (("image.json", record["profile"]), ("capacity.json", manifest["profile"])):
                  if value != profile:
                      sys.exit(f"image-profiles: {name}'s {field} says {value}, built as {profile}")
              for f, key in (("system.sdf", "system_sdf_sha256"), ("capacity.json", "capacity_json_sha256")):
                  if hashlib.sha256((out / f).read_bytes()).hexdigest() != record[key]:
                      sys.exit(f"image-profiles: {name}'s {f} is not the one image.json checked")
              m = json.loads((out / "capacity-measured.json").read_text())
              row = "  ".join(f"{k} {m[k]['measured'] / 2**20:.1f}/{m[k]['declared'] / 2**20:.1f} MiB"
                              for k in ("kernel_bytes", "kernel_image_reserve", "base_bytes"))
              print(f"{name:28} {profile:10} {row}")
              EOF
            '') images
          )}
          touch $out
        '';
    };
}

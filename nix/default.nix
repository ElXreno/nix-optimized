{
  pkgs,
  root,
}:
let
  inherit (pkgs) lib;
  inherit (pkgs.llvmPackages) bolt;
  inherit (pkgs.nixVersions) latest stable;
  inherit (pkgs.stdenv.hostPlatform) system;

  generateDir = "/tmp/nix-optimized-pgo";

  latestVersion = lib.versions.majorMinor latest.version;

  patchDirFor = nix: root + "/patches/${lib.versions.majorMinor nix.version}";

  versions =
    if latest.version == stable.version then
      [ latest ]
    else
      [
        latest
        stable
      ];

  patchable = lib.filter (nix: builtins.pathExists (patchDirFor nix)) versions;

  upstreamPatches = {
    "2.35" = [
      {
        rev = "d4c237e7216eea15fef6b8339889dbe7a0e1ad54";
        hash = "sha256-Ef1Aj3Wrm8JttWfPzRpGjeC6t/uue5oX0rAiSCjlCZk=";
      }
      {
        rev = "f8233f32b7e7371995ec4e8b4d41fd0bbfc6ec02";
        hash = "sha256-wdCEGUGACvxvij8G6BjhV1UB3xPlYXeKE+suY1kZboQ=";
      }
      {
        rev = "163bc20dc21cdd2cada95fa0c11c7b0c0c574221";
        hash = "sha256-i/nbvNBnbndD5M4BSOnqMzipu1NVAO88ea0mDSmo8xQ=";
      }
      {
        rev = "fc8f3a516c4c65079de03740d25e16719d7ed818";
        hash = "sha256-/Ebr0KB7WC8eOWaB29PruE39SqxXWM89tQ+6IkWUQm4=";
      }
      {
        rev = "f12bfeec7d9395990f019638b5b2712a21948092";
        hash = "sha256-jdapWT5jf62KquvypY4Yn844q1v7Y7g115tklxrkxE0=";
      }
    ];
    "2.36" = [
      {
        rev = "163bc20dc21cdd2cada95fa0c11c7b0c0c574221";
        hash = "sha256-i/nbvNBnbndD5M4BSOnqMzipu1NVAO88ea0mDSmo8xQ=";
      }
      {
        rev = "fc8f3a516c4c65079de03740d25e16719d7ed818";
        hash = "sha256-/Ebr0KB7WC8eOWaB29PruE39SqxXWM89tQ+6IkWUQm4=";
      }
      {
        rev = "f12bfeec7d9395990f019638b5b2712a21948092";
        hash = "sha256-jdapWT5jf62KquvypY4Yn844q1v7Y7g115tklxrkxE0=";
      }
    ];
  };

  fetchUpstream =
    { rev, hash }:
    pkgs.fetchpatch {
      url = "https://github.com/NixOS/nix/commit/${rev}.patch";
      inherit hash;
    };

  patch =
    nix:
    (nix.appendPatches (
      map fetchUpstream (upstreamPatches.${lib.versions.majorMinor nix.version} or [ ])
      ++ lib.filesystem.listFilesRecursive (patchDirFor nix)
    )).overrideScope
      (
        _: _: {
          boehmgc = pkgs.nixDependencies.boehmgc.overrideAttrs (prevAttrs: {
            patches = (prevAttrs.patches or [ ]) ++ [ (root + "/patches/boehmgc/madvise-hugepage.patch") ];
            env = (prevAttrs.env or { }) // {
              NIX_CFLAGS_COMPILE =
                toString (prevAttrs.env.NIX_CFLAGS_COMPILE or "") + " -ftls-model=initial-exec";
            };
          });
        }
      );

  components = f: nix: nix.overrideAllMesonComponents (_: f);

  compile =
    flags: depFlags: nix:
    let
      addDepFlags = prevAttrs: {
        env = (prevAttrs.env or { }) // {
          NIX_CFLAGS_COMPILE = toString (prevAttrs.env.NIX_CFLAGS_COMPILE or "") + " ${depFlags}";
        };
      };
    in
    components
      (prevAttrs: {
        env = (prevAttrs.env or { }) // {
          NIX_CFLAGS_COMPILE = flags;
        };
      })
      (
        nix.overrideScope (
          _: prev: {
            boehmgc = (prev.boehmgc or pkgs.nixDependencies.boehmgc).overrideAttrs addDepFlags;
            mimalloc = pkgs.mimalloc.overrideAttrs addDepFlags;
          }
        )
      );

  train = nix: ''
    export NIX_CONFIG="extra-experimental-features = nix-command"
    NIX_STATE_DIR=$TMPDIR/state-query ${nix}/bin/nix-env -qaP --json --meta -f ${pkgs.path} > /dev/null &
    query=$!
    NIX_STATE_DIR=$TMPDIR/state-instantiate ${nix}/bin/nix eval --read-only --raw --impure --expr \
      'import ${
        root + "/workloads/instantiate.nix"
      } { nixpkgs = ${pkgs.path}; system = "${system}"; }' &
    instantiate=$!
    wait $query
    wait $instantiate
  '';

  optimize =
    name: nix:
    let
      generate = "-fprofile-generate=${generateDir}";
      use = "-fprofile-use=${pgoProfile} -fprofile-partial-training";

      instrumented = (compile generate generate nix).overrideAttrs { doCheck = false; };

      pgoProfile = pkgs.runCommand "${name}-pgo-profile" { } ''
        export GCOV_PREFIX=$TMPDIR/gcov
        ${train instrumented}
        mkdir $out
        cp $GCOV_PREFIX${generateDir}/*.gcda $out/
      '';

      pgo =
        components
          (prevAttrs: {
            env = (prevAttrs.env or { }) // {
              NIX_LDFLAGS = "--emit-relocs";
            };
            stripDebugFlags = [
              "-S"
              "-p"
              "--keep-file-symbols"
            ];
          })
          (
            compile "${use} -fno-reorder-blocks-and-partition"
              "${use} -fprofile-correction -Wno-error=coverage-mismatch"
              nix
          );

      boltProfile = pkgs.runCommand "${name}-bolt-profile" { } ''
        mkdir lib fdata $out
        for so in ${lib.concatMapStringsSep " " (p: "${p}/lib/libnix*.so.*") (lib.attrValues pgo.libs)}; do
          ${bolt}/bin/llvm-bolt $so -o lib/$(basename $so) -instrument \
            -instrumentation-file=$PWD/fdata/$(basename $so) -instrumentation-file-append-pid
        done
        export LD_LIBRARY_PATH=$PWD/lib
        ${train (pgo.overrideAttrs { doCheck = false; })}
        for n in $(ls fdata | sed 's/\.[0-9]*\.fdata$//' | sort -u); do
          ${bolt}/bin/merge-fdata fdata/$n.*.fdata > $out/$n.fdata
        done
      '';

      bolted = components (prevAttrs: {
        postFixup = (prevAttrs.postFixup or "") + ''
          for so in $out/lib/libnix*.so.*; do
            fdata=${boltProfile}/$(basename $so).fdata
            if [ -e $fdata ]; then
              ${bolt}/bin/llvm-bolt $so -o $so.bolt -data=$fdata \
                -reorder-blocks=ext-tsp -reorder-functions=cdsort -split-functions \
                -split-all-cold -split-eh -no-huge-pages -bolt-info=false
              mv $so.bolt $so
            fi
          done
        '';
      }) pgo;
    in
    bolted.overrideAttrs (prevAttrs: {
      passthru = (prevAttrs.passthru or { }) // {
        inherit instrumented pgoProfile boltProfile;
      };
    });

  nameFor =
    nix: "nix-optimized-${lib.replaceStrings [ "." ] [ "_" ] (lib.versions.majorMinor nix.version)}";

  versioned = lib.mapAttrs optimize (
    lib.listToAttrs (
      map (nix: lib.nameValuePair "${nameFor nix}-plain" nix) [
        latest
        stable
      ]
    )
    // lib.listToAttrs (
      lib.reverseList (map (nix: lib.nameValuePair (nameFor nix) (patch nix)) patchable)
    )
  );

  newest = lib.head patchable;
in
{
  checks = versioned;

  packages = versioned // rec {
    nix-optimized =
      if patchable == [ ] then
        lib.warn "nix-optimized: no patches for Nix ${latestVersion}, building it unpatched" nix-optimized-plain
      else if newest.version != latest.version then
        lib.warn "nix-optimized: no patches for Nix ${latestVersion}, using patched ${newest.version}"
          versioned.${nameFor newest}
      else
        versioned.${nameFor newest};
    nix-optimized-plain = versioned."${nameFor latest}-plain";
    default = nix-optimized;
  };
}

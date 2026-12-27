{
  description = "AppGlider: a Linux AppImage installer, updater and launcher";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # The Nim packages AppGlider builds with. nimvcl is at the commit named
    # NIMVCL_REF in .github/workflows/appimage.yml; keep the two the same.
    nimvcl = {
      url = "github:Vyrnexis/nimvcl/f2bfe7d334402145fa6f09118f8ed6b901a12e99";
      flake = false;
    };
    nim-sdl3 = {
      url = "github:nim-lang/sdl3/6f7f0328b07966db9287ae40ac6189237e7d917b";
      flake = false;
    };
    nimcrypto = {
      url = "github:cheatfate/nimcrypto/dc07e3058c6904eef965394493b6ea99aa2adefc";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nimvcl,
      nim-sdl3,
      nimcrypto,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      version = builtins.head (
        builtins.match ".*\nversion *= *\"([^\"]+)\".*" (builtins.readFile ./appglider.nimble)
      );

      # nixpkgs has no Nim 2.4 yet, so its compiler is rebuilt from the 2.4.0
      # sources, the version the releases are built with.
      nimFor =
        pkgs:
        pkgs.nim.override {
          nim-unwrapped = pkgs.nim-unwrapped.overrideAttrs (old: {
            version = "2.4.0";
            # Links OpenSSL instead of loading it by name, and does not apply to
            # 2.4.0. AppGlider finds its OpenSSL through `runtimeLibs`.
            patches = builtins.filter (p: baseNameOf p != "openssl.patch") old.patches;
            src = pkgs.fetchurl {
              url = "https://nim-lang.org/download/nim-2.4.0.tar.xz";
              hash = "sha256-T6AIU7xqyS692STY4s5CUJ0/cI12o//MA04WKI4OAyU=";
            };
          });
        };

      nimPaths = [
        "--path:${nimvcl}/src"
        "--path:${nim-sdl3}/src"
        "--path:${nimcrypto}"
      ];

      # Libraries AppGlider loads by name while it runs.
      runtimeLibs = pkgs: [
        pkgs.sdl3
        pkgs.sdl3-image
        pkgs.sdl3-ttf
        pkgs.openssl
        pkgs.dbus
      ];

      mkAppGlider =
        pkgs:
        pkgs.stdenv.mkDerivation {
          pname = "appglider";
          inherit version;

          # Only the files the build needs, so editing flake.nix or docs
          # does not trigger a rebuild.
          src = pkgs.lib.fileset.toSource {
            root = ./.;
            fileset = pkgs.lib.fileset.unions [
              ./appglider.nimble
              ./nim.cfg
              ./LICENSE
              ./ATTRIBUTION.md
              ./THIRD_PARTY_NOTICES.md
              ./src
              ./packaging/appglider.desktop
              ./packaging/io.github.vyrnexis.AppGlider.appdata.xml
            ];
          };

          nativeBuildInputs = [
            (nimFor pkgs)
            pkgs.makeWrapper
            pkgs.patchelf
          ];

          # AppGlider writes its own ~/.local/share/applications entry using the
          # path of the running program, which here is a store path behind the
          # wrapper. Point it at `appglider` on PATH instead (this also survives
          # rebuilds, unlike a store path).
          postPatch = ''
            substituteInPlace src/appglider.nim \
              --replace-fail 'else: @[getAppFilename()]' 'else: @["appglider"]'
            substituteInPlace src/appglider/ui/mainwindow/settingshelpers.nim \
              --replace-fail 'selfupdate.runningImage().get(getAppFilename())' \
                             'selfupdate.runningImage().get("appglider")'
          '';

          buildPhase = ''
            runHook preBuild
            export HOME=$TMPDIR
            nim c -d:release --noNimblePath ${toString nimPaths} \
              --nimcache:$TMPDIR/nimcache --parallelBuild:$NIX_BUILD_CORES \
              -o:build/appglider src/appglider.nim
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall
            install -Dm755 build/appglider $out/bin/appglider
            mkdir -p $out/share/appglider
            cp -r src/appglider/assets $out/share/appglider/assets
            install -Dm644 packaging/appglider.desktop \
              $out/share/applications/appglider.desktop
            install -Dm644 packaging/io.github.vyrnexis.AppGlider.appdata.xml \
              $out/share/metainfo/io.github.vyrnexis.AppGlider.appdata.xml
            install -Dm644 src/appglider/assets/icons/appglider-taskbar.png \
              $out/share/icons/hicolor/256x256/apps/appglider.png
            install -Dm644 -t $out/share/doc/appglider LICENSE ATTRIBUTION.md THIRD_PARTY_NOTICES.md
            runHook postInstall
          '';

          # After the fixup phase, which would drop library paths nothing links
          # to. An rpath, unlike LD_LIBRARY_PATH, is not passed on to the apps
          # AppGlider launches.
          postFixup = ''
            patchelf --add-rpath ${pkgs.lib.makeLibraryPath (runtimeLibs pkgs)} $out/bin/appglider
            wrapProgram $out/bin/appglider \
              --suffix PATH : ${pkgs.lib.makeBinPath [ pkgs.squashfsTools ]}
          '';

          # Tests live outside `src` above; run them in `nix develop` instead
          # (see devShells.default).
          doCheck = false;

          meta = {
            description = "A Linux AppImage installer, updater and launcher";
            homepage = "https://github.com/Vyrnexis/AppGlider";
            license = pkgs.lib.licenses.gpl3Plus;
            mainProgram = "appglider";
            platforms = pkgs.lib.platforms.linux;
          };
        };
    in
    {
      packages = forAllSystems (pkgs: rec {
        appglider = mkAppGlider pkgs;
        default = appglider;
      });

      apps = forAllSystems (pkgs: {
        default = {
          type = "app";
          program = "${self.packages.${pkgs.stdenv.hostPlatform.system}.default}/bin/appglider";
        };
      });

      overlays.default = final: _prev: { appglider = mkAppGlider final; };

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            (nimFor pkgs)
            pkgs.squashfsTools
            (pkgs.python3.withPackages (ps: [ ps.markdown ]))
          ];
          LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath (runtimeLibs pkgs);
          NIM_FLAGS = toString nimPaths;
          shellHook = ''
            echo "AppGlider dev shell. Run:  nim c -r \$NIM_FLAGS -o:build/appglider src/appglider.nim"
            echo "Tests:                     bash scripts/test.sh \$NIM_FLAGS"
          '';
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}

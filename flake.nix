{
  description = "kitty, built from this source tree";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      forAllSystems = lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
      ];

      # e.g. 0.51.1-unstable-4e32b6e, from kitty/constants.py and the git revision
      version =
        let
          versionLine = lib.findFirst (m: m != null) null (
            map (builtins.match "version: Version = Version\\(([0-9]+), ([0-9]+), ([0-9]+)\\)") (
              lib.splitString "\n" (builtins.readFile ./kitty/constants.py)
            )
          );
        in
        "${lib.concatStringsSep "." versionLine}-unstable-${
          self.shortRev or self.dirtyShortRev or "dirty"
        }";

      # The source tree, minus the flake itself, so that editing the flake
      # does not change the source hash.
      src = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.difference ./. (
          lib.fileset.unions [
            ./flake.nix
            (lib.fileset.maybeMissing ./flake.lock)
          ]
        );
      };

      mkKitty =
        pkgs:
        let
          libPath = pkg: name: "${lib.getLib pkg}/lib/${name}";
          inherit (pkgs) mesa;
          # The pkg-config file uses pcfiledir, but Nix splits it from the
          # libraries into dev and out respectively.
          shaderSlang = pkgs.symlinkJoin {
            name = "shader-slang";
            paths = [
              pkgs.shader-slang.out
              pkgs.shader-slang.dev
            ];
          };
        in
        # Start from the nixpkgs recipe, which packages the latest release, and
        # adapt it to the source tree.
        pkgs.kitty.overridePythonAttrs (old: {
          inherit version src;

          goModules =
            (pkgs.buildGoModule {
              pname = "kitty-go-modules";
              inherit version src;
              # Changes whenever go.mod or go.sum change. To update, set it to
              # lib.fakeHash, build, and copy the hash Nix reports ("got: ...").
              vendorHash = "sha256-anZGKFDiJJId97esm0p58Evy09jOe+Y6Y2PIjnvGMRs=";
            }).goModules;

          nativeBuildInputs = [
            shaderSlang
          ]
          ++ (lib.remove pkgs.go_1_26 old.nativeBuildInputs)
          ++ [ pkgs.go ];

          # Needed by the source tree, but not by the release packaged in nixpkgs
          buildInputs = old.buildInputs ++ [
            pkgs.brotli
            pkgs.fribidi
            pkgs.libpng
            pkgs.libxrender
            pkgs.vulkan-headers
          ];

          # nixpkgs' zsh-compinit.patch only touches the ssh tests and does not
          # apply to the source tree.
          patches = lib.filter (p: !(lib.hasSuffix "zsh-compinit.patch" (toString p))) old.patches;

          # 1. The source tree dlopen()s several libraries by bare soname, which
          #    a Nix build cannot resolve, so use their store paths, like
          #    nixpkgs does for the X11 libraries.
          # 2. A Nix build cannot use the GPU drivers of a non-NixOS system such
          #    as Ubuntu, they are linked against the system's libc. So unless
          #    the system is NixOS, which provides drivers in /run/opengl-driver,
          #    point libglvnd (EGL) and the Vulkan loader at the Mesa drivers from
          #    Nix. This is done in the kitty process itself, so that a kitty
          #    started from a kitty works too, and the variables are removed from
          #    the environment of child processes, so that programs of the system
          #    run in kitty keep using the system drivers.
          postPatch = old.postPatch + ''
            for f in gpu/vulkan/driver.c glfw/vulkan.c; do
              substituteInPlace "$f" \
                --replace-fail '"libvulkan.so.1"' '"${libPath pkgs.vulkan-loader "libvulkan.so.1"}"'
            done
            substituteInPlace gpu/opengl/egl.c \
              --replace-fail '"libwayland-egl.so.1"' '"${libPath pkgs.wayland "libwayland-egl.so.1"}"' \
              --replace-fail '"libGL.so.1"' '"${libPath pkgs.libGL "libGL.so.1"}"'
            substituteInPlace gpu/opengl/glx.c \
              --replace-fail '"libGL.so.1"' '"${libPath pkgs.libGL "libGL.so.1"}"' \
              --replace-fail '"libX11.so.6"' '"${libPath pkgs.libx11 "libX11.so.6"}"' \
              --replace-fail '"libXrender.so.1"' '"${libPath pkgs.libxrender "libXrender.so.1"}"'
            substituteInPlace gpu/vulkan/surfaces.c \
              --replace-fail '"libX11.so.6"' '"${libPath pkgs.libx11 "libX11.so.6"}"'
            substituteInPlace glfw/wl_init.c \
              --replace-fail '"libwayland-cursor.so.0"' '"${libPath pkgs.wayland "libwayland-cursor.so.0"}"'
            substituteInPlace glfw/x11_init.c \
              --replace-fail '"libxcb-present.so.0"' '"${libPath pkgs.libxcb "libxcb-present.so.0"}"' \
              --replace-fail '"libXxf86vm.so.1"' '"${libPath pkgs.libxxf86vm "libXxf86vm.so.1"}"' \
              --replace-fail '"libXrender.so.1"' '"${libPath pkgs.libxrender "libXrender.so.1"}"'

            cat > kitty/nix_gpu_drivers.py <<'EOF'
            # Generated by flake.nix, see the comment there.
            import os

            set_by_kitty: tuple[str, ...] = ()


            def setup() -> None:
                global set_by_kitty
                if os.path.exists('/run/opengl-driver'):
                    return
                env = {
                    '__EGL_VENDOR_LIBRARY_FILENAMES': '${mesa}/share/glvnd/egl_vendor.d/50_mesa.json',
                    'VK_DRIVER_FILES': '${mesa}/share/vulkan/icd.d',
                }
                set_by_kitty = tuple(k for k in env if k not in os.environ)
                for k in set_by_kitty:
                    os.environ[k] = env[k]
            EOF
            substituteInPlace kitty/main.py \
              --replace-fail \
                '    drivers = available_gpu_drivers(gpu_drivers)' \
                '    from .nix_gpu_drivers import setup
                setup()
                drivers = available_gpu_drivers(gpu_drivers)'
            substituteInPlace kitty/child.py \
              --replace-fail \
                "    ans.pop('XDG_ACTIVATION_TOKEN', None)" \
                "    from .nix_gpu_drivers import set_by_kitty
                for k in set_by_kitty:
                    ans.pop(k, None)
                ans.pop('XDG_ACTIVATION_TOKEN', None)"
          '';

          # nixpkgs builds kitty with shell_integration defaulting to
          # "enabled no-rc", as on NixOS shells are hooked up by home-manager
          # instead. Outside NixOS that means shells such as fish never load
          # kitty's shell integration (no bar cursor at the prompt, no prompt
          # marks, etc.), so restore kitty's own default.
          buildPhase =
            let
              from = "--shell-integration=enabled\\ no-rc";
            in
            assert lib.assertMsg (lib.hasInfix from old.buildPhase)
              "flake.nix: nixpkgs' kitty buildPhase no longer contains ${from}, update the substitution";
            lib.replaceStrings [ from ] [ "--shell-integration=enabled" ] old.buildPhase;

          # The test suite needs things the Nix build sandbox does not provide,
          # such as fonts. Build .#kitty-with-tests to run it.
          doCheck = false;

          meta = old.meta // {
            description = old.meta.description + " (built from source)";
          };
        });
    in
    {
      packages = forAllSystems (
        system:
        let
          kitty = mkKitty nixpkgs.legacyPackages.${system};
        in
        {
          inherit kitty;
          default = kitty;
          kitty-with-tests = kitty.overridePythonAttrs { doCheck = true; };
        }
      );

      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = lib.getExe self.packages.${system}.kitty;
        };
      });

      # For hacking on the source tree with `make`, using kitty's shell.nix
      devShells = forAllSystems (system: {
        default = import ./shell.nix { pkgs = nixpkgs.legacyPackages.${system}; };
      });

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt);
    };
}

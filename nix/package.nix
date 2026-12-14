{
  lib,
  stdenv,
  zig,
  callPackage,
  fetchgit,
  linkFarm,
  pkg-config,
  wayland-scanner,
  glslang,
  apple-sdk,
  pkgsStatic,
  useX11 ? false,
}:
let
  # Zig 0.17 crashes when linking the Nix Apple iconv dylib; its static build works.
  libiconv = pkgsStatic.libiconv;
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      ../build-support
      ../src
    ];
  };
  deps = callPackage ../deps.nix {
    # Keep disabled backends and dead upstream tarballs out of Zig's eager cached-package scan.
    # These optional packages still use pre-0.17 build APIs, hashes, or unreachable hosts
    # (pkg.machengine.org xcode-frameworks is unused because Darwin builds use apple-sdk).
    linkFarm =
      name: entries:
      linkFarm name (
        builtins.filter (
          entry:
          !(builtins.elem entry.name [
            "tree_sitter-0.25.0-8heIf51vAQConvVIgvm-9mVIbqh7yabZYqPXfOpS3YoG"
            "pugl-0.1.0-CUvtTqRjAQAQ2sX-zW39HvOnN8MLoyJQneShRiBG8F4n"
            "pugl-0.4.0-sVTl0TNnBQBSjAyctAh5h6b6dAWgH36eN9OOywpCF8BT"
            "N-V-__8AALShqgXkvqYU6f__FrA22SMWmi2TXCJjNTO1m8XJ"
          ])
        ) entries
      );
    # Match zon2nix's prefetch semantics with current nixpkgs fetchgit.
    fetchgit =
      args:
      fetchgit (
        builtins.removeAttrs args [ "ref" ]
        // lib.optionalAttrs (args ? ref) { tag = args.ref; }
        // {
          url = builtins.head (lib.splitString "?" args.url);
          fetchSubmodules = false;
        }
      );
  };
  runtime = callPackage ./runtime.nix { inherit useX11; };
in
stdenv.mkDerivation {
  pname = "vela";
  inherit version src;
  nativeBuildInputs = [
    zig
    pkg-config
  ]
  ++ lib.optionals stdenv.hostPlatform.isLinux [
    wayland-scanner
    glslang
  ]
  ++ lib.optionals stdenv.hostPlatform.isDarwin [ apple-sdk ]
  ++ runtime.nativeBuildInputs;
  buildInputs = runtime.libraries ++ lib.optionals stdenv.hostPlatform.isDarwin [ libiconv ];
  dontConfigure = true;
  strictDeps = true;
  # Zig owns C compilation and optimization flags.
  dontUseZigBuild = true;
  dontUseZigInstall = true;

  buildPhase = ''
    runHook preBuild
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
    mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
    export ZIG_LOCAL_PKG_DIR=${deps}
    # Keep bundled-library defaults; the Nix sandbox provides offline isolation.
    zig build compile-app \
      -Ddisable-update-install=true \
      ${lib.optionalString stdenv.hostPlatform.isLinux "-Dtarget=${stdenv.hostPlatform.parsed.cpu.name}-linux-gnu.2.35"} \
      ${lib.optionalString stdenv.hostPlatform.isDarwin "-Dmacos-sdk=${apple-sdk.sdkroot} -Dtarget=${stdenv.hostPlatform.parsed.cpu.name}-macos.${stdenv.hostPlatform.darwinMinVersion} --search-prefix ${lib.getLib libiconv} --search-prefix ${lib.getDev libiconv}"} \
      -Doptimize=ReleaseSmall -Dcpu=baseline -j2 --prefix "$TMPDIR/vela-install"
    runHook postBuild
  '';

  installPhase = runtime.install "$TMPDIR/vela-install/bin/vela" version;

  # Preserve the Zig-linked ELF; the wrapper supplies its loader and libraries.
  dontPatchELF = true;
  dontStrip = true;
  passthru = {
    inherit deps;
    updateScript = [ "${callPackage ./update-script.nix { }}/bin/vela-update" "source" ];
  };
  meta = {
    description = "Minecraft launcher built with Zig and DVUI";
    homepage = "https://github.com/HumXC/vela-launcher";
    mainProgram = "vela";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
      "x86_64-darwin"
      "aarch64-darwin"
    ];
  };
}

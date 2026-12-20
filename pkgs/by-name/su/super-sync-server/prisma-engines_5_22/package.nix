{
  autoPatchelfHook,
  fetchurl,
  lib,
  openssl,
  stdenv,
}:

# Prebuilt Prisma 5.22 engine binaries.
#
# The sync server pins `prisma` / `@prisma/client` 5.22.0, and nixpkgs only
# packages prisma-engines 6 and 7. Building the 5.22 engines from source is an
# expensive Rust build for a single consumer, and `npm ci --ignore-scripts`
# cannot run the engine download postinstall, so the published binaries are
# fetched directly. The commit hash is the one pinned by
# `@prisma/engines-version@5.22.0`.
let
  enginesCommit = "605197351a3c8bdd595af2d2a9bc3025bca48ea2";

  sources = {
    x86_64-linux = {
      platform = "debian-openssl-3.0.x";
      schemaEngineHash = "sha256-rzzzPHOpUM3GJvkhU08lQ7rNspdq3RKxMRRW9YZtvhU=";
      queryEngineHash = "sha256-ETwMIJMjMgZmjH6QGD7GVwYYlyx9mo2ydEeunFViCjQ=";
    };
    aarch64-linux = {
      platform = "linux-arm64-openssl-3.0.x";
      schemaEngineHash = "sha256-nwY82T7XiwcxzDglox1lUSpm5AGwHZ52tgiAdKNr5nA=";
      queryEngineHash = "sha256-JcUbhq35Xrw0QiInxA+vTBHuKXBdnmB1i0d9W0OizrI=";
    };
  };

  source =
    sources.${stdenv.hostPlatform.system}
      or (throw "prisma-engines_5_22: unsupported system ${stdenv.hostPlatform.system}");

  baseUrl = "https://binaries.prisma.sh/all_commits/${enginesCommit}/${source.platform}";

  schemaEngine = fetchurl {
    url = "${baseUrl}/schema-engine.gz";
    hash = source.schemaEngineHash;
  };

  queryEngine = fetchurl {
    url = "${baseUrl}/libquery_engine.so.node.gz";
    hash = source.queryEngineHash;
  };
in
stdenv.mkDerivation {
  pname = "prisma-engines_5_22";
  version = "5.22.0";

  dontUnpack = true;

  nativeBuildInputs = [ autoPatchelfHook ];
  # The engines dynamically link OpenSSL, which is not in the default search
  # path of a prebuilt binary on NixOS.
  buildInputs = [
    openssl
    stdenv.cc.cc.lib
  ];

  installPhase = ''
    runHook preInstall

    mkdir -p $out/bin $out/lib
    gunzip -c ${schemaEngine} > $out/bin/schema-engine
    chmod +x $out/bin/schema-engine
    gunzip -c ${queryEngine} > $out/lib/libquery_engine.so.node

    runHook postInstall
  '';

  # The binaries are already stripped upstream.
  dontStrip = true;

  meta = {
    description = "Collection of engines that power the core stack for Prisma 5.22";
    homepage = "https://www.prisma.io/";
    license = lib.licenses.asl20;
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "schema-engine";
    maintainers = with lib.maintainers; [
      pineapplehunter
      tebriel
      yzx9
    ];
  };
}

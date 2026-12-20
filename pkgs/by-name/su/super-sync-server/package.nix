{
  lib,
  super-productivity,
  bash,
  buildNpmPackage,
  coreutils,
  gawk,
  gnugrep,
  gnused,
  makeWrapper,
  nodejs,
  openssl,
  callPackage,
  prisma-engines_5_22 ? callPackage ./prisma-engines_5_22/package.nix { },
  stdenv,
}:

# Self-hosted SuperSync server for Super Productivity.
#
# Fastify + Prisma 5.22 + PostgreSQL. The server also serves its own landing
# page, auth pages and privacy/terms pages from `public/`, and it *generates
# files into that directory at boot* (index.html, privacy.html, terms.html).
# Because a Nix store path is read-only, `public` is a symlink into
# /var/lib/super-sync-server/public; the NixOS module repopulates it from
# `public.dist` before starting the service. See `services.super-sync-server`.
buildNpmPackage (finalAttrs: {
  pname = "super-sync-server";

  inherit (super-productivity)
    version
    src
    npmDeps
    makeCacheWritable
    npmDepsFetcherVersion
    ;

  nativeBuildInputs = [
    makeWrapper
    nodejs
    # Lets `prisma generate` detect the OpenSSL version instead of warning and
    # falling back to openssl-1.1.x.
    openssl
  ];

  env = {
    PRISMA_SCHEMA_ENGINE_BINARY = "${prisma-engines_5_22}/bin/schema-engine";
    PRISMA_QUERY_ENGINE_LIBRARY = "${prisma-engines_5_22}/lib/libquery_engine.so.node";
    PRISMA_HIDE_UPDATE_MESSAGE = "1";
    CHECKPOINT_DISABLE = "1";
  };

  buildPhase = ''
    runHook preBuild

    # The server imports these two workspaces, so their dist/ must exist before
    # tsc runs and before the runtime tree is assembled.
    (cd packages/sync-core && npm run build)
    (cd packages/shared-schema && npm run build)

    (cd packages/super-sync-server && \
      ${lib.getExe nodejs} ../../node_modules/prisma/build/index.js generate --schema=prisma/schema.prisma && \
      npm run build)

    # Assemble a production-only dependency tree in a separate directory: the
    # root devDependencies (Angular, Electron, Playwright, ...) must not end up
    # in the runtime closure.
    mkdir -p runtime/packages
    cp package.json package-lock.json runtime/
    for pkg in packages/*/; do
      name=$(basename "$pkg")
      if [ -f "$pkg/package.json" ]; then
        mkdir -p "runtime/packages/$name"
        cp "$pkg/package.json" "runtime/packages/$name/"
      fi
    done
    (cd runtime && npm ci --omit=dev --offline --ignore-scripts)

    # `prisma` is a workspace devDependency, but the CLI is required for
    # `prisma migrate deploy` at runtime. It is pinned exactly, so installing
    # it from the cache is deterministic.
    (cd runtime && npm install --offline --omit=dev --no-save --ignore-scripts prisma@5.22.0)
    patchShebangs runtime/node_modules

    # Generate the client against the production tree, then drop the schema
    # copy again (it is installed below from the real tree).
    cp -r packages/super-sync-server/prisma runtime/packages/super-sync-server/
    (cd runtime/packages/super-sync-server && \
      ${lib.getExe nodejs} ../../node_modules/prisma/build/index.js generate --schema=prisma/schema.prisma)
    rm -rf runtime/packages/super-sync-server/prisma

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    app=$out/share/super-sync-server
    serverApp=$app/packages/super-sync-server
    mkdir -p $serverApp $app/packages/sync-core $app/packages/shared-schema

    cp -r runtime/node_modules $app/node_modules
    # npm nests dependencies that conflict with the hoisted tree (currently
    # `nodemailer`) under the workspace directory.
    if [ -d runtime/packages/super-sync-server/node_modules ]; then
      cp -r runtime/packages/super-sync-server/node_modules $serverApp/node_modules
    fi

    cp -r packages/super-sync-server/dist \
      packages/super-sync-server/prisma \
      packages/super-sync-server/templates \
      packages/super-sync-server/scripts \
      $serverApp/
    cp packages/super-sync-server/package.json $serverApp/

    # Writable copy seed; `public` itself points at the service's state
    # directory because the server writes generated pages into it at boot.
    cp -r packages/super-sync-server/public $serverApp/public.dist
    ln -s /var/lib/super-sync-server/public $serverApp/public

    cp -r packages/sync-core/package.json packages/sync-core/dist \
      $app/packages/sync-core/
    cp -r packages/shared-schema/package.json packages/shared-schema/dist \
      $app/packages/shared-schema/

    # npm links every workspace into node_modules; the server only needs the
    # packages shipped above, so drop the symlinks whose targets are not part
    # of the output (the fixup phase rejects dangling symlinks).
    find $app/node_modules -xtype l -delete

    mkdir -p $out/bin

    makeWrapper ${lib.getExe nodejs} $out/bin/super-sync-server \
      --add-flags $serverApp/dist/src/index.js \
      --set-default NODE_ENV production \
      --set-default PORT 1900 \
      --set-default DATA_DIR /var/lib/super-sync-server \
      --prefix PATH : ${lib.makeBinPath [ openssl ]} \
      --set PRISMA_SCHEMA_ENGINE_BINARY ${prisma-engines_5_22}/bin/schema-engine \
      --set PRISMA_QUERY_ENGINE_LIBRARY ${prisma-engines_5_22}/lib/libquery_engine.so.node \
      --set PRISMA_HIDE_UPDATE_MESSAGE 1 \
      --set CHECKPOINT_DISABLE 1

    # Upstream's migrate-deploy.sh, not a bare `prisma migrate deploy`: some
    # migrations use CREATE/DROP INDEX CONCURRENTLY, which Prisma cannot run
    # inside its migration transaction, and the script recovers from the P3018
    # / P3009 that follows. It needs `timeout`, `sed`, `awk`, `grep` and `npx`
    # (with the local prisma CLI) on PATH.
    cat > $out/bin/super-sync-server-migrate <<'EOF'
    #!@shell@
    set -eu
    cd @serverApp@
    export PATH=@path@
    export PRISMA_SCHEMA_ENGINE_BINARY=@schemaEngine@
    export PRISMA_QUERY_ENGINE_LIBRARY=@queryEngine@
    export PRISMA_HIDE_UPDATE_MESSAGE=1
    export CHECKPOINT_DISABLE=1
    exec @shell@ @serverApp@/scripts/migrate-deploy.sh "$@"
    EOF
    substituteInPlace $out/bin/super-sync-server-migrate \
      --replace-fail '@shell@' ${stdenv.shell} \
      --replace-fail '@serverApp@' $serverApp \
      --replace-fail '@path@' "${
        lib.makeBinPath [
          bash
          nodejs
          coreutils
          gnused
          gawk
          gnugrep
          openssl
        ]
      }:$app/node_modules/.bin:$serverApp/node_modules/.bin" \
      --replace-fail '@schemaEngine@' ${prisma-engines_5_22}/bin/schema-engine \
      --replace-fail '@queryEngine@' ${prisma-engines_5_22}/lib/libquery_engine.so.node
    chmod +x $out/bin/super-sync-server-migrate

    runHook postInstall
  '';

  meta = {
    description = "Self-hosted server for Super Productivity";
    longDescription = ''
      SuperSync is the sync backend for Super Productivity.
      It stores the encrypted operation log in PostgreSQL and serves the
      server's landing, sign-in and legal pages.
    '';
    homepage = "https://super-productivity.com";
    license = lib.licenses.mit;
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "super-sync-server";
    maintainers = with lib.maintainers; [
      eljamm
    ];
  };
})

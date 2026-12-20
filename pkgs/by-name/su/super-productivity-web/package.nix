# This is a static web build of Super Productivity (the Angular/PWA app).
#
# The Electron desktop app is pkgs.super-productivity in Nixpkgs, whereas this
# package only produces the browser bundle that a web server can serve.

{
  lib,
  super-productivity,
  buildNpmPackage,
  # Must match where the files are mounted: "/" for a standalone site, "/app/"
  # when served next to the SuperSync server so that the app resolves its
  # assets correctly.
  baseHref ? "/",
}:
buildNpmPackage (finalAttrs: {
  pname = "super-productivity-web";

  inherit (super-productivity)
    version
    src
    npmDeps
    makeCacheWritable
    npmDepsFetcherVersion
    ;

  env = {
    ELECTRON_SKIP_BINARY_DOWNLOAD = "1";
    CHROMEDRIVER_SKIP_DOWNLOAD = "true";
    # Use JavaScript Sass implementation instead bundled Dart executable.
    NG_BUILD_SASS_EMBEDDED = "false";
  };

  buildPhase = ''
    runHook preBuild

    # Npm hooks do not install packages for the plugins. The build
    # script does install the packages, but it does not handle patching
    # the shebangs.
    find packages -name package-lock.json | while read -r p; do
      npm --prefix "$(dirname "$p")" ci --ignore-scripts
    done
    patchShebangs packages

    npm run prepare
    npm run buildFrontend:prodWeb -- --base-href ${baseHref}

    # Source maps are over half the output and the service worker never
    # fetches them.
    find dist/browser -name '*.map' -delete

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p $out/share/super-productivity-web
    cp -r dist/browser/. $out/share/super-productivity-web/

    runHook postInstall
  '';

  meta = {
    description = "To-Do List / Time Tracker in the browser";
    longDescription = ''
      Browser build of Super Productivity, the to-do list / time tracker with
      integrated time-boxing.

      The data is stored in the browser's IndexedDB.
      Use a sync provider to share it between devices.
    '';
    inherit (super-productivity.meta)
      homepage
      license
      platforms
      maintainers
      ;
  };
})

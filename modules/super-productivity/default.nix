{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.super-productivity;

  inherit (lib)
    filterAttrs
    literalExpression
    mkEnableOption
    mkIf
    mkOption
    types
    ;

  # The bundle is mounted at /app/ when it shares an origin with the SuperSync
  # server (mirroring upstream's `-bundle` image), and at / otherwise.
  baseHref = if cfg.syncServer.enable then "/app/" else "/";
  webPackage = cfg.package.override { inherit baseHref; };
  webRoot = if cfg.syncServer.enable then "app" else ".";

  syncProvider =
    if cfg.syncServer.enable then
      "SuperSync"
    else if cfg.sync.webDav.baseUrl != null then
      "WebDAV"
    else
      cfg.sync.provider;

  # Partial GlobalConfig.sync override, read by the app from
  # /assets/sync-config-default-override.json. Only non-null values are
  # emitted so the app's own defaults stay in effect.
  syncConfig = filterAttrs (_: v: v != null) {
    syncProvider = syncProvider;
    syncInterval = if cfg.sync.interval != null then cfg.sync.interval * 60000 else null;
    isCompressionEnabled = cfg.sync.compression;
    isEncryptionEnabled = cfg.sync.encryption;
    superSync = if cfg.syncServer.enable then { baseUrl = cfg.syncServer.publicUrl; } else null;
    webDav =
      if cfg.sync.webDav.baseUrl != null then
        filterAttrs (_: v: v != null) {
          baseUrl = cfg.sync.webDav.baseUrl;
          userName = cfg.sync.webDav.userName;
          syncFolderPath = cfg.sync.webDav.syncFolderPath;
        }
      else
        null;
  };

  site = pkgs.runCommand "super-productivity-web-site" { } (
    ''
      mkdir -p $out/${webRoot}
      cp -r ${webPackage}/share/super-productivity-web/. $out/${webRoot}/
      # The store copies are read-only; the JSON below is written in place.
      chmod -R u+w $out
      mkdir -p $out/${webRoot}/assets
      cp ${pkgs.writeText "sync-config-default-override.json" (builtins.toJSON syncConfig)} \
        $out/${webRoot}/assets/sync-config-default-override.json
    ''
    # The app fetches the sync defaults with an absolute /assets/ URL, so in
    # the /app/ layout they must also be reachable at the origin root.
    + lib.optionalString cfg.syncServer.enable ''
      mkdir -p $out/assets
      cp $out/app/assets/sync-config-default-override.json $out/assets/
    ''
  );

  # A Caddy site address must be a host (optionally with scheme), whereas the
  # nginx vhost is keyed by the bare name.
  caddyAddress =
    if lib.hasInfix "://" cfg.virtualHost then cfg.virtualHost else "http://${cfg.virtualHost}";

  # Caddy's handle blocks are mutually exclusive and ordered by matcher
  # specificity, so the exact paths win over the /app/ prefix and the catch-all.
  # reverse_proxy upgrades websockets on its own (/api/sync/ws).
  caddySite =
    if cfg.syncServer.enable then
      ''
        handle /app {
            redir /app/ 301
        }
        handle /app/* {
            root * ${site}
            try_files {path} {path}/ /app/index.html
            file_server
        }
        handle /assets/sync-config-default-override.json {
            root * ${site}
            file_server
        }
        handle {
            reverse_proxy ${cfg.syncServer.url}
        }
      ''
    else
      ''
        root * ${site}
        try_files {path} {path}/ /index.html
        file_server
      '';

  nginxLocations =
    if cfg.syncServer.enable then
      {
        "/app/" = {
          root = site;
          tryFiles = "$uri $uri/ /app/index.html";
        };
        "= /app".return = "301 /app/";
        # The app loads its sync defaults from an absolute /assets/ URL.
        "= /assets/sync-config-default-override.json".root = site;
        # Landing page, /api and /api/sync/ws all come from the sync server, so
        # the web app and the sync API share one origin (no CORS needed).
        "/" = {
          proxyPass = cfg.syncServer.url;
          proxyWebsockets = true;
          recommendedProxySettings = true;
        };
      }
    else
      {
        "/" = {
          root = site;
          tryFiles = "$uri $uri/ /index.html";
        };
      };
in
{
  options.services.super-productivity = {
    enable = mkEnableOption "the Super Productivity web app";
    package = lib.mkPackageOption pkgs "super-productivity-web" { };

    virtualHost = mkOption {
      type = types.str;
      default = "superproductivity.localhost";
      description = ''
        Name of the nginx virtual host, or site address for Caddy. TLS settings
        such as `enableACME` and `forceSSL` can be set on
        {option}`services.nginx.virtualHosts.${cfg.virtualHost}` in the usual
        way. For Caddy the address is `http://''${virtualHost}` unless the value
        already contains a scheme, so set e.g.
        `virtualHost = "https://sp.example.com"` to get automatic TLS.
      '';
    };

    webserver = mkOption {
      type = types.enum [
        "nginx"
        "caddy"
        "none"
      ];
      default = "nginx";
      description = ''
        Reverse proxy to configure. Use `caddy` on hosts where Caddy already
        owns ports 80 and 443, and `none` to declare the virtual host yourself.
      '';
    };

    syncServer = {
      enable = mkEnableOption ''
        serving the app at `/app/` next to a SuperSync server and proxying
        everything else to it
      '';

      url = mkOption {
        type = types.str;
        default = "http://127.0.0.1:1900";
        description = ''
          Internal URL of the SuperSync server that nginx proxies to. Matches
          the default of {option}`services.super-sync-server.host` and
          {option}`services.super-sync-server.port`.
        '';
      };

      publicUrl = mkOption {
        type = types.str;
        default = "https://${cfg.virtualHost}";
        defaultText = literalExpression ''"https://''${config.services.super-productivity.virtualHost}"'';
        description = ''
          URL the browser uses to reach the SuperSync server. Written into the
          app's sync defaults; the address it was opened from is shared with
          the user's other devices.
        '';
      };
    };

    sync = {
      provider = mkOption {
        type = types.nullOr (
          types.enum [
            "WebDAV"
            "SuperSync"
            "Nextcloud"
            "Dropbox"
            "OneDrive"
            "LocalFile"
          ]
        );
        default = null;
        description = ''
          Default sync provider. Inferred from {option}`syncServer.enable` or
          {option}`sync.webDav.baseUrl` when left unset.
        '';
      };

      interval = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = "Sync interval in minutes. The app default is used when unset.";
      };

      compression = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = "Default for compression of sync data.";
      };

      encryption = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = ''
          Default for encryption of sync data. The encryption key itself is
          never set here; the user enters it in the app.
        '';
      };

      webDav = {
        baseUrl = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "https://cloud.example.com/remote.php/dav/files/user/super-productivity";
          description = "Default WebDAV server URL.";
        };

        userName = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Default WebDAV user name.";
        };

        syncFolderPath = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Default WebDAV folder.";
        };
      };
    };

    openFirewall = mkEnableOption "the HTTP and HTTPS ports in the firewall";
  };

  config = mkIf cfg.enable (
    lib.mkMerge [
      {
        networking.firewall.allowedTCPPorts = lib.optionals cfg.openFirewall [
          80
          443
        ];
      }

      (lib.mkIf (cfg.webserver == "nginx") {
        services.nginx = {
          enable = lib.mkDefault true;
          virtualHosts.${cfg.virtualHost}.locations = nginxLocations;
        };
      })

      (lib.mkIf (cfg.webserver == "caddy") {
        services.caddy = {
          enable = lib.mkDefault true;
          virtualHosts.${caddyAddress}.extraConfig = caddySite;
        };
      })
    ]
  );
}

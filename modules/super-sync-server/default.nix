{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.super-sync-server;

  inherit (lib)
    concatStringsSep
    literalExpression
    mkEnableOption
    mkIf
    mkOption
    optional
    optionalAttrs
    types
    ;

  # The server runs as "supersync" and connects to the local database over the
  # Unix socket, where peer authentication requires the role and the system
  # user to have the same name.
  user = "supersync";
  group = "supersync";
  dataDir = "/var/lib/super-sync-server";

  # WEBAUTHN_RP_ID is the hostname without scheme or port; passkeys are bound
  # to it, so it cannot change later without invalidating every credential.
  publicHost =
    let
      withoutScheme = lib.removePrefix "https://" (lib.removePrefix "http://" cfg.publicUrl);
      withoutPath = lib.head (lib.splitString "/" withoutScheme);
    in
    lib.head (lib.splitString ":" withoutPath);

  privacyEnv =
    optionalAttrs (cfg.privacy.contactName != null) {
      PRIVACY_CONTACT_NAME = cfg.privacy.contactName;
      PRIVACY_ADDRESS_STREET = cfg.privacy.addressStreet;
      PRIVACY_ADDRESS_CITY = cfg.privacy.addressCity;
      PRIVACY_ADDRESS_COUNTRY = cfg.privacy.addressCountry;
      PRIVACY_CONTACT_EMAIL = cfg.privacy.contactEmail;
    }
    // optionalAttrs (cfg.privacy.hostingProvider != null) {
      PRIVACY_HOSTING_PROVIDER = cfg.privacy.hostingProvider;
    }
    // optionalAttrs (cfg.privacy.supervisoryAuthority != null) {
      PRIVACY_SUPERVISORY_AUTHORITY = cfg.privacy.supervisoryAuthority;
    }
    // optionalAttrs (cfg.privacy.dataRegion != null) {
      PRIVACY_DATA_REGION = cfg.privacy.dataRegion;
    };

  localDatabaseUrl =
    "postgresql://${user}@localhost/${cfg.database.name}"
    + "?host=/run/postgresql&connection_limit=10&pool_timeout=10";

  environment = {
    NODE_ENV = cfg.nodeEnv;
    HOST = cfg.host;
    PORT = toString cfg.port;
    DATA_DIR = dataDir;
    PUBLIC_URL = cfg.publicUrl;
    CORS_ORIGINS = concatStringsSep "," cfg.corsOrigins;
    TRUST_PROXY = concatStringsSep "," cfg.trustProxy;
    WEBAUTHN_RP_ID = cfg.webauthn.rpId;
    WEBAUTHN_ORIGIN = cfg.webauthn.origin;
    SUPERSYNC_REVISION = cfg.package.version;
  }
  // optionalAttrs (cfg.webauthn.rpName != null) {
    WEBAUTHN_RP_NAME = cfg.webauthn.rpName;
  }
  // optionalAttrs (cfg.allowedEmails != [ ]) {
    ALLOWED_EMAILS = concatStringsSep "," cfg.allowedEmails;
  }
  // optionalAttrs (cfg.storageQuotaBytes != null) {
    SUPERSYNC_DEFAULT_STORAGE_QUOTA_BYTES = toString cfg.storageQuotaBytes;
  }
  // optionalAttrs cfg.captureConnector.enable {
    CAPTURE_CONNECTOR_ENABLED = "true";
  }
  // optionalAttrs (cfg.smtp.host != null) {
    SMTP_HOST = cfg.smtp.host;
    SMTP_PORT = toString cfg.smtp.port;
    SMTP_SECURE = lib.boolToString cfg.smtp.secure;
    SMTP_FROM = cfg.smtp.from;
  }
  // optionalAttrs (cfg.smtp.user != null) {
    SMTP_USER = cfg.smtp.user;
  }
  // optionalAttrs cfg.database.createLocally {
    DATABASE_URL = localDatabaseUrl;
  }
  // privacyEnv
  // cfg.environment;

  credentials = [
    "jwt-secret:${cfg.jwtSecretFile}"
  ]
  ++ optional (cfg.database.urlFile != null) "database-url:${cfg.database.urlFile}"
  ++ optional (cfg.smtp.passwordFile != null) "smtp-password:${cfg.smtp.passwordFile}";

  # Shell snippet that loads file-provided secrets into the environment. Used
  # by both the migration pre-start hook and the main process.
  exportSecrets =
    lib.optionalString (cfg.database.urlFile != null) ''
      export DATABASE_URL="$(${lib.getExe' pkgs.coreutils "cat"} "$CREDENTIALS_DIRECTORY/database-url")"
    ''
    + lib.optionalString (cfg.smtp.passwordFile != null) ''
      export SMTP_PASS="$(${lib.getExe' pkgs.coreutils "cat"} "$CREDENTIALS_DIRECTORY/smtp-password")"
    ''
    + ''
      export JWT_SECRET="$(${lib.getExe' pkgs.coreutils "cat"} "$CREDENTIALS_DIRECTORY/jwt-secret")"
    '';
in
{
  options.services.super-sync-server = {
    enable = mkEnableOption "the SuperSync server for Super Productivity";
    package = lib.mkPackageOption pkgs "super-sync-server" { };

    host = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = ''
        Address the server listens on. The server is meant to be put behind a
        reverse proxy, which is why it only listens on loopback by default.
      '';
    };

    port = mkOption {
      type = types.port;
      default = 1900;
      description = "TCP port the server listens on.";
    };

    publicUrl = mkOption {
      type = types.str;
      example = "https://sync.example.com";
      description = ''
        Publicly reachable base URL, without a trailing slash. Used for links
        in e-mails and as the WebAuthn origin. Must start with `https://` when
        {option}`nodeEnv` is `production`.
      '';
    };

    nodeEnv = mkOption {
      type = types.enum [
        "production"
        "development"
      ];
      default = "production";
      description = ''
        Value of `NODE_ENV`. In `production` the server refuses to start with a
        non-HTTPS {option}`publicUrl`; `development` allows plain HTTP, but
        passkeys and the service worker require a secure context, so this is
        only useful on `localhost`.
      '';
    };

    jwtSecretFile = mkOption {
      type = types.path;
      description = ''
        File containing the JWT signing secret (at least 32 characters), for
        example generated with `openssl rand -base64 32`.
      '';
    };

    corsOrigins = mkOption {
      type = types.listOf types.str;
      default = [ cfg.publicUrl ];
      defaultText = literalExpression "[ config.services.super-sync-server.publicUrl ]";
      description = ''
        Allowed CORS origins. Only needed when the web app is served from a
        different origin than this server; when both are on the same origin no
        CORS header is required.
      '';
    };

    trustProxy = mkOption {
      type = types.listOf types.str;
      default = [ "loopback" ];
      description = ''
        Peers whose `X-Forwarded-*` headers are trusted, as proxy-addr
        keywords, IP addresses or CIDR ranges.
      '';
    };

    webauthn = {
      rpId = mkOption {
        type = types.str;
        default = publicHost;
        defaultText = literalExpression "hostname of publicUrl";
        description = ''
          WebAuthn relying-party ID: the hostname without scheme or port.
          Passkeys are bound to this value, so changing it invalidates every
          credential already registered.
        '';
      };

      rpName = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Name shown in the user's passkey prompt.";
      };

      origin = mkOption {
        type = types.str;
        default = cfg.publicUrl;
        defaultText = literalExpression "config.services.super-sync-server.publicUrl";
        description = "Origin where users reach the sign-in pages.";
      };
    };

    allowedEmails = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        Restrict registration to these addresses or `*@domain` patterns. Only
        meaningful together with SMTP; unset means anyone who can reach the
        server may register.
      '';
    };

    storageQuotaBytes = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "Per-user storage quota in bytes (server default: 100 MiB).";
    };

    smtp = {
      host = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          SMTP host. When unset the server runs in "private install" mode: it
          prints a one-time setup code to the journal instead of sending
          e-mails, and the first visitor creates the owner account.
        '';
      };

      port = mkOption {
        type = types.port;
        default = 587;
        description = "SMTP port.";
      };

      secure = mkOption {
        type = types.bool;
        default = false;
        description = "Use implicit TLS (usually port 465).";
      };

      user = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "SMTP user name.";
      };

      passwordFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "File containing the SMTP password.";
      };

      from = mkOption {
        type = types.str;
        default = ''"SuperSync" <noreply@example.com>'';
        description = "From address of outgoing e-mails.";
      };
    };

    captureConnector.enable = mkEnableOption "the AI assistant capture connector (`/mcp`)";

    privacy = {
      contactName = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Name of the data controller. Setting the five contact options makes
          the server publish `/privacy.html`; leaving all of them unset
          disables the legal pages and the registration consent notice.
        '';
      };
      addressStreet = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Street address of the data controller.";
      };
      addressCity = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "City (and postal code) of the data controller.";
      };
      addressCountry = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Country of the data controller.";
      };
      contactEmail = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Contact e-mail address of the data controller.";
      };
      hostingProvider = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional hosting provider block included in the privacy policy.";
      };
      supervisoryAuthority = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional data-protection supervisory authority included in the privacy policy.";
      };
      dataRegion = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Operator-asserted storage region label; only `EU`/`EEA` shows a badge.";
      };
    };

    database = {
      createLocally = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Provision a local PostgreSQL database and connect to it over the
          Unix socket with peer authentication.
        '';
      };

      name = mkOption {
        type = types.str;
        default = "supersync";
        description = "Database name.";
      };

      urlFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = ''
          File containing a complete `DATABASE_URL` for an external database.
          Required when {option}`database.createLocally` is disabled. Append
          `?connection_limit=N&pool_timeout=10` to bound Prisma's connection
          pool, which is otherwise sized from the host's CPU count.
        '';
      };
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = literalExpression ''
        {
          LOG_LEVEL = "debug";
          NODE_OPTIONS = "--max-old-space-size=512";
        }
      '';
      description = "Extra environment variables for the service.";
    };

    openFirewall = mkEnableOption "the SuperSync server port in the firewall";
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.nodeEnv == "development" || lib.hasPrefix "https://" cfg.publicUrl;
        message = ''
          services.super-sync-server.publicUrl must start with https:// when
          nodeEnv is "production". Set nodeEnv = "development" only for
          localhost testing (passkeys need a secure context).
        '';
      }
      {
        assertion = cfg.database.createLocally || cfg.database.urlFile != null;
        message = ''
          services.super-sync-server.database.urlFile is required when
          database.createLocally is disabled.
        '';
      }
      {
        assertion = !cfg.database.createLocally || cfg.database.urlFile == null;
        message = ''
          services.super-sync-server.database.createLocally and
          database.urlFile are mutually exclusive.
        '';
      }
      {
        assertion =
          let
            set = lib.filter (v: v != null) [
              cfg.privacy.contactName
              cfg.privacy.addressStreet
              cfg.privacy.addressCity
              cfg.privacy.addressCountry
              cfg.privacy.contactEmail
            ];
          in
          set == [ ] || lib.length set == 5;
        message = ''
          The five PRIVACY_CONTACT_NAME/ADDRESS_STREET/ADDRESS_CITY/
          ADDRESS_COUNTRY/CONTACT_EMAIL settings must be either all set or all
          unset.
        '';
      }
      {
        assertion = !(lib.hasPrefix "http" cfg.webauthn.rpId) && !(lib.hasInfix ":" cfg.webauthn.rpId);
        message = ''
          services.super-sync-server.webauthn.rpId must be a bare hostname
          (no scheme, no port).
        '';
      }
      {
        assertion = (cfg.smtp.user == null) == (cfg.smtp.passwordFile == null);
        message = ''
          services.super-sync-server.smtp.user and smtp.passwordFile must be
          set together.
        '';
      }
    ];

    users.users.${user} = {
      isSystemUser = true;
      group = group;
      home = dataDir;
      description = "SuperSync server";
    };
    users.groups.${group} = { };

    services.postgresql = optionalAttrs cfg.database.createLocally {
      enable = lib.mkDefault true;
      ensureDatabases = [ cfg.database.name ];
      ensureUsers = [
        {
          name = user;
          ensureDBOwnership = true;
        }
      ];
    };

    networking.firewall.allowedTCPPorts = lib.optional cfg.openFirewall cfg.port;

    systemd.services.super-sync-server = {
      description = "SuperSync server for Super Productivity";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ] ++ optional cfg.database.createLocally "postgresql.target";
      requires = optional cfg.database.createLocally "postgresql.target";

      environment = environment;

      preStart = ''
        ${exportSecrets}

        # The server writes generated pages into public/ at boot, so it cannot
        # live in the read-only store. Refresh the writable copy, then run the
        # database migrations (idempotent).
        ${lib.getExe' pkgs.coreutils "rm"} -rf "$STATE_DIRECTORY/public"
        ${lib.getExe' pkgs.coreutils "cp"} -r ${cfg.package}/share/super-sync-server/packages/super-sync-server/public.dist "$STATE_DIRECTORY/public"
        ${lib.getExe' pkgs.coreutils "chmod"} -R u+w "$STATE_DIRECTORY/public"

        ${lib.getExe' cfg.package "super-sync-server-migrate"}
      '';

      script = ''
        ${exportSecrets}
        exec ${lib.getExe cfg.package}
      '';

      serviceConfig = {
        User = user;
        Group = group;
        StateDirectory = "super-sync-server";
        StateDirectoryMode = "0700";
        WorkingDirectory = "${cfg.package}/share/super-sync-server/packages/super-sync-server";

        LoadCredential = credentials;

        Restart = "on-failure";
        RestartSec = 5;
        KillSignal = "SIGTERM";
        # Graceful shutdown closes every WebSocket connection.
        TimeoutStopSec = 90;
        LimitNOFILE = 65535;
        UMask = "0077";

        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        ReadWritePaths = [ dataDir ];
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        LockPersonality = true;
      };
    };
  };
}

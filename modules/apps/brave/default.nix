{
  lib,
  config,
  pkgs,
  username,
  constants,
  ...
}:
let
  cfg = config.apps.brave;
  inherit (constants) isDarwin isLinux homeDir;
  toolchain = config.apps.javascript-toolchain;
  cdpPort = 9222;
  mainProfileDir =
    if isDarwin then
      "${homeDir}/Library/Application Support/BraveSoftware/Brave-Browser"
    else
      "${homeDir}/.config/BraveSoftware/Brave-Browser";
  agentProfileDir =
    if isDarwin then
      "${homeDir}/Library/Application Support/BraveSoftware/Brave-Agent"
    else
      "${homeDir}/.config/brave-agent";
  braveExe =
    if isDarwin then
      "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"
    else
      "${pkgs.brave}/bin/brave";

  braveAgentLauncher = pkgs.writeShellApplication {
    name = "brave-agent";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      profile=${lib.escapeShellArg agentProfileDir}
      mkdir -p "$profile"
      chmod 700 "$profile"
      exec ${lib.escapeShellArg braveExe} \
        "--user-data-dir=$profile" \
        --remote-debugging-address=127.0.0.1 \
        --remote-debugging-port=${toString cdpPort} \
        --no-first-run \
        --no-default-browser-check \
        "$@"
    '';
  };

  # Bridges Claude/Codex to Brave via official chrome-devtools-mcp:
  # - If `brave-agent` is listening on 127.0.0.1:9222 (dedicated persistent
  #   profile for unattended/headless work), attach there.
  # - Otherwise attach via --autoConnect to your main Brave profile (requires
  #   enabling brave://inspect/#remote-debugging and clicking Allow in Brave).
  braveMcpWrapper = pkgs.writeShellApplication {
    name = "rgo-brave-mcp";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.python3
      toolchain.node.package
    ];
    text = ''
      mcp_bin=${lib.escapeShellArg "${toolchain.npm.binDir}/chrome-devtools-mcp"}
      if [ ! -x "$mcp_bin" ]; then
        echo "rgo-brave-mcp: chrome-devtools-mcp is not installed yet; run update-javascript-toolchain" >&2
        exit 1
      fi
      export PATH="${toolchain.node.binDir}:$PATH"
      if python3 -c "import socket, sys; s = socket.create_connection(('127.0.0.1', ${toString cdpPort}), timeout=0.4); s.close()" 2>/dev/null; then
        exec "$mcp_bin" --browserUrl="http://127.0.0.1:${toString cdpPort}" "$@"
      fi
      exec "$mcp_bin" --autoConnect --userDataDir=${lib.escapeShellArg mainProfileDir} "$@"
    '';
  };

  # Brave force-installs these through Chromium's WebAppInstallForceList
  # policy: a real PWA when the site has a manifest, a windowed shortcut
  # otherwise. Plain-HTTP origins are marked trustworthy so their manifests
  # count too (PWAs need a secure context).
  # https://chromeenterprise.google/policies/#WebAppInstallForceList
  webAppUrls = lib.attrValues cfg.webApps;
  policies = lib.optionalAttrs (cfg.webApps != { }) {
    WebAppInstallForceList = lib.mapAttrsToList (name: url: {
      inherit url;
      default_launch_container = "window";
      create_desktop_shortcut = false;
      fallback_app_name = name;
    }) cfg.webApps;
    OverrideSecurityRestrictionsOnInsecureOrigin = map (
      url: lib.head (builtins.match "(http://[^/]+).*" url)
    ) (lib.filter (lib.hasPrefix "http://") webAppUrls);
  };
  darwinPolicyFile = pkgs.writeText "com.brave.Browser.plist" (
    lib.generators.toPlist { escape = true; } policies
  );
  darwinPolicyPath = "/Library/Managed Preferences/com.brave.Browser.plist";
in
{
  options.apps.brave = {
    enable = lib.mkEnableOption "Enable Brave web browser";

    webApps = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        "YouTube Music" = "https://music.youtube.com/";
      };
      description = "Web apps Brave installs as standalone apps, by name and URL.";
    };

    agentBrowser = {
      enable = lib.mkEnableOption "Brave CDP agent access (brave-agent launcher + chrome-devtools-mcp)";

      mcpCommand = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        readOnly = true;
        default = if cfg.enable && cfg.agentBrowser.enable then lib.getExe braveMcpWrapper else null;
        description = "Absolute path to the Brave MCP wrapper binary when enabled.";
      };
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (lib.mkIf cfg.agentBrowser.enable {
        apps.javascript-toolchain = {
          enable = true;
          npm.cliPackages.chrome-devtools-mcp = {
            package = "chrome-devtools-mcp@latest";
            binaries = [ "chrome-devtools-mcp" ];
          };
        };

        environment.systemPackages = [
          braveAgentLauncher
          braveMcpWrapper
        ];
      })
      (lib.optionalAttrs isLinux {
        environment.systemPackages = [ pkgs.brave ];
        environment.etc."brave/policies/managed/rgo.json" = lib.mkIf (policies != { }) {
          text = builtins.toJSON policies;
        };

        home-manager.users.${username}.xdg.mimeApps = {
          enable = true;
          defaultApplications = lib.genAttrs [
            "application/xhtml+xml"
            "text/html"
            "x-scheme-handler/http"
            "x-scheme-handler/https"
          ] (_: [ "brave-browser.desktop" ]);
        };
      })

      (lib.optionalAttrs isDarwin {
        homebrew.casks = [ "brave-browser" ];

        # Machine-wide managed preferences are Chromium's policy source on an
        # unenrolled Mac. Brave applies changes on its next policy refresh.
        system.activationScripts.extraActivation.text = lib.mkAfter (
          if policies == { } then
            ''
              rm -f ${lib.escapeShellArg darwinPolicyPath}
            ''
          else
            ''
              if ! cmp -s ${darwinPolicyFile} ${lib.escapeShellArg darwinPolicyPath}; then
                mkdir -p "/Library/Managed Preferences"
                install -m 0644 -o root -g wheel ${darwinPolicyFile} ${lib.escapeShellArg darwinPolicyPath}
                killall cfprefsd 2>/dev/null || true
              fi
            ''
        );

        home-manager.users.${username} =
          { lib, ... }:
          {
            home.packages = [ pkgs.duti ];

            home.activation.braveDefaultBrowser = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
              if [ -d "/Applications/Brave Browser.app" ]; then
                set_brave_handler() {
                  handler="$1"
                  shift

                  if [ "$(${lib.getExe pkgs.duti} -d "$handler" 2>/dev/null || true)" = "com.brave.Browser" ]; then
                    return
                  fi

                  ${lib.getExe pkgs.duti} -s com.brave.Browser "$handler" "$@" || true

                  if [ "$(${lib.getExe pkgs.duti} -d "$handler" 2>/dev/null || true)" != "com.brave.Browser" ]; then
                    echo "warning: macOS refused to set Brave as the handler for $handler; choose Brave under System Settings > Desktop & Dock > Default web browser" >&2
                  fi
                }

                set_brave_handler http
                set_brave_handler https
                set_brave_handler public.html all
              fi
            '';
          };
      })
    ]
  );
}

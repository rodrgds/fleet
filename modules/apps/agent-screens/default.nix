# Isolated per-session Xvnc agent screens (rgo-space) and desktop MCP server.
# Linux-only: relies on systemd user slices, TigerVNC Xvnc with DRI3 render
# nodes, and X11 tooling.
{
  config,
  constants,
  lib,
  pkgs,
  username,
  ...
}:
let
  cfg = config.apps.agent-screens;
  inherit (constants) isLinux;

  chromeBin =
    if config.apps.google-chrome.enable then
      "${pkgs.google-chrome}/bin/google-chrome-stable"
    else
      "google-chrome-stable";

  rgoSpace = pkgs.writeShellApplication {
    name = "rgo-space";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.openbox
      pkgs.python3
      pkgs.systemd
      pkgs.tailscale
      pkgs.tigervnc
    ];
    text = ''
      export RGO_LIBCRYPTO=${lib.escapeShellArg "${pkgs.openssl.out}/lib/libcrypto.so.3"}
      exec python3 ${./rgo_space.py} "$@"
    '';
  };

  rgoDesktopMcp = pkgs.writeShellApplication {
    name = "rgo-desktop-mcp";
    runtimeInputs = [
      pkgs.bash
      pkgs.coreutils
      pkgs.imagemagick
      pkgs.python3
      pkgs.tailscale
      pkgs.xdotool
      pkgs.xdpyinfo
      pkgs.xmodmap
      pkgs.xprop
      pkgs.xwininfo
    ]
    ++ lib.optional config.apps.google-chrome.enable pkgs.google-chrome;
    text = ''
      export RGO_CHROME_BIN=${lib.escapeShellArg chromeBin}
      exec python3 ${./desktop_mcp.py} "$@"
    '';
  };

  # When Chrome is launched inside an agent space (:101..:140), isolate its
  # profile automatically so it never redirects URLs to the user's personal
  # browser window or prompts for a keyring password.
  chromeSpaceWrapper = lib.hiPrio (
    pkgs.writeShellScriptBin "google-chrome-stable" ''
      screen="''${DISPLAY%.0}"
      case " $*" in
        *" --headless"* | *" --window-"* | *" --start-"* | *" --kiosk"*) ;;
        *)
          case "$screen" in
            :1[0-9][0-9]) set -- --start-maximized "$@" ;;
          esac
          ;;
      esac
      case "$screen $*" in
        *" --headless"* | *" --user-data-dir"*) ;;
        :1[0-9][0-9]" "*)
          space="$HOME/.cache/rgo-spaces/$(( ''${screen#:} - 100 ))"
          if [ -d "$space" ] && [ -z "''${CHROME_USER_DATA_DIR:-}" ] &&
            ${lib.getExe rgoSpace} list 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q "^''${space##*/}[[:space:]]"; then
            set -- "--user-data-dir=$space/chrome" --no-first-run --no-default-browser-check --password-store=basic "$@"
          fi
          ;;
      esac
      exec ${pkgs.google-chrome}/bin/google-chrome-stable "$@"
    ''
  );
in
{
  options.apps.agent-screens = {
    enable = lib.mkEnableOption "Isolated per-session Xvnc agent screens and desktop MCP server";

    mcpCommand = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      readOnly = true;
      default = if isLinux && cfg.enable then lib.getExe rgoDesktopMcp else null;
      description = "Absolute path to the desktop MCP server binary when enabled on Linux.";
    };
  };
}
// lib.optionalAttrs isLinux {
  config = lib.mkIf cfg.enable {
    # Keep systemd-tmpfiles from removing the live control socket in /tmp after 10 days.
    systemd.tmpfiles.rules = [
      "x /tmp/rgo-spaces"
    ];

    environment.systemPackages = [
      rgoSpace
      rgoDesktopMcp
    ]
    ++ lib.optional config.apps.google-chrome.enable chromeSpaceWrapper;

    home-manager.users.${username} = {
      # Memory cap per agent screen so a runaway browser or Electron build is
      # stopped inside its own space without stalling the host.
      systemd.user.slices."rgo-space-" = {
        Unit.Description = "Isolated agent screen slice";
        Slice = {
          MemoryMax = "6G";
          MemorySwapMax = "1G";
        };
      };

      systemd.user.services.rgo-spaced = {
        Unit.Description = "Isolated per-session agent screens daemon (rgo-space)";
        Service = {
          ExecStart = "${lib.getExe rgoSpace} daemon";
          Restart = "on-failure";
          RestartSec = 5;
        };
        Install.WantedBy = [ "default.target" ];
      };
    };
  };
}

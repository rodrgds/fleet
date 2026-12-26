{
  lib,
  config,
  pkgs,
  username,
  constants,
  ...
}:
let
  cfg = config.apps.gamemode;
  inherit (constants) isLinux;

  # Automatically throttle background coding-agent cgroups while any game is
  # active under GameMode, and restore full CPU/IO weight the instant it exits.
  gamemodeAgentsHook = pkgs.writeShellApplication {
    name = "gamemode-agents-hook";
    runtimeInputs = [ pkgs.systemd ];
    text = ''
      slices=(
        app-t3code-agents.slice
        rgo-space.slice
      )

      case "''${1:-}" in
        start)
          for slice in "''${slices[@]}"; do
            systemctl --user set-property --runtime "$slice" \
              CPUWeight=10 IOWeight=10 CPUQuota=300% 2>/dev/null || true
          done
          ;;
        end)
          for slice in "''${slices[@]}"; do
            systemctl --user set-property --runtime "$slice" \
              CPUWeight=100 IOWeight=100 CPUQuota= 2>/dev/null || true
          done
          ;;
        *)
          echo "usage: gamemode-agents-hook [start|end]" >&2
          exit 2
          ;;
      esac
    '';
  };
in
{
  options.apps.gamemode = {
    enable = lib.mkEnableOption "Enable Gamemode";
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (lib.optionalAttrs isLinux {
        programs.gamemode = {
          enable = true;
          settings = {
            general = {
              desiredgov = "performance";
              renice = 10;
              ioprio = 0;
              disable_splitlock = 1;
              # The current desktop session does not expose
              # org.freedesktop.ScreenSaver, so attempting to inhibit it only
              # creates a D-Bus error on every launch.
              inhibit_screensaver = 0;
            };
            # Skip short-lived shell and Steam/Wine container launcher wrappers
            # so gamemoded tracks the actual game binary instead of spamming
            # already-known / refused-to-renice errors. NixOS's gamemode INI
            # generator expands lists into repeated `blacklist=` lines.
            filter = {
              blacklist = [
                "coreutils"
                "bash"
                "sh"
                "reaper"
                "steam-runtime-supervisor"
                "pv-adverb"
                "srt-bwrap"
                "wineserver"
              ];
            };
            custom = {
              start = "${lib.getExe gamemodeAgentsHook} start";
              end = "${lib.getExe gamemodeAgentsHook} end";
            };
          };
        };

        users.users.${username}.extraGroups = [ "gamemode" ];

        # Upstream's helper policy defaults to "no" even for an active local
        # session. Authorize only this configured user and only GameMode's
        # narrowly scoped CPU and process helpers.
        security.polkit.extraConfig = ''
          polkit.addRule(function(action, subject) {
            if (subject.user == "${username}" &&
                action.id.indexOf("com.feralinteractive.GameMode.") == 0) {
              return polkit.Result.YES;
            }
          });
        '';
      })
    ]
  );
}

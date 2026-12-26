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
            # Skip short-lived shell and Steam container launcher wrappers so
            # gamemoded tracks the actual game binary instead of spamming
            # already-known / refused-to-renice errors.
            filter = {
              blacklist = "coreutils;bash;sh;reaper;steam-runtime-supervisor;pv-adverb;srt-bwrap;wineserver";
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

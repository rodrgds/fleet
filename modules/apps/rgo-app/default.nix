# The notes app (~/dev/rgo-app), opened at login. The Mac runs the native build
# from ~/Applications, installed by that repository's tools/bundle. Linux opens
# the web version from modules/shared/rgo-app in its own Brave window.
{
  lib,
  config,
  username,
  constants,
  ...
}:
let
  cfg = config.apps.rgo-app;
  inherit (constants) isDarwin isLinux homeDir;
in
{
  options.apps.rgo-app.enable = lib.mkEnableOption "opening the notes app at login";

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (lib.optionalAttrs isDarwin {
        # Through open, so that quitting the app keeps it closed and a second
        # start only finds the first. -g leaves the front window alone.
        home-manager.users.${username}.launchd.agents.rgo-app = {
          enable = true;
          config = {
            ProgramArguments = [
              "/usr/bin/open"
              "-g"
              "${homeDir}/Applications/rgo-app.app"
            ];
            RunAtLoad = true;
            ProcessType = "Interactive";
          };
        };
      })
      (lib.optionalAttrs isLinux {
        # An autostart entry instead of a service: this process can be the one
        # that owns every Brave window, and a rebuild must not restart it.
        home-manager.users.${username}.xdg.configFile."autostart/rgo-app.desktop".text = ''
          [Desktop Entry]
          Type=Application
          Name=rgo-app
          Exec=brave --app=https://app.rgo.pt/
          Terminal=false
        '';
      })
    ]
  );
}

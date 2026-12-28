{
  lib,
  config,
  pkgs,
  constants,
  username,
  ...
}:
let
  inherit (constants) isDarwin isLinux homeDir;
in
{
  options.core.docker.enable = lib.mkEnableOption "Docker";

  config = lib.mkIf config.core.docker.enable (
    lib.mkMerge [
      (lib.optionalAttrs isLinux {
        virtualisation.docker = {
          enable = true;
          enableOnBoot = false;
          package = pkgs.docker_29;
        };
      })

      (lib.optionalAttrs isDarwin {
        homebrew.taps = [
          {
            name = "libracoder/kiri";
            trusted = true;
          }
        ];
        homebrew.casks = [ "libracoder/kiri/kiri" ];

        environment.systemPackages = [ pkgs.docker-credential-helpers ];

        # Preserve absolute CLI paths used by scripts outside the login shell.
        system.activationScripts.homebrew.text = lib.mkAfter ''
          /bin/mkdir -p /usr/local/bin
          for tool in docker cli-plugins/docker-compose; do
            link="/usr/local/bin/''${tool##*/}"
            case "$(/usr/bin/readlink "$link" || true)" in
              /Applications/Docker.app/*) /bin/rm "$link" ;;
            esac
            if [ ! -e "$link" ] && [ ! -L "$link" ]; then
              /bin/ln -s "/Applications/Kiri.app/Contents/Resources/bin/$tool" "$link"
            fi
          done
        '';

        # Clients that ignore Docker contexts use this path. /var/run resets at boot.
        launchd.daemons.kiri-docker-socket.serviceConfig = {
          RunAtLoad = true;
          ProgramArguments = [
            "/bin/sh"
            "-ec"
            ''
              socket=/var/run/docker.sock
              if [ "$(/usr/bin/readlink "$socket" || true)" = "${homeDir}/.docker/run/docker.sock" ] && [ ! -e "$socket" ]; then
                /bin/rm "$socket"
              fi
              if [ ! -e "$socket" ] && [ ! -L "$socket" ]; then
                /bin/ln -s "${homeDir}/.kiri/run/docker.sock" "$socket"
              fi
            ''
          ];
        };

        home-manager.users.${username} =
          { lib, ... }:
          {
            home.sessionPath = [ "${homeDir}/.kiri/bin" ];
            home.activation.kiri = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
              if [ ! -f "$HOME/.docker/config.json" ]; then
                run mkdir -p "$HOME/.docker"
                run install -m 600 ${
                  pkgs.writeText "docker-config.json" (builtins.toJSON { credsStore = "osxkeychain"; })
                } "$HOME/.docker/config.json"
              fi
              if [ ! -x "$HOME/.kiri/bin/docker" ] || [ ! -f "$HOME/Library/LaunchAgents/dev.kiri.daemon.plist" ]; then
                run /Applications/Kiri.app/Contents/MacOS/kiri setup --use --no-profiles --no-domains
              fi
            '';
          };
      })
    ]
  );
}

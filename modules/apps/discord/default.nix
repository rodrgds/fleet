{
  lib,
  config,
  pkgs,
  username,
  constants,
  ...
}:
let
  cfg = config.apps.discord;
  inherit (constants) isDarwin isLinux;
in
{
  options.apps.discord = {
    enable = lib.mkEnableOption "Enable Discord";
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (lib.optionalAttrs isLinux {
        environment.systemPackages = [ pkgs.discord ];

        # Nix owns the Discord binary on Linux; skip Discord's mandatory host
        # updater check so upstream version bumps never block launch between rebuilds.
        home-manager.users.${username} = hm: {
          home.activation.discordSettings = hm.lib.hm.dag.entryAfter [ "writeBoundary" ] ''
            settings="$HOME/.config/discord/settings.json"
            mkdir -p "$(dirname "$settings")"
            merged=$(mktemp "$settings.XXXXXX")
            chmod 644 "$merged"
            if [ -f "$settings" ]; then cat "$settings"; else echo '{}'; fi \
              | ${pkgs.jq}/bin/jq '. + {"SKIP_HOST_UPDATE": true}' > "$merged"
            run mv -f "$merged" "$settings"
          '';
        };
      })

      (lib.optionalAttrs isDarwin {
        homebrew.casks = [ "discord" ];
      })
    ]
  );
}

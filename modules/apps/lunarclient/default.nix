{
  lib,
  config,
  pkgs,
  constants,
  ...
}:
let
  cfg = config.apps.lunarclient;
  inherit (constants) isLinux;

  # On native Wayland, Lunar thinks its Microsoft sign-in window is open
  # but Hyprland never displays it. Use XWayland for the launcher.
  launcher = pkgs.symlinkJoin {
    name = pkgs.lunar-client.name;
    paths = [ pkgs.lunar-client ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram "$out/bin/lunarclient" \
        --unset NIXOS_OZONE_WL \
        --add-flags "--ozone-platform=x11"
    '';
  };
in
{
  options.apps.lunarclient = {
    enable = lib.mkEnableOption "Enable Lunar Client";
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      (lib.optionalAttrs isLinux {
        environment.systemPackages = [ launcher ];
      })
    ]
  );
}

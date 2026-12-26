{ lib, config, ... }:
let
  cfg = config.core.system;
in
{
  options.core.system = {
    enable = lib.mkEnableOption "Enable system";
  };

  config = lib.mkIf cfg.enable {
    system.autoUpgrade = {
      enable = true;
      dates = "weekly";
      flake = "/home/rgo/.config/home";
    };

    # Reboot automatically after a kernel panic instead of hanging unattended.
    # NixOS already sets fs.inotify.max_user_{watches,instances} = 524288 and
    # vm.max_map_count = 1048576 by default.
    boot.kernel.sysctl = {
      "kernel.panic" = lib.mkDefault 10;
    };

    # Match shell file-descriptor limits for systemd-managed services (T3 Code,
    # dev servers, containers, transient systemd-run --user units) and enable
    # hardware watchdog recovery when a watchdog device is present.
    systemd.settings.Manager = {
      DefaultLimitNOFILE = lib.mkDefault "65536:1048576";
      RuntimeWatchdogSec = lib.mkDefault "30s";
      RebootWatchdogSec = lib.mkDefault "2min";
    };

    systemd.user.extraConfig = lib.mkDefault ''
      DefaultLimitNOFILE=65536:1048576
    '';

    security.pam.loginLimits = [
      {
        domain = "*";
        type = "soft";
        item = "nofile";
        value = "65536";
      }
      {
        domain = "*";
        type = "hard";
        item = "nofile";
        value = "1048576";
      }
    ];

    system.stateVersion = lib.mkDefault "25.05";
  };
}

{
  lib,
  config,
  pkgs,
  ...
}:
let
  cfg = config.core.networking;
in
{
  options.core.networking = {
    enable = lib.mkEnableOption "Enable networking";
    tailscale.acceptDns = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether this host should accept DNS settings pushed by Tailscale.";
    };
    tailscale.operator = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Non-root user allowed to manage Tailscale (e.g. tailscale serve) without sudo.";
    };
  };

  config = lib.mkIf cfg.enable {
    networking.useDHCP = false;
    networking.dhcpcd.enable = false;
    networking.networkmanager = {
      enable = true;
      dns = "systemd-resolved";
    };

    services.resolved = {
      enable = true;
    };

    networking.firewall = {
      enable = true;
      trustedInterfaces = [ "tailscale0" ];
    };

    services.tailscale = {
      enable = true;
      useRoutingFeatures = "client";
      extraUpFlags = [ "--accept-dns=${lib.boolToString cfg.tailscale.acceptDns}" ];
    };

    # Tailscale persists DNS and operator preferences in its own state, so
    # re-apply the declarative settings after the daemon starts.
    systemd.services.tailscale-apply-dns-settings = {
      description = "Apply persisted Tailscale DNS and operator preferences";
      after = [
        "tailscaled.service"
        "network-online.target"
      ];
      wants = [
        "tailscaled.service"
        "network-online.target"
      ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        Type = "oneshot";
      };

      script = ''
        if ! ${pkgs.tailscale}/bin/tailscale status >/dev/null 2>&1; then
          exit 0
        fi

        ${pkgs.tailscale}/bin/tailscale set --accept-dns=${lib.boolToString cfg.tailscale.acceptDns} \
          ${lib.optionalString (
            cfg.tailscale.operator != null
          ) "--operator=${lib.escapeShellArg cfg.tailscale.operator}"}
      '';
    };

    # Self-heal a wedged tailscaled when basic network reachability is intact.
    # Deliberately leaves NeedsLogin, NeedsMachineAuth, Stopped, and disabled
    # tailscaled alone, and never restarts the host or NetworkManager.
    systemd.services.tailscale-watchdog = {
      description = "Recover wedged tailscaled when network is reachable";
      path = [
        pkgs.coreutils
        pkgs.curl
        pkgs.gawk
        pkgs.gnugrep
        pkgs.iproute2
        pkgs.iputils
        pkgs.systemd
        pkgs.tailscale
      ];
      serviceConfig = {
        Type = "oneshot";
      };
      script = ''
        if ! systemctl -q is-enabled tailscaled.service; then
          exit 0
        fi

        gw=$(ip route show default | awk '{print $3; exit}')
        if { [ -n "$gw" ] && ping -c1 -W3 "$gw" >/dev/null 2>&1; } ||
          ping -c1 -W3 1.1.1.1 >/dev/null 2>&1 ||
          curl -sS --max-time 8 -o /dev/null https://pkgs.tailscale.com; then
          if ! tailscale status --json 2>/dev/null | grep -Eq '"BackendState": "(Running|NeedsLogin|NeedsMachineAuth|Stopped)"'; then
            echo "tailscale-watchdog: tailscaled wedged while network is up; restarting" >&2
            systemctl restart tailscaled.service
          fi
        fi
      '';
    };

    systemd.timers.tailscale-watchdog = {
      description = "Check tailscaled health every 2 minutes";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "2min";
      };
    };
  };
}

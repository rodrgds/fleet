# SSH client configuration and Tailscale peer access
{
  config,
  constants,
  lib,
  username,
  ...
}:
let
  cfg = config.apps.ssh;
  inherit (constants) isDarwin sshPublicKeys;
  isGhosttyEnabled = config.apps.ghostty.enable or false;
  tailnetDomain = "long-barometric.ts.net";
  keepAlive = {
    ServerAliveInterval = 30;
    ServerAliveCountMax = 3;
  };
in
{
  options.apps.ssh = {
    enable = lib.mkEnableOption "Enable SSH";
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        home-manager.users.${username} =
          { lib, ... }:
          {
            programs.ssh = {
              enable = true;
              enableDefaultConfig = false;
              settings = {
                # Fleet aliases pinned to Tailscale MagicDNS so both workstations
                # and the VPS reach each other cleanly over WireGuard.
                rgo-desktop = {
                  HostName = "rgo-desktop.${tailnetDomain}";
                  User = username;
                }
                // keepAlive;
                rgo-laptop = {
                  HostName = "rgo-laptop.${tailnetDomain}";
                  User = username;
                }
                // keepAlive;
                rgo-vps = {
                  HostName = "rgo-vps.${tailnetDomain}";
                  User = username;
                }
                // keepAlive;
                rgo-nas = {
                  HostName = "rgo-nas.${tailnetDomain}";
                }
                // keepAlive;
                "*" = lib.mkIf isGhosttyEnabled {
                  SetEnv.TERM = "xterm-256color";
                };
              };
            };

            # Fix for nix shells with buildFHSEnv - SSH config needs to be a regular file, not a symlink
            home.file.".ssh/config".force = true;
            home.activation.fixSshPermissions = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
              run install -d -m 0700 "$HOME/.ssh"
              if [ -L "$HOME/.ssh/config" ]; then
                src="$(readlink -f "$HOME/.ssh/config")"
                run rm -f "$HOME/.ssh/config"
                run install -m 0600 "$src" "$HOME/.ssh/config"
              fi
            '';
          };
      }

      # On macOS (rgo-laptop), harden Remote Login to key-only Tailscale access
      # and authorize rgo-desktop's key while preserving any manually added keys.
      (lib.optionalAttrs isDarwin {
        environment.etc."ssh/sshd_config.d/00-rgo-tailscale.conf".text = ''
          PasswordAuthentication no
          KbdInteractiveAuthentication no
          PermitRootLogin no
          AllowUsers ${username}

          # macOS sshd is socket-activated by launchd, so enforce Tailscale-only
          # access via Match Address rather than ListenAddress.
          Match Address *,!100.64.0.0/10,!127.0.0.1,!::1
            DenyUsers *
        '';

        home-manager.users.${username} =
          { lib, ... }:
          {
            home.activation.authorizeDesktopSshKey = lib.hm.dag.entryAfter [ "fixSshPermissions" ] ''
              auth_file="$HOME/.ssh/authorized_keys"
              desktop_key=${lib.escapeShellArg sshPublicKeys.rgo-desktop}
              run install -d -m 0700 "$HOME/.ssh"
              touch "$auth_file"
              chmod 600 "$auth_file"
              if ! grep -Fqx "$desktop_key" "$auth_file"; then
                printf '%s\n' "$desktop_key" >> "$auth_file"
              fi
            '';
          };
      })
    ]
  );
}

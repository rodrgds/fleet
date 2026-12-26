{
  config,
  constants,
  pkgs,
  lib,
  username,
  ...
}:
let
  # Instant away/agent mode: keeps the desktop session, T3 Code, Brave, and
  # terminals running while locking the screen, turning both monitors off
  # (dropping RTX 2070 idle draw), inhibiting sleep/suspend, and pausing
  # desk-only daemons until unlock.
  rgoMode = pkgs.writeShellApplication {
    name = "rgo-mode";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.hyprland
      pkgs.hyprlock
      pkgs.libnotify
      pkgs.procps
      pkgs.systemd
      pkgs.util-linux
    ];
    text = ''
      set -u

      runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
      state_dir="$runtime_dir/rgo-agent-mode"
      inhibit_file="$state_dir/inhibit.pid"
      paused_file="$state_dir/paused-units"
      lock_file="$runtime_dir/rgo-agent-mode.lock"

      desk_units=(
        hex-hyprland.service
        vicinae.service
        easyeffects.service
        solaar.service
        rescrobbled.service
        hyprsunset.service
      )

      ensure_hypr_env() {
        if [ -z "''${HYPRLAND_INSTANCE_SIGNATURE:-}" ] && [ -d "$runtime_dir/hypr" ]; then
          local sig
          sig=$(find "$runtime_dir/hypr" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' 2>/dev/null \
            | sort -rn | head -n 1 | cut -d' ' -f2- || true)
          if [ -n "$sig" ]; then
            export HYPRLAND_INSTANCE_SIGNATURE="$sig"
          fi
        fi
        if [ -z "''${WAYLAND_DISPLAY:-}" ]; then
          local sock
          sock=$(find "$runtime_dir" -maxdepth 1 -type s -name 'wayland-*' -printf '%f\n' 2>/dev/null \
            | head -n 1 || true)
          if [ -n "$sock" ]; then
            export WAYLAND_DISPLAY="$sock"
          fi
        fi
      }

      inhibit_pid() {
        local pid
        pid=$(head -n 1 "$inhibit_file" 2>/dev/null) || return 1
        [[ ''${pid:-} =~ ^[0-9]+$ ]] || return 1
        kill -0 "$pid" 2>/dev/null || return 1
        [[ "$(basename "$(ps -p "$pid" -o comm= 2>/dev/null)")" == "systemd-inhibit" ]] || return 1
        printf '%s' "$pid"
      }

      is_active() {
        inhibit_pid >/dev/null 2>&1
      }

      enter_agent_mode() {
        if is_active; then
          return 0
        fi
        ensure_hypr_env
        mkdir -p "$state_dir"

        # Block system sleep/suspend while allowing hypridle to re-blank monitors
        # if a mouse bump wakes the lock screen while nobody is at the desk.
        systemd-inhibit --what=sleep --who="rgo-agent-mode" \
          --why="Remote coding agent mode" --mode=block \
          sleep infinity </dev/null >/dev/null 2>&1 9>&- &
        printf '%s\n' "$!" > "$inhibit_file"

        # Pause desk-only daemons that were actually active so we restore the
        # exact same set when returning.
        : > "$paused_file"
        local to_stop=()
        for unit in "''${desk_units[@]}"; do
          if systemctl --user is-active --quiet "$unit" 2>/dev/null; then
            printf '%s\n' "$unit" >> "$paused_file"
            to_stop+=("$unit")
          fi
        done
        if [ "''${#to_stop[@]}" -gt 0 ]; then
          systemctl --user stop --no-block "''${to_stop[@]}" 2>/dev/null || true
        fi

        # Lock and turn monitors off, then automatically restore when hyprlock exits.
        nohup "$0" _watch </dev/null >/dev/null 2>&1 9>&- &
      }

      watch_lock() {
        ensure_hypr_env
        if ! pgrep -x hyprlock >/dev/null 2>&1; then
          (sleep 1 && hyprctl dispatch dpms off >/dev/null 2>&1 || true) &
          hyprlock >/dev/null 2>&1 || true
        else
          hyprctl dispatch dpms off >/dev/null 2>&1 || true
          while pgrep -x hyprlock >/dev/null 2>&1; do
            sleep 1
          done
        fi
        "$0" off >/dev/null 2>&1 || true
      }

      leave_agent_mode() {
        ensure_hypr_env
        local was_active=0
        local pid
        if pid=$(inhibit_pid); then
          was_active=1
          pkill -P "$pid" 2>/dev/null || true
          kill "$pid" 2>/dev/null || true
        fi

        if [ -f "$paused_file" ]; then
          was_active=1
          local to_start=()
          while IFS= read -r unit; do
            [ -n "$unit" ] && to_start+=("$unit")
          done < "$paused_file"
          if [ "''${#to_start[@]}" -gt 0 ]; then
            systemctl --user start --no-block "''${to_start[@]}" 2>/dev/null || true
          fi
        fi

        rm -rf "$state_dir"
        hyprctl dispatch dpms on >/dev/null 2>&1 || true
        if pgrep -x hyprlock >/dev/null 2>&1; then
          pkill -USR1 -x hyprlock 2>/dev/null || true
        fi

        if [ "$was_active" -eq 1 ] && command -v notify-send >/dev/null 2>&1; then
          notify-send -a "Agent Mode" "Agent mode off" "Desktop daemons restored" 2>/dev/null || true
        fi
      }

      cmd=''${1:-status}
      case "$cmd" in
        status)
          if is_active; then
            echo "on"
          else
            echo "off"
          fi
          ;;
        on|headless|agent)
          (
            flock -x 9
            enter_agent_mode
          ) 9>"$lock_file"
          echo "on"
          ;;
        off|desktop)
          (
            flock -x 9
            leave_agent_mode
          ) 9>"$lock_file"
          echo "off"
          ;;
        toggle)
          (
            flock -x 9
            if is_active; then
              leave_agent_mode
              echo "off"
            else
              enter_agent_mode
              echo "on"
            fi
          ) 9>"$lock_file"
          ;;
        _watch)
          watch_lock
          ;;
        *)
          echo "usage: rgo-mode [status|on|off|toggle]" >&2
          exit 2
          ;;
      esac
    '';
  };
in
{
  imports = [
    ./hardware-configuration.nix
    ./hardware.nix
    ./networking.nix
    ./fortnite.nix
  ];

  core.boot.enable = true;
  core.nix.enable = true;
  core.users.enable = true;
  core.locale.enable = true;
  core.security.enable = true;
  core.system.enable = true;
  # Updating a pinned local flake requires an intentional lock-file change.
  # The generic root-run auto-upgrade service cannot do that and also rejects
  # this user-owned Git checkout, so keep upgrades in the rebuild workflow.
  system.autoUpgrade.enable = lib.mkForce false;

  # Wall-powered desktop: avoid amd-pstate-epp powersave throttling parallel
  # builds and agent loops when GameMode is not active.
  powerManagement.cpuFreqGovernor = "performance";

  # Allow unattended agents on rgo-desktop (only this host; rgo-laptop stays
  # Touch ID / password gated) to run privileged operations without stalling.
  security.sudo.wheelNeedsPassword = false;

  # Prefer IPv4 over IPv6 so flaky home ISP IPv6 never stalls curl, git, nix,
  # npm, or Playwright downloads (IPv6 remains available as fallback).
  environment.etc."gai.conf".text = ''
    precedence ::ffff:0:0/96  100
  '';

  # Docker bypasses standard INPUT firewall chains when publishing ports.
  # Restrict forwarded container traffic to loopback, Tailscale, RFC1918 LAN,
  # and replies to outbound connections.
  networking.firewall = {
    extraCommands = ''
      iptables -N DOCKER-USER 2>/dev/null || true
      iptables -F DOCKER-USER
      iptables -A DOCKER-USER -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
      iptables -A DOCKER-USER -i lo -j RETURN
      iptables -A DOCKER-USER -i tailscale0 -j RETURN
      iptables -A DOCKER-USER -s 10.0.0.0/8 -j RETURN
      iptables -A DOCKER-USER -s 172.16.0.0/12 -j RETURN
      iptables -A DOCKER-USER -s 192.168.0.0/16 -j RETURN
      iptables -A DOCKER-USER -j REJECT --reject-with icmp-admin-prohibited
    '';
    extraStopCommands = ''
      iptables -F DOCKER-USER 2>/dev/null || true
    '';
  };

  # Isolated per-session Xvnc agent screens (rgo-space) and desktop MCP server,
  # available in both desktop and headless modes without touching Hyprland.
  apps.agent-screens.enable = true;

  # Keep user services and systemd-run --user jobs alive across sessions and
  # allow key-only remote SSH access from rgo-laptop over Tailscale only.
  users.users.${username} = {
    linger = true;
    openssh.authorizedKeys.keys = [
      constants.sshPublicKeys.rgo-laptop
    ];
  };
  core.networking.tailscale.operator = username;

  # Tailscale is already in trustedInterfaces; keep SSH off the LAN/public
  # firewall so only tailnet peers can connect.
  services.openssh = {
    enable = true;
    openFirewall = false;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };

  # Give systemd-oomd real reclaim headroom without consuming SSD space, and
  # protect the desktop from total freezes when parallel builds spike memory.
  zramSwap = {
    enable = true;
    memoryPercent = 25;
    priority = 100;
  };
  systemd.oomd = {
    enable = true;
    enableRootSlice = true;
    enableUserSlices = true;
  };

  # Four GiB of historical journals is excessive on the 457 GiB root volume.
  services.journald.extraConfig = ''
    SystemMaxUse=1G
    SystemKeepFree=10G
    MaxRetentionSec=14day
  '';

  # Keep recent crash data for debugging without allowing a few large desktop
  # or game crashes to consume multiple gigabytes indefinitely.
  systemd.coredump.settings.Coredump = {
    MaxUse = "1G";
    KeepFree = "20G";
    ExternalSizeMax = "512M";
  };
  systemd.tmpfiles.rules = [
    "d /var/lib/systemd/coredump 0755 root root 3d"
  ];

  # The root NVMe has historical media/data-integrity errors and is beyond its
  # published TBW rating. Monitor both local drives so any further degradation
  # is recorded and surfaced in the desktop session.
  services.smartd = {
    enable = true;
    notifications.wall.enable = false;
    notifications.systembus-notify.enable = true;
  };
  core.audio.enable = true;
  core.fonts.enable = true;
  core.networking.enable = true;
  core.xserver.enable = true;
  core.nvidia.enable = true;
  core.peripherals.enable = true;

  networking.wireless.enable = lib.mkForce false;
  apps.syncthing.enable = false;
  core.printing.enable = true;
  core.docker.enable = true;
  apps.virtualization.enable = false;
  core.downloads-cleanup.enable = true;
  core.cache-cleanup = {
    enable = true;
    userCache.boundedDirectories = [
      {
        # Turbo's local cache never evicts on its own.
        name = "OpenPost Turbo";
        directory = "/home/rgo/dev/openpost/.turbo";
        processPattern = "(^|/)(turbo|bun|node|npm|pnpm)( |$)";
      }
    ];
  };

  profiles.personalWorkstation.enable = true;
  profiles.development.enable = true;
  profiles.agentWorkstation.enable = true;

  # Dormant tools kept for intentional, temporary opt-in.
  apps.davinci-resolve.enable = false;
  apps.hermes-desktop.enable = false;
  apps.fish.enable = false;
  apps.lamp.enable = false;
  apps.lunarclient.enable = false;
  apps.nushell.enable = false;
  apps.ollama = {
    enable = false;
    environmentVariables = {
      # RTX 2070 (Turing) supports flash attention: faster prompt
      # processing, slightly lower VRAM use, more layers fit on GPU.
      OLLAMA_FLASH_ATTENTION = "true";
      # q8 KV cache halves the ~500MB GPU KV cost of a 12B model at 4k
      # context, freeing room for roughly one more model layer on GPU.
      OLLAMA_KV_CACHE_TYPE = "q8_0";
    };
  };
  apps.vscode.enable = true;
  apps.zed.enable = true;
  apps.zsh.enable = false;

  apps.thunar.enable = true;
  apps.brave = {
    enable = true;
    agentBrowser.enable = true;
  };
  apps.cursor.enable = false;
  apps.arduino.enable = false;

  apps.hyprland.enable = true;
  # T3 Code is the main interface; it opens with the session.
  apps.t3-code.autostart = true;
  apps.quickshell = {
    enable = true;
    agentModeCommand = lib.getExe rgoMode;
  };

  apps.dunst.enable = true;
  apps.solaar.enable = true;
  apps.xdg-portals.enable = true;
  apps.rescrobbled.enable = true;

  apps.gtk-theme.enable = true;
  apps.qt-theme.enable = true;
  apps.cursor-theme.enable = true;

  apps.obs.enable = true;
  apps.easyeffects.enable = true;
  apps.mpv.enable = true;
  apps.normcap.enable = true;
  apps.charm-freeze.enable = true;

  apps.cap.enable = false;
  apps.darktable.enable = false;
  apps.gimp.enable = false;
  apps.screenshot-tools.enable = true;
  apps.vicu.enable = false;
  apps.flatpak.installFlatseal = false;

  apps.steam.enable = true;
  apps.epic-games.enable = true;
  apps.gamemode.enable = true;
  apps.cs2.enable = true;
  apps.prismlauncher.enable = true;
  apps.wine.enable = true;
  apps.winetricks.enable = true;
  apps.mangohud.enable = true;

  apps.playwright = {
    enable = true;
    browserPackage = pkgs.ungoogled-chromium;
  };
  apps.beeper.enable = true;
  apps.discord.enable = true;
  apps.telegram.enable = true;
  apps.anydesk.enable = true;

  apps.teamspeak.enable = false;
  apps.surfshark.enable = true;
  apps.cake-wallet.enable = false;

  apps.obsidian.enable = true;
  apps.obsidian.liveSync.enable = true;
  apps.qdirstat.enable = true;

  # Remote-coding tools and instant Away/Agent mode switcher (`rgo-mode`).
  environment.systemPackages = [
    pkgs.xvfb-run
    rgoMode
  ];
}

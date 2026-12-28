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
  # terminals running while locking the screen, turning both monitors off,
  # inhibiting sleep/suspend, and pausing desk-only daemons until unlock.
  # hypridle runs `rgo-mode auto` when the desk goes idle.
  rgoMode = pkgs.writeShellApplication {
    name = "rgo-mode";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.hyprland
      pkgs.hyprlock
      pkgs.jq
      pkgs.libnotify
      pkgs.pipewire
      pkgs.procps
      pkgs.systemd
      pkgs.util-linux
    ];
    text = ''
      set -u

      runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
      state_dir="$runtime_dir/rgo-agent-mode"
      agent_unit=rgo-agent-mode.service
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

      is_active() {
        systemctl --user is-active --quiet "$agent_unit"
      }

      display() {
        local out
        out=$(hyprctl dispatch "hl.dsp.dpms({ action = \"$1\" })" 2>&1) || true
        [ "$out" = ok ] || echo "turning displays $1 failed: $out" >&2
      }

      # Games, calls, recordings and screen shares must keep the desk daemons
      # (EasyEffects in particular). Hex and EasyEffects always hold the mic.
      is_busy() {
        ensure_hypr_env
        local games
        games=$(busctl --user --auto-start=no get-property com.feralinteractive.GameMode \
          /com/feralinteractive/GameMode com.feralinteractive.GameMode ClientCount 2>/dev/null \
          | cut -d' ' -f2 || true)
        [ "''${games:-0}" -gt 0 ] && return 0

        hyprctl clients -j | jq -e 'any(.[]; .contentType == "game"
          or (.class | test("^(cs2|steam_app_.*|fortnite.*|gamescope|minecraft.*|lunar.*)$"; "i")))' \
          >/dev/null && return 0

        pw-dump | jq -e 'any(.[]; .type == "PipeWire:Interface:Node"
          and .info.state == "running"
          and (.info.props["media.class"] // "" | test("^Stream/Input/(Audio|Video)$"))
          and (.info.props["node.name"] // "" | test("^(hex$|ee_|easyeffects)") | not))' >/dev/null
      }

      enter_agent_mode() {
        if is_active; then
          return 0
        fi
        ensure_hypr_env
        mkdir -p "$state_dir"

        # Lock and turn monitors off, then restore when hyprlock exits. Its own
        # unit keeps the lock alive when a rebuild restarts hypridle or
        # Quickshell. Only sleep is inhibited, so hypridle can still re-blank
        # monitors after a mouse bump.
        systemd-run --user --quiet --collect --unit="$agent_unit" -- \
          systemd-inhibit --what=sleep --who="rgo-agent-mode" \
          --why="Remote coding agent mode" --mode=block \
          "$0" _watch

        # Pause desk-only daemons that were actually active so we restore the
        # exact same set when returning.
        : > "$paused_file"
        local unit to_stop=()
        for unit in "''${desk_units[@]}"; do
          if systemctl --user is-active --quiet "$unit" 2>/dev/null; then
            printf '%s\n' "$unit" >> "$paused_file"
            to_stop+=("$unit")
          fi
        done
        if [ "''${#to_stop[@]}" -gt 0 ]; then
          systemctl --user stop --no-block "''${to_stop[@]}" 2>/dev/null || true
        fi
      }

      watch_lock() {
        ensure_hypr_env
        local failed=0
        if ! pgrep -x hyprlock >/dev/null 2>&1; then
          (sleep 1 && display off) &
          hyprlock || failed=1
        else
          display off
          while pgrep -x hyprlock >/dev/null 2>&1; do
            sleep 1
          done
        fi
        # `off` holds the lock while it waits for this unit, and has already
        # cleared the state.
        if [ -d "$state_dir" ]; then
          "$0" off >/dev/null || true
          # Never leave an idle desk unlocked. This comes after `off`, which
          # would unlock it again.
          if [ "$failed" -eq 1 ]; then
            echo "hyprlock failed; locking through hypridle instead" >&2
            loginctl lock-session
          fi
        fi
      }

      leave_agent_mode() {
        ensure_hypr_env
        local was_active=0
        if [ -f "$paused_file" ]; then
          was_active=1
          local unit to_start=()
          while IFS= read -r unit; do
            [ -n "$unit" ] && to_start+=("$unit")
          done < "$paused_file"
          if [ "''${#to_start[@]}" -gt 0 ]; then
            systemctl --user start --no-block "''${to_start[@]}" 2>/dev/null || true
          fi
        fi

        rm -rf "$state_dir"
        display on
        if pgrep -x hyprlock >/dev/null 2>&1; then
          pkill -USR1 -x hyprlock 2>/dev/null || true
          # Let the watcher finish, so an immediate `on` can start a new one.
          for _ in {1..30}; do
            is_active || break
            sleep 0.1
          done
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
        auto)
          if is_busy; then
            loginctl lock-session
            echo "locked"
          else
            # Idle must always end in a locked session.
            "$0" on || loginctl lock-session
          fi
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
          echo "usage: rgo-mode [status|on|off|toggle|auto]" >&2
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

  apps.hyprland = {
    enable = true;
    idleCommand = "${lib.getExe rgoMode} auto";
  };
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
  apps.lunarclient.enable = true;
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

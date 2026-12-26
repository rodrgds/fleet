{
  config,
  constants,
  pkgs,
  lib,
  username,
  ...
}:
let
  eacDir = config.eacnix.boot.directory;
  eacEsp = config.boot.loader.efi.efiSysMountPoint;
  eacTimeout = toString config.eacnix.boot.timeout;

  # Append headless/agent BLS entries to eacnix's GRUB menu using the exact
  # same vendor-signed kernel and initrd that eacnix-boot just installed, and
  # wire /EFI/<dir>/default.cfg so `rgo-mode headless` survives reboots.
  syncEacHeadlessBoot = pkgs.writeScriptBin "sync-eac-headless-boot" ''
    #!${pkgs.python3}/bin/python3
    import os
    import re
    import sys

    esp = ${builtins.toJSON eacEsp}
    eac_dir = ${builtins.toJSON eacDir}
    efi_dir = f"EFI/{eac_dir}"
    dest = os.path.join(esp, efi_dir)
    entries_dir = os.path.join(dest, "entries")
    grub_cfg = os.path.join(dest, "grub.cfg")
    default_cfg = os.path.join(dest, "default.cfg")
    profile_dir = "/nix/var/nix/profiles"
    timeout = ${builtins.toJSON eacTimeout}

    if not os.path.isdir(entries_dir):
        sys.exit(0)

    def write_if_changed(path, text):
        if os.path.exists(path):
            with open(path) as f:
                if f.read() == text:
                    return
        tmp = path + ".tmp"
        with open(tmp, "w") as f:
            f.write(text)
        os.replace(tmp, path)

    # Prune old headless entries before regenerating for current generations.
    for fname in os.listdir(entries_dir):
        if fname.endswith("~headless.conf"):
            os.remove(os.path.join(entries_dir, fname))

    gen_re = re.compile(r"^nixos-eac-generation-(\d+)\.conf$")
    gens = []
    for fname in os.listdir(entries_dir):
        m = gen_re.match(fname)
        if m:
            gens.append((int(m.group(1)), fname))
    gens.sort(reverse=True)
    if not gens:
        sys.exit(0)

    newest_desktop_id = f"nixos-eac-generation-{gens[0][0]}"
    newest_headless_id = None

    for number, fname in gens:
        gen_link = os.path.join(profile_dir, f"system-{number}-link")
        headless_link = os.path.join(gen_link, "specialisation", "headless")
        if not os.path.exists(os.path.join(headless_link, "init")):
            continue

        gen_kernel = os.path.realpath(os.path.join(gen_link, "kernel"))
        gen_initrd = os.path.realpath(os.path.join(gen_link, "initrd"))
        hl_kernel = os.path.realpath(os.path.join(headless_link, "kernel"))
        hl_initrd = os.path.realpath(os.path.join(headless_link, "initrd"))
        if hl_kernel != gen_kernel or hl_initrd != gen_initrd:
            print(
                f"sync-eac-headless-boot: generation {number} headless kernel/initrd differs from eac; skipping",
                file=sys.stderr,
            )
            continue

        with open(os.path.join(entries_dir, fname)) as f:
            base_text = f.read()
        linux_m = re.search(r"^linux\s+(\S+)$", base_text, re.MULTILINE)
        initrd_m = re.search(r"^initrd\s+(\S+)$", base_text, re.MULTILINE)
        if not linux_m or not initrd_m:
            continue

        with open(os.path.join(headless_link, "kernel-params")) as f:
            params = f.read().strip()
        hl_real = os.path.realpath(headless_link)
        hl_id = f"nixos-eac-generation-{number}~headless"
        if newest_headless_id is None:
            newest_headless_id = hl_id

        write_if_changed(
            os.path.join(entries_dir, f"{hl_id}.conf"),
            f"title NixOS Agent / Headless (generation {number})\n"
            f"version {number}~headless\n"
            f"linux {linux_m.group(1)}\n"
            f"initrd {initrd_m.group(1)}\n"
            f"options init={hl_real}/init {params}\n",
        )

    write_if_changed(
        grub_cfg,
        f"set timeout={timeout}\n"
        f"set blsdir=/{efi_dir}/entries\n"
        f'set default="{newest_desktop_id}"\n'
        f"if test -f /{efi_dir}/default.cfg; then\n"
        f"  source /{efi_dir}/default.cfg\n"
        f"fi\n"
        "function load_video {\n"
        "  insmod all_video\n"
        "}\n"
        "blscfg\n",
    )

    # Keep an active headless pin pointing at the newest generation across rebuilds.
    if os.path.exists(default_cfg):
        with open(default_cfg) as f:
            cur = f.read()
        if "~headless" in cur and newest_headless_id:
            write_if_changed(default_cfg, f'set default="{newest_headless_id}"\n')
  '';

  rgoMode = pkgs.writeShellApplication {
    name = "rgo-mode";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnused
      pkgs.jq
      pkgs.systemd
    ];
    text = ''
      SUDO=/run/wrappers/bin/sudo
      EAC_DIR="${eacEsp}/EFI/${eacDir}"
      EAC_DEFAULT_CFG="$EAC_DIR/default.cfg"

      mode=''${1:-status}
      case "$mode" in
        status)
          if systemctl is-active --quiet display-manager.service 2>/dev/null; then
            echo "active:  desktop (GUI + gaming)"
          else
            echo "active:  headless (remote coding, no physical display)"
          fi
          pinned=""
          if [ -r "$EAC_DEFAULT_CFG" ]; then
            pinned=$(sed -n 's/^set default="\([^"]*\)"/\1/p' "$EAC_DEFAULT_CFG" | head -n 1 || true)
          elif "$SUDO" -n test -r "$EAC_DEFAULT_CFG" 2>/dev/null; then
            pinned=$("$SUDO" -n sed -n 's/^set default="\([^"]*\)"/\1/p' "$EAC_DEFAULT_CFG" 2>/dev/null | head -n 1 || true)
          fi
          if [ -n "$pinned" ]; then
            echo "on boot: $pinned (GRUB)"
          else
            echo "on boot: desktop (default)"
          fi
          ;;
        headless)
          spec=/nix/var/nix/profiles/system/specialisation/headless/bin/switch-to-configuration
          if [ ! -x "$spec" ]; then
            echo "rgo-mode: headless specialisation not built yet; run rebuild first" >&2
            exit 1
          fi
          # Pin the newest headless GRUB entry so a crash or power cut while
          # away automatically boots back into headless mode instead of SDDM.
          if "$SUDO" test -d "$EAC_DIR/entries"; then
            hl_conf=$("$SUDO" find "$EAC_DIR/entries" -maxdepth 1 -name 'nixos-eac-generation-*~headless.conf' -printf '%f\n' \
              | sort -V | tail -n 1 || true)
            if [ -n "$hl_conf" ]; then
              hl_id="''${hl_conf%.conf}"
              printf 'set default="%s"\n' "$hl_id" | "$SUDO" tee "$EAC_DEFAULT_CFG.tmp" >/dev/null
              "$SUDO" mv -f "$EAC_DEFAULT_CFG.tmp" "$EAC_DEFAULT_CFG"
              echo "Default GRUB boot entry set to $hl_id"
            fi
          fi
          # Keep systemd-boot in sync as a fallback if booted outside GRUB.
          sd_entry=$("$SUDO" bootctl list --json=short 2>/dev/null \
            | jq -r '.[] | select(.id | test("headless")) | .id' 2>/dev/null \
            | sort -V | tail -n 1 || true)
          if [ -n "$sd_entry" ]; then
            "$SUDO" bootctl set-default "$sd_entry" 2>/dev/null || true
          fi
          echo "Switching to headless mode (stopping GUI, starting t3code-headless)..."
          "$SUDO" systemd-run --unit=rgo-mode-switch --collect "$spec" test
          ;;
        desktop)
          sys=/nix/var/nix/profiles/system/bin/switch-to-configuration
          "$SUDO" rm -f "$EAC_DEFAULT_CFG"
          "$SUDO" bootctl set-default "" 2>/dev/null || true
          echo "Default boot entry restored to desktop/gaming."
          echo "Switching to desktop/gaming mode..."
          "$SUDO" systemd-run --unit=rgo-mode-switch --collect "$sys" test
          ;;
        *)
          echo "usage: rgo-mode [status|headless|desktop]" >&2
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

  # Headless remote-coding tools and quick mode switcher (desktop <-> headless).
  environment.systemPackages = [
    pkgs.xvfb-run
    rgoMode
  ];

  # Run strictly after eacnix-boot (mkAfter = 1500) so every rebuild installs
  # matching Agent / Headless GRUB entries alongside the signed EAC entries.
  boot.loader.systemd-boot.extraInstallCommands = lib.mkOrder 1600 ''
    ${lib.getExe syncEacHeadlessBoot} || echo "warning: sync-eac-headless-boot failed" >&2
  '';

  # If the user manually picks Desktop/Gaming from GRUB while headless was
  # pinned, clear the headless pin once graphical.target boots so subsequent
  # reboots stay in Desktop mode (unattended headless crashes never reach this).
  systemd.services.rgo-desktop-clear-headless-boot = {
    description = "Clear headless GRUB boot pin when entering Desktop mode";
    wantedBy = [ "graphical.target" ];
    after = [ "local-fs.target" ];
    unitConfig.ConditionPathExists = "${eacEsp}/EFI/${eacDir}/default.cfg";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.coreutils}/bin/rm -f ${eacEsp}/EFI/${eacDir}/default.cfg";
    };
  };

  # Bootable standalone headless mode for remote coding (selectable in the
  # GRUB boot menu or switched live via the bar button / `rgo-mode headless`):
  # - No SDDM, Hyprland, Quickshell, screenshot/dictation/chat GUI apps
  # - Sleep/suspend/hibernate masked so the box stays reachable 24/7
  # - T3 Code runs headlessly as a lingering user service (T3 Connect + LAN/tailnet)
  # - NVIDIA driver and headless Playwright/Chromium remain available
  specialisation.headless.configuration = {
    system.nixos.tags = [ "headless" ];
    apps.agents.hostMode = lib.mkForce "headless (remote coding, no physical display)";

    systemd.defaultUnit = lib.mkForce "multi-user.target";
    services.displayManager.sddm.enable = lib.mkForce false;
    systemd.services.rgo-desktop-clear-headless-boot.enable = lib.mkForce false;

    apps.t3-code = {
      autostart = lib.mkForce false;
      headlessService = lib.mkForce true;
    };

    # Stay awake and recover unattended when nobody is at the desk.
    boot.kernel.sysctl."kernel.panic_on_oops" = lib.mkForce 1;
    systemd.targets = {
      sleep.enable = false;
      suspend.enable = false;
      hibernate.enable = false;
      hybrid-sleep.enable = false;
      suspend-then-hibernate.enable = false;
    };
    services.logind.settings.Login = {
      HandlePowerKey = "ignore";
      HandleSuspendKey = "ignore";
      HandleHibernateKey = "ignore";
      IdleAction = "ignore";
    };
  };
}

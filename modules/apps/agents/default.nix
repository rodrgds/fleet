{
  config,
  constants,
  lib,
  pkgs,
  username,
  ...
}:
let
  cfg = config.apps.agents;

  pinnedSkills = import ./_skill-sources.nix { inherit (pkgs) fetchFromGitHub; };

  # Local skills stay editable in the repo, with one link per skill.
  skillsDir = "${constants.homeDir}/.config/home/modules/apps/agents/skills";
  localSkills = builtins.attrNames (
    lib.filterAttrs (_: type: type == "directory") (builtins.readDir ./skills)
  );
  retiredSkills = lib.subtractLists (builtins.attrNames pinnedSkills ++ localSkills) (
    import ./_retired-skills.nix
  );

  # Concise, host-specific operational facts for coding agents, generated from
  # the declarative Nix configuration so every machine describes itself cleanly.
  rootFs =
    if constants.isDarwin then
      "apfs (reflinks/clones supported)"
    else
      let
        fsType = config.fileSystems."/".fsType or "unknown";
        reflinkNote =
          if
            builtins.elem fsType [
              "btrfs"
              "xfs"
              "zfs"
            ]
          then
            "reflinks supported (use cp --reflink=auto)"
          else
            "no reflinks (copies and worktrees use full disk space)";
      in
      "${fsType} (${reflinkNote})";

  extraMounts =
    if constants.isDarwin then
      lib.optional (config.darwin.core.networking.nas.enable or false) "/Volumes/kraktoos (NAS)"
    else
      lib.filter (m: m != "/" && m != "/boot") (builtins.attrNames (config.fileSystems or { }));

  backgroundJobsNote =
    if constants.isLinux then
      "Use `systemd-run --user -d -E PATH --unit=<name> -- <cmd>` for servers and watchers; inspect logs with `journalctl --user -u <name>`."
    else
      "Start servers and watchers detached with output redirected to `/tmp/<name>.log`, and poll the log or port with a bounded command.";

  passwordlessSudo = constants.isLinux && !(config.security.sudo.wheelNeedsPassword or true);
  privilegeNote =
    if passwordlessSudo then
      "passwordless `sudo` is enabled on this host (still a personal machine with real logins and vaults; prefer Nix edits in `~/.config/home` over ad-hoc system changes)."
    else
      "personal workstation with real logins and vaults; `sudo` requires confirmation (password or Touch ID).";

  hostFacts = ''
    # Host facts: ${config.networking.hostName}

    - Platform: ${
      if constants.isDarwin then "macOS (nix-darwin)" else "Linux (NixOS)"
    }, ${pkgs.stdenv.hostPlatform.system}
    - Mode: ${cfg.hostMode}
    - Root filesystem: ${rootFs}
    - Extra mounts: ${if extraMounts == [ ] then "none" else lib.concatStringsSep ", " extraMounts}
    - Privilege boundary: ${privilegeNote}
    - Source of truth: `~/.config/home` (apply changes with `rebuild`, not ad-hoc system edits).
    - Background jobs: ${backgroundJobsNote}
    - Diagnostics: run `rgo-doctor` (or `rgo-doctor <host>...` over SSH) to check machine health.
  ''
  + lib.optionalString (constants.isLinux && (config.apps.playwright.enable or false)) ''
    - Playwright browser: preinstalled Chromium via `PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH` (do not download browsers or pass `--no-sandbox`).
  ''
  + lib.optionalString (constants.isLinux && (config.apps.agent-screens.enable or false)) ''
    - Private agent screens: `desktop` MCP (`rgo-space`) creates an isolated Xvnc screen (`:101+`, 6G cap, isolated Chrome profile) on demand without touching Hyprland. Call `screen_info` before GUI commands; watch over Tailscale VNC using the password in `~/.config/rgo-spaces/vnc-password`. Prefer headless Chromium/Playwright for normal web checks.
  ''
  + lib.optionalString (config.apps.brave.agentBrowser.enable or false) ''
    - Signed-in Brave access: `brave` MCP (`rgo-brave-mcp`) attaches to `brave-agent` (`127.0.0.1:9222`, dedicated persistent profile) when running, or to the user's main Brave via `brave://inspect/#remote-debugging` (which asks the user to click Allow).
  ''
  + lib.optionalString (config.apps.ssh.enable or false) ''
    - Tailscale SSH peers: `ssh rgo-desktop`, `ssh rgo-laptop`, `ssh rgo-vps`, `ssh rgo-nas` (MagicDNS over WireGuard).
  ''
  + lib.optionalString (constants.isLinux && (config.users.users.${username}.linger or false)) ''
    - User services: `linger` is enabled, so user services and `systemd-run --user` jobs continue after logout.
  '';

  renderedInstructionsFile = pkgs.writeText "AGENTS-${config.networking.hostName}.md" (
    builtins.readFile ./AGENTS.md + "\n" + hostFacts
  );

  rgoDoctor = pkgs.writeShellScriptBin "rgo-doctor" ''
    exec ${pkgs.python3}/bin/python3 ${../../../tools/rgo-doctor/rgo-doctor.py} "$@"
  '';

  # Codex and OpenCode read ~/.agents/skills directly.
  linkedDirs = [
    ".agents/skills"
    ".claude/skills"
  ]
  ++ lib.optional config.apps.antigravity.enable ".gemini/config/skills";

  linkSkillsSnippet = ''
    agent_skill_source=${lib.escapeShellArg skillsDir}
    if [ -L "$HOME/.agents/skills" ]; then
      if [ "$(readlink "$HOME/.agents/skills")" != "$agent_skill_source" ]; then
        echo "agents: unexpected skills directory symlink: $HOME/.agents/skills" >&2
        exit 1
      fi
      rm "$HOME/.agents/skills"
    fi
    retired_marker="$HOME/.agents/.retired-skills-removed"
    if [ ! -e "$retired_marker" ]; then
      rm -f "$HOME/.agents/.skill-lock.json"
    fi
    for agent_skill_dir in ${lib.escapeShellArgs linkedDirs}; do
      agent_skill_dir="$HOME/$agent_skill_dir"
      mkdir -p "$agent_skill_dir"
      if [ ! -e "$retired_marker" ]; then
        for skill_name in ${lib.escapeShellArgs retiredSkills}; do
          rm -rf "''${agent_skill_dir:?}/$skill_name"
        done
      fi
      # Unlink every pin first, so one dropped from the config goes away.
      for existing_skill in "$agent_skill_dir"/*; do
        case "$(readlink "$existing_skill" || true)" in
          /nix/store/*-source/*) rm -f "$existing_skill" ;;
        esac
      done
      # A pin replaces a copy the skills CLI installed under the same name.
      ${lib.concatStringsSep "\n      " (
        lib.mapAttrsToList (name: source: ''
          rm -rf "''${agent_skill_dir:?}"/${lib.escapeShellArg name}
          ln -s ${lib.escapeShellArg source} "$agent_skill_dir"/${lib.escapeShellArg name}'') pinnedSkills
      )}
      for skill_name in ${lib.escapeShellArgs localSkills}; do
        if [ -e "$agent_skill_dir/$skill_name" ] && [ ! -L "$agent_skill_dir/$skill_name" ]; then
          echo "agents: local skill would overwrite an installed directory: $agent_skill_dir/$skill_name" >&2
          exit 1
        fi
        ln -sfn "$agent_skill_source/$skill_name" "$agent_skill_dir/$skill_name"
      done
      # Drop dangling links from skills that were removed or renamed.
      for existing_skill in "$agent_skill_dir"/*; do
        if [ -L "$existing_skill" ] && [ ! -e "$existing_skill" ]; then
          rm -f "$existing_skill"
        fi
      done
    done
    touch "$retired_marker"
  '';
in
{
  imports = [
    (lib.mkAliasOptionModule
      [
        "apps"
        "agent-skills"
        "enable"
      ]
      [
        "apps"
        "agents"
        "enable"
      ]
    )
  ];

  options.apps.agents = {
    enable = lib.mkEnableOption "Enable declaratively managed global Agent Skills and AGENTS.md";
    hostMode = lib.mkOption {
      type = lib.types.str;
      default = "workstation";
      description = "Short label describing the active boot mode in /etc/host-agent-facts.md.";
    };
    renderedInstructions = lib.mkOption {
      type = lib.types.path;
      readOnly = true;
      default = renderedInstructionsFile;
      description = "Generated AGENTS.md combining global instructions with this host's facts.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Only for trying skills by hand. It deliberately has no postUpdate hook, so
    # nothing it installs updates by itself.
    apps.javascript-toolchain.npm.cliPackages.skills.package = "skills@latest";

    environment.etc."host-agent-facts.md".text = hostFacts;
    environment.systemPackages = [ rgoDoctor ];

    home-manager.users.${username} =
      { lib, ... }:
      lib.mkMerge [
        {
          # Global AGENTS.md composed with this host's generated facts.
          # Deployed to every harness so instructions stay consistent
          # regardless of which CLI is driving the session.
          home.file.".codex/AGENTS.md".source = renderedInstructionsFile;
          home.file.".claude/CLAUDE.md".source = renderedInstructionsFile;
          home.file.".claude/AGENTS.md".source = renderedInstructionsFile;
          xdg.configFile."opencode/AGENTS.md".source = renderedInstructionsFile;

          # Agent shells start in the project directory. Load the project's
          # approved environment using direnv/devenv's own cache. Login PATH
          # resets must not leave inherited activation flags hiding the tools.
          home.file.".config/agent-shell/env.sh".source = ./agent-env.sh;
          home.file.".local/bin/timeout" = {
            executable = true;
            text = ''
              #!/bin/sh
              exec ${pkgs.coreutils}/bin/timeout "$@"
            '';
          };
          programs.bash.profileExtra = lib.mkAfter ''
            if [ -r "$HOME/.config/agent-shell/env.sh" ]; then
              . "$HOME/.config/agent-shell/env.sh"
            fi
          '';
          programs.zsh.envExtra = lib.mkAfter ''
            if [ -r "$HOME/.config/agent-shell/env.sh" ]; then
              . "$HOME/.config/agent-shell/env.sh"
            fi
          '';

          home.activation.linkSkills = lib.hm.dag.entryAfter [ "writeBoundary" ] linkSkillsSnippet;
        }
      ];
  };
}

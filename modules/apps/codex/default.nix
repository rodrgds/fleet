{
  lib,
  config,
  constants,
  pkgs,
  username,
  ...
}:
let
  cfg = config.apps.codex;
  agentShellEnv = "${constants.homeDir}/.config/agent-shell/env.sh";
  desktopMcp = config.apps.agent-screens.mcpCommand;
  braveMcp = config.apps.brave.agentBrowser.mcpCommand;
  configure = pkgs.writeShellApplication {
    name = "configure-codex";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      exec python3 ${./configure.py} "$@"
    '';
  };
in
{
  options.apps.codex = {
    enable = lib.mkEnableOption "Enable Codex";
  };

  config = lib.mkIf cfg.enable {
    apps.agents.enable = true;
    apps.javascript-toolchain = {
      enable = true;
      npm.cliPackages.codex.package = "@openai/codex@latest";
    };
    environment.systemPackages = lib.optionals pkgs.stdenv.isLinux [ pkgs.bubblewrap ];

    home-manager.users.${username} =
      { lib, ... }:
      {
        # Preserve mutable user settings (model, TUI state, trusted projects,
        # MCP servers) while wiring BASH_ENV and disabling shell_snapshot so
        # Codex always loads the current project's Devenv/direnv environment.
        home.activation.configureCodex = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          ${configure}/bin/configure-codex \
            "$HOME/.codex/config.toml" \
            ${lib.escapeShellArg agentShellEnv} \
            ${lib.escapeShellArg (if desktopMcp != null then desktopMcp else "")} \
            ${lib.escapeShellArg (if braveMcp != null then braveMcp else "")}
        '';
      };
  };
}

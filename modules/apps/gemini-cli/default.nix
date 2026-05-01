{
  lib,
  config,
  pkgs,
  username,
  ...
}:
let
  cfg = config.apps.gemini-cli;
  installDir = ".local/share/npm-global";
  packageName = "@google/gemini-cli";
in
{
  options.apps.gemini-cli = {
    enable = lib.mkEnableOption "Enable Gemini CLI";
  };

  config = lib.mkIf cfg.enable {
    apps.nodejs.enable = true;

    environment.variables.GEMINI_YOLO_MODE = "true";

    home-manager.users.${username} =
      { lib, ... }:
      {
        home.sessionPath = [ "$HOME/${installDir}/bin" ];

        home.activation.installGeminiCli = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          export PATH="${pkgs.nodejs}/bin:$PATH"
          INSTALL_ROOT="$HOME/${installDir}"

          mkdir -p "$INSTALL_ROOT"
          ${pkgs.nodejs}/bin/npm install --global --prefix "$INSTALL_ROOT" ${packageName}
        '';
      };
  };
}

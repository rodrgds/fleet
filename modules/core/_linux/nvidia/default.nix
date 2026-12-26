{ lib, config, ... }:
let
  cfg = config.core.nvidia;
in
{
  options.core.nvidia = {
    enable = lib.mkEnableOption "Enable NVIDIA";
  };

  config = lib.mkIf cfg.enable {
    hardware.graphics.enable = true;

    hardware.nvidia = {
      modesetting.enable = true;
      powerManagement.enable = true;
      powerManagement.finegrained = false;
      # The RTX 2070 (Turing) is supported by NVIDIA's open kernel modules.
      open = true;
      nvidiaSettings = true;
      package = config.boot.kernelPackages.nvidiaPackages.stable;
    };

    # Apply shader cache persistence and SDL focus-loss protection globally so
    # every game (CS2, Fortnite, Steam/Proton, Epic, Minecraft) benefits.
    environment.sessionVariables = {
      __GL_SHADER_DISK_CACHE = "1";
      __GL_SHADER_DISK_CACHE_SKIP_CLEANUP = "1";
      SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS = "0";
    };
  };
}

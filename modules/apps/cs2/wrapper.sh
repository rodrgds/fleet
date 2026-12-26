#!/usr/bin/env bash

# Run CS2 directly through Xwayland, without a nested compositor.
# Shader cache persistence and SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS are set
# globally for all games in modules/core/_linux/nvidia/default.nix.
export SDL_VIDEO_DRIVER=x11
unset SDL_WINDOW_FULLSCREEN
exec "$@"

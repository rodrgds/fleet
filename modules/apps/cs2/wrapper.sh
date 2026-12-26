#!/usr/bin/env bash

# Run CS2 directly through Xwayland, without a nested compositor.
export SDL_VIDEO_DRIVER=x11
unset SDL_WINDOW_FULLSCREEN

# Prevent Alt-Tab or clicking the second monitor from minimizing CS2.
export SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS=0

# Keep NVIDIA's shader cache from evicting compiled CS2 shaders at the default
# 1 GiB ceiling, avoiding mid-match shader recompilation hitches.
export __GL_SHADER_DISK_CACHE=1
export __GL_SHADER_DISK_CACHE_SKIP_CLEANUP=1

exec "$@"

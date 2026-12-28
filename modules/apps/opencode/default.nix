{
  lib,
  config,
  pkgs,
  username,
  constants,
  ...
}:
let
  cfg = config.apps.opencode;
  inherit (constants) isDarwin isLinux;
  toolchain = config.apps.javascript-toolchain;
  # Pinned and local skills, linked by modules/apps/agents.
  skillsDir = "${constants.homeDir}/.agents/skills";
  opencodeSkills =
    if builtins.pathExists ./skills then
      lib.mapAttrs' (
        name: _:
        lib.nameValuePair "opencode/skills/${lib.removeSuffix ".md" name}/SKILL.md" {
          source = ./skills + "/${name}";
        }
      ) (lib.attrsets.filterAttrs (_: type: type == "regular") (builtins.readDir ./skills))
    else
      { };
in
{
  options.apps.opencode = {
    enable = lib.mkEnableOption "Enable Opencode";
    nineRouter = {
      baseURL = lib.mkOption {
        type = lib.types.str;
        default = "http://rgo-nas:20128/v1";
        description = "9Router OpenAI-compatible API base URL.";
      };
      defaultCombo = lib.mkOption {
        type = lib.types.str;
        default = "cheap";
        description = "9Router combo OpenCode uses unless another model is picked.";
      };
    };

    web = {
      enable = lib.mkEnableOption "Enable Opencode web";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        apps.javascript-toolchain = {
          enable = true;
          # V2 ships as @opencode/cli; opencode-ai is the retired V1 package.
          # Both provide the `opencode` binary, so uninstall V1 first.
          npm.cliPackages.opencode = {
            package = "@opencode/cli@latest";
            allowScripts = [ "@opencode/cli" ];
            retiredPackages = [ "opencode-ai" ];
          };
          npm.retiredPackages = [ "@vectorize-io/hindsight-coding-agents" ];
        };

        home-manager.users.${username} =
          { config, lib, ... }:
          let
            nineRouterApiKeyPath = config.sops.secrets.nine_router_api_key.path;
            exaApiKeyPath = config.sops.secrets.exa_api_key.path;

            # Each launch syncs the combos made in the 9Router dashboard
            # into opencode.jsonc, which OpenCode merges with opencode.json and
            # reloads live. The last list stays in place when the NAS is away.
            launcher = pkgs.writeShellScriptBin "opencode" ''
              if [ -z "''${NINE_ROUTER_API_KEY:-}" ] && [ -r "${nineRouterApiKeyPath}" ]; then
                export NINE_ROUTER_API_KEY="$(< "${nineRouterApiKeyPath}")"
              fi

              sync_combos() {
                local file=${lib.escapeShellArg "${config.xdg.configHome}/opencode/opencode.jsonc"}
                local jq=${lib.getExe pkgs.jq} models old new
                [ -n "''${NINE_ROUTER_API_KEY:-}" ] || return 0
                models=$(
                  printf 'header = "Authorization: Bearer %s"\n' "$NINE_ROUTER_API_KEY" \
                    | ${lib.getExe pkgs.curl} -K - -fsS --connect-timeout 1 --max-time 3 \
                      ${lib.escapeShellArg "${cfg.nineRouter.baseURL}/models"} \
                    | "$jq" -ce '[.data[] | select(.owned_by == "combo") | {
                        key: .id,
                        value: ({ name: .id } + if .context_length and .max_completion_tokens then
                          { limit: { context: .context_length, output: .max_completion_tokens } }
                        else {} end)
                      }] | from_entries | select(length > 0)'
                ) || return 0
                # Keep every other setting; leave a file alone when it cannot
                # be read or has comments.
                old='{}'
                if [ -e "$file" ]; then
                  old=$(< "$file") || return 0
                fi
                new=$("$jq" --argjson models "$models" \
                  '.providers.nine_router.models = $models' <<< "$old") || return 0
                [ "$new" = "$old" ] && return 0
                # The file may hold credentials, so never widen its mode.
                (umask 077 && printf '%s\n' "$new" > "$file.tmp.$$") \
                  && ${pkgs.coreutils}/bin/mv "$file.tmp.$$" "$file"
              }
              sync_combos 2>/dev/null

              exec ${lib.escapeShellArg "${toolchain.npm.binDir}/opencode"} "$@"
            '';

            opencodeConfig = {
              "$schema" = "https://opencode.ai/config.json";
              update = "auto";
              model = "nine_router/${cfg.nineRouter.defaultCombo}";
              # Native websearch (V2): Exa key comes from EXA_API_KEY,
              # exported from the sops secret in shell init below.
              websearch = {
                provider = "exa";
              };
              # Global agent skills shared with the other harnesses.
              skills = [ skillsDir ];
              providers = {
                nine_router = {
                  package = "@opencode/ai/providers/openai-compatible";
                  name = "My 9Router (NAS)";
                  settings = {
                    baseURL = cfg.nineRouter.baseURL;
                    apiKey = "{env:NINE_ROUTER_API_KEY}";
                  };
                  # Models come from opencode.jsonc, which the launcher below
                  # refreshes. OpenCode's own discovery cannot be limited to
                  # combos and would list every upstream model.
                };
              };
              # Only the 9Router combos, not OpenCode's built-in Zen catalog.
              policies = [
                {
                  action = "provider.use";
                  effect = "deny";
                  resource = "*";
                }
                {
                  action = "provider.use";
                  effect = "allow";
                  resource = "nine_router";
                }
              ];
              # Executor aggregates the integrations (exa, context7, github).
              # Uses OAuth: run `opencode mcp auth executor` once per machine.
              mcp = {
                servers = {
                  executor = {
                    type = "remote";
                    url = "https://executor.sh/rodrigo-dias/mcp";
                  };
                };
              };
            };
          in
          {
            sops = {
              secrets = {
                nine_router_api_key = { };
                exa_api_key = { };
              };
            }
            // lib.optionalAttrs isLinux {
              templates."opencode-config" = {
                content = builtins.toJSON opencodeConfig;
              };
            };

            # Do not enable HM's V1-oriented module: it installs a second CLI
            # that rejects the V2 config when selected by PATH or a shell hash.
            # Keep the profile entry point, but route it to the shared npm owner.
            home.packages = [ launcher ];
            # On macOS ~/scripts precedes npm's bin, which otherwise shadows
            # the profile launcher and skips model discovery on every start.
            home.file."scripts/opencode" = lib.mkIf isDarwin {
              source = "${launcher}/bin/opencode";
            };

            # V2 owns this mutable client file. Seed our theme only on first
            # use; later rebuilds must preserve preferences changed in the UI.
            home.activation.seedOpenCodeCliConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
              cli_config=${lib.escapeShellArg "${config.xdg.configHome}/opencode/cli.json"}
              if [ ! -e "$cli_config" ]; then
                ${pkgs.coreutils}/bin/install -Dm600 ${
                  pkgs.writeText "opencode-cli-defaults.json" (builtins.toJSON { theme.name = "flexoki"; })
                } "$cli_config"
              fi
            '';

            programs.bash.initExtra = lib.mkAfter ''
              if [ -z "''${NINE_ROUTER_API_KEY:-}" ] && [ -r "${nineRouterApiKeyPath}" ]; then
                export NINE_ROUTER_API_KEY="$(tr -d '\n' < "${nineRouterApiKeyPath}")"
              fi
              if [ -z "''${EXA_API_KEY:-}" ] && [ -r "${exaApiKeyPath}" ]; then
                export EXA_API_KEY="$(tr -d '\n' < "${exaApiKeyPath}")"
              fi
            '';

            programs.zsh.envExtra = lib.mkAfter ''
              if [ -z "''${NINE_ROUTER_API_KEY:-}" ] && [ -r "${nineRouterApiKeyPath}" ]; then
                export NINE_ROUTER_API_KEY="$(tr -d '\n' < "${nineRouterApiKeyPath}")"
              fi
              if [ -z "''${EXA_API_KEY:-}" ] && [ -r "${exaApiKeyPath}" ]; then
                export EXA_API_KEY="$(tr -d '\n' < "${exaApiKeyPath}")"
              fi
            '';

            xdg.configFile =
              opencodeSkills
              // lib.optionalAttrs isLinux {
                "opencode/opencode.json".source =
                  config.lib.file.mkOutOfStoreSymlink
                    config.sops.templates."opencode-config".path;
              }
              // lib.optionalAttrs isDarwin {
                "opencode/opencode.json".text = builtins.toJSON opencodeConfig;
              }
              // {
                "opencode/commands/release.md".text = ''
                  # Release Command

                  Create a new release with conventional commits, tag, and GitHub release.

                  ## Steps

                  1. Run `git status` and `git diff --stat` to see all uncommitted changes
                  2. Run `git log --oneline -10` to see recent commit history
                  3. Run `git tag -l --sort=-v:refname | head -3` to find the latest tag
                  4. If there are uncommitted changes, group them logically and commit using conventional commits:
                     - Review diffs with `git diff <files>`
                     - Stage related files: `git add <files>`
                     - Commit: `git commit -m "type(scope): description\n\nBody"`
                     - Types: feat, fix, chore, docs, refactor, test, ci
                  5. Run `git push` to push all commits
                  6. Determine next version: increment patch from last tag (or minor/major if warranted)
                  7. Create annotated tag: `git tag -a v<version> -m "Release v<version>\n\n## Changes\n- ..."`
                  8. Push tag: `git push origin v<version>`
                  9. Create GitHub release: `gh release create v<version> --title "v<version>" --notes "..."`

                  ## Rules

                  - Group related changes into single commits
                  - Always push commits before tagging
                  - If no uncommitted changes, ask user what version to release
                  - Use `--generate-notes` flag for auto-generated release notes from commits OR, if you prefer, write custom release notes in the tag message body with all relevant changes listed since the last release.
                  - Never use @ in release notes (GitHub interprets as user mentions)
                '';
              };

            # Remove the retired coding-agent config left by older generations.
            home.activation.removeRetiredAgentMemoryConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
              retired_dir=${lib.escapeShellArg "${config.home.homeDirectory}/.hindsight"}
              ${pkgs.coreutils}/bin/rm -f "$retired_dir/coding-agent.json" "$retired_dir/coding-agent.json.tmp"
              ${pkgs.coreutils}/bin/rmdir "$retired_dir" 2>/dev/null || true
            '';
          };
      }
      # (lib.optionalAttrs isLinux {
      #   environment.systemPackages = [ pkgs.unstable.opencode-desktop ];
      # })
      # (lib.optionalAttrs isDarwin {
      #   homebrew.casks = [ "opencode-desktop" ];
      # })
      # (lib.optionalAttrs isLinux (
      #   lib.mkIf cfg.web.enable {
      #     systemd.services.opencode-web = {
      #       description = "Opencode Web Server";
      #       after = [
      #         "network.target"
      #         "tailscaled.service"
      #       ];
      #       wants = [ "tailscaled.service" ];
      #       wantedBy = [ "multi-user.target" ];

      #       serviceConfig = {
      #         Type = "simple";
      #         User = username;
      #         Group = "users";
      #         WorkingDirectory = "/home/${username}";
      #         ExecStart = "${toolchain.npm.binDir}/opencode serve --hostname 0.0.0.0 --port 4096";
      #         Restart = "always";
      #         RestartSec = 5;
      #         NoNewPrivileges = true;
      #         PrivateTmp = true;
      #         ProtectSystem = "strict";
      #         ProtectHome = false;
      #         ReadWritePaths = [ "/home/${username}" ];
      #       };

      #       environment = {
      #         HOME = "/home/${username}";
      #         USER = username;
      #       };
      #     };
      #   }
      # ))
    ]
  );
}

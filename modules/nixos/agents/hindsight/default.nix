# Hindsight memory for the agent wrappers, on trial beside Basic Memory.
#
# Two MCP servers, both talking to one bank on the server in hosts/vps/hindsight.nix:
# - `hindsight`, upstream's coding-agent plugin: hooks that recall into the
#   first prompt and write every session back on Stop, plus its page and
#   reflect tools.
# - `hindsight-memory`, the server's own MCP: recall, retain, and the only
#   way to retire a wrong fact (invalidate_memory) or drop a source
#   (delete_document).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  agents = config.my.programs.agents;
  cfg = agents.hindsight;

  codingAgents = pkgs.callPackage ./coding-agents.nix { };

  # The one bank the server proxies, see hosts/vps/hindsight.nix.
  bank = "memory";

  # The plugin's settings, as its own config file rather than
  # ~/.hindsight/coding-agent.json. The token comes from the wrapper's
  # environment instead, see envFromFiles below.
  settings = (pkgs.formats.json { }).generate "coding-agent.json" {
    serverMode = "self-hosted";
    apiUrl = cfg.url;
    # One bank for every repository, like Basic Memory's one graph, rather
    # than upstream's bank per repo.
    bankId = bank;
    # Recall still reads the whole bank; the tag only lets a search narrow to
    # one repo should the shared bank ever get too noisy.
    retainTags = [ "project:{gitProject}" ];
    # The version comes from Nix; a runtime it staged itself in
    # ~/.hindsight would be unreviewed code.
    autoUpdate = false;
    # Seeding from git history and the headless `claude -p` survey of a
    # cold repo, which both hang off this, map code into the bank. Into a
    # bank shared by every repo, that would bury what was learned and decided.
    autoSeed = false;
    # The server keeps its bank config API off (see hosts/vps/hindsight.nix),
    # so the plugin must not try to shape the bank through it.
    manageBankConfig = false;
    # Its two write tools create pages and documents of their own; the
    # server refuses page writes (see hosts/vps/hindsight.nix), and retain
    # on hindsight-memory is the way to store something deliberately.
    writeTools = false;
    # The first prompt gets recalled memories rather than upstream's reflect,
    # which takes 40-55s on the vps and so always ran into its 15s timeout,
    # leaving the session with nothing. Recall takes 8-10s; 20s still fits
    # inside the hook's own 30s.
    autoInject = "recall";
    injectTimeoutMs = 20000;
    # Upstream's 2000 tokens plus its tool guide run past what Claude Code
    # puts in context from a hook (10,000 characters); the rest went to a
    # file the agent never opened, leaving a 2 KB preview.
    recallOptions.max_tokens = 1000;
  };

  # The token is read here too: Codex starts MCP servers with a filtered
  # environment. Without one the plugin stays out of the way, for users who
  # are not meant to share the bank (Jane on vps).
  launcher = pkgs.writeShellScript "hindsight-coding-agents" ''
    if [ -z "''${HINDSIGHT_API_TOKEN:-}" ]; then
      [ -r ${lib.escapeShellArg cfg.tokenFile} ] || exit 0
      HINDSIGHT_API_TOKEN=$(< ${lib.escapeShellArg cfg.tokenFile})
      export HINDSIGHT_API_TOKEN
    fi
    export HINDSIGHT_CONFIG=${settings}
    exec ${lib.getExe pkgs.nodejs} ${codingAgents}/dist/"$1" "''${@:2}"
  '';

  # upstream installer's HOOK_HARNESSES, which names one entry point per
  # event and harness.
  hooksJson =
    prefix:
    builtins.toJSON {
      hooks =
        lib.mapAttrs
          (_: hook: [
            {
              hooks = [
                {
                  type = "command";
                  command = "${launcher} ${hook.entry}";
                  inherit (hook) timeout;
                }
              ];
            }
          ])
          {
            SessionStart = {
              entry = "${prefix}-sessionstart-hook.js";
              timeout = 30;
            };
            UserPromptSubmit = {
              entry = "${prefix}-hook.js";
              timeout = 30;
            };
            Stop = {
              entry = "${prefix}-stop-hook.js";
              timeout = 60;
            };
          };
    };

  mcpJson =
    harness:
    builtins.toJSON {
      mcpServers.hindsight = {
        command = "${launcher}";
        args = [ "mcp-server.js" ];
        env.HINDSIGHT_MCP_HARNESS = harness;
      };
    };

  manifest = {
    name = "hindsight";
    inherit (codingAgents) version;
    description = "Hindsight long-term memory for coding agents";
  };

  # Only the everyday skill: the setup skill installs and updates through npx.
  mkPlugin =
    { prefix, harness }:
    pkgs.runCommand "hindsight-${prefix}-plugin" { } ''
      mkdir -p $out/hooks $out/skills $out/.claude-plugin $out/.codex-plugin
      cp -r ${codingAgents}/skill/hindsight-coding-agent $out/skills/
      echo ${lib.escapeShellArg (hooksJson prefix)} > $out/hooks/hooks.json
      echo ${lib.escapeShellArg (mcpJson harness)} > $out/.mcp.json
      echo ${lib.escapeShellArg (builtins.toJSON manifest)} > $out/.claude-plugin/plugin.json
      echo ${
        lib.escapeShellArg (
          builtins.toJSON (
            manifest
            // {
              skills = "./skills/";
              mcpServers = "./.mcp.json";
            }
          )
        )
      } > $out/.codex-plugin/plugin.json
    '';
in
{
  options.my.programs.agents.hindsight = {
    enable = lib.mkEnableOption "Hindsight memory for Claude Code and Codex";
    url = lib.mkOption {
      type = lib.types.str;
      description = "Base URL of the Hindsight server.";
    };
    tokenFile = lib.mkOption {
      type = lib.types.str;
      description = "File holding the server's bearer token, read at each launch.";
    };
  };

  config = lib.mkIf (agents.enable && cfg.enable) {
    my.programs.agents = {
      plugins.hindsight = {
        claude = mkPlugin {
          prefix = "claude";
          harness = "claude-code";
        };
        codex = mkPlugin {
          prefix = "codex";
          harness = "codex";
        };
      };
      envFromFiles.HINDSIGHT_API_TOKEN = cfg.tokenFile;
      mcpServers.hindsight-memory = {
        type = "http";
        url = "${cfg.url}/mcp/${bank}/";
        headers.Authorization = "Bearer \${HINDSIGHT_API_TOKEN}";
        codex.bearer_token_env_var = "HINDSIGHT_API_TOKEN";
      };
    };
  };
}

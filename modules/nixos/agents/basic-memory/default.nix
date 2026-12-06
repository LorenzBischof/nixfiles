# Basic Memory for the agent wrappers: the plugin with its MCP server, hooks
# and skills (./plugin.nix), the CLI and the settings block both harnesses read.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  agents = config.my.programs.agents;
  cfg = agents.basicMemory;

  basicMemory = pkgs.callPackage ./plugin.nix {
    basicMemory = pkgs.callPackage ../../../../packages/basic-memory { inherit inputs; };
    inherit (cfg) notesDir stateDir;
  };

  # Hooks and skills read the `basicMemory` block of ~/.claude/settings.json
  # and ~/.codex/basic-memory.json. Per key, so a host can change one value
  # for one harness and keep the rest.
  hookSettings = lib.mapAttrs (_: lib.mkDefault) {
    primaryProject = "main";
    # Claude Code's upstream default; pinned so Codex uses it too rather than
    # its own codex-remember/, which would split quick captures by harness.
    rememberFolder = "bm-remember";
    placementConventions =
      "Folders say what kind of note it is: notes/ for findings and research, "
      + "decisions/ for type: decision notes, tasks/ for work in flight, "
      + "people/ one per human, meetings/ one per meeting, clients/ one per "
      + "engagement, repositories/ one per git repo, schemas/ for schemas, "
      + "sessions/ for checkpoints, bm-remember/ for quick captures. "
      + "Link a repo as [[name]] instead of writing \"the repo\".";
  };
in
{
  options.my.programs.agents.basicMemory = {
    enable = lib.mkEnableOption "the Basic Memory plugin, MCP server and CLI";
    notesDir = lib.mkOption {
      type = lib.types.str;
      default = "basic-memory";
      description = "Where each user's notes live, relative to their home.";
    };
    stateDir = lib.mkOption {
      type = lib.types.str;
      default = ".basic-memory";
      description = "Where each user's SQLite index and config live, relative to their home.";
    };
  };

  config = lib.mkIf (agents.enable && cfg.enable) {
    my.programs.agents = {
      plugins.basic-memory = basicMemory.plugin;
      claude.settings = {
        outputStyle = "basic-memory";
        basicMemory = hookSettings;
      };
      codex.ownedSettings."basic-memory.json".basicMemory = hookSettings;
      # Writes to the graph go through without a prompt each time.
      codex.config.plugins."basic-memory@nixos".mcp_servers.basic-memory.tools =
        lib.genAttrs
          [
            "write_note"
            "edit_note"
            "bm_write"
            "bm_edit"
          ]
          (_: {
            approval_mode = "approve";
          });
    };

    # For the parts of the graph the MCP tools do not cover: status, doctor,
    # project, reindex.
    environment.systemPackages = [ basicMemory.package ];
  };
}

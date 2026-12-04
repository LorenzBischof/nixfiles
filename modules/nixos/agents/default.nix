# Claude Code and Codex for every user on the host, configured through
# wrappers rather than home-manager (see ./wrappers.nix).
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.my.programs.agents;
  llmAgents = pkgs.llm-agents;

  wrappers = pkgs.callPackage ./wrappers.nix {
    claude-code = llmAgents.claude-code;
    inherit (pkgs) codex;
    skillPackages = [
      (pkgs.callPackage ../../../packages/agent-skills { inherit (cfg) browser browserEnv; })
    ];
    inherit (cfg) frontends mcpServers plugins;
    claudeSettings = cfg.claude.settings;
    claudeFlagSettings = { };
    codexConfig = cfg.codex.config;
    codexOwnedSettings = cfg.codex.ownedSettings;
  };
in
{
  imports = [
    ./basic-memory
    ./frontends/hc.nix
    ./frontends/orca.nix
  ];

  options.my.programs.agents = {
    enable = lib.mkEnableOption "Claude Code and Codex with a shared skill and plugin set";
    mcpServers = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      default = { };
      description = "MCP servers in Claude's .mcp.json shape; translated for Codex.";
    };
    frontends = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            detect = lib.mkOption {
              type = lib.types.strMatching "[A-Za-z_][A-Za-z0-9_]*";
              example = "HC_TERMINAL_ID";
              description = "Environment variable set in every agent this front end starts.";
            };
            order = lib.mkOption {
              type = lib.types.int;
              default = 100;
              description = ''
                Front ends are checked by ascending order, then name, and the
                first whose variable is set wins. One started from another's
                terminal inherits that one's variable too, so the outer one
                goes later.
              '';
            };
            skills = lib.mkOption {
              type = lib.types.listOf lib.types.package;
              default = [ ];
              description = ''
                Skill packages, in nixpkgs' installAgentSkills layout, loaded
                as the plugin `<name>` only in this front end's agents.
              '';
            };
            instructions = lib.mkOption {
              type = lib.types.str;
              default = "";
              description = ''
                What its agents load or use to start and coordinate other
                agents, for hosts that write agent instructions.
              '';
            };
          };
        }
      );
      default = { };
      description = ''
        Apps that start and coordinate agents (Herdr, Orca, ...), each in its
        own way. A launch gets only the skills of the front end it runs in, as
        the others' would compete with them, and outside all of them none.
      '';
    };
    browser = lib.mkOption {
      type = lib.types.package;
      default = pkgs.chromium;
      defaultText = lib.literalExpression "pkgs.chromium";
      description = "Browser that playwright-cli drives.";
    };
    browserEnv = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        DISPLAY = ":99";
        PLAYWRIGHT_MCP_HEADLESS = "false";
      };
      description = "Environment playwright-cli runs with.";
    };
    plugins = lib.mkOption {
      type = with lib.types; attrsOf (either path (attrsOf (nullOr path)));
      default = { };
      description = ''
        Plugins registered under `<name>@nixos`: one directory for both
        harnesses, or `{ claude, codex }` with one each (null to skip one).
      '';
    };
    claude.settings = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = ''
        Top-level keys of ~/.claude/settings.json that Nix owns: the wrapper
        replaces each one at launch and leaves the rest of the file alone.
      '';
    };
    codex.config = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Codex config.toml settings for this host, passed as `-c` flags.";
    };
    codex.ownedSettings = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      default = { };
      description = ''
        JSON files under ~/.codex -> their top-level keys that Nix owns, merged
        at launch the way claude.settings is.
      '';
    };
    wrappers = lib.mkOption {
      readOnly = true;
      internal = true;
      default = wrappers;
      description = "The claude and codex wrappers, for `.override` by sandboxing wrappers.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      wrappers.claude
      wrappers.codex
      # Agents reach for python3 for one-off scripting; without it they fall
      # back to awk and sed, which is where the fiddly mistakes come from.
      pkgs.python3
    ];
    my.programs.agents = {
      plugins.egm = inputs.egm;
      claude.settings = lib.mapAttrs (_: lib.mkDefault) {
        attribution = {
          commit = "";
          pr = "";
        };
        spinnerVerbs = {
          mode = "replace";
          verbs = [ "Working" ];
        };
        spinnerTipsEnabled = false;
        prefersReducedMotion = true;
        feedbackSurveyRate = 0;
        statusLine = {
          type = "command";
          command = lib.getExe (pkgs.callPackage ./claude-statusline.nix { });
        };
        # After 5 auto-mode denials Claude Code opens a "Teach auto mode about
        # your environment?" dialog, which blocks an agent in an hc terminal
        # until someone answers it. "off" turns the whole setup feature off.
        skillOverrides."auto-mode-setup" = "off";
        # Entries are prose rules for the classifier. Keep each one short and
        # simple, and add one only for a block that actually happened: they
        # tend to grow long and complicated. Name what the classifier can see
        # in the command (branch names, URLs), and give an allow entry its
        # reason. A list without "$defaults" drops the built-in rules, and an
        # allow entry overrides the built-in blocks, so keep allow entries
        # narrow. Before deploying, run `claude --settings FILE auto-mode
        # critique` once, for ambiguity and redundancy; its suggestions to add
        # more are rarely worth taking.
        autoMode = {
          environment = [
            "$defaults"
            "Source control: github.com/lorenzbischof-agents is the user's org of forks, each with its upstream's visibility."
          ];
          allow = [
            "$defaults"
            "Force-pushing a branch other than main or master to a repository under github.com/lorenzbischof-agents is allowed: only agents work on those branches."
          ];
        };
      };
      codex.config.tui.animations = lib.mkDefault false;
    };
  };
}

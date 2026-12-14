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
      (pkgs.callPackage ../../../packages/agent-skills { })
    ];
    # T3 Code sessions have T3's own browser, so playwright-cli's skill is
    # only for hc terminals, which don't.
    hcSkillPackages = [
      llmAgents.herdr-core
      (pkgs.callPackage ../../../packages/playwright-cli-skill { inherit (cfg) browser browserEnv; })
    ];
    inherit (cfg) plugins envFromFiles;
    # Claude takes the servers as they are; `codex` holds Codex's own keys.
    mcpServers = lib.mapAttrs (_: server: removeAttrs server [ "codex" ]) cfg.mcpServers;
    claudeSettings = cfg.claude.settings;
    codexConfig = cfg.codex.config;
    codexOwnedSettings = cfg.codex.ownedSettings;
  };
in
{
  imports = [
    ./basic-memory
    ./hindsight
  ];

  options.my.programs.agents = {
    enable = lib.mkEnableOption "Claude Code and Codex with a shared skill and plugin set";
    mcpServers = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      default = { };
      description = ''
        MCP servers in Claude's .mcp.json shape; translated for Codex, with a
        server's `codex` attrs set merged in for keys only Codex knows.
      '';
    };
    envFromFiles = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = ''
        Environment variables both wrappers export from a file's content at
        each launch, for credentials their hooks and MCP servers read. A file
        the user cannot read leaves its variable unset.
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
        DISPLAY = "127.0.0.1:99";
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
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      wrappers.claude
      wrappers.codex
      # Antigravity's agent CLI (`agy`), for T3 Code to offer as a provider.
      pkgs.antigravity-cli
      # GitLab's CLI, the counterpart to gh for repos hosted on GitLab.
      pkgs.glab
      # Agents reach for python3 for one-off scripting; without it they fall
      # back to awk and sed, which is where the fiddly mistakes come from.
      pkgs.python3
    ];
    # Codex's MCP servers go in its system config layer rather than a `-c`
    # flag: a later `-c` that sets the same table replaces the flag's whole
    # table, so T3 Code's `-c 'mcp_servers={"cooklang"={enabled=false}}'` left
    # cooklang with no url ("invalid transport", codex 0.172). Over a file
    # layer the same override merges in. Unlike the flag, ~/.codex/config.toml
    # now overrides these.
    environment.etc."codex/config.toml" = lib.mkIf (cfg.mcpServers != { }) {
      # Codex has no `type`; it tells the transport from `url` or `command`.
      # Nor `headers` with ${VAR} expansion: a server that needs one says how
      # Codex gets the value in its `codex` attrs.
      source = (pkgs.formats.toml { }).generate "codex-config.toml" {
        mcp_servers = lib.mapAttrs (
          _: server:
          removeAttrs server [
            "type"
            "headers"
            "codex"
          ]
          // server.codex or { }
        ) cfg.mcpServers;
      };
    };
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

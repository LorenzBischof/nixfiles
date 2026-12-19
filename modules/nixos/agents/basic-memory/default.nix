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
    claudeSettings = agents.claude.settings.basicMemory;
    codexSettings = agents.codex.ownedSettings."basic-memory.json".basicMemory;
  };

  # Hooks and skills read the `basicMemory` block of ~/.claude/settings.json
  # and ~/.codex/basic-memory.json. Per key, so a host can change one value
  # for one harness and keep the rest.
  hookSettings = lib.mapAttrs (_: lib.mkDefault) {
    primaryProject = "main";
    # An audit log of session starts that nothing here reads, and that the
    # hooks skip when they print the brief built ahead (see ./plugin.nix).
    captureEvents = false;
    # Claude Code's upstream default; pinned so Codex uses it too rather than
    # its own codex-remember/, which would split quick captures by harness.
    rememberFolder = "bm-remember";
    # Likewise for checkpoints, which Codex would file under the name of the
    # session's git checkout (codex/<dir>), one folder per T3 worktree, and
    # its brief with it.
    captureFolder = "sessions";
    # Codex's brief would otherwise tell every unattended session to write a
    # checkpoint after each compaction, a prompt the brief built ahead lacks.
    checkpointOnCompact = false;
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
    serverPorts = lib.mkOption {
      type = lib.types.attrsOf lib.types.port;
      default = { };
      example = {
        agent = 3003;
      };
      description = ''
        User -> loopback port of a Basic Memory MCP server kept running for
        that user's Claude sessions, which connect to it over HTTP instead of
        each starting their own over stdio. Only that user may connect.
      '';
    };
  };

  config = lib.mkIf (agents.enable && cfg.enable) {
    my.programs.agents = {
      plugins.basic-memory = basicMemory.plugin;
      claude.userPlugins = lib.mapAttrs (_: port: {
        basic-memory = basicMemory.claudeHttpPlugin port;
      }) cfg.serverPorts;
      claude.settings = {
        outputStyle = "basic-memory";
        basicMemory = hookSettings;
      };
      codex.ownedSettings."basic-memory.json".basicMemory = hookSettings;
      codex.systemConfig.hooks = basicMemory.codexHooks;
      # Writes to the graph go through without a prompt each time.
      codex.config.plugins."basic-memory@nixos".mcp_servers.basic-memory.tools =
        lib.genAttrs
          [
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

    # Builds the SessionStart briefs ahead of the hooks (see ./plugin.nix).
    systemd.user.services.basic-memory-brief = {
      description = "Rebuild the Basic Memory session brief";
      unitConfig.ConditionPathIsDirectory = "%h/${cfg.notesDir}";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe basicMemory.refreshBrief;
        # A hung build would hold off every later one: oneshot has no start
        # timeout by default. A build takes about 7 s.
        TimeoutStartSec = "2min";
      };
    };
    # TODO: a resumed Claude session waits for its MCP servers (T3 Code sets
    # MCP_CONNECTION_NONBLOCKING=0), and a stdio server takes about 5.5 s of
    # Python imports to answer (basicmachines-co/basic-memory#1731, still
    # v1.1.0 as of 2026-12). This one is already running. It has the stdio
    # server's command and environment and stays stateful, as Basic Memory
    # keeps per-session state (the active project). It serves only the MCP
    # endpoint, none of the REST API. Unlike a stdio server, it ignores a
    # BASIC_MEMORY_HOME or BASIC_MEMORY_CONFIG_DIR set in the session; nothing
    # here sets them. On every Basic Memory update, check
    # that HTTP mode still serves only /mcp and the same tools as stdio, and
    # drop this for stdio once a stdio server answers in well under a second.
    systemd.services = lib.mapAttrs' (
      user: port:
      lib.nameValuePair "basic-memory-mcp-${user}" {
        description = "Basic Memory MCP server for ${user}";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          User = user;
          WorkingDirectory = "~";
          ExecStart = "${lib.getExe basicMemory.package} mcp --transport streamable-http --host 127.0.0.1 --port ${toString port}";
          Restart = "always";
          # Outside the user's slice (my.services allows no Slice=), so it
          # yields like the agents do.
          CPUWeight = 20;
          IOWeight = 20;
          # One process for every session: a stdio server here grows to about
          # 540 MB, and an OOM kill would drop them all at once.
          MemoryMax = "4G";
        };
      }
    ) cfg.serverPorts;
    my.services = lib.mapAttrs' (
      user: port:
      lib.nameValuePair "basic-memory-mcp-${user}" {
        ports = [ port ];
        users = [ user ];
        # As over stdio: the embedding and reranker models are fetched on
        # first use.
        internet = true;
      }
    ) cfg.serverPorts;

    systemd.user.timers.basic-memory-brief = {
      wantedBy = [ "timers.target" ];
      # It rebuilds only once the copy is stale (see ./plugin.nix).
      timerConfig.OnCalendar = "minutely";
    };
  };
}

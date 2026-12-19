# Basic Memory for the agent wrappers: the CLI with its environment baked in,
# and upstream's Claude Code and Codex plugins with the MCP server, the hooks
# and the memory-* skills pointed at it.
{
  lib,
  runCommand,
  writeText,
  writeTextDir,
  coreutils,
  findutils,
  gnugrep,
  symlinkJoin,
  writeShellApplication,
  writeShellScriptBin,
  jq,
  basicMemory,
  # Where the notes and the SQLite index and config live, relative to each
  # user's $HOME.
  notesDir,
  stateDir,
  # The Nix-owned basicMemory blocks of Claude's settings.json and Codex's
  # basic-memory.json.
  claudeSettings,
  codexSettings,
}:
let
  # Defaults rather than overrides, so `BASIC_MEMORY_HOME=... bm` still works.
  # Resolved per user at runtime, which is why none of this sits in a .mcp.json
  # `env` block.
  envScript = ''
    export BASIC_MEMORY_HOME="''${BASIC_MEMORY_HOME:-$HOME/${notesDir}}"
    # Declared rather than inherited: `resolve_data_dir` prefers this, then
    # $XDG_CONFIG_HOME/basic-memory, then ~/.basic-memory, and an XDG_CONFIG_HOME
    # would point at an empty state dir, every project needing a re-add.
    export BASIC_MEMORY_CONFIG_DIR="''${BASIC_MEMORY_CONFIG_DIR:-$HOME/${stateDir}}"
    # Pin telemetry off even if upstream changes its defaults.
    export BASIC_MEMORY_LOGFIRE_ENABLED=false
    export BASIC_MEMORY_LOGFIRE_SEND_TO_LOGFIRE=false
    # The version comes from the flake input; a PyPI update check could only
    # ever nag, never apply.
    export BASIC_MEMORY_AUTO_UPDATE=false
    # Likewise for FastMCP, whose startup banner checks PyPI (up to 2 s, every
    # 12 h) before the MCP server answers.
    export FASTMCP_SHOW_SERVER_BANNER=false
    export FASTMCP_CHECK_FOR_UPDATES=off
    # Rerank search hits with a local cross-encoder (jina-reranker-v1-tiny-en,
    # fetched once into the fastembed cache in the state dir): it puts the right
    # note first where embedding distance alone picks a schema or a tangent.
    export BASIC_MEMORY_RERANKER_ENABLED=true
  '';
  wrap =
    bin:
    writeShellScriptBin bin ''
      ${envScript}
      exec ${basicMemory}/bin/${bin} "$@"
    '';
  cli = wrap "basic-memory";

  # TODO: the SessionStart brief takes about 7 s of Python startup on the vps,
  # importing Basic Memory's whole app (basicmachines-co/basic-memory#1731;
  # upstream waits for Python 3.15's lazy imports, still v1.1.0 as of
  # 2026-12), and Claude and Codex both hold the first request for it. A
  # background job (see ./default.nix) builds a copy per harness ahead of
  # time, from the Nix-owned settings, and the hook prints it while it is
  # fresh; otherwise it builds the brief itself as before. On every Basic
  # Memory update, time `basic-memory hook session-start` and drop the copies
  # once it is fast; otherwise check the hook still reads only what their
  # freshness covers (the notes, the settings, the time window, the project
  # settings files below).
  # Each harness's Nix-owned settings, where its live hook reads them, and how
  # a build points the hook at them. Codex's reads ~/.codex whatever
  # CODEX_HOME says, so its build gets a HOME of its own (the notes and the
  # index stay put: envScript has pinned them by then).
  briefSettings = {
    claude = writeTextDir "settings.json" (builtins.toJSON { basicMemory = claudeSettings; });
    codex = writeTextDir ".codex/basic-memory.json" (builtins.toJSON { basicMemory = codexSettings; });
  };
  briefSettingsFile = {
    claude = "${briefSettings.claude}/settings.json";
    codex = "${briefSettings.codex}/.codex/basic-memory.json";
  };
  briefUserSettings = {
    claude = ''"''${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"'';
    codex = ''"$HOME/.codex/basic-memory.json"'';
  };
  briefEnv = {
    claude = "CLAUDE_CONFIG_DIR=${briefSettings.claude}";
    codex = "HOME=${briefSettings.codex}";
  };
  # Named after the settings, the package and the graph, so a switch that
  # changes any of them starts a new copy.
  briefName =
    harness:
    "session-brief-${harness}-${
      builtins.substring 0 16 (
        builtins.hashString "sha256" (
          builtins.unsafeDiscardStringContext "${briefSettings.${harness}} ${basicMemory} ${notesDir} ${stateDir}"
        )
      )
    }";
  briefDir = "\${XDG_CACHE_HOME:-$HOME/.cache}/basic-memory";
  # Fresh: no note changed, moved or deleted (its directory) since, and under
  # an hour old, as the brief's recent sessions are a window back from now.
  # A failing find counts as stale.
  briefFresh = ''
    brief_fresh() {
      local newer
      [ -s "$1" ] && [ -n "$(find "$1" -mmin -60)" ] &&
        newer=$(find -H "$HOME/${notesDir}" -newer "$1" -print -quit) && [ -z "$newer" ]
    }
  '';

  refreshBrief = writeShellApplication {
    name = "basic-memory-refresh-brief";
    runtimeInputs = [
      basicMemory
      coreutils
      findutils
      gnugrep
    ];
    text = ''
      ${envScript}
      ${briefFresh}
      # The brief reads the index, which catches up with a note edited outside
      # the MCP tools only seconds later: build once notes are a minute old.
      if [ -n "$(find -H "$BASIC_MEMORY_HOME" -newermt '-1 minute' -print -quit)" ]; then exit 0; fi
      dir="${briefDir}"
      mkdir -p "$dir"
      find "$dir" -maxdepth 1 -name 'session-brief*' ! -name '${briefName "claude"}*' ! -name '${briefName "codex"}*' -delete
      failed=
      build() {
        local cache=$dir/$1 harness=$2 tmp started
        shift 2
        if brief_fresh "$cache"; then return; fi
        tmp=$(mktemp "$dir/session-brief-build.XXXXXX")
        # Dated from the start, so a note changed during the build is newer.
        started=$(stat -c %y "$tmp")
        env "$@" basic-memory hook session-start --harness "$harness" </dev/null >"$tmp"
        # The CLI fails open: a failed build exits 0 and prints nothing, or
        # only this note when no search worked.
        if [ ! -s "$tmp" ] || grep -q "Couldn't read from" "$tmp"; then
          rm -f "$tmp"
          failed=1
          return
        fi
        touch -d "$started" "$tmp"
        mv "$tmp" "$cache"
      }
      build ${briefName "claude"} claude ${briefEnv.claude}
      build ${briefName "codex"} codex ${briefEnv.codex}
      [ -z "$failed" ]
    '';
  };

  # Upstream's hooks.json runs a Python launcher per hook through
  # `uv run --script`, resolving basic-memory and fastmcp from PyPI at every
  # session start. Each launcher only turns its own filename into
  # `basic-memory hook <verb>`, so this runner does that from the packaged CLI
  # and takes the launcher's path as its one argument, standing in for every
  # hook the plugin ships, present and future.
  hookRunner =
    harness:
    let
      # The project settings files the hook reads above the session's
      # directory, besides the user's own in ~.
      projectSettings =
        {
          claude = ''
            for f in "$dir"/.claude/settings.json "$dir"/.claude/settings.local.json; do
              # One the hook can't read as an object changes the brief too.
              [ ! -e "$f" ] || jq -e 'type == "object" and (has("basicMemory") | not)' "$f" >/dev/null 2>&1 || own=1
            done
          '';
          codex = ''
            [ ! -e "$dir/.codex/basic-memory.json" ] || own=1
          '';
        }
        .${harness};
    in
    writeShellApplication {
      name = "basic-memory-hook-${harness}";
      runtimeInputs = [
        cli
        coreutils
        findutils
        jq
      ];
      # No --project-dir, which upstream's Claude launcher passes from
      # CLAUDE_PROJECT_DIR: it only overrides the cwd the harness already sends
      # in the payload.
      #
      # A failure inside a verb already exits 0 through the CLI's own fail-open
      # path, so what reaches here is a packaging bug worth seeing. Not passed
      # through verbatim: typer exits 2 on a usage error, and 2 is the one code
      # PreCompact treats as blocking.
      text = ''
        # ".../hooks/pre_compact.py" -> `basic-memory hook pre-compact`.
        verb=$(basename "''${1:-}" .py)
        verb=''${verb//_/-}
        # The copy is built for ~. Project settings above the session's
        # directory (the harness runs hooks there), or a session pointed at
        # another graph or index, change the brief, so then it is built as
        # before.
        if [ "$verb" = session-start ]; then
          own=''${BASIC_MEMORY_HOME:-}''${BASIC_MEMORY_CONFIG_DIR:-}
          dir=$PWD
          while [ "$dir" != / ]; do
            if [ "$dir" != "$HOME" ]; then
              ${projectSettings}
            fi
            dir=$(dirname "$dir")
          done
          # The copy is built from the Nix-owned settings, which the wrapper
          # writes at launch; a session started before that reads others.
          jq -e --slurpfile nix ${briefSettingsFile.${harness}} '.basicMemory == $nix[0].basicMemory' \
            ${briefUserSettings.${harness}} >/dev/null 2>&1 || own=1
          cache="${briefDir}/${briefName harness}"
          ${briefFresh}
          if [ -z "$own" ] && brief_fresh "$cache"; then
            cat "$cache"
            exit 0
          fi
        fi
        basic-memory hook "$verb" --harness ${harness} || exit 1
      '';
    };

  package = symlinkJoin {
    name = "basic-memory-${basicMemory.version}";
    paths = [
      cli
      (wrap "bm")
    ];
    meta.mainProgram = "basic-memory";
  };

  stdioServer = {
    command = lib.getExe package;
    args = [ "mcp" ];
  };
  mcpJson =
    server: writeText "basic-memory-mcp.json" (builtins.toJSON { mcpServers.basic-memory = server; });

  # From the package source, so the bm-* skills, the output style and the
  # manifests follow the MCP server's version. `--replace-fail` so a release
  # that stops shipping the uv prefix fails the build instead of reaching for
  # uv. The memory-* skills sit outside upstream's plugins (it expects
  # `npx skills add`); carrying them here keeps them in lockstep too.
  mkPlugin =
    {
      pluginDir,
      harness,
      mcp ? stdioServer,
      extraSetup ? "",
    }:
    runCommand "basic-memory-${harness}-plugin" { nativeBuildInputs = [ jq ]; } ''
      cp -r ${basicMemory.src}/plugins/${pluginDir} $out
      chmod -R u+w $out
      substituteInPlace $out/hooks/hooks.json \
        --replace-fail 'uv run --quiet --script' ${lib.getExe (hookRunner harness)}
      cp -r ${basicMemory.src}/skills/memory-* $out/skills/
      cp ${mcpJson mcp} $out/.mcp.json
      ${extraSetup}
    '';
in
{
  inherit package refreshBrief;
  # Claude's plugin for a user whose server already runs (see ./default.nix).
  # The same server and plugin names, so the tools keep theirs.
  claudeHttpPlugin =
    port:
    mkPlugin {
      pluginDir = "claude-code";
      harness = "claude";
      mcp = {
        type = "http";
        url = "http://127.0.0.1:${toString port}/mcp";
      };
    };
  plugin = {
    claude = mkPlugin {
      pluginDir = "claude-code";
      harness = "claude";
    };
    codex = mkPlugin {
      pluginDir = "codex";
      harness = "codex";
      mcp = stdioServer // {
        required = true;
      };
      # Upstream calls it "codex"; the wrapper's cache layout and the
      # `<name>@nixos` key expect the name it is registered under. Its hooks
      # are registered as managed ones instead, see codexHooks.
      extraSetup = ''
        jq '.name = "basic-memory"' $out/.codex-plugin/plugin.json > manifest.json
        mv manifest.json $out/.codex-plugin/plugin.json
        rm $out/hooks/hooks.json
      '';
    };
  };
  # Codex runs a plugin's hooks only once a user has trusted them in its TUI,
  # again after every change, and the hook command changes with each build:
  # unattended sessions never ran them. Hooks from its system config layer are
  # managed, trusted without review. Upstream's SessionStart hook, with our
  # runner for uv; its PreCompact does nothing for Codex with captureEvents
  # off.
  codexHooks.SessionStart = [
    {
      matcher = "startup|resume|compact";
      hooks = [
        {
          type = "command";
          command = "${lib.getExe (hookRunner "codex")} session_start";
          statusMessage = "Loading Basic Memory context";
          timeout = 30;
        }
      ];
    }
  ];
}

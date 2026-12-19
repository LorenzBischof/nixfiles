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
  # The Nix-owned basicMemory block of Claude's settings.json.
  claudeSettings,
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

  # TODO: Claude's first request waits for the SessionStart brief, and the hook
  # spends about 7 s of Python startup on the vps importing Basic Memory's
  # whole app (basicmachines-co/basic-memory#1731; upstream waits for
  # Python 3.15's lazy imports, still v1.1.0 as of 2026-12). A background job
  # (see ./default.nix) builds it ahead of time, from the Nix-owned settings
  # every Claude profile has, and the hook prints that copy while it is
  # fresh; otherwise it builds the brief itself as before. On every Basic
  # Memory update, time `basic-memory hook session-start` and drop the copy
  # once it is fast; otherwise check the hook still reads only what the
  # copy's freshness covers (the notes, the settings, the time window).
  briefSettings = writeTextDir "settings.json" (builtins.toJSON { basicMemory = claudeSettings; });
  # Named after the settings and the package, so a switch that changes either
  # starts a new copy.
  briefName = "session-brief-${
    builtins.substring 0 16 (
      builtins.hashString "sha256" (builtins.unsafeDiscardStringContext "${briefSettings} ${basicMemory}")
    )
  }";
  briefCache = "\${XDG_CACHE_HOME:-$HOME/.cache}/basic-memory/${briefName}";
  # Fresh: no note changed, moved or deleted (its directory) since, and under
  # an hour old, as the brief's recent sessions are a window back from now.
  # A failing find counts as stale.
  briefFresh = ''
    brief_fresh() {
      local newer
      [ -s "$cache" ] && [ -n "$(find "$cache" -mmin -60)" ] &&
        newer=$(find -H "$HOME/${notesDir}" -newer "$cache" -print -quit) && [ -z "$newer" ]
    }
  '';

  refreshBrief = writeShellApplication {
    name = "basic-memory-refresh-brief";
    runtimeInputs = [
      cli
      coreutils
      findutils
      gnugrep
    ];
    text = ''
      cache="${briefCache}"
      ${briefFresh}
      if brief_fresh; then exit 0; fi
      # The brief reads the index, which catches up with a note edited outside
      # the MCP tools only seconds later: build once notes are a minute old.
      if [ -n "$(find -H "$HOME/${notesDir}" -newermt '-1 minute' -print -quit)" ]; then exit 0; fi
      mkdir -p "$(dirname "$cache")"
      find "$(dirname "$cache")" -maxdepth 1 -name 'session-brief*' ! -name '${briefName}*' -delete
      tmp=$(mktemp "$cache.XXXXXX")
      trap 'rm -f "$tmp"' EXIT
      # Dated from the start, so a note changed during the build is newer.
      started=$(stat -c %y "$tmp")
      CLAUDE_CONFIG_DIR=${briefSettings} basic-memory hook session-start --harness claude </dev/null >"$tmp"
      # The CLI fails open: a failed build exits 0 and prints nothing, or only
      # this note when no search worked.
      if [ ! -s "$tmp" ] || grep -q "Couldn't read from" "$tmp"; then exit 1; fi
      touch -d "$started" "$tmp"
      mv "$tmp" "$cache"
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
      ''
      + lib.optionalString (harness == "claude") ''
        # The copy is built for ~. A basicMemory block in a project's
        # .claude/settings{,.local}.json changes the brief, so with one
        # anywhere above the session's directory (Claude runs hooks there)
        # the brief is built as before.
        # The same for a session pointed at another graph or index.
        if [ "$verb" = session-start ]; then
          own=''${BASIC_MEMORY_HOME:-}''${BASIC_MEMORY_CONFIG_DIR:-}
          dir=$PWD
          while [ "$dir" != / ]; do
            # One the hook can't read as an object changes the brief too.
            for f in "$dir"/.claude/settings.json "$dir"/.claude/settings.local.json; do
              [ "$dir" = "$HOME" ] || [ ! -e "$f" ] ||
                jq -e 'type == "object" and (has("basicMemory") | not)' "$f" >/dev/null 2>&1 || own=1
            done
            dir=$(dirname "$dir")
          done
          cache="${briefCache}"
          ${briefFresh}
          if [ -z "$own" ] && brief_fresh; then
            cat "$cache"
            exit 0
          fi
        fi
      ''
      + ''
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
      # `<name>@nixos` key expect the name it is registered under.
      extraSetup = ''
        jq '.name = "basic-memory"' $out/.codex-plugin/plugin.json > manifest.json
        mv manifest.json $out/.codex-plugin/plugin.json
      '';
    };
  };
}

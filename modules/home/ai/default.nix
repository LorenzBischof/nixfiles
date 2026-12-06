{
  config,
  osConfig,
  pkgs,
  lib,
  inputs,
  ...
}:
let
  cfg = config.my.profiles.ai;
  system = pkgs.stdenv.hostPlatform.system;
  # TODO: wtype sleeps 2 ms after every key press and again after every release
  # even without `-d`, so a 200-character dictation takes most of a second to
  # appear. 0.2 ms is tuned for foot, where all 30 test runs of up to 1000
  # characters came through exact. Firefox scrambled 3 of 7 runs of 1000
  # characters at 0.2 ms and 0 of 76 at 0.5 ms, so go back to 500 if dictating
  # into other apps starts to matter (agent VM, 2026-12-01).
  # https://github.com/atx/wtype/issues/73 asks for no delay by default, still
  # open as of 2026-12. Drop once a wtype release makes the sleep optional.
  fastWtype = pkgs.wtype.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace main.c --replace-fail "usleep(2000);" "usleep(200);"
    '';
  });
  renderedAgentsMd = builtins.readFile cfg.agentsFile;

  # TODO: voxtype's GGUF worker drops the per-token confidence that
  # transcribe.cpp's Parakeet decoder computes; the patch sends each word's
  # mean as "p", which auto-dictate logs. Ours alone, not offered upstream as
  # of 2026-12. Drop once voxtype's worker reports it, or auto-dictate stops
  # logging it.
  stockGgufWorker = inputs.voxtype.packages.${system}.gguf-worker-vulkan;
  ggufWorker = stockGgufWorker.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./voxtype-word-confidence.patch ];
  });

  # Smart Turn v3.2, the int8 CPU build (BSD-2-Clause), which tells auto-dictate
  # whether a pause ends the speaker's turn.
  smartTurn = pkgs.fetchurl {
    url = "https://huggingface.co/pipecat-ai/smart-turn-v3/resolve/f766f81d3cfdf7737ac64aad813d91bbfd56bf93/smart-turn-v3.2-cpu.onnx";
    hash = "sha256-K7AmMWsUpmBIanWxczzT+6uML9AxTcmve+SfjMqWfk8=";
  };

  # Always-on English dictation, the auto-dictate user unit the bar toggles;
  # see auto-dictate.py. Silero's ONNX model comes out of the source rather
  # than the Python package, which would pull in 2.8 GB of torch.
  autoDictate = pkgs.writers.writePython3Bin "auto-dictate" {
    libraries = with pkgs.python3Packages; [
      langid
      numpy
      onnxruntime
    ];
    flakeIgnore = [
      "E203" # black-style slices
      "E501"
      "W503"
    ];
    makeWrapperArgs = [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath [
        pkgs.pipewire
        fastWtype
        pkgs.sway # swaymsg, to tell whether focus moved between segments
      ])
      "--add-flags"
      "${pkgs.python3Packages.silero-vad.src}/src/silero_vad/data/silero_vad.onnx"
      "--add-flags"
      smartTurn
      "--add-flags"
      "${config.programs.voxtype.package}/bin/voxtype-gguf-worker"
      "--add-flags"
      config.programs.voxtype.settings.parakeet.model
      # SCOWL size 60, the usual spell-check list. In tests on logged
      # transcripts, 35 lacked "yeah" and "typo", and 70 let "English
      # Ritter." through.
      "--add-flags"
      "${pkgs.scowl}/share/dict/wamerican.60"
    ]
    ++ lib.optionals osConfig.my.services.keypress-activity.enable [
      "--add-flags"
      "--keypresses=${osConfig.my.services.keypress-activity.file}"
    ];
  } (builtins.readFile ./auto-dictate.py);
in
{
  imports = [
    inputs.voxtype.homeManagerModules.default
  ];
  options.my.profiles.ai = {
    enable = lib.mkEnableOption "ai";
    agentsFile = lib.mkOption {
      type = lib.types.path;
      default = ./AGENTS.md;
      description = "Source AGENTS.md file for AI tools.";
    };
  };
  options.my.programs.autoDictate = {
    enable = lib.mkEnableOption "an always-on English dictation toggle in the bar";
  };
  config = lib.mkIf cfg.enable {
    home.packages = [
      pkgs.nil
      pkgs.obsidian
      # Also used by browser automation.
      pkgs.nodejs
      pkgs.socat
      pkgs.llm-agents.pi
      #inputs.nix-ai-tools.packages.${system}.openclaw
    ];

    # Ring the idle bell after 10s instead of 60s. Undocumented: Claude Code
    # reads this key only from ~/.claude.json, its own state file, so it is
    # merged in rather than declared in settings.json.
    home.activation.claudeIdleNotifThreshold = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      claude_json="$HOME/.claude.json"
      if [ -f "$claude_json" ] && [ -z "''${DRY_RUN:-}" ]; then
        tmp="$(mktemp "$claude_json.XXXXXX")"
        ${lib.getExe pkgs.jq} '.messageIdleNotifThresholdMs = 10000' "$claude_json" > "$tmp"
        mv "$tmp" "$claude_json"
      fi
    '';

    programs.voxtype = {
      enable = true;
      # Upstream's ONNX package also carries the Vulkan GGUF worker that Parakeet
      # Ultra runs on; the ONNX engines stay available to fall back to v3.
      # TODO: nixpkgs' cargoSetupHook forces onig_sys and libsqlite3-sys onto
      # system libraries since #537108, and the voxtype flake doesn't provide
      # them (nixpkgs' own voxtype got both in #585434). No upstream issue or
      # fix, still missing on voxtype main as of 2026-11. Drop the override
      # once the flake's onnx build lists oniguruma and sqlite.
      package = inputs.voxtype.packages.${system}.onnx.overrideAttrs (old: {
        paths = [
          (inputs.voxtype.packages.${system}.voxtype-onnx-unwrapped.overrideAttrs (old: {
            buildInputs = old.buildInputs ++ [
              pkgs.oniguruma
              pkgs.sqlite
            ];
            # The patched worker, in place of the stock one beside the binary.
            postInstall =
              assert lib.assertMsg
                (lib.hasInfix (builtins.unsafeDiscardStringContext "${stockGgufWorker}/bin") old.postInstall)
                "voxtype no longer links its Vulkan GGUF worker: fix or drop the ggufWorker override";
              lib.replaceStrings [ "${stockGgufWorker}/bin" ] [ "${ggufWorker}/bin" ] old.postInstall;
          }))
        ];
        # The wrapper's wtype comes first on PATH, so swap it in the wrapper.
        buildCommand =
          assert lib.assertMsg
            (lib.hasInfix (builtins.unsafeDiscardStringContext "${pkgs.wtype}/bin") old.buildCommand)
            "voxtype's wrapper no longer uses pkgs.wtype: fix or drop the fastWtype override";
          lib.replaceStrings [ "${pkgs.wtype}/bin" ] [ "${fastWtype}/bin" ] old.buildCommand;
      });
      service.enable = true;
      settings = {
        hotkey.enabled = false;
        status.icon_theme = "material";
        engine = "parakeet";
        # Moondream's post-trained parakeet-tdt-0.6b-v3: same 25 European
        # languages, punctuated, batch-only. The .gguf name makes voxtype run it
        # through transcribe.cpp, where the default `gguf_backend = "auto"` uses
        # Vulkan on the iGPU. `parakeet-unified-en-0.6b`, which the streaming
        # pipeline needs, is English-only and was tried and dropped. Fetched with
        # `voxtype setup --download --model parakeet-ultra-Q8_0.gguf`.
        parakeet.model = "parakeet-ultra-Q8_0.gguf";
        # The floating waveform panel duplicates what the quickshell bar
        # already draws (the level strip and the state icon in
        # modules/home/wayland/quickshell), and it cannot render anyway: this
        # package ships no `voxtype-osd-gtk4`, so the daemon falls back to
        # `voxtype-osd-quickshell`, which wants QML that only
        # `voxtype setup quickshell` installs imperatively. Left on, that is
        # three failed child spawns and an ERROR line on every start.
        osd.enabled = false;
        # The text is already at the cursor by the time this fires, so the
        # notification only repeats it over whatever is being dictated into.
        # The other two are off upstream; this one defaults on.
        output.notification.on_transcription = false;
      };
    };

    systemd.user.services.voxtype = lib.mkIf config.programs.voxtype.service.enable {
      # TODO: The voxtype flake's wrapper only puts its typing/clipboard tools on
      # PATH, not `which`, which the daemon shells out to. voxtype#253 was closed
      # by fixing the nixpkgs package (NixOS/nixpkgs#520520), not this flake's,
      # and no upstream issue is open for the flake as of 2026-11. Drop this once
      # the flake's runtimeDeps include `which`.
      Service.Environment = [ "PATH=/run/current-system/sw/bin" ];
      # The daemon reads config.toml once at startup and never re-reads it,
      # and upstream's unit doesn't name the file — so a settings-only change
      # leaves the unit text byte-identical, sd-switch leaves the running
      # daemon alone, and the old settings stay live until the next logout.
      # Naming the file here makes every settings change a unit change, so
      # `just switch` restarts the daemon.
      Unit.X-Restart-Triggers = [
        "${config.xdg.configFile."voxtype/config.toml".source}"
      ];
    };

    # Started and stopped by the bar's toggle, never at login: a microphone
    # that types into whatever has focus is not something to come back on by
    # itself in a new session. It outlives bar restarts, and a switch restarts
    # it only when the listener itself changes. Unplugging the charger makes it
    # exit cleanly, which on-failure does not restart.
    systemd.user.services.auto-dictate = lib.mkIf config.my.programs.autoDictate.enable {
      Unit = {
        Description = "Always-on English dictation";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
        Requisite = [ "graphical-session.target" ];
      };
      Service = {
        Type = "notify";
        ExecStart = lib.getExe autoDictate;
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    home.file = {
      # Global Claude Code context file
      ".claude/CLAUDE.md".text = renderedAgentsMd;

      # Global Codex context file
      ".codex/AGENTS.md".text = renderedAgentsMd;

      # Global Pi context file
      ".pi/agent/AGENTS.md".text = renderedAgentsMd;

      ".pi/agent/models.json".text = builtins.toJSON {
        providers = {
          llama-cpp = {
            baseUrl = "http://127.0.0.1:8080/v1";
            api = "openai-completions";
            apiKey = "none";
            compat = {
              supportsDeveloperRole = false;
              supportsReasoningEffort = false;
            };
            models = [
              {
                id = "qwen3.6";
                input = [
                  "text"
                  "image"
                ];
              }
              {
                id = "qwen3-coder";
              }
              {
                id = "gemma4";
                input = [
                  "text"
                  "image"
                ];
              }
            ];
          };
          flm = {
            baseUrl = "http://127.0.0.1:52625/v1";
            api = "openai-completions";
            apiKey = "none";
            compat = {
              supportsDeveloperRole = false;
              supportsReasoningEffort = false;
            };
            # The server loads the requested model on demand.
            models = map (id: {
              inherit id;
              input = [
                "text"
                "image"
              ];
            }) (import ./flm-models.nix).models;
          };
        };
      };
    };
  };
}

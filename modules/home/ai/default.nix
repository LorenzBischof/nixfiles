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
  # least sure token as "p", which auto-dictate judges and logs. Ours alone,
  # not offered upstream as of 2026-12. Drop once voxtype's worker reports it,
  # or auto-dictate stops using it.
  #
  # TODO: transcribe.cpp keeps Parakeet's encoder output to itself. Our patch
  # to it averages, over time, the host copy the decoder reads anyway, and
  # voxtype-encoder-mean.patch has the worker send that when auto-dictate
  # asks, for its language score. Ours alone, no upstream issue as of
  # 2026-12. Drop once both expose it, or auto-dictate stops scoring language.
  stockGgufWorker = inputs.voxtype.packages.${system}.gguf-worker-vulkan;
  ggufWorker = stockGgufWorker.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [
      ./voxtype-word-confidence.patch
      ./voxtype-encoder-mean.patch
    ];
    # transcribe-cpp comes vendored from crates.io: patched in the writable
    # copy cargoSetupHook makes, whose checksums list no files.
    postPatch = (old.postPatch or "") + ''
      patch -d "$cargoDepsCopy" -p1 < ${./transcribe-cpp-encoder-mean.patch}
    '';
    # Its tests rebuild the whole crate for little: the patch's own is a
    # one-line minimum.
    doCheck = false;
  });

  # Smart Turn v3.2, the int8 CPU build (BSD-2-Clause), which tells auto-dictate
  # whether a pause ends the speaker's turn.
  smartTurn = pkgs.fetchurl {
    url = "https://huggingface.co/pipecat-ai/smart-turn-v3/resolve/f766f81d3cfdf7737ac64aad813d91bbfd56bf93/smart-turn-v3.2-cpu.onnx";
    hash = "sha256-K7AmMWsUpmBIanWxczzT+6uML9AxTcmve+SfjMqWfk8=";
  };

  # TitaNet-small (NeMo, CC-BY-4.0) as sherpa-onnx exports it: a voice's
  # embedding, which tells the user's voice from others'.
  speakerModel = pkgs.fetchurl {
    url = "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/nemo_en_titanet_small.onnx";
    hash = "sha256-rUoYAkhdizTHItKp0EJJZi8uzl0op6A5BjyiL1FaeJ4=";
  };

  # Brouhaha (MIT): per frame, speech, SNR and C50, the last of which tells
  # speech close to the microphone from speech across the room. Exported to
  # ONNX at build time, so the unit needs no torch.
  echoModel =
    pkgs.runCommand "brouhaha.onnx"
      {
        nativeBuildInputs = [
          (pkgs.python3.withPackages (
            ps: with ps; [
              einops
              onnx
              pyannote-audio
            ]
          ))
        ];
        src = pkgs.fetchFromGitHub {
          owner = "marianne-m";
          repo = "brouhaha-vad";
          rev = "9132cbe62ac78f90abdbc21bcf6ec6cfe9bb4891";
          hash = "sha256-CKhG2xYWGjo5XTjg07pr+20B9TwAXOdRa/crFZAmv8Y=";
        };
      }
      ''
        export HOME=$TMPDIR
        python3 ${./brouhaha-export.py} $src $src/models/best/checkpoints/best.ckpt $out
      '';

  # Kokoro v1.0 as sherpa-onnx packs it (Apache-2.0), which reads replies
  # aloud in auto-dictate's voice mode. On 6 CPU threads it makes speech at a
  # third of its length (2026-12-10), so the next sentence is ready before the
  # one playing ends; Piper's lessac, the voice before it, was 15x faster but
  # flat. The int8 pack is 4x slower on this CPU than this fp32 one.
  kokoroVoice = pkgs.fetchzip {
    url = "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-multi-lang-v1_0.tar.bz2";
    hash = "sha256-HKrjB25Dqlu7p000Js6S6+y32h/dDEjn7vQqWnCU74E=";
  };

  t3VoiceLogin = pkgs.writers.writePython3Bin "t3-voice-login" {
    flakeIgnore = [
      "E501"
      "W503" # black breaks before binary operators
    ];
    makeWrapperArgs = [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath [ pkgs.xdg-utils ])
    ];
  } (builtins.readFile ./t3-voice-login.py);

  voiceCfg = config.my.programs.autoDictate.voice;
  coordinatorCfg = config.my.programs.coordinator;

  # voxtype's text.replacements, for dictation-replacements to suggest only
  # what they don't fix yet.
  replacements = pkgs.writeText "voxtype-replacements.json" (
    builtins.toJSON (config.programs.voxtype.settings.text.replacements or { })
  );

  # Always-on English dictation, the auto-dictate user unit the bar toggles;
  # see auto-dictate.py. Silero's ONNX model comes out of the source rather
  # than the Python package, which would pull in 2.8 GB of torch.
  autoDictate = pkgs.writers.writePython3Bin "auto-dictate" {
    libraries = with pkgs.python3Packages; [
      langid
      numpy
      onnxruntime
      sherpa-onnx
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
        pkgs.libnotify # notify-send, for transcribed segments
        pkgs.pipewire
        fastWtype
        pkgs.sway # swaymsg, to tell whether focus moved between segments
        pkgs.systemd # stop the local dictation request when unplugged
      ])
      "--add-flags"
      "${pkgs.python3Packages.silero-vad.src}/src/silero_vad/data/silero_vad.onnx"
      "--add-flags"
      smartTurn
      "--add-flags"
      speakerModel
      "--add-flags"
      echoModel
      "--add-flags"
      "${config.programs.voxtype.package}/bin/voxtype-gguf-worker"
      "--add-flags"
      config.programs.voxtype.settings.parakeet.model
      # SCOWL size 60, the usual spell-check list. In tests on logged
      # transcripts, 35 lacked "yeah" and "typo", and 70 let "English
      # Ritter." through.
      "--add-flags"
      "${pkgs.scowl}/share/dict/wamerican.60"
      "--add-flags"
      "${config.programs.voxtype.package}/bin/voxtype-text"
      "--add-flags"
      "${config.xdg.configFile."voxtype/config.toml".source}"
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
    ./phone-link.nix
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
    settingsFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${config.xdg.stateHome}/auto-dictate/settings.json";
      description = ''
        The switches the bar's dictation menu writes and auto-dictate reads
        while it runs: whether only segments in the user's voice count,
        whether every segment's audio and verdict is kept in
        ~/.local/state/auto-dictate/segments, to label for the voice profile,
        and a description of what is being recorded to save with them,
        whether Enter is pressed once the user stops speaking, whether
        coordinator threads are talked to, and whether their
        replies are read aloud.
      '';
    };
    languageProbe = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        A linear probe on Parakeet's encoder output averaged over time (see
        LanguageProbe in auto-dictate.py) whose score of how English each
        segment sounds is logged beside Parakeet's confidence. Only logged:
        no segment is typed or dropped by it.
      '';
    };
    voice.enable = lib.mkEnableOption ''
      voice mode: while T3 Code shows a coordinator thread, what is said is
      sent to it and the replies are read aloud. Needs
      my.programs.coordinator; run t3-voice-login once
    '';
  };
  options.my.programs.coordinator = {
    enable = lib.mkEnableOption ''
      a T3 project whose threads coordinate task threads in other projects,
      talked to by typing or through auto-dictate's voice mode
    '';
    project = lib.mkOption {
      type = lib.types.str;
      default = "coordinator";
      description = ''
        The coordinator project's title in T3, which voice mode finds its
        threads by. Its folder, ~/.local/share/<project>, gets the
        coordinator's instructions. Add the folder to T3 as a project of that
        title.
      '';
    };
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
    ]
    ++ lib.optional config.my.programs.autoDictate.enable (
      pkgs.callPackage ../../../packages/dictation-replacements { inherit replacements; }
    )
    ++ lib.optional voiceCfg.enable t3VoiceLogin;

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
            # TODO: voxtype applies its [text] cleanup (fillers, replacements,
            # restarts) only inside its daemon and `voxtype transcribe`, never
            # to given text. The patch adds `voxtype-text`, built alongside
            # `voxtype`, which cleans one transcript per line, so auto-dictate
            # types what the daemon would. Ours alone, not offered upstream as
            # of 2026-12. Drop once voxtype can clean given text.
            patches = (old.patches or [ ]) ++ [ ./voxtype-text.patch ];
            # The suite rebuilds the whole crate for a patch that adds a bin.
            doCheck = false;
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
        # Cleanup for both dictation modes; auto-dictate runs it through
        # voxtype-text. Fillers go, and numbers are formatted, by default.
        # LARD is left off: on logged dictation it deleted words that were
        # said ("not what I meant" -> "not what meant", "I had had").
        text = {
          # "Make it similar to the odd one. Make it similar to the old one."
          # keeps the second; "Scratch that." retracts the sentence before.
          collapse_restarts = true;
          # It repairs breaks within one transcript, and auto-dictate's
          # breaks fall between segments, which it cleans one at a time and
          # never rewrites once typed.
          repair_sentence_breaks = false;
          # Words Parakeet hears the same wrong way every time.
          # `dictation-replacements` suggests more.
          replacements = {
            "nicks" = "nix";
            "vox type" = "voxtype";
          };
        };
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
        StopWhenUnneeded = lib.mkIf voiceCfg.phoneLink.enable true;
      };
      Service = {
        Type = "notify";
        # Segments labelled the user's own English make the voice profile; see
        # auto-dictate.py.
        ExecStart = lib.concatStringsSep " " (
          [
            (lib.getExe autoDictate)
            "--profile=%h/.local/share/auto-dictate/labelled/my-english"
            # Kept only while the bar's switch is on.
            "--segments=%S/auto-dictate/segments"
            "--settings=${lib.escapeShellArg config.my.programs.autoDictate.settingsFile}"
          ]
          ++ lib.optional (
            config.my.programs.autoDictate.languageProbe != null
          ) "--language-probe=${config.my.programs.autoDictate.languageProbe}"
          ++ lib.optionals voiceCfg.enable [
            "--coordinator-project=${lib.escapeShellArg coordinatorCfg.project}"
            "--tts=${kokoroVoice}"
            # Where t3-voice-login saves it.
            "--t3-token=%S/auto-dictate/t3-token.json"
          ]
          ++ lib.optionals voiceCfg.phoneLink.enable [
            "--phone-link=%t/phone-link/on"
            "--local-dictation=%t/auto-dictate-local"
          ]
        );
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    systemd.user.services.auto-dictate-local =
      lib.mkIf (config.my.programs.autoDictate.enable && voiceCfg.phoneLink.enable)
        {
          Unit = {
            Description = "Listen to the laptop microphone for dictation";
            PartOf = [ "graphical-session.target" ];
            After = [ "graphical-session.target" ];
            Requisite = [ "graphical-session.target" ];
            Before = [ "auto-dictate.service" ];
            Wants = [ "auto-dictate.service" ];
          };
          Service = {
            Type = "oneshot";
            RemainAfterExit = true;
            RuntimeDirectory = "auto-dictate-local";
            ExecStart = lib.getExe' pkgs.coreutils "true";
          };
        };

    assertions = [
      {
        assertion = voiceCfg.enable -> coordinatorCfg.enable;
        message = "my.programs.autoDictate.voice talks to coordinator threads: enable my.programs.coordinator";
      }
    ];

    xdg.dataFile = lib.optionalAttrs coordinatorCfg.enable {
      # The coordinator project's folder: every thread in it, Claude or
      # Codex, hands work to other threads, answering a spoken message (voice
      # mode ends each with "[spoken]") in short spoken sentences and a typed
      # one normally. CLAUDE.md is the same file as AGENTS.md rather than an
      # @AGENTS.md import, which would resolve next to the link's target in
      # /nix/store and load nothing. A task thread launched into this folder
      # gets the instructions too; their first lines tell it to ignore them.
      #
      # TODO: The instructions launch task threads with t3_thread_launch and
      # wait on each in a delegate_task child in this project, because T3's
      # delegate_task refuses a local child in another project (the
      # coordinator project holds no code), and a launched thread never wakes
      # its launcher: only delegate_task children do.
      # https://github.com/pingdotgg/t3code/issues/30329, still open on T3
      # Code 0.1.12 as of 2026-12. Drop the background wait and switch the
      # instructions to delegate_task with target.projectId once T3 ships
      # https://github.com/pingdotgg/t3code/pull/28859.
      "${coordinatorCfg.project}/AGENTS.md".source = ./coordinator.md;
      "${coordinatorCfg.project}/CLAUDE.md".source = ./coordinator.md;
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

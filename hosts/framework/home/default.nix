{
  self,
  config,
  osConfig,
  pkgs,
  lib,
  inputs,
  secrets,
  ...
}:
let
  flmModels = import ../../../modules/home/ai/flm-models.nix;
  # gh with the agenix token (`github.com=TOKEN`), also for processes no
  # shell started, such as T3 Code's desktop app from the launcher. A token
  # the caller set wins; without one in the file, gh uses its own login.
  gh = pkgs.writeShellApplication {
    name = "gh";
    text = ''
      file=/run/agenix/github-token
      if [[ -z ''${GH_TOKEN-}''${GITHUB_TOKEN-} && -r $file &&
        $(< "$file") =~ (^|[[:space:]])github\.com=([^[:space:]]+) ]]; then
        export GH_TOKEN=''${BASH_REMATCH[2]}
      fi
      exec ${lib.getExe pkgs.github-cli} "$@"
    '';
  };
in
{
  imports = [
    ../../../modules/home
    inputs.nix-secrets.homeManagerModule
  ];

  my.programs.firefox.enable = true;
  programs.firefox.profiles.default.settings."network.lna.skip-domains" = secrets.vps-domain;

  my.programs.git.enable = true;
  # My GitHub SSH remotes use a security key that wants a touch, which
  # nothing asks for when T3 Code fetches to create a worktree. So fetch them
  # over HTTPS with gh's token and push over SSH as before: an identity
  # pushInsteadOf keeps insteadOf off push URLs. Other owners' repos stay on
  # SSH, since the token is mine.
  programs.git.settings = {
    url = lib.mkMerge (
      map
        (owner: {
          "https://github.com/${owner}/".insteadOf = "git@github.com:${owner}/";
          "git@github.com:${owner}/".pushInsteadOf = "git@github.com:${owner}/";
        })
        [
          "LorenzBischof"
          "lorenzbischof"
        ]
    );
    credential."https://github.com".helper = [
      ""
      "!${lib.getExe gh} auth git-credential"
    ];
  };
  my.profiles.ai.enable = true;
  my.programs.autoDictate.enable = true;
  my.programs.autoDictate.voice.enable = true;
  # Reset the built-in mic's gain whenever auto-dictate starts, since other
  # apps change it. 18104 (28%, -33.5 dB) is what puts the ALC285 at Capture
  # 58/63 with Internal Mic Boost 0. That was the best of four settings
  # measured 2026-12-04: 31 dB of voice over noise, peaks at -13 dBFS. Lower
  # capture gain lost 6 dB of that; +10 dB boost added noise, and +20 clipped.
  # The "-" keeps a missing mic from blocking dictation.
  systemd.user.services.auto-dictate.Service.ExecStartPre =
    "-${lib.getExe' pkgs.pulseaudio "pactl"} set-source-volume alsa_input.pci-0000_c1_00.6.analog-stereo 18104";
  my.programs.coordinator.enable = true;
  dconf.settings."org/gnome/desktop/interface".toolkit-accessibility = true;

  services.kanshi = {
    enable = true;
    systemdTarget = "sway-session.target";
    settings = [
      {
        profile.name = "undocked";
        profile.outputs = [
          {
            criteria = "eDP-1";
          }
        ];
      }
      {
        profile.outputs = [
          {
            criteria = "eDP-1";
            mode = "2880x1920@120Hz";
            position = "2822,2037";
            scale = 2.0;
          }
          {
            criteria = "LG Electronics LG HDR 4K 0x00021724";
            mode = "3840x2160@60Hz";
            position = "2585,957";
            scale = 2.0;
          }
        ];
      }
      {
        profile.outputs = [
          {
            criteria = "Dell Inc. DELL U3421WE DKDB753";
            mode = "3440x1440@59Hz";
            position = "2121,1321";
            scale = 1.0;
          }
          {
            criteria = "eDP-1";
            mode = "2880x1920@120Hz";
            position = "3140,2761";
            scale = 2.0;
          }
        ];
      }
      {
        profile.outputs = [
          {
            criteria = "eDP-1";
            mode = "2880x1920@120Hz";
            position = "591,1440";
            scale = 2.0;
          }
          {
            criteria = "Lenovo Group Limited P27q-30 V30BGZ9H";
            mode = "2560x1440";
            position = "0,0";
            scale = 1.0;
          }
        ];
      }
      {
        profile.outputs = [
          {
            criteria = "eDP-1";
            mode = "2880x1920";
            position = "568,1080";
            scale = 2.0;
          }
          {
            criteria = "Dell Inc. DELL U4025QW 4MQ6FP3";
            mode = "5120x2160";
            position = "0,0";
            scale = 2.0;
          }
        ];
      }
      {
        profile.outputs = [
          {
            criteria = "eDP-1";
            mode = "2880x1920";
            position = "240,1080";
            scale = 2.0;
          }
          {
            criteria = "Dell Inc. DELL U2720Q 6YSSY13";
            mode = "3840x2160";
            position = "0,0";
            scale = 2.0;
          }
        ];
      }
    ];
  };

  # The home.packages option allows you to install Nix packages into your
  # environment.
  home.packages = with pkgs; [
    (pkgs.callPackage ../../../packages/ovis-desktop.nix { })
    # Pairs with T3 Code's server on the vps (hosts/vps/t3code). Without
    # its bundled claude and codex, so threads run here use our wrappers.
    # Electron 44 leaves Wayland IME off and defaults text-input to v1, which
    # Sway does not implement; enable v3 so dictation-caret tracks its caret.
    (
      let
        t3codeDesktop = llm-agents.t3code-desktop.override {
          t3code = llm-agents.t3code.override { providerPackages = [ ]; };
        };
      in
      symlinkJoin {
        inherit (t3codeDesktop) name;
        paths = [ t3codeDesktop ];
        nativeBuildInputs = [ makeWrapper ];
        postBuild = ''
          wrapProgram $out/bin/t3code-desktop \
            --set T3CODE_DESKTOP_LAUNCHER_PATH "$out/bin/t3code-desktop" \
            --add-flags "--ozone-platform-hint=auto --enable-wayland-ime --wayland-text-input-version=3"
        '';
      }
    )
    github-cli
    (lib.hiPrio gh)
    # Keep KeePassXC off the AT-SPI bus. Qt uses this address in place
    # of the session's bus. Sway can still focus the window and capture it.
    (symlinkJoin {
      inherit (keepassxc) name;
      paths = [ keepassxc ];
      nativeBuildInputs = [ makeWrapper ];
      postBuild = "wrapProgram $out/bin/keepassxc --set AT_SPI_BUS_ADDRESS unix:path=/dev/null";
    })
    gnumake
    logseq
    pavucontrol
    xournalpp
    simple-scan
    mpv
    gramps
    imv
    wl-mirror
    sshfs
    devbox
    yubikey-manager
    google-chrome

    # Required so that Logseq can open links
    # There is probably a NixOS option for this...
    xdg-utils

    # fonts
    font-awesome
    nerd-fonts.dejavu-sans-mono
    (writeShellApplication {
      name = "wfica";
      runtimeInputs = [
        citrix-workspace
      ];
      text = ''
        sed -i 's/TWIMode=On/TWIMode=Off/' "$1"
        nohup systemd-inhibit --what=sleep --mode=block --why="Citrix session" wfica "$1" >/dev/null 2>&1 &
      '';
    })
  ];

  systemd.user.startServices = true;
  systemd.user.tmpfiles.rules = [
    "d %h/.ssh/controlmasters 0700 - - -"
  ];

  # FastFlowLM serves one model at a time and switches on request; the
  # agents reach it through the `flm` provider in modules/home/ai. It is a user
  # service because FLM keeps its models under $HOME/.config/flm/models, and
  # ExecStartPre fetches the models there on first start. `flm list` shows which
  # ids the installed version knows.
  systemd.user.services.flm = {
    Unit = {
      Description = "FastFlowLM NPU inference server";
      After = [ "network-online.target" ];
    };
    Service = {
      ExecStartPre = map (model: "${lib.getExe' pkgs.fastflowlm "flm"} pull ${model}") flmModels.models;
      ExecStart = "${lib.getExe' pkgs.fastflowlm "flm"} serve ${flmModels.default} --port 52625";
      # Initial downloads and NPU compilation can exceed systemd's default.
      TimeoutStartSec = "infinity";
      # flm links libxrt_coreutil from the plain `xrt` package, which carries no
      # xdna driver plugin, so XRT enumerates zero devices and flm dies with
      # "No such device with index '0'" even though xrt-smi sees the NPU. The
      # plugin only exists in the module's combined tree, which is what it
      # points XILINX_XRT at — putting that on the library path is what lets
      # flm find the device. Drop this if nix-amd-ai links the combined tree.
      Environment = "LD_LIBRARY_PATH=${osConfig.environment.sessionVariables.XILINX_XRT}/lib";
      # NPU buffers are pinned; @video gets unlimited memlock from the
      # hardware.amd-npu PAM limits, this raises the unit's own soft limit to it.
      LimitMEMLOCK = "infinity";
      Restart = "on-failure";
      RestartSec = 10;
    };
    Install.WantedBy = [ "default.target" ];
  };

  # Pi keeps UI preferences in this mutable file. Merge only our defaults.
  home.activation.piNpuDefaults = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    settings=${lib.escapeShellArg "${config.home.homeDirectory}/.pi/agent/settings.json"}
    run mkdir -p "$(dirname "$settings")"
    if [ -z "''${DRY_RUN_CMD:-}" ]; then
      source=/dev/null
      [ ! -f "$settings" ] || source="$settings"
      tmp=$(mktemp "$(dirname "$settings")/.settings.XXXXXX")
      if ${lib.getExe pkgs.jq} -s --arg model ${lib.escapeShellArg flmModels.default} \
        '(.[0] // {}) + {defaultProvider: "flm", defaultModel: $model}' "$source" > "$tmp"; then
        mv "$tmp" "$settings"
      else
        rm -f "$tmp"
        exit 1
      fi
    fi
  '';

  fonts.fontconfig.enable = true;
  # Base16 Eighties (Chris Kempson)
  my.theme.palette = {
    base00 = "2d2d2d";
    base01 = "393939";
    base02 = "515151";
    base03 = "747369";
    base04 = "a09f93";
    base05 = "d3d0c8";
    base06 = "e8e6df";
    base07 = "f2f0ec";
    base08 = "f2777a";
    base09 = "f99157";
    base0A = "ffcc66";
    base0B = "99cc99";
    base0C = "66cccc";
    base0D = "6699cc";
    base0E = "cc99cc";
    base0F = "d27b53";
  };
  home.pointerCursor = {
    enable = true;
    name = "Adwaita";
    package = pkgs.adwaita-icon-theme;
    size = 28;
    gtk.enable = true;
    x11.enable = true;
    sway.enable = true;
  };
  programs = {
    obs-studio.enable = true;
    go.enable = true;
    thunderbird = {
      enable = true;
      profiles.default = {
        isDefault = true;
      };
    };
    ssh = {
      enable = true;
      enableDefaultConfig = false;
      settings = {
        "*" = {
          IdentitiesOnly = true;
        };
        "gitlab.com" = {
          # SSH connection multiplexing to avoid multiple yubikey touches (e.g. for git-lfs)
          # https://github.com/git-lfs/git-lfs/issues/5784
          ControlMaster = "auto";
          ControlPersist = "5s";
          ControlPath = "~/.ssh/controlmasters/%C";
        };
        "scanner" = {
          HostName = "192.168.0.157";
          User = "pi";
          IdentityFile = "~/.ssh/id_ed25519_sk_rk_homelab";
        };
        "ha" = {
          HostName = "192.168.0.103";
          User = "hassio";
          IdentityFile = "~/.ssh/id_ed25519_sk_rk_homelab";
        };
        "rpi3" = {
          HostName = "192.168.0.108";
          User = "nixos";
          IdentityFile = "~/.ssh/id_ed25519_sk_rk_homelab";
        };
        "Match originalhost nas exec \"tailscale status\"" = lib.hm.dag.entryBefore [ "nas" ] {
          HostName = "nas";
          IdentityFile = "~/.ssh/id_ed25519_sk_rk_homelab";
        };
        "nas" = {
          HostName = "192.168.0.124";
          IdentityFile = "~/.ssh/id_ed25519_sk_rk_homelab";
        };
        "nas-unlock" = {
          HostName = "192.168.0.124";
          User = "root";
          Port = 2222;
          IdentityFile = "~/.ssh/id_ed25519_sk_rk_homelab";
        };
        "nas.local" = {
          HostName = "192.168.1.2";
          IdentityFile = "~/.ssh/id_ed25519_sk_rk_homelab";
        };
        "vps" = {
          IdentityFile = "~/.ssh/id_ed25519_sk_rk_homelab";
        };
      };
    };
  };

  programs.zsh.initContent = lib.mkAfter ''
    # Home Assistant's mcp_server, for .mcp.json. Exported rather than written
    # into .mcp.json because that file is checked into a public repo and the
    # domain is a nix-secrets value. It authenticates with a long-lived access
    # token.
    export HA_MCP_URL=https://homeassistant.${secrets.prod-domain}/api/mcp
    if [[ -r /run/agenix/homeassistant-mcp-token ]]; then
      export HA_MCP_TOKEN=$(</run/agenix/homeassistant-mcp-token)
    fi
  '';

  home = {
    # Home Manager needs a bit of information about you and the paths it should
    # manage.
    username = "lbischof";
    homeDirectory = "/home/lbischof";

    # This value determines the Home Manager release that your configuration is
    # compatible with. This helps avoid breakage when a new Home Manager release
    # introduces backwards incompatible changes.
    #
    # You should not change this value, even if you update Home Manager. If you do
    # want to update the value, then make sure to first check the Home Manager
    # release notes.
    stateVersion = "23.05"; # Please read the comment before changing.
  };
  # Let Home Manager install and manage itself.
  programs.home-manager.enable = true;
}

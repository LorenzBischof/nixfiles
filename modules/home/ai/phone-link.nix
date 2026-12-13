{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.programs.autoDictate.voice.phoneLink;

  # nixpkgs builds baresip without libopus, so its opus module is missing and
  # calls fall back to G.722. Opus copes better with a mobile link's loss and
  # jitter. TODO: no upstream issue or PR to add it; drop once nixpkgs'
  # baresip has libopus in buildInputs (not as of 4.13.0, 2026-12).
  baresip = pkgs.baresip.overrideAttrs (old: {
    buildInputs = old.buildInputs ++ [ pkgs.libopus ];
  });

  # The call's audio, routed through two virtual sinks, each looped back to a
  # source: baresip plays the phone's audio into phone-link-in, which
  # auto-dictate records as phone-link-in.source, and auto-dictate plays
  # replies and cues into phone-link-out, which baresip records as
  # phone-link-out.source and sends to the phone. They exist only while the
  # link is on. At priority.session 1 WirePlumber never makes one a default
  # device while the laptop's own are there (1000 and up, echo-cancel 2000).
  loopback = name: description: {
    name = "libpipewire-module-loopback";
    args = {
      "node.description" = description;
      "audio.position" = [ "MONO" ];
      "capture.props" = {
        "node.name" = name;
        "media.class" = "Audio/Sink";
        "priority.session" = 1;
      };
      "playback.props" = {
        "node.name" = "${name}.source";
        "media.class" = "Audio/Source";
        "priority.session" = 1;
      };
    };
  };

  # A PipeWire client that holds only the loopbacks, as filter-chain's
  # template does.
  audioConfig = pkgs.writeText "phone-link-pipewire.conf" (
    builtins.toJSON {
      "context.spa-libs" = {
        "audio.convert.*" = "audioconvert/libspa-audioconvert";
        "support.*" = "support/libspa-support";
      };
      "context.modules" = [
        {
          name = "libpipewire-module-rt";
          flags = [
            "ifexists"
            "nofail"
          ];
        }
        { name = "libpipewire-module-protocol-native"; }
        { name = "libpipewire-module-client-node"; }
        { name = "libpipewire-module-adapter"; }
        (loopback "phone-link-in" "Phone link: from the phone")
        (loopback "phone-link-out" "Phone link: to the phone")
      ];
    }
  );

  # baresip answers every call at once (answermode=auto) and registers
  # nowhere (regint=0): the phone calls sip:framework@ADDRESS directly. It
  # listens on the tailnet address, over UDP alone (by default it also takes
  # TLS on 5061), and the host's firewall lets only the phone reach it
  # (hosts/framework/nixos). It follows no transfer (call_transfer=no): a
  # REFER would have it dial whatever the caller names. Without a ui module
  # it takes no commands; stopping the unit hangs up.
  baresipConfig = pkgs.linkFarm "phone-link-baresip" {
    config = pkgs.writeText "config" ''
      sip_listen ${cfg.address}:5060
      sip_transports udp
      net_interface tailscale0
      module_path ${baresip}/lib/baresip/modules
      module opus.so
      module g722.so
      module auconv.so
      module auresamp.so
      module pipewire.so
      module_app account.so
      module_app menu.so
      audio_player pipewire,phone-link-in
      audio_source pipewire,phone-link-out.source
      # Keep call tones out of the transcription source.
      audio_alert pipewire,phone-link-out
      auplay_channels 1
      ausrc_channels 1
      rtp_ports 10000-10019
      # Release an established call if the phone disappears without a BYE.
      rtp_timeout 45
    '';
    accounts = pkgs.writeText "accounts" ''
      <sip:framework@${cfg.address}>;regint=0;answermode=auto;call_transfer=no
    '';
    contacts = pkgs.writeText "contacts" "";
  };
in
{
  options.my.programs.autoDictate.voice.phoneLink = {
    enable = lib.mkEnableOption ''
      a switch in the bar that lets the phone call the laptop over SIP on the
      tailnet: for the call, voice mode hears the phone and answers into it,
      talking to the latest coordinator thread, and the laptop doesn't sleep.
      baresip answers anyone who reaches UDP 5060: have the host's firewall
      drop everyone but the phone there and on RTP (10000-10019). The host
      must create /run/phone-link-firewall-ready once the rules are installed.
    '';
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = "This host's tailnet address, which baresip listens on.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.my.programs.autoDictate.voice.enable;
        message = "my.programs.autoDictate.voice.phoneLink needs my.programs.autoDictate.voice";
      }
    ];

    systemd.user.services.phone-link-audio = {
      Unit = {
        Description = "Phone link's virtual sinks";
        PartOf = [ "phone-link.service" ];
      };
      # Not restarted: its crash stops the link (BindsTo), which is
      # switched on again from the bar.
      Service.ExecStart = "${lib.getExe' pkgs.pipewire "pipewire"} -c ${audioConfig}";
    };

    # Started and stopped by the bar's switch, never at login, like
    # auto-dictate. While it runs, %t/phone-link/on exists, which tells
    # auto-dictate to hear the call rather than the microphone; auto-dictate
    # is kept running (Upholds) and doesn't stop when the charger is pulled.
    # Sleep, idle sleep and the lid are blocked meanwhile, so the phone can
    # call again after a dropped call.
    systemd.user.services.phone-link = {
      Unit = {
        Description = "Phone link: answer SIP calls from the phone for voice mode";
        BindsTo = [ "phone-link-audio.service" ];
        After = [
          "phone-link-audio.service"
          "graphical-session.target"
        ];
        PartOf = [ "graphical-session.target" ];
        Requisite = [ "graphical-session.target" ];
        Before = [ "auto-dictate.service" ];
        Upholds = [ "auto-dictate.service" ];
      };
      Service = {
        RuntimeDirectory = "phone-link";
        # baresip runs on without a socket when the address isn't there
        # (tailscale0 down, or not up yet): fail, so it is tried again.
        ExecStartPre = "${pkgs.writeShellScript "phone-link-address" ''
          if [ ! -f /run/phone-link-firewall-ready ]; then
            echo "Phone link firewall has not been installed" >&2
            exit 1
          fi
          ${lib.getExe' pkgs.iproute2 "ip"} -4 -o address show dev tailscale0 \
            | ${lib.getExe pkgs.gnugrep} -qF ' inet ${cfg.address}/'
        ''}";
        # Once the address check passed: the directory itself is there
        # for a moment on each failed start too.
        ExecStartPost = "${lib.getExe' pkgs.coreutils "touch"} %t/phone-link/on";
        ExecStart = lib.concatStringsSep " " [
          (lib.getExe' pkgs.systemd "systemd-inhibit")
          "--what=sleep:idle:handle-lid-switch"
          "--mode=block"
          "--who=phone-link"
          ''"--why=The phone may call"''
          "${baresip}/bin/baresip"
          "-4"
          "-f"
          "${baresipConfig}"
        ];
        Restart = "on-failure";
        RestartSec = 5;
      };
    };
  };
}

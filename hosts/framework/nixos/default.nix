# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running `nixos-help`).

{
  config,
  lib,
  pkgs,
  secrets,
  inputs,
  ...
}:
let
  # The tailnet address the Tailscale operator gives the Gateway of the k3s
  # playground on vps; see the dnsmasq file below. null until it exists.
  vpsClusterIngress = null;
in
{
  imports = [
    ./hardware-configuration.nix
    ./agents.nix
    ./ai.nix
    ./autoupgrade.nix
    ./monitoring.nix
    ./disko.nix
    ./low-battery-power-button-led.nix
    ./lid-closed.nix
    ./vm-autosleep.nix
    ./power.nix
  ];

  my.services = {
    detect-reboot-required.enable = true;
    detect-syncthing-conflicts.enable = true;
    nixpkgs-age-monitor.enable = true;
    # For auto-dictate: whether something was typed between two segments.
    keypress-activity.enable = true;
  };
  my.programs.coordinator.enable = true;
  # upower automatically hibernates when battery is low
  services.upower = {
    enable = true;
    noPollBatteries = true;
  };

  services.tailscale.enable = true;

  boot = {
    consoleLogLevel = 3;
    kernelParams = [ "quiet" ];

    # KVM halt-polling busy-spins an idle vCPU before actually halting it: a
    # latency-for-power trade that costs ~2.5% of a host core per idle vCPU.
    # The local VM guests are its worst case: vCPUs that are permanently idle
    # but never quiet, because their workload heartbeats forever. Measured as
    # an alternating A/B (200000/0/200000/0, 45s phases):
    # 0.800 cores with polling on vs 0.694 with it off, 13% off for free.
    # Nothing in the guests cares about interrupt latency, so buy the battery.
    #
    # Wi-Fi boots in the world regdomain "00", which disables 6 GHz. The Pixel
    # hotspot runs 6 GHz only, so it stayed invisible until the MT7925 picked
    # up a country hint from nearby beacons -- 17 minutes on 2026-11-14 with
    # only other phone hotspots around. Pin CH so 6 GHz is usable from boot.
    extraModprobeConfig = ''
      options kvm halt_poll_ns=0
      options cfg80211 ieee80211_regdom=CH
    '';

    plymouth = {
      enable = true;
    };
    kernelPackages = pkgs.linuxPackages_latest;
    loader = {
      timeout = 0;
      systemd-boot.enable = false; # disable when using lanzaboote
      efi = {
        canTouchEfiVariables = true;
        efiSysMountPoint = "/boot";
      };
    };
    binfmt.emulatedSystems = [ "aarch64-linux" ];
  };

  boot.lanzaboote = {
    enable = true;
    pkiBundle = "/var/lib/sbctl";
  };

  # The tpm2 module ships the unit but never enables it, so the
  # tpm2-measure-pcr=yes extend in disko.nix fails with ENOENT.
  boot.initrd.systemd.sockets.systemd-pcrextend.wantedBy = [ "sockets.target" ];

  environment.sessionVariables.NIXOS_OZONE_WL = "1";

  systemd.sleep.settings.Sleep = {
    HibernateDelaySec = "2h";
    SuspendState = "mem";
    HibernateOnACPower = "no";
  };
  # The hibernation image carries every page the kernel can't drop. Page cache
  # can be dropped; the ~23 GB of NPU buffers flm pins can't, short of ending
  # flm. systemd-sleep has frozen user sessions by the time this hook runs, so
  # `systemctl --user` can't reach flm.service; its cgroup is killed instead,
  # which works on frozen tasks, and Restart=on-failure brings flm back 10 s
  # after the session thaws. The reload reads the 21 GB model at ~460 MB/s for
  # about a minute; measured alongside fio, that costs other I/O about as much
  # as run-to-run noise, so it is not throttled.
  environment.etc."systemd/system-sleep/shrink-hibernate-image".source =
    pkgs.writeShellScript "shrink-hibernate-image" ''
      [ "$1" = "pre" ] && [ "$SYSTEMD_SLEEP_ACTION" = "hibernate" ] || exit 0
      PATH=${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.gawk
          pkgs.util-linux
        ]
      }
      log() { logger -t shrink-hibernate-image "$*"; }
      meminfo() { awk -v k="$1:" '$1 == k { print $2 }' /proc/meminfo; }

      uid=$(id -u lbischof)
      cg=/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service/app.slice/flm.service
      pids=$(cat $cg/cgroup.procs 2>/dev/null)
      if [ -n "$pids" ]; then
        # The driver frees the buffers asynchronously, ~0.8 s after the process
        # is already a zombie, so wait on the memory itself rather than the pid.
        npu=$(cat $(printf '/proc/%s/fdinfo/* ' $pids) 2>/dev/null \
          | awk '$1 == "drm-total-memory:" { s += $2 } END { print s + 0 }')
        target=$(( $(meminfo Unevictable) - npu * 9 / 10 ))
        echo 1 > $cg/cgroup.kill
        for _ in $(seq 100); do
          [ "$(meminfo Unevictable)" -le "$target" ] && break
          sleep 0.1
        done
        log "killed flm holding $(( npu / 1024 )) MiB of NPU memory; unevictable now $(( $(meminfo Unevictable) / 1024 )) MiB"
      fi

      log "syncing before hibernate"
      ${pkgs.coreutils}/bin/sync
      echo 3 > /proc/sys/vm/drop_caches
    '';
  # Disable Bluetooth as wakeup source, because it prevents automatic hibernation
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="usb", DRIVERS=="btusb", ATTR{power/wakeup}="disabled"
  '';
  services.logind.settings.Login = {
    HandlePowerKey = "suspend-then-hibernate";
    HandleLidSwitch = "suspend-then-hibernate";
  };

  networking = {
    hostName = "framework";
    networkmanager.enable = true;
  };

  # The Talos cluster ingress VIP. vm-autosleep.nix needs the same address to keep
  # it wakeable while the guests are paused, and a VIP resolving to one address
  # while only another is wakeable is silent -- *.talos simply stops working -- so
  # both read this one binding.
  _module.args.talosIngressVip = "10.69.0.200";

  # Resolve *.talos to that VIP via NM's dnsmasq plugin. Don't switch this to
  # systemd-resolved with a global DNS/Domains override: that hijacks the global
  # resolver and breaks Tailscale MagicDNS.
  networking.networkmanager.dns = "dnsmasq";
  environment.etc."NetworkManager/dnsmasq.d/talos.conf".text = ''
    address=/talos/${config._module.args.talosIngressVip}
  '';

  # The same shape for the cluster on vps (hosts/vps/k3s.nix): one wildcard
  # name, and its Gateway demuxes by Host header. Tailscale assigns that
  # address when the operator first creates the proxy, so read it off
  # `tailscale status` once; it is stable after that, and until it is set
  # nothing resolves rather than resolving somewhere wrong.
  environment.etc."NetworkManager/dnsmasq.d/vps-k3s.conf" = lib.mkIf (vpsClusterIngress != null) {
    text = ''
      address=/k3s.${secrets.vps-domain}/${vpsClusterIngress}
    '';
  };

  # The PAM service the quickshell lock screen authenticates against
  # (modules/home/wayland/quickshell/qml/LockScreen.qml). home-manager cannot
  # create one, so it has to come from the system config.
  security.pam.services.quickshell = { };

  # Lets an untrusted user opt into the nixpkgs-update cache with
  # `--option extra-substituters`, for the nixpkgs-bump-review skill. The key
  # has to be system-wide, since only trusted users can pass keys.
  nix.settings = {
    trusted-substituters = [ "https://nixpkgs-update-cache.nix-community.org" ];
    trusted-public-keys = [
      "nixpkgs-update-cache.nix-community.org-1:U8d6wiQecHUPJFSqHN9GSSmNkmdiFW7GW7WNAnHW0SM="
    ];
  };

  # Containers
  virtualisation = {
    # Rootless: no daemon and no group that hands out root, unlike docker.
    # dockerCompat provides the `docker` command for muscle memory and scripts.
    podman = {
      enable = true;
      dockerCompat = true;
      defaultNetwork.settings.dns_enabled = true;
    };
    libvirtd = {
      enable = true;
      # The default "suspend" saves guests to disk on host shutdown and restores
      # them at boot; the restored Talos VMs came back with a frozen clock.
      onShutdown = "shutdown";
    };
  };

  hardware = {
    bluetooth.enable = true;
    sane.enable = true;
    # For some reason the avahi options above do not work
    sane.netConf = "192.168.0.157";

    brillo.enable = true;

    i2c.enable = true;
    # Required for Sway
    graphics.enable = true;

    opentabletdriver.enable = true;

    # The EC's built-in fan curve lets the chassis get hot before spinning up.
    # Strategies ship with the package; "medium" starts ramping at 40°C.
    fw-fanctrl = {
      enable = true;
      settings = {
        defaultStrategy = "medium";
        strategyOnDischarging = "lazy";
      };
    };
  };

  services.thermald.enable = true;

  security.polkit.enable = true;

  # Sound
  services.pipewire = {
    enable = true;
    pulse.enable = true;
    # The ALC285 emits ~1s of clipped audio when it resumes from D3, so
    # dictation loses its first word. WirePlumber suspends the mic after 5s by
    # default; a 10 minute grace keeps a dictation session warm and still
    # suspends an idle mic, unlike pinning the codec in D0 permanently.
    wireplumber.extraConfig."51-mic-suspend-grace" = {
      "monitor.alsa.rules" = [
        {
          matches = [ { "node.name" = "alsa_input.pci-0000_c1_00.6.analog-stereo"; } ];
          actions.update-props."session.suspend-timeout-seconds" = 600;
        }
      ];
    };
  };
  # Echo cancellation (WebRTC AEC) between the built-in mic and speakers. The
  # cancelled source and sink are the defaults apps see; the hardware nodes are
  # pinned as masters so the module never captures from or plays into itself.
  # priority.session above the hardware nodes' default makes WirePlumber pick
  # them as the defaults.
  services.pipewire.extraConfig.pipewire."99-echo-cancel" = {
    "context.modules" = [
      {
        name = "libpipewire-module-echo-cancel";
        args = {
          "library.name" = "aec/libspa-aec-webrtc";
          "capture.props" = {
            "node.name" = "echo-cancel-capture";
            "node.passive" = true;
            "target.object" = "alsa_input.pci-0000_c1_00.6.analog-stereo";
          };
          "playback.props" = {
            "node.name" = "echo-cancel-playback";
            "node.passive" = true;
            "target.object" = "alsa_output.pci-0000_c1_00.6.analog-stereo";
          };
          "source.props" = {
            "node.name" = "echo-cancel-source";
            "node.description" = "Echo-cancelled microphone";
            "priority.session" = 2000;
          };
          "sink.props" = {
            "node.name" = "echo-cancel-sink";
            "node.description" = "Echo-cancelled speakers";
            "priority.session" = 2000;
          };
        };
      }
    ];
  };
  # Set a higher priority, so that the headset port activates automatically
  #environment.etc."alsa-card-profile/mixer/paths/analog-input-headset-mic.conf".source =
  #  ./analog-input-headset-mic.conf;
  programs.noisetorch.enable = true;

  services.syncthing =
    let
      tailscaleIp = "100.70.164.5";
    in
    {
      enable = true;
      user = "lbischof";
      dataDir = "/home/lbischof";
      # Devices and folders are managed in the GUI. Without these, setting any
      # option below makes syncthing-init delete every one of them.
      overrideDevices = false;
      overrideFolders = false;
      # Tailnet only: this laptop joins networks it can't trust. Bound to the
      # Tailscale IP, which is also what global discovery announces; the nas
      # dials it there too. The bind alone doesn't keep other networks out
      # (Linux accepts a local address on any interface): the tailscale0-only
      # firewall rule below does. Syncthing retries the bind until tailscale0
      # has the address.
      settings.options = {
        listenAddresses = [
          "tcp://${tailscaleIp}:22000"
          "quic://${tailscaleIp}:22000"
        ];
        localAnnounceEnabled = false;
        natEnabled = false;
        relaysEnabled = false;
      };
    };
  networking.firewall.interfaces.tailscale0 = {
    allowedTCPPorts = [ 22000 ];
    allowedUDPPorts = [ 22000 ];
  };
  # The phone link (my.programs.autoDictate.voice.phoneLink): only the
  # user's phone (pixel-9a-1) may place a call, which reaches the
  # coordinator and its agents; baresip answers whoever calls. nixos-fw
  # can't say so: tailscaled's ts-input, ahead of it in INPUT, accepts all
  # of tailscale0. Drop the other inbound traffic to local addresses in the
  # raw table, which tailscaled leaves alone. Drop loopback traffic too,
  # including from an agent's sandbox, since RTP listens on all addresses.
  networking.firewall.extraCommands =
    let
      phone = "100.91.183.20";
    in
    ''
      # extraStopCommands also runs during reload. Keep these rules installed
      # as long as baresip can be running, including if a firewall reload fails.
      # Under --noflush the chain declaration replaces only our chain.
      {
        echo '*raw'
        echo ':phone-link - [0:0]'
        iptables -w -t raw -C PREROUTING -m addrtype --dst-type LOCAL -j phone-link 2>/dev/null \
          || echo '-A PREROUTING -m addrtype --dst-type LOCAL -j phone-link'
        iptables -w -t raw -C OUTPUT -o lo -j phone-link 2>/dev/null \
          || echo '-A OUTPUT -o lo -j phone-link'
        echo '-A phone-link -i tailscale0 -s ${phone} -j RETURN'
        echo '-A phone-link -p udp -m multiport --dports 5060,10000:10019 -j DROP'
        echo COMMIT
      } | iptables-restore -w --noflush
      ${lib.getExe' pkgs.coreutils "touch"} /run/phone-link-firewall-ready
    '';

  users.mutableUsers = false;
  users.users.lbischof = {
    isNormalUser = true;
    extraGroups = [
      "wheel"
      "video"
      # Writing a wifi profile needs polkit's settings.modify.system, which
      # only this group gets: no polkit agent runs in the sway session to ask
      # for a password. Without it the bar's wifi menu silently cannot join or
      # forget a network.
      "networkmanager"
      "i2c"
      "scanner"
      "libvirtd"
      "kvm"
    ];
    shell = pkgs.zsh;
  };

  environment.systemPackages = with pkgs; [
    git
    home-manager
    ddcutil
  ];

  console.keyMap = "adnw";

  services.libinput.enable = true;
  programs.sway.enable = true;

  services.greetd = {
    enable = true;
    settings.default_session = {
      command = "${pkgs.tuigreet}/bin/tuigreet --xsessions ${config.services.displayManager.sessionData.desktops}/share/xsessions --sessions ${config.services.displayManager.sessionData.desktops}/share/wayland-sessions --remember --remember-user-session";
      user = "greeter";
    };
  };

  # A Secret Service for apps that refuse to store credentials without one
  # (T3 Code's desktop app). Logging in at greetd, whose PAM stack includes
  # login's, unlocks it with the login password. A fingerprint login leaves it
  # locked, so the first app to need it asks for the password. Log in with the
  # password once before anything uses it: otherwise that prompt creates a
  # separate default keyring that login never unlocks. The keyring keeps the
  # password it was created with: after changing the login password, change
  # its password to match (`nix-shell -p seahorse`). Its SSH agent, which
  # nixpkgs enables along with it, stays off: ssh talks to the YubiKey directly.
  services.gnome.gnome-keyring.enable = true;
  services.gnome.gcr-ssh-agent.enable = false;

  programs = {
    nix-index-database.comma.enable = true;
    command-not-found.enable = false;
    zsh.enable = true;
    # Required for Stylix
    dconf.enable = true;
    yubikey-touch-detector.enable = true;
    virt-manager.enable = true;
    nix-ld.enable = true;
  };

  # xdg-desktop-portal works by exposing a series of D-Bus interfaces
  # known as portals under a well-known name
  # (org.freedesktop.portal.Desktop) and object path
  # (/org/freedesktop/portal/desktop).
  # The portal interfaces include APIs for file access, opening URIs,
  # printing and others.
  services.dbus.enable = true;
  xdg.portal = {
    enable = true;
    wlr.enable = true;
    extraPortals = [
      pkgs.xdg-desktop-portal-gtk
    ];
    # TODO: Figure out if we can use configPackages
    config.common.default = "*";
  };

  services = {
    hardware.bolt.enable = true;

    # Firmware updater
    fwupd.enable = true;
  };

  nixpkgs.overlays = [
    inputs.neovim-config.overlays.default
    (final: prev: {
      # Fetch the tarball nixpkgs takes through requireFile - see citrix-tarball.nix.
      citrix-workspace = prev.citrix-workspace.overrideAttrs (
        finalAttrs: prevAttrs: {
          src = final.callPackage ../../../packages/citrix-tarball.nix {
            inherit (finalAttrs) version;
            hash = prevAttrs.src.outputHash;
          };
        }
      );
    })
  ];

  # https://github.com/NixOS/nixpkgs/issues/180175
  systemd.services.NetworkManager-wait-online.enable = false;

  system.stateVersion = "23.05"; # Did you read the comment?
  nixpkgs.config.allowUnfree = true;
}

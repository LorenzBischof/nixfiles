{
  config,
  lib,
  options,
  pkgs,
  secrets,
  ...
}:
{
  imports = [
    ./hardware-configuration.nix
    ./disk-config.nix
    #./n8n.nix
    ./cooklang.nix
    ./galaxus.nix
    ./open-webui.nix
    ./mcp.nix
    ./agents.nix
    ./jane.nix
    ./k3s.nix
    ./k3s-ingress.nix
    ./observability.nix
    ./hc
    ./t3code
    ../../modules/nixos
  ];
  nixpkgs.config.allowUnfree = true;

  my.services.nixpkgs-age-monitor.enable = true;

  # Always-on with a stable tailnet address, so the nas scrapes it (pull).
  my.monitoring.client.enable = true;

  my.system.autoUpgrade = {
    enable = true;
    # Agent instruction and skill changes go live soon after a merge. The
    # no-op check is one GitHub API call.
    dates = "*:0/10";
    flake = "github:LorenzBischof/nixfiles";
  };

  my.homelab = {
    domain = secrets.vps-domain;
    nginx = {
      enable = true;
      acme = {
        enable = true;
        dnsProvider = "cloudflare";
        credentialFiles.CLOUDFLARE_DNS_API_TOKEN_FILE = config.age.secrets.cloudflare-dns-token.path;
      };
    };
  };
  services.nginx.defaultListenAddresses = [ "100.91.84.39" ];

  boot = {
    # nginx binds the tailnet address set above, which only exists while
    # tailscale0 is up. A switch that restarts tailscaled briefly drops it, and
    # the nginx reload then fails its config test on bind(). Allowing a
    # non-local bind keeps the reload working regardless.
    kernel.sysctl."net.ipv4.ip_nonlocal_bind" = 1;

    loader = {
      systemd-boot.enable = true;
      efi = {
        canTouchEfiVariables = true;
        efiSysMountPoint = "/boot";
      };
    };
  };

  systemd.targets.multi-user.enable = true;

  networking.hostName = "vps";
  networking.networkmanager.enable = true;
  # my.services matches services by cgroup, which needs nftables.
  networking.nftables.enable = true;
  # Agents, builds and services reach neither the VCN, the tailnet nor OCI's
  # metadata endpoint, which hands out the instance principal's key - except
  # through tailscaled, see private-egress.nix.
  my.system.privateEgress = {
    enable = true;
    # OCI's resolver, from DHCP: resolv.conf falls back to it whenever
    # tailscaled isn't managing DNS. The metadata service is HTTP on 80.
    dnsServers = options.my.system.privateEgress.dnsServers.default ++ [ "169.254.169.254" ];
  };

  time.timeZone = "Europe/Zurich";
  i18n.defaultLocale = "en_US.UTF-8";

  users = {
    mutableUsers = false;
    users.lbischof = {
      isNormalUser = true;
      extraGroups = [
        "networkmanager"
        "wheel"
      ];
      openssh.authorizedKeys.keys = [
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIHkFqdhSF5DYceP6AJDgBj2PihSSht6LRfTk39llKX8uAAAAC3NzaDpob21lbGFi"
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIB/zgMFamMRd57dXMuU7E4NHP/gHrybWrGi55m8D8nrKAAAAC3NzaDpob21lbGFi"
      ];
    };
  };
  security.sudo.wheelNeedsPassword = false;
  # wheel is root already through passwordless sudo, so trusting it costs
  # nothing; `just switch` copies unsigned locally-built paths in as lbischof.
  nix.settings.trusted-users = [ "@wheel" ];

  environment.systemPackages = with pkgs; [
    curl
    git
    vim
    wget
  ];

  # Starship for every interactive bash (no home-manager on this host). Bash has
  # no right prompt, so not the home config's right-prompt layout. The agents
  # start under `bash -li`, so they inherit its STARSHIP_* env vars; harmless.
  programs.starship = {
    enable = true;
    settings.add_newline = false;
  };

  # Enable the OpenSSH daemon.
  services.openssh = {
    enable = true;
    # Opened on tailscale0 only, below.
    openFirewall = false;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      # PasswordAuthentication alone is not enough: keyboard-interactive goes
      # through PAM and accepts the Unix password anyway. Matters now that
      # lbischof has a declared password instead of a locked account.
      KbdInteractiveAuthentication = false;
    };
  };

  services.tailscale = {
    enable = true;
    # Accept inbound WireGuard so peers can establish a direct path instead of
    # falling back to a DERP relay, which throttles cache pulls to ~1 MB/s.
    # This exposes no service: the port only answers a valid handshake from a
    # key already in the tailnet and silently drops anything else.
    # The Oracle VCN security list has to allow UDP 41641 too.
    openFirewall = true;
  };

  # Disable autologin.
  services.getty.autologinUser = null;

  # Open ports in the firewall.
  # SSH only over the tailnet. Nothing deploys over public SSH (the host pulls
  # its own upgrades), and with tailscaled down the Oracle serial console still
  # takes lbischof's password.
  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ 22 ];
  # networking.firewall.allowedUDPPorts = [ ... ];

  # Disable documentation for minimal install.
  documentation.enable = false;

  # This option defines the first version of NixOS you have installed on this particular machine,
  # and is used to maintain compatibility with application data (e.g. databases) created on older NixOS versions.
  #
  # Most users should NEVER change this value after the initial install, for any reason,
  # even if you've upgraded your system to a new NixOS release.
  #
  # This value does NOT affect the Nixpkgs version your packages and OS are pulled from,
  # so changing it will NOT upgrade your system - see https://nixos.org/manual/nixos/stable/#sec-upgrading for how
  # to actually do that.
  #
  # This value being lower than the current NixOS release does NOT mean your system is
  # out of date, out of support, or vulnerable.
  #
  # Do NOT change this value unless you have manually inspected all the changes it would make to your configuration,
  # and migrated your data accordingly.
  #
  # For more information, see `man configuration.nix` or https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion .
  system.stateVersion = "25.05"; # Did you read the comment?
}

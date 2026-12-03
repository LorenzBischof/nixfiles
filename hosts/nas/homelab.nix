{
  config,
  lib,
  secrets,
  ...
}:
let
  tailscaleIp = "100.102.187.46";
in
{
  my.homelab = {
    domain = lib.mkDefault secrets.prod-domain;
    nginx = {
      enable = true;
      # The LAN is untrusted: everything behind nginx is for the tailnet only.
      firewallInterface = "tailscale0";
      acme = {
        enable = true;
        dnsProvider = "cloudflare";
        credentialFiles.CLOUDFLARE_DNS_API_TOKEN_FILE = config.age.secrets.cloudflare-dns-token.path;
      };
    };
  };

  services.nginx.defaultListenAddresses = [ tailscaleIp ];

  # tailscaled reports itself ready to systemd before tailscale0 actually has
  # this address bound, which makes nginx's `-t` bind-test fail during
  # `nixos-rebuild switch`. Upstream's answer to tailscale/tailscale#11504 is
  # tailscale-online.target, which runs `tailscale wait` and ships in the
  # package's units; nothing pulls it in unless a unit asks for it.
  systemd.services.nginx = {
    wants = [ "tailscale-online.target" ];
    after = [ "tailscale-online.target" ];
  };
}

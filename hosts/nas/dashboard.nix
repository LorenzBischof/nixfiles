{
  config,
  lib,
  ...
}:
let
  domain = config.my.homelab.domain;
  homepageDomain = "homepage.${domain}";
  port = 7037;
in
{
  # Section -> service name -> homepage service settings, such as href. Merged
  # here rather than in services.homepage-dashboard.services, whose list would
  # repeat a section for every module that adds to it.
  options.my.homelab.dashboard = lib.mkOption {
    type = with lib.types; attrsOf (attrsOf (attrsOf str));
    default = { };
  };
  config = {
    services.homepage-dashboard = {
      enable = true;
      listenPort = port;
      allowedHosts = homepageDomain;
      services = lib.mapAttrsToList (section: items: {
        ${section} = lib.mapAttrsToList (name: value: { ${name} = value; }) items;
      }) config.my.homelab.dashboard;
    };
    # Next.js binds every interface by default; only nginx needs to reach it.
    systemd.services.homepage-dashboard.environment.HOSTNAME = "127.0.0.1";
    services.nginx.virtualHosts.${homepageDomain} = {
      forceSSL = true;
      useACMEHost = domain;
      enableAuthelia = true;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString port}";
        proxyWebsockets = true;
        enableAuthelia = true;
      };
    };
    my.homelab.ports = [ port ];
  };
}

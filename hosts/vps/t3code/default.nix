# T3 Code's servers (modules/nixos/t3code.nix): the agent's and Jane's
# (../jane.nix), set up alike.
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.programs.t3code;
  ports = lib.mapAttrsToList (_: s: s.port) cfg.servers;
in
{
  my.programs.t3code = {
    enable = true;
    address = lib.head config.services.nginx.defaultListenAddresses;
    servers = {
      t3code = {
        user = "agent";
        port = 3773;
      };
      t3code-jane = {
        user = "jane";
        port = 3774;
      };
    };
  };

  my.homelab.ports = ports;

  # ovis runs the agent's code outside the agent's slice, so it is kept off
  # the other T3 ports too.
  systemd.services.ovis.serviceConfig.SocketBindDeny = map (p: "tcp:${toString p}") (
    lib.remove cfg.servers.t3code.port ports
  );
}

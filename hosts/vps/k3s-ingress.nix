# The wildcard certificate the cluster's Gateway terminates TLS with, issued
# here and handed in as a Secret. cert-manager would renew it in-cluster, but a
# Cloudflare token cannot be scoped below a zone and the agent has
# cluster-admin: it would let the agent mint certificates for the whole domain
# and rewrite its DNS. lego keeps the token as root; the cluster holds one
# certificate.
#
# Nothing on this host listens for it: the Gateway's Service gets a tailnet
# address and a 443 of its own from the Tailscale operator, whose OAuth client
# and ACL are set up by hand in the admin console.
{
  config,
  pkgs,
  secrets,
  ...
}:
let
  domain = "k3s.${secrets.vps-domain}";
  acme = config.security.acme.certs.${domain};
  # The contract with whoever builds the Gateway: this namespace, this Secret.
  namespace = "ingress";
  name = "wildcard-tls";
  kubectl = "${config.services.k3s.package}/bin/kubectl";
  # The create-or-update kubectl has no single verb for.
  sync = pkgs.writeShellScript "k3s-wildcard-cert" ''
    set -euo pipefail
    export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
    ${kubectl} create namespace ${namespace} --dry-run=client -o yaml | ${kubectl} apply -f -
    ${kubectl} -n ${namespace} create secret tls ${name} \
      --cert=${acme.directory}/fullchain.pem \
      --key=${acme.directory}/key.pem \
      --dry-run=client -o yaml | ${kubectl} apply -f -
  '';
in
{
  # Its own certificate: on nginx's, the cluster would hold the key nginx
  # serves the whole domain with.
  security.acme.certs.${domain} = {
    inherit (config.my.homelab.nginx.acme) dnsProvider credentialFiles extraLegoFlags;
    extraDomainNames = [ "*.${domain}" ];
    reloadServices = [ "k3s-wildcard-cert.service" ];
  };

  systemd.services.k3s-wildcard-cert = {
    description = "Hand the cluster its wildcard certificate";
    # Ordered after the certificate too, or the first run pushes the
    # self-signed placeholder ACME leaves until lego has answered.
    after = [
      "k3s.service"
      "acme-${domain}.service"
    ];
    requires = [ "k3s.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      # reloadServices above is `systemctl try-reload-or-restart`, which does
      # nothing to an inactive unit: without this the Secret would keep the
      # certificate from the first run for ever.
      RemainAfterExit = true;
      ExecStart = sync;
      # The apiserver answers a while after k3s starts, and lego may not have
      # written the certificate yet. Far enough apart to never trip the start
      # limit.
      Restart = "on-failure";
      RestartSec = "30s";
    };
  };

  # It reaches the apiserver over loopback, which only a declared client may.
  my.services.k3s.clients = [ "k3s-wildcard-cert" ];
}

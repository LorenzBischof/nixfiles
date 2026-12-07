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
  user = "agent";
  kubectl = "${pkgs.kubectl}/bin/kubectl";
  # The create-or-update kubectl has no single verb for. The Secret is applied
  # server-side: a client-side apply copies the whole object, key included,
  # into the last-applied-configuration annotation, where anything that shows
  # metadata but hides .data would print it.
  sync = pkgs.writeShellScript "k3s-wildcard-cert" ''
    set -euo pipefail
    # k3s is the agent's user unit, which a system unit cannot order itself
    # after. A switch can restart both at once, and a run that fails while the
    # apiserver comes up fails the switch, so wait for it here.
    until ${kubectl} get --raw=/readyz --request-timeout=5s >/dev/null; do sleep 2; done
    ${kubectl} create namespace ${namespace} --dry-run=client -o yaml | ${kubectl} apply -f -
    ${kubectl} -n ${namespace} create secret tls ${name} \
      --cert="$CREDENTIALS_DIRECTORY/cert" \
      --key="$CREDENTIALS_DIRECTORY/key" \
      --dry-run=client -o yaml \
      | ${kubectl} apply --server-side --force-conflicts --field-manager=k3s-wildcard-cert -f -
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

  # As the agent, whose cluster it is: root would gain nothing but trust in a
  # kubeconfig the agent writes. The key comes in as a credential, readable by
  # this unit alone.
  systemd.services.k3s-wildcard-cert = {
    description = "Hand the cluster its wildcard certificate";
    # Ordered after the certificate, or the first run pushes the self-signed
    # placeholder ACME leaves until lego has answered.
    after = [ "acme-${domain}.service" ];
    wantedBy = [ "multi-user.target" ];
    environment.KUBECONFIG = "${config.users.users.${user}.home}/.kube/k3s.yaml";
    serviceConfig = {
      Type = "oneshot";
      User = user;
      LoadCredential = [
        "cert:${acme.directory}/fullchain.pem"
        "key:${acme.directory}/key.pem"
      ];
      # reloadServices above is `systemctl try-reload-or-restart`, which does
      # nothing to an inactive unit: without this the Secret would keep the
      # certificate from the first run for ever.
      RemainAfterExit = true;
      ExecStart = sync;
      # A oneshot has no start timeout by default; don't let a broken cluster
      # hang the switch. Past it, and until lego has written the certificate,
      # this fails and tries again, far enough apart to never trip the start
      # limit.
      TimeoutStartSec = "3min";
      Restart = "on-failure";
      RestartSec = "30s";
    };
  };
}

# A persistent single-node cluster for the agents to experiment in, rootless:
# k3s runs as the agent's own user service, so the cluster is root only in the
# agent's user namespace. The agent's kubeconfig is cluster-admin, and on a
# rootful cluster that is root on this host (a privileged pod, a hostPath on
# /); here it is uid 1001 again. Ingress: ./k3s-ingress.nix.
#
# Rootless also puts the cluster's whole network in that namespace. Pods
# reach out through slirp4netns, a process of the agent's, so private_egress
# filters them as it filters the agent; kubelet and the other components
# listen inside, out of this host's reach. Only the API is published, by
# rootlesskit on 6443, which nixos-fw keeps off the network. In exchange the
# agent's shell no longer reaches a ClusterIP: `kubectl port-forward`.
#
# The pods sit in the agent's slice, so its SocketBindDeny (./t3code) holds
# for them too, though a pod's port is its own: a pod cannot listen on any
# port a service here uses either. Accepted; a pod picks another port.
#
# k3s calls this mode experimental, and NixOS's services.k3s only builds a
# system unit, so the unit below follows upstream's k3s-rootless.service.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "agent";
  agent = config.users.users.${user};
  inherit (agent) home;
  # Pinned to a minor: the hourly auto-upgrade may carry patch releases, not
  # a Kubernetes version step under a running experiment.
  k3s = pkgs.k3s_1_36;
in
{
  systemd.user.services.k3s = {
    description = "k3s (rootless)";
    wantedBy = [ "default.target" ];
    unitConfig.ConditionUser = user;
    # TODO: the package's wrapper puts shadow's newuidmap on PATH, which on
    # NixOS is not setuid, ahead of anything the unit sets, and rootlesskit
    # then cannot map the agent's subuid range. So the unwrapped binary, with
    # the wrapper's PATH behind /run/wrappers. Still so in nixpkgs' k3s 1.36.6
    # as of 2026-12; no upstream issue. Drop once nixpkgs' k3s leaves shadow
    # to the system or appends it instead.
    path = [
      "/run/wrappers"
      k3s
      pkgs.slirp4netns
    ]
    ++ k3s.k3sRuntimeDeps;
    serviceConfig = {
      ExecStart = lib.escapeShellArgs [
        "${k3s}/bin/.k3s-wrapped"
        "server"
        "--rootless"
        # Envoy Gateway instead.
        "--disable=traefik"
        # Under rootless, servicelb would have k3s publish each LoadBalancer
        # Service's ports on this host. Ingress is the Tailscale operator's.
        "--disable=servicelb"
        # Pods share a bridge, so one answering another directly skips undoing
        # the Service's DNAT, and cluster DNS with it. br_netfilter caught that
        # until Linux 6.18.71 disabled it in user namespaces as too buggy; it
        # goes away altogether in 2027. Masquerading needs no bridge filtering:
        # replies return through the node, and Service backends see the node's
        # address instead of the client pod's.
        # Not covered: a NetworkPolicy no longer sees a pod reaching another by
        # pod IP.
        "--kube-proxy-arg=masquerade-all=true"
      ];
      ExecReload = "${pkgs.coreutils}/bin/kill -s HUP $MAINPID";
      # Kubelet makes a cgroup per pod under this unit.
      Delegate = true;
      KillMode = "mixed";
      Restart = "always";
      RestartSec = "2s";
      TimeoutStartSec = 0;
      # So a runaway experiment hits this rather than the agents' own
      # sessions. Kubelet doesn't see it: past it, pods are OOM-killed rather
      # than evicted.
      MemoryMax = "6G";
      # Agents' experiments, as low as the agents themselves (agents.nix).
      CPUWeight = 10;
    };
  };

  # kubelet refuses to start without cpuset, which systemd doesn't delegate to
  # a user manager by default. The agent's only: it limits nothing, it lets
  # the agent's manager hand cpuset on to the cluster.
  systemd.services."user@${toString agent.uid}" = {
    overrideStrategy = "asDropin";
    serviceConfig.Delegate = "cpu cpuset io memory pids";
  };

  # TODO: the cluster forwards only inside its own namespace, but k3s refuses
  # to start rootless unless this host forwards too - a bug its own source
  # admits (pkg/rootless/rootless.go, citing
  # https://github.com/k3s-io/k3s/issues/2420#issuecomment-715051120), still
  # there in 1.36.6 as of 2026-12. nixos-fw then drops whatever would be
  # routed through this host, which nothing here needs. Drop both once k3s
  # stops checking.
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
  networking.firewall.filterForward = true;

  users.users.${user} = {
    # The cluster runs whether or not the agent has a session.
    linger = true;
    packages = [
      pkgs.kubectl
      pkgs.kubernetes-helm
    ];
  };

  # Where kubectl looks by default; k3s writes ~/.kube/k3s.yaml. The directory
  # first, or tmpfiles would create it as root and k3s could not write there.
  systemd.tmpfiles.rules = [
    "d ${home}/.kube 0755 ${user} ${agent.group} -"
    "L+ ${home}/.kube/config - - - - k3s.yaml"
  ];
}

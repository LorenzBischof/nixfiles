# A persistent single-node cluster for the agents to experiment in. systemd
# owns what needs root and the agent only gets a kubeconfig - a cluster-admin
# one, so whatever the cluster holds is the agent's too. Ingress:
# ./k3s-ingress.nix.
{
  config,
  pkgs,
  ...
}:
let
  # k3s's defaults, named so the firewall rules below can read them.
  podCidr = "10.42.0.0/16";
  serviceCidr = "10.43.0.0/16";
  # flannel's bridge: the only interface pods reach this host on.
  cni = "cni0";
  # Reads the kubeconfig k3s writes; the agent is the only member.
  kubeGroup = "k3s";
  user = "agent";
  agent = config.users.users.${user};
in
{
  services.k3s = {
    enable = true;
    # Pinned to a minor: the hourly auto-upgrade may carry patch releases, not
    # a Kubernetes version step under a running experiment.
    package = pkgs.k3s_1_36;
    disable = [
      # Envoy Gateway instead.
      "traefik"
      # klipper-lb publishes a LoadBalancer Service as a hostPort on 0.0.0.0,
      # and a hostPort DNATs in prerouting, ahead of every input rule: a
      # Service on 443 would take this host's public 443 from nginx.
      "servicelb"
    ];
    extraFlags = [
      # Readable by the group below rather than world-readable.
      "--write-kubeconfig-mode=0640"
      "--write-kubeconfig-group=${kubeGroup}"
    ];
    # my.services asserts no Slice=, so the cap comes from inside kubelet
    # instead. enforceNodeAllocatable makes these a real memory.max on
    # kubepods.slice, not just a scheduling hint: of 23G the agents may take
    # 16G (agents.nix), jane 4G (jane.nix) and the services about 1G, which
    # leaves the cluster a little over 6G.
    extraKubeletConfig = {
      enforceNodeAllocatable = [ "pods" ];
      systemReserved = {
        cpu = "1";
        memory = "13Gi";
      };
      kubeReserved = {
        cpu = "500m";
        memory = "512Mi";
      };
      # Node-wide, so a runaway experiment is evicted before it reaches
      # nginx or the agents.
      evictionHard = {
        "memory.available" = "3Gi";
        "nodefs.available" = "10%";
        "imagefs.available" = "10%";
      };
    };
  };

  # 6443 is the API; the rest are k3s's own loopback listeners, which it has
  # to reach itself - a declared service is its own client, but reaches no
  # undeclared port here (tests/k3s.nix fails if a release adds one). 10010 is
  # containerd's CRI stream server, behind every `kubectl exec`. Declaring
  # them keeps every other account off them.
  #
  # Pods are outside my.services: kubelet puts them in kubepods.slice, so its
  # rules match none of them. One with hostNetwork is still refused these
  # ports, but not an undeclared loopback service such as alloy on 12345.
  my.services.k3s = {
    ports = [
      6443
      6444
      10010
      10248
      10249
      10250
      10256
      10257
      10258
      10259
    ];
    users = [ user ];
    internet = true;
  };

  # Pods reach the apiserver through the `kubernetes` Service, which DNATs to
  # the node address on 6443; metrics-server scrapes the kubelet on 10250.
  # Both arrive on the bridge as input, where nixos-fw would drop them. The
  # only interface that opens either, so the API stays loopback-only off the
  # cluster: the agent here, or `ssh -L 6443:127.0.0.1:6443 vps`.
  networking.firewall.interfaces.${cni}.allowedTCPPorts = [
    6443
    10250
  ];

  # k3s would turn this on as a side effect of starting; declared, so the
  # host's forwarding state is in the config.
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

  my.system.privateEgress = {
    # Inside the 10.0.0.0/8 the output chain refuses for non-root, and
    # `curl <ClusterIP>` from the agent's shell is the point of a cluster. The
    # agent's uid only: no service, account or Nix build here needs the
    # cluster, and the pods cannot reach them either (nixos-fw drops that).
    allowedUsers = [ user ];
    allowedDestinations = [
      podCidr
      serviceCidr
    ];
    # Or pods would reach the Oracle VCN, the tailnet and 169.254.169.254,
    # which hands out the instance principal's key: private_egress has only
    # an output hook, and ip filter's FORWARD accepts what tailscaled leaves.
    containerSources = [ podCidr ];
    # The bridge carries pod-to-pod; tailscale0 lets a laptop reach a
    # NodePort directly.
    containerInterfaces = [
      cni
      "tailscale0"
    ];
  };

  users.groups.${kubeGroup} = { };
  users.users.${user} = {
    extraGroups = [ kubeGroup ];
    packages = [
      pkgs.kubectl
      pkgs.kubernetes-helm
    ];
  };

  systemd.tmpfiles.rules = [
    # k3s rewrites the kubeconfig on every start, so its mode comes from the
    # flag above; the directory only has to stay traversable.
    "d /etc/rancher/k3s 0755 root root -"
    "d ${agent.home}/.kube 0755 ${user} ${agent.group} -"
    "L+ ${agent.home}/.kube/config - - - - /etc/rancher/k3s/k3s.yaml"
  ];
}

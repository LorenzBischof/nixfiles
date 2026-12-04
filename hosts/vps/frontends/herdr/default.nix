# The Herdr front end to the agents in ../../agents.nix: herdr-core (`hc`),
# which the agents also use among themselves, ovis's web UI and the Herdr
# phone app on top of it.
{
  config,
  lib,
  pkgs,
  agentUser,
  ...
}:
let
  domain = config.my.homelab.domain;
  llmAgents = pkgs.llm-agents;

  # Agents driven from a phone over the tailnet, through ovis's web UI.
  # It runs on herdr-core (`hc`) rather than herdr's own TUI server: hc keeps
  # each terminal in a "holder" user service of its own, apart from the core,
  # so a core restart or upgrade leaves the agents running, and it starts those
  # units itself through systemd-run. herdr's server instead holds every pane
  # in its one process, and under a systemd unit its upgrade path kills them
  # all - https://github.com/herdrdev/herdr/issues/4972.
  ovis = llmAgents.ovis.override {
    runtime = "herdr-core";
    # TODO: chat mode shows no prompt cache state. The patch reads until
    # when the Claude prompt cache stays warm from the transcript, beside the
    # context ring it already reads there, and shows that time next to the ring,
    # or a warning once the cache has gone cold.
    # No upstream issue or PR (none on devswha/ovis as of 2026-12). Drop once
    # ovis shows the cache state itself.
    ovis-unwrapped = llmAgents.ovis.unwrapped.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [
        ./ovis-cache-mark.patch
      ];
    });
  };
  port = 7317;

  # `hc run --bg` with the same arguments, in a hidden pane; prints the
  # address. The pane goes beside the caller's own, or, for a caller that is
  # itself a hidden worker, beside its nearest ancestor in the window. With
  # none in the window it stays a plain hidden worker.
  #
  # Why a labeled pane rather than a plain `hc run --bg`: the Herdr app hides
  # unlabeled workers, but Ovis opens each one as a tab of its own. Labeled
  # with the caller's space and tab, it joins that tab instead, and Ovis on
  # the phone shows a tab's panes as numbers to switch between.
  #
  # TODO: the app shows a labeled terminal too, so the pane is first written
  # into the app's layout document as hidden, then labeled; in that order the
  # app never shows it. The app adds a labeled terminal to that document only
  # while it runs, so a caller labeled while it was closed (one Ovis started)
  # is not there yet: then the worker is only labeled, and the app, when it
  # next starts, places both, the worker as a visible pane if it still runs.
  # The app has no command to hide a pane:
  # https://github.com/herdrdev/herdr-app/issues/1301 (open as of 2026-11). A
  # hidden pane still makes its tab act as split (frame, move grip, a zoom
  # that does nothing):
  # https://github.com/herdrdev/herdr-app/issues/1251 (open as of 2026-11).
  # Drop the document write once the app ships a hide command; drop the whole
  # script if Ovis stops giving unlabeled workers tabs (no upstream issue yet).
  hcRunHidden = pkgs.writeShellApplication {
    name = "hc-run-hidden";
    runtimeInputs = [
      llmAgents.herdr-core
      pkgs.jq
    ];
    text = ''
      t=$(hc run --bg "$@" | jq -r .address)
      echo "$t"
      # The nearest of the caller and its ancestors that is in the window.
      at=''${HC_TERMINAL_ID:-} labels=()
      while [ -n "$at" ]; do
        info=$(hc get "$at" 2>/dev/null) || exit 0
        mapfile -t labels < <(jq -r '.labels // {} | select(."herdr.tab") | "herdr.space=\(."herdr.space")", "herdr.tab=\(."herdr.tab")"' <<<"$info")
        [ ''${#labels[@]} -eq 0 ] || break
        at=$(jq -r '.parent // empty' <<<"$info")
      done
      [ ''${#labels[@]} -gt 0 ] || exit 0
      # A write the app got in first is refused as a conflict: read again.
      # Any other failure leaves it unlabeled.
      for _ in 1 2 3 4 5; do
        doc=$(echo '{"id":1,"method":"doc.get","params":{"name":"herdr-app"}}' | hc connect) || break
        jq -e .result >/dev/null <<<"$doc" || break
        # A caller not in the document yet is labeled only: see above.
        req=$(jq -c --arg me "$at" --arg t "$t" 'if any(.result.value | ..; .content?.terminal? == $me) then
          {id: 1, method: "doc.set", params: {name: "herdr-app", version: .result.version,
            value: (.result.value | (.. | objects | select(any(.children[]?; .content.terminal == $me)) | .children) += [{type: "block", id: "p-\($t)", content: {terminal: $t}, hidden: true}])}}
          else empty end' <<<"$doc")
        if [ -n "$req" ]; then
          reply=$(hc connect <<<"$req") || break
          if ! jq -e .result >/dev/null <<<"$reply"; then
            jq -e '.error.data.kind == "conflict"' >/dev/null <<<"$reply" && continue
            break
          fi
        fi
        hc label "$t" "''${labels[@]}" >/dev/null
        exit 0
      done
      echo "hc-run-hidden: $t stays an unlabeled hidden worker ''${reply:-}" >&2
    '';
  };
in
{
  users.users.${agentUser.name} = {
    # The Herdr phone app, which reaches hc over SSH (`hc connect`).
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBH8bxoqLrAa1VDpuTVGVrMpqAFxhj3WtvuaktzrHYRL herdr-mobile"
    ];
    packages = [
      ovis
      # On PATH as well as inside the ovis wrapper, for `hc attach` over SSH.
      llmAgents.herdr-core
      hcRunHidden
    ];
  };

  my.programs.agents.frontends.hc = {
    # This host's hc conventions, beside the herdr-core skill.
    skills = [ (pkgs.linkFarm "hc-conventions-skill" { "share/skills/vps" = ./skills; }) ];
    instructions = "you are in a herdr-core (`hc`) terminal. Load `hc:herdr-core` and this host's `hc:hc-conventions`.";
  };

  # The helper roles as hc templates (`hc run bug-reviewer "…"`), linked one
  # by one so the folder stays writable for templates still being tried out.
  systemd.tmpfiles.rules =
    let
      inherit (agentUser) name group;
      home = "/home/${name}";
    in
    [
      "d ${home}/.config/herdr-core 0755 ${name} ${group} -"
      "d ${home}/.config/herdr-core/templates 0755 ${name} ${group} -"
    ]
    ++ map (
      role: "L+ ${home}/.config/herdr-core/templates/${role} - - - - ${../../agent-roles + "/${role}"}"
    ) (lib.attrNames (builtins.readDir ../../agent-roles));

  # A system service running as the agent, so my.services lets only nginx
  # reach its port; it reaches hc's sockets and user manager as the agents do.
  # hc starts its server and terminals through `systemd-run --user`, so they
  # stay in user.slice, but what ovis runs itself (CLI sign-ins, git) runs
  # here. Its egress is the agent's all the same: anything it starts through
  # the user manager has the agent's network, so my.services can't hold it to
  # its loopback targets.
  systemd.services.ovis = {
    description = "ovis web UI for herdr-core terminals";
    wantedBy = [ "multi-user.target" ];
    requires = [ "user@${toString agentUser.uid}.service" ];
    after = [ "user@${toString agentUser.uid}.service" ];
    inherit (agentUser) path;
    environment = {
      # Loopback only; nginx below is the one way in.
      HOST = "127.0.0.1";
      PORT = toString port;
      OVIS_TELEMETRY = "0";
      # No account.ovis.sh sign-in, so no relay or hosted app on top of the
      # tailnet. The relay is off by default as well.
      OVIS_ACCOUNT_SERVICE_URL = "off";
      XDG_RUNTIME_DIR = "/run/user/${toString agentUser.uid}";
      DBUS_SESSION_BUS_ADDRESS = "unix:path=/run/user/${toString agentUser.uid}/bus";
    };
    serviceConfig = {
      User = agentUser.name;
      Group = agentUser.group;
      # OVIS_TOKEN. Without it every process on this host is loopback to ovis
      # and gets in unpaired - galaxus-mcp, cook-server and nginx included.
      EnvironmentFile = config.age.secrets.ovis-token.path;
      ExecStart = "${ovis}/bin/ovis";
      # The terminals live in hc's units, so restarting this costs nothing.
      Restart = "always";
      RestartSec = "5s";
    };
  };

  # The phone's way in. No listen address of its own, so it answers only on
  # the tailnet address from configuration.nix. recommendedProxySettings adds
  # the forwarding headers by which ovis tells a proxied request from a local
  # one, so it asks for the token or a paired device.
  services.nginx.virtualHosts."ovis.${domain}" = {
    forceSSL = true;
    useACMEHost = domain;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString port}";
      proxyWebsockets = true;
      # Live updates are SSE and must not be buffered.
      extraConfig = "proxy_buffering off;";
    };
  };

  my.services.ovis = {
    ports = [ port ];
    clients = [ "nginx" ];
    # The CLI sign-ins it runs itself.
    internet = true;
  };
}

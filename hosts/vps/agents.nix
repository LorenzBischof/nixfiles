{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  # A normal login user, not a system user: hc and T3 Code need a lingering
  # user manager to start their units under. Not lbischof, whose passwordless
  # sudo would hand every agent root.
  user = "agent";
  # Pinned so the slice below can name it.
  uid = 1001;
  # Three fine-grained PATs, because one can only reach the repos of a single
  # owner, with the same permissions on all of them: the personal token
  # (LorenzBischof: contents read, PRs; read access to public repos anywhere),
  # the org token (lorenzbischof-agents: full access) and the bern-3d token
  # (LorenzBischof/bern-3d only: contents, workflows, actions and PRs, read and
  # write). git and gh share one rule: the org token for lorenzbischof-agents,
  # the bern-3d token for that repo, the personal token for everything else. The
  # personal and org tokens keep a lifetime of at most 366 days, as the NixOS
  # enterprise refuses longer-lived fine-grained tokens (the org token reads
  # nixpkgs when forking it). All are read from their agenix file per request,
  # so none is in the config or the environment, where `git config -l` or `env`
  # would print it.
  orgToken = config.age.secrets.agents-push-org.path;
  personalToken = config.age.secrets.agents-pr.path;
  bern3dToken = config.age.secrets.agents-push-bern-3d.path;

  # git appends the operation, so this runs as `<helper> <file> get|store|erase`
  # and only answers get. Git only asks after a 401, so public clones stay
  # anonymous until GitHub demands authentication. An empty helper resets the
  # list, so a narrower section replaces the catch-all instead of adding to it.
  credentialHelper = pkgs.writeShellScript "git-credential-token-file" ''
    [ "$2" = get ] || exit 0
    printf 'username=x-access-token\npassword=%s\n' "$(< "$1")"
  '';

  # Plus spoken.md: voice mode can talk to any thread.
  agentInstructions = pkgs.writeText "agent-instructions.md" (
    builtins.readFile ./agent-instructions.md + "\n" + builtins.readFile ../../modules/home/ai/spoken.md
  );

  # `glab auth login` makes itself git's helper for gitlab.com with `git config
  # --global`, which fails on this read-only file. Finding a glab helper
  # already set there, it skips that step.
  #
  # git matches a section's path only up to a slash, so bern-3d needs one with
  # .git and one without.
  gitConfig = pkgs.writeText "agent-gitconfig" ''
    [credential "https://github.com"]
      helper =
      helper = ${credentialHelper} ${personalToken}
    [credential "https://github.com/lorenzbischof-agents"]
      helper =
      helper = ${credentialHelper} ${orgToken}
    [credential "https://github.com/LorenzBischof/bern-3d"]
      helper =
      helper = ${credentialHelper} ${bern3dToken}
    [credential "https://github.com/LorenzBischof/bern-3d.git"]
      helper =
      helper = ${credentialHelper} ${bern3dToken}
    [credential "https://gitlab.com"]
      helper =
      helper = !${lib.getExe pkgs.glab} auth git-credential
  '';

  # gh only reads GH_TOKEN, so pick it per call by the same rule: the org
  # token for `gh repo fork` (the fork is created in the org) and for any
  # argument that names an org repo (`-R lorenzbischof-agents/REPO`, an API
  # path or URL), the bern-3d token for one that names that repo, the personal
  # token otherwise. Arguments are matched from their start, so a PR body that
  # mentions the org changes nothing. A wrong pick fails with 403/404 rather
  # than writing anywhere, and a GH_TOKEN set by the caller wins.
  gh = pkgs.writeShellApplication {
    name = "gh";
    text = ''
      shopt -s extglob
      if [[ -z ''${GH_TOKEN-} ]]; then
        token=${personalToken}
        if [[ "''${1-} ''${2-}" == "repo fork" ]]; then
          token=${orgToken}
        fi
        for arg in "$@"; do
          case ''${arg,,} in
            lorenzbischof-agents/* | --repo=lorenzbischof-agents/* | \
              repos/lorenzbischof-agents/* | /repos/lorenzbischof-agents/* | \
              https://github.com/lorenzbischof-agents/*)
              token=${orgToken}
              ;;
            ?(--repo=|?(/)repos/|https://github.com/)lorenzbischof/bern-3d?(.git|[/?]*))
              token=${bern3dToken}
              ;;
          esac
        done
        GH_TOKEN=$(< "$token")
        export GH_TOKEN
      fi
      exec ${pkgs.gh}/bin/gh "$@"
    '';
  };

  # Waits for the user to open the PR from a compare link the agent gave them
  # and prints its URL. Run from the clone, after pushing BRANCH to the `fork`
  # remote. A run stops after 25 minutes, so the agent's turn keeps its prompt
  # cache warm, and the agent runs it again.
  prWatch = pkgs.writeShellApplication {
    name = "pr-watch";
    runtimeInputs = [
      gh
      pkgs.git
      pkgs.coreutils
    ];
    text = ''
      repo=$1 branch=$2
      end=$((SECONDS + 1500))
      # gh calls stay out of conditions: an error ends the watch with gh's
      # message rather than passing for "not yet".
      while :; do
        # The PR whose head is the branch's pushed commit, re-read so a later
        # push still matches. An older PR from the same branch, or another
        # fork's branch of the same name, has another head. Any state: the
        # user may merge it before the next poll.
        sha=$(git rev-parse "fork/$branch")
        n=$(gh pr list -R "$repo" --head "$branch" --state all --json number,headRefOid \
          -q "first(.[] | select(.headRefOid == \"$sha\") | .number) // empty")
        [ -z "$n" ] || break
        if [ "$SECONDS" -ge "$end" ]; then
          echo "no PR opened yet. Run pr-watch $repo $branch again; after about 2 hours of this, tell the user instead."
          exit 75
        fi
        sleep 60
      done
      echo "https://github.com/$repo/pull/$n"
    '';
  };

  # A throwaway x86_64 machine with KVM, from .github/workflows/vm.yml: see
  # there for how it is reached. It is for testing; two rules keep what it
  # sends back from reaching the vps's own store:
  # - `agent` stays an untrusted nix user, so the daemon refuses unsigned paths
  #   and a client-set `builders`;
  # - `gha-vm nix` builds in the machine's store (`--store ssh-ng://`) and
  #   copies nothing back.
  ghaVm = pkgs.writeShellApplication {
    name = "gha-vm";
    runtimeInputs = [
      gh
      pkgs.dumbpipe
      pkgs.openssh
      pkgs.coreutils
    ];
    text = ''
      repo=lorenzbischof-agents/nixfiles
      state=''${XDG_STATE_HOME:-$HOME/.local/state}/gha-vm
      key=$state/id_ed25519
      usage() {
        echo "usage: gha-vm up [MINUTES] | ssh NAME [ARGS...] | nix NAME COMMAND [ARGS...] | down NAME | ls" >&2
        exit 2
      }
      vm() {
        [[ ''${1-} =~ ^gha-[0-9]+$ && -d $state/$1 ]] || { echo "gha-vm: no machine ''${1-}" >&2; exit 1; }
        dir=$state/$1 id=''${1#gha-}
      }
      # Cancels run $id and forgets $dir; keeps it when the run may still be up.
      stop() {
        gh run cancel "$id" -R "$repo" >/dev/null 2>&1 ||
          [ "$(gh run view "$id" -R "$repo" --json status -q .status)" = completed ] || return 1
        rm -r "$dir"
      }
      case ''${1-} in
      up)
        mkdir -p "$state"
        [ -f "$key" ] || ssh-keygen -q -t ed25519 -N "" -C gha-vm -f "$key"
        # The run takes vm.yml, and dumbpipe.nix with it, from the fork's main,
        # which nothing keeps in sync: refuse one behind upstream's.
        sync=$(gh api "repos/LorenzBischof/nixfiles/compare/main...lorenzbischof-agents:nixfiles:main" -q .status) || sync=""
        [[ $sync =~ ^(identical|ahead)$ ]] ||
          { echo "gha-vm: $repo's main is ''${sync:-unknown} against upstream's; sync it: git push fork origin/main:main" >&2; exit 1; }
        # The runner takes openssh and dumbpipe from our nixpkgs revision, and
        # dumbpipe with the same override as ours, so both ends run the same one.
        url=$(gh workflow run vm.yml -R "$repo" -f ssh_key="$(<"$key.pub")" -f minutes="''${2:-60}" \
          -f nixpkgs=${inputs.nixpkgs.rev} | grep -o "https://github.com/$repo/actions/runs/[0-9]*$") ||
          { echo "gha-vm: gh gave no run URL" >&2; exit 1; }
        id=''${url##*/} name=gha-''${url##*/}
        echo "gha-vm: $name is $url" >&2
        # From here on `down` can find it, and any failure stops it.
        dir=$state/$name
        mkdir "$dir"
        trap 'stop || echo "gha-vm: $name may still be running: gha-vm down $name" >&2' EXIT
        fail() { echo "gha-vm: $name $1" >&2; exit 1; }
        # A new run takes a few seconds to show up in the API.
        sha=""
        for _ in $(seq 30); do
          sha=$(gh run view "$id" -R "$repo" --json headSha -q .headSha 2>/dev/null) && break
          sleep 2
        done
        [ -n "$sha" ] || fail "never showed up"
        ticket=""
        for _ in $(seq 120); do
          # Set by that run itself, not by anyone else who can write statuses.
          # The newest one counts: a stopped run follows its pending status.
          ticket=$(gh api "repos/$repo/commits/$sha/statuses?per_page=100" -q "first(.[] | select(
            .context == \"vm/$id\" and .creator.login == \"github-actions[bot]\")) |
            select(.state == \"pending\" and .target_url == \"$url\") | .description")
          [ -z "$ticket" ] || break
          [ "$(gh run view "$id" -R "$repo" --json status -q .status)" != completed ] || fail "ended before it came up"
          sleep 5
        done
        # It becomes part of a ProxyCommand.
        [[ $ticket =~ ^endpoint[a-z0-9]+$ ]] || fail "never came up"
        # The pipe is authenticated to the runner's endpoint, so pinning the
        # host key it first shows is enough.
        cat >"$dir/ssh_config" <<EOF
      Host $name
        User runner
        ProxyCommand dumbpipe connect $ticket 2>>$dir/dumbpipe.log
        IdentityFile $key
        IdentitiesOnly yes
        UserKnownHostsFile $dir/known_hosts
        StrictHostKeyChecking accept-new
      EOF
        trap - EXIT
        echo "$name"
        ;;
      ssh)
        vm "''${2-}"
        exec ssh -F "$dir/ssh_config" "''${@:2}"
        ;;
      nix)
        vm "''${2-}"
        [ -n "''${3-}" ] || usage
        NIX_SSHOPTS="-F $dir/ssh_config" exec nix "$3" --eval-store auto --store "ssh-ng://$2" "''${@:4}"
        ;;
      down)
        vm "''${2-}"
        stop || { echo "gha-vm: could not cancel run $id" >&2; exit 1; }
        ;;
      ls)
        # Machines whose run has ended are gone: forget them.
        for dir in "$state"/gha-*/; do
          [ -d "$dir" ] || continue
          name=$(basename "$dir")
          if [ "$(gh run view "''${name#gha-}" -R "$repo" --json status -q .status)" = completed ]; then
            rm -r "$dir"
          else
            echo "$name"
          fi
        done
        ;;
      *) usage ;;
      esac
    '';
  };
in
{
  # The runner builds the same file: see there.
  nixpkgs.overlays = [
    (_final: prev: {
      dumbpipe = prev.callPackage ../../packages/dumbpipe.nix { inherit (prev) dumbpipe; };
    })
  ];

  # The agent user reads the whole system journal (systemd-journal below), so
  # keep secrets out of it. systemd-coredump logs a crashed process's full
  # environment (COREDUMP_ENVIRON) there, EnvironmentFile secrets included.
  systemd.coredump.enable = false;
  # And keep only a month, so whatever a service does log by mistake ages out.
  services.journald.settings.Journal.MaxRetentionSec = "1month";

  users.users.${user} = {
    inherit uid;
    isNormalUser = true;
    # The user manager, and so every terminal, start at boot and outlive every
    # SSH session. hc would enable this itself if it were off.
    linger = true;
    # Read the system journal without root, to debug the services here. See
    # the coredump and retention settings below for what that exposes.
    extraGroups = [ "systemd-journal" ];
    openssh.authorizedKeys.keys = config.users.users.lbischof.openssh.authorizedKeys.keys;
    packages = [
      # Over the plain gh ./t3code installs for every T3 user.
      (lib.hiPrio gh)
      prWatch
      ghaVm
      (pkgs.writeShellApplication {
        name = "tech-brief-collect";
        runtimeInputs = [ pkgs.curl ];
        text = ''
          exec ${
            lib.getExe (pkgs.python3.withPackages (ps: [ ps.feedparser ]))
          } ${../../packages/tech-brief.py} "$@"
        '';
      })
      pkgs.git
      pkgs.jq
      pkgs.ripgrep
    ];
  };

  # The agents are most of what this box (4 cores, 23G) is for, so
  # they get all of it, at the lowest priority: what a thread starts may use
  # every core and all memory the rest leaves free, and yields to the rest.
  # Caps throttled the slice until hc and T3 stopped answering. T3 runs each
  # thread at an equal share of a slice at CPU weight 10, with oom_score_adj
  # 800, so the OOM killer takes an agent first. Chromium and k3s (./k3s.nix)
  # leave that slice and are lowered too; services an agent starts itself
  # with `systemd-run --user` are not.
  # Against fork bombs.
  systemd.slices."user-${toString uid}".sliceConfig.TasksMax = 4096;
  # Chromium moves itself into a scope of its own.
  systemd.user.units."app-org.chromium.Chromium-.scope" = {
    overrideStrategy = "asDropin";
    text = ''
      [Scope]
      CPUWeight=10
    '';
  };
  # About what the system services, the MCP servers among them, use;
  # recursive memory protection shares it among them by usage.
  systemd.slices.system = {
    overrideStrategy = "asDropin";
    sliceConfig.MemoryLow = "4G";
  };
  # Compressed swap gives the kernel somewhere to put cold anonymous pages
  # before it has to kill. With swap, T3 also sets MemoryHigh on its agents'
  # slice (about 6G below RAM, 2G below its MemoryMax), throttling all agents
  # together while reclaim moves their pages to zram. Once zram is full that
  # throttle can only stall them, so zram may hold as much as RAM: its
  # compressed pages fill RAM first and the OOM killer takes an agent.
  zramSwap = {
    enable = true;
    memoryPercent = 100;
  };
  # Reclaim cold anonymous pages into zram before code and file pages, and
  # without read-ahead, which only adds latency on a RAM-backed device.
  boot.kernel.sysctl = {
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
  };
  # A runaway would otherwise make the kernel thrash on code pages, stalling
  # every service, before the OOM killer acts: with MGLRU, it kills instead
  # once it would evict what was used in the last second.
  systemd.tmpfiles.settings.lru-gen."/sys/kernel/mm/lru_gen/min_ttl_ms".w.argument = "1000";

  # Both MCP servers run locally, so no DNS, TLS or nginx hop is needed.
  my.programs.agents = {
    enable = true;
    # Local to this host: the graph lives in ~agent/basic-memory and only the
    # agents here use it. A tailnet server was tried and reverted (2026-11-13)
    # for its unauthenticated REST API; this one serves only MCP. Codex keeps
    # stdio; jane has a server of her own (jane.nix).
    basicMemory.enable = true;
    basicMemory.serverPorts.agent = 3003;
    mcpServers = {
      cooklang = {
        type = "http";
        url = "http://127.0.0.1:3001/mcp";
      };
      galaxus = {
        type = "http";
        url = "http://127.0.0.1:3002/mcp";
      };
    };
    # What `--approve-for-me` sets: commands outside the workspace-write
    # sandbox go to Codex's automatic reviewer rather than wait for a person
    # who may not be watching. hc needs that too: its socket is a network
    # connection to the sandbox, and network access stays off.
    codex.config = {
      approvals_reviewer = "auto_review";
      approval_policy = "on-request";
      sandbox_mode = "workspace-write";
    };
  };

  programs.git = {
    enable = true;
    config.user = {
      name = "LorenzBischof";
      email = "1837725+LorenzBischof@users.noreply.github.com";
    };
  };

  my.programs.coordinator.enable = true;

  # The tokens stay out of programs.git.config, which lbischof reads too. The agent
  # instructions describe the GitHub setup above, so they are generated next
  # to it: Claude Code reads ~/CLAUDE.md as a parent of every working
  # directory, Codex reads only $CODEX_HOME/AGENTS.md (~/.codex, 0700 for its
  # auth.json) and the repo it works in. ~/CLAUDE.md is the file itself: an
  # `@AGENTS.md` import in a linked file resolves next to its target in
  # /nix/store and loads nothing.
  systemd.tmpfiles.rules = [
    "d /home/${user}/.config 0755 ${user} ${config.users.users.${user}.group} -"
    "d /home/${user}/.config/git 0755 ${user} ${config.users.users.${user}.group} -"
    "d /home/${user}/.codex 0700 ${user} ${config.users.users.${user}.group} -"
    "L+ /home/${user}/.config/git/config - - - - ${gitConfig}"
    "L+ /home/${user}/CLAUDE.md - - - - ${agentInstructions}"
    "L+ /home/${user}/.codex/AGENTS.md - - - - ${agentInstructions}"
    # The bern-3d token's hand-made setup from 2026-12-27, which would override
    # the config above. Drop both once deployed.
    "r /home/${user}/.gitconfig"
    "R /home/${user}/.config/agent-tokens"
  ];
}

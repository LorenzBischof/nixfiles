{
  config,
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
  # The Xvfb display below (TCP only, see there), and the cookie that keeps
  # it the agent's.
  xDisplay = "127.0.0.1:99";
  xAuthority = "/run/user/${toString uid}/xvfb.auth";

  # Answers cookie banners in the agents' browser: see there.
  autoconsent = pkgs.callPackage ../../packages/autoconsent.nix { };

  # Two fine-grained PATs, because one can only reach the repos of a single
  # owner: the personal token (LorenzBischof: contents read, PRs; read access
  # to public repos anywhere) and the org token (lorenzbischof-agents: full
  # access). git and gh share one rule: the org token for lorenzbischof-agents,
  # the personal token for everything else. Both keep a lifetime of at most
  # 366 days, as the NixOS enterprise refuses longer-lived fine-grained tokens
  # (the org token reads nixpkgs when forking it). Both are read from their
  # agenix file per request, so neither is in the config or the environment,
  # where `git config -l` or `env` would print it.
  orgToken = config.age.secrets.agents-push-org.path;
  personalToken = config.age.secrets.agents-pr.path;

  # git appends the operation, so this runs as `<helper> <file> get|store|erase`
  # and only answers get. Git only asks after a 401, so public clones stay
  # anonymous until GitHub demands authentication. An empty helper resets the
  # list, so the org section replaces the catch-all instead of adding to it.
  credentialHelper = pkgs.writeShellScript "git-credential-token-file" ''
    [ "$2" = get ] || exit 0
    printf 'username=x-access-token\npassword=%s\n' "$(< "$1")"
  '';
  gitConfig = pkgs.writeText "agent-gitconfig" ''
    [credential "https://github.com"]
      helper =
      helper = ${credentialHelper} ${personalToken}
    [credential "https://github.com/lorenzbischof-agents"]
      helper =
      helper = ${credentialHelper} ${orgToken}
  '';

  # gh only reads GH_TOKEN, so pick it per call by the same rule: the org
  # token for `gh repo fork` (the fork is created in the org) and for any
  # argument that names an org repo (`-R lorenzbischof-agents/REPO`, an API
  # path or URL), the personal token otherwise. Arguments are matched by
  # prefix, so a PR body that mentions the org changes nothing. A wrong pick
  # fails with 403/404 rather than writing anywhere, and a GH_TOKEN set by the
  # caller wins.
  gh = pkgs.writeShellApplication {
    name = "gh";
    text = ''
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
          esac
        done
        GH_TOKEN=$(< "$token")
        export GH_TOKEN
      fi
      exec ${pkgs.gh}/bin/gh "$@"
    '';
  };

  # Waits for the user to open the PR from a compare link the agent gave them,
  # then for its checks and CodeRabbit's review, and prints the path of a file
  # with CodeRabbit's comments and gh's check table once at the end. With
  # --opened it stops at the PR's URL, for a front end that watches the PR
  # itself. Run from the clone, after pushing BRANCH to the `fork` remote.
  # Agents run it as a background command and wait for it (see
  # agent-instructions.md). A run stops after 25 minutes with what it still
  # waits for, so the agent's turn keeps its prompt cache warm, and the agent
  # runs it again.
  prWatch = pkgs.writeShellApplication {
    name = "pr-watch";
    runtimeInputs = [
      gh
      pkgs.git
      pkgs.coreutils
      pkgs.gnused
    ];
    text = ''
      args=$* opened=""
      if [ "''${1-}" = --opened ]; then
        opened=1
        shift
      fi
      repo=$1 branch=$2
      end=$((SECONDS + 1500))
      waiting() {
        echo "still waiting: $1. Run pr-watch $args again; after about 2 hours of this, tell the user instead."
        exit 75
      }
      # Waits a minute, or past the end stops.
      tick() { [ "$SECONDS" -lt "$end" ] || waiting "$1"; sleep 60; }
      # When it detects an agent, gh prints a hint to use `gh event listen`
      # on stderr after every read of a PR; gh 2.106 has no setting for it.
      # Cut the hint's lines and keep gh's errors.
      gh() {
        command gh "$@" 2> >(sed '/^hint: .* instead of polling:$/,/^[^ ]/{/^hint: \|^ /d}' >&2)
      }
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
        tick "no PR opened yet"
      done
      echo "https://github.com/$repo/pull/$n"
      # A merged or closed PR has nothing left to wait for. Else sets `now`
      # to its head.
      state() {
        pr=$(gh pr view "$n" -R "$repo" --json state,headRefOid -q '"\(.state) \(.headRefOid)"')
        [ "''${pr% *}" = OPEN ] || { echo "the PR is ''${pr% *}; stopped watching."; exit 0; }
        now=''${pr#* }
      }
      state
      [ -z "$opened" ] || exit 0
      # Checks register up to half a minute after each push, one workflow or
      # app at a time. So wait a minute after each new head, and start over
      # when the head moved.
      # On a private repo the fine-grained token has no Checks permission, so
      # it can't read check runs; poll the head's Actions runs and commit
      # statuses instead.
      private=$(gh repo view "$repo" --json isPrivate -q 'select(.isPrivate) | 1')
      head=""
      while :; do
        state
        if [ "$now" = "$head" ]; then
          if [ -z "$private" ]; then
            # Check runs have a status, commit statuses a state.
            pending=$(gh pr view "$n" -R "$repo" --json statusCheckRollup -q '.statusCheckRollup[]
              | select((.status != null and .status != "COMPLETED") or .state == "PENDING" or .state == "EXPECTED")
              | .name // .context')
          else
            pending=$(gh run list -R "$repo" --commit "$head" --limit 1000 --json status -q '.[] | select(.status != "completed") | .status')
            pending+=$(gh api --paginate "repos/$repo/commits/$head/status" -q '.statuses[] | select(.state == "pending") | .state')
          fi
          [ -n "$pending" ] || break
        fi
        head=$now
        tick "checks still running"
      done
      # Only CodeRabbit's comments: anyone can write a comment, but no user
      # account can take a `[bot]` login.
      mine='(.user.login == "coderabbitai[bot]")'
      # Its review can land after the checks finish, so wait up to 20 minutes
      # for its review of the head commit, or for its notice that it is out of
      # reviews. A PR it hasn't commented on within 10 minutes is in a repo
      # without it; so is one in a repo where none of the last 100 comments
      # is its own, which gets no wait. That misses a repo it was just added
      # to, or where it is drowned out.
      quiet=$(gh api "repos/$repo/issues/comments?sort=created&direction=desc&per_page=100" \
        -q "if any(.[]; $mine) then 600 else 0 end")
      start=$SECONDS reviewed="" limited=""
      wait_end=$((SECONDS + 1200))
      [ "$wait_end" -lt "$end" ] || wait_end=$end
      while [ "$SECONDS" -lt "$wait_end" ]; do
        state
        reviewed=$(gh api --paginate "repos/$repo/pulls/$n/reviews" \
          -q ".[] | select($mine and .commit_id == \"$head\") | .id")
        comments=$(gh api --paginate "repos/$repo/issues/$n/comments" -q ".[] | select($mine) | .html_url")
        limited=$(gh api --paginate "repos/$repo/issues/$n/comments" \
          -q ".[] | select($mine and (.body | contains(\"rate limited by coderabbit.ai\"))) | .html_url")
        [ -z "$reviewed$limited" ] || break
        [ -n "$comments" ] || [ "$SECONDS" -lt "$((start + quiet))" ] || break
        sleep 60
      done
      [ -n "$reviewed$limited" ] || [ "$SECONDS" -lt "$end" ] || waiting "no CodeRabbit review yet"
      # The notice sits in a summary comment CodeRabbit edits in place, so it
      # can be left over from an earlier push.
      [ -n "$reviewed" ] || [ -z "$limited" ] || echo "CodeRabbit is out of reviews: $limited"
      # Its reviews and top-level inline comments, for every commit. Replies,
      # where anyone can have it answer in words they choose, are left out, and
      # so is the summary comment, which restates the diff. HTML comments, also
      # an unclosed one, are cut: the browser hides them from the user.
      out=''${XDG_STATE_HOME:-$HOME/.local/state}/pr-watch/''${repo//\//-}-$n.md
      mkdir -p "''${out%/*}"
      strip='.body | gsub("(?s)<!--.*?-->"; "") | gsub("(?s)<!--.*"; "")'
      {
        gh api --paginate "repos/$repo/pulls/$n/reviews" \
          -q ".[] | select($mine and (.body // \"\") != \"\") | \"# Review of \(.commit_id)\n\(.html_url)\n\n\($strip)\n\""
        gh api --paginate "repos/$repo/pulls/$n/comments" \
          -q ".[] | select($mine and .in_reply_to_id == null) | \"# \(.path):\(.line // .original_line) at \(.commit_id)\n\(.html_url)\n\n\($strip)\n\""
      } >"$out"
      if [ -s "$out" ]; then echo "CodeRabbit's comments: $out"; else echo "no CodeRabbit comments"; fi
      # A run held for a maintainer's approval has no checks, so gh pr checks
      # can't show it.
      gh run list -R "$repo" --commit "$head" --status action_required --json name,url \
        -q '.[] | "waits for approval\t\(.name)\t\(.url)"'
      if [ -z "$private" ]; then
        gh pr checks "$n" -R "$repo"
      else
        echo "other apps' check runs can't be read with this token; Actions runs and commit statuses:"
        gh run list -R "$repo" --commit "$head" --limit 1000 --json workflowName,status,conclusion,url \
          -q '.[] | "\(if .status == "completed" then .conclusion else .status end)\t\(.workflowName)\t\(.url)"'
        gh api --paginate "repos/$repo/commits/$head/status" -q '.statuses[] | "\(.state)\t\(.context)\t\(.target_url // "")"'
      fi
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
      gh
      prWatch
      ghaVm
      pkgs.git
      pkgs.jq
      pkgs.ripgrep
    ];
  };

  # The agents are most of what this box (4 cores, 23G, no swap) is for, so
  # they may use nearly all of it - but a runaway agent must not starve the
  # services beside it (cook-server, galaxus-mcp, nginx, which together need
  # about 1G). With jane's 4G (jane.nix), the memory ceiling leaves those ~3G;
  # the low CPU and IO weights let agents use every core when the box is idle
  # and make them yield the moment another service wants it. A cap at 6G once
  # throttled the slice so hard that hc stopped answering with ~10 Claude
  # sessions open, each with its own basic-memory MCP. On the whole slice
  # rather than a unit, because hc creates its units at runtime.
  systemd.slices."user-${toString uid}" = {
    overrideStrategy = "asDropin";
    sliceConfig = {
      MemoryHigh = "15G";
      MemoryMax = "16G";
      TasksMax = 4096;
      CPUWeight = 20;
      IOWeight = 20;
    };
  };

  # A display for headed browsers: shops answer headless Chromium with a
  # CAPTCHA where a headed one loads. Xvfb rather than a headless Wayland
  # compositor, as it is what Playwright documents for headed runs on Linux.
  # TCP only, on port 6099, which jane may not bind (jane.nix): any account
  # could claim the local X sockets while Xvfb is down and collect the
  # browsers' cookie. A private /tmp keeps its lock file out of reach.
  systemd.user.services.xvfb = {
    description = "Xvfb display for the agents' headed browsers";
    wantedBy = [ "default.target" ];
    unitConfig.ConditionUser = user;
    path = [
      pkgs.xauth
      pkgs.util-linux
    ];
    # A new cookie each start. Without the file Xvfb would let anyone in, but
    # a failed preStart keeps it from starting at all.
    preStart = ''
      xauth -q -f ${xAuthority} add ${xDisplay} . "$(mcookie)"
    '';
    serviceConfig = {
      ExecStart = "${pkgs.xvfb}/bin/Xvfb :99 -auth ${xAuthority} -nolisten unix -nolisten local -listen tcp";
      Restart = "on-failure";
      PrivateTmp = true;
    };
  };

  # Both MCP servers run locally, so no DNS, TLS or nginx hop is needed.
  my.programs.agents = {
    enable = true;
    # Upstream closes only a headless browser after an hour without commands,
    # so a headed one gets the same timeout rather than run on after its agent
    # is gone.
    browserEnv = {
      DISPLAY = xDisplay;
      XAUTHORITY = xAuthority;
      PLAYWRIGHT_MCP_HEADLESS = "false";
      PLAYWRIGHT_MCP_IDLE_TIMEOUT = "3600000";
      PLAYWRIGHT_MCP_INIT_SCRIPT = "${autoconsent}/dist/autoconsent.standalone.js";
    };
    # Local to this host over stdio, with no network service: the graph lives
    # in ~agent/basic-memory and only the agents here use it. A shared server
    # was tried and reverted (2026-11-13) for its unauthenticated REST API.
    basicMemory.enable = true;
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
    "L+ /home/${user}/CLAUDE.md - - - - ${./agent-instructions.md}"
    "L+ /home/${user}/.codex/AGENTS.md - - - - ${./agent-instructions.md}"
  ];
}

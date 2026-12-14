# A directory kept as a git history and pushed to a private gitlab.com repo on
# every change, through nixpkgs' gitwatch module. That module generates little
# beyond the ExecStart: the initial commit, a git identity, the deploy key, the
# pinned host key and the sandbox are ours.
{
  config,
  lib,
  ...
}:
let
  cfg = config.my.services.gitBackup;
in
{
  # my.services is one option (services.nix), so its entries are declared
  # through its type.
  options.my.services = lib.mkOption {
    type = lib.types.submodule {
      options.gitBackup = lib.mkOption {
        default = { };
        description = "Directories auto-committed and pushed by gitwatch, by name; the unit is gitwatch-<name>.";
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              path = lib.mkOption {
                type = lib.types.str;
                description = "The directory to commit; it must already exist.";
              };
              user = lib.mkOption {
                type = lib.types.str;
                description = "The user that owns the directory, and runs gitwatch.";
              };
              remote = lib.mkOption {
                type = lib.types.str;
                description = "An ssh URL on gitlab.com, the only host whose key is pinned.";
              };
              deployKey = lib.mkOption {
                type = lib.types.str;
                description = "Path to the private key of a deploy key with push access, readable by `user`.";
              };
            };
          }
        );
      };
    };
  };

  config = lib.mkIf (cfg != { }) {
    # gitwatch pushes over ssh from a sandbox with no writable HOME, so ssh can
    # never learn a host key at runtime: the remote's key has to be pinned here
    # or every push fails on an unverified host. Cross-checked against the key
    # GitLab publishes at https://docs.gitlab.com/user/gitlab_com/.
    programs.ssh.knownHosts.gitlab = {
      hostNames = [ "gitlab.com" ];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAfuCHKVTjquxvt6CM6tdG4SLp1Btn/nOeHHE5UOzRdf";
    };

    services.gitwatch = lib.mapAttrs (name: b: {
      enable = true;
      inherit (b) user path remote;
      branch = "main";
      # Quoted deliberately. The module splices `message` into a shell script
      # unquoted, so a multi-word one would break into positional args and
      # gitwatch would exit printing its usage - the service never starts.
      # Being a script and not the unit also means `%d`, gitwatch's date
      # placeholder, needs no systemd escaping.
      # https://github.com/NixOS/nixpkgs/pull/561894
      message = ''"${name}: auto-commit on %d"'';
    }) cfg;

    systemd.services = lib.mapAttrs' (
      name: b:
      lib.nameValuePair "gitwatch-${name}" {
        environment = {
          # git refuses to commit without an identity, and the service user
          # may have no git config of its own (or one meant for other work).
          GIT_AUTHOR_NAME = "gitwatch";
          GIT_AUTHOR_EMAIL = "gitwatch@${config.networking.hostName}";
          GIT_COMMITTER_NAME = "gitwatch";
          GIT_COMMITTER_EMAIL = "gitwatch@${config.networking.hostName}";
          # The push-only deploy key, and nothing else: there is no agent and
          # no ~/.ssh to fall back on, and known_hosts is the system file
          # pinned above. The timeout keeps an unanswering remote from
          # stalling preStart's push past the unit's start timeout, which
          # would keep gitwatch from ever running.
          GIT_SSH_COMMAND = "ssh -i ${b.deployKey} -o IdentitiesOnly=yes -o UserKnownHostsFile=/etc/ssh/ssh_known_hosts -o ConnectTimeout=15";
        };
        # gitwatch never initialises the repo itself: it would just run `git
        # add` in a plain directory and log one failure per change. Seed it
        # with the directory as it stands, so the first real commit is a diff.
        # The module's own `git clone` never fires, because the directory
        # already exists.
        preStart = ''
          if [ ! -e .git ]; then
            git init -b main
            git add --all .
            git commit --allow-empty -m "${name}: initial state"
          fi
          # gitwatch pushes only after a change, so without this the history
          # already on disk would sit unmirrored until the next edit.
          # Deliberately not fatal: unit scripts run under `set -e`, and a
          # remote that is unreachable or has diverged must not take down the
          # local history, which is the actual safety net. git logs the reason.
          git push ${b.remote} main || :
        '';
        serviceConfig = {
          WorkingDirectory = b.path;
          Restart = "on-failure";
          RestartSec = "5s";

          # The directory is all it sees of /home, even when it lives there,
          # and the only writable path.
          ProtectHome = "tmpfs";
          BindPaths = [ b.path ];
          ProtectSystem = "strict";
          PrivateTmp = true;
          PrivateDevices = true;
          NoNewPrivileges = true;
          RestrictAddressFamilies = [
            "AF_UNIX"
            "AF_INET"
            "AF_INET6"
            # glibc's resolver probes the available address families over
            # netlink; denying it makes name resolution degrade in ways that
            # are hard to read off a failed push.
            "AF_NETLINK"
          ];
          RestrictNamespaces = true;
          LockPersonality = true;
          SystemCallArchitectures = "native";
          SystemCallFilter = [ "@system-service" ];
        };
      }
    ) cfg;
  };
}

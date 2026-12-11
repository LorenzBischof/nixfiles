# Template for a slim NixOS VM test of a host's options under gha-vm (see
# "x86_64 and KVM" in agent-instructions.md). Copy it to a scratch directory
# as flake.nix, replace WORKTREE and HOST, and run
# `gha-vm nix NAME build -L .#packages.x86_64-linux.default` there.
# The lock pins the worktree as it was: run `nix flake update` after changing it.
{
  inputs = {
    nixfiles.url = "path:WORKTREE";
    stub.url = "path:WORKTREE/ci/secrets-stub";
    nixfiles.inputs.nix-secrets.follows = "stub";
  };

  outputs =
    { nixfiles, ... }:
    let
      host = nixfiles.nixosConfigurations.HOST;
    in
    {
      # The host's own nixpkgs and overlays, so shared packages match it.
      packages.x86_64-linux.default = host.pkgs.testers.runNixOSTest {
        name = "HOST-slim";
        nodes.machine = {
          # Only the options under test, read from the host's config.
          services.fprintd.enable = host.config.services.fprintd.enable;
          users.users.test = {
            isNormalUser = true;
            password = "test";
          };
        };
        testScript = ''
          machine.wait_for_unit("multi-user.target")
        '';
      };
    };
}

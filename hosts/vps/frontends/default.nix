# The apps that start and coordinate the agents in ../agents.nix, one folder
# each: its services here, and its my.programs.agents.frontends entry, the
# part every host shares in modules/nixos/agents/frontends.
{
  imports = [
    ./herdr
    ./orca
    ./t3code
  ];
}

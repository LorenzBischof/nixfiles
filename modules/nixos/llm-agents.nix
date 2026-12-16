# llm-agents' packages as pkgs.llm-agents, built from our nixpkgs.
{ inputs, ... }:
{
  nixpkgs.overlays = [ inputs.llm-agents.overlays.shared-nixpkgs ];
}

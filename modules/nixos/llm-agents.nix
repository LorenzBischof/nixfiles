# llm-agents' packages as pkgs.llm-agents, built from our nixpkgs.
{ inputs, ... }:
{
  nixpkgs.overlays = [
    inputs.llm-agents.overlays.shared-nixpkgs
    # TODO: nixpkgs 92606a2269c6 (2026-12-23) strips `gypfile` from what
    # fetchPnpmDeps stores, which changes the hash, and llm-agents still
    # builds against a nixpkgs from before it as of 2027-01. No upstream issue.
    # Drop with the first llm-agents bump whose t3code hash is made on a newer
    # nixpkgs; any t3code bump needs it gone or refreshed.
    (_final: prev: {
      llm-agents = prev.llm-agents // {
        t3code = prev.llm-agents.t3code.override {
          t3code-unwrapped = prev.llm-agents.t3code.unwrapped.overrideAttrs (old: {
            pnpmDeps = old.pnpmDeps.overrideAttrs {
              outputHash = "sha256-ul3f2RUJv1IAAahNXsbMv+61jFeVPOMlS8peDknwl4c=";
            };
          });
        };
      };
    })
  ];
}

# Our skills, with the helpers they call in bin/.
{
  lib,
  stdenvNoCC,
  installAgentSkills,
  writers,
  writeShellApplication,
  gh,
  gnugrep,
}:
let
  workLogExtract = writers.writePython3Bin "work-log-extract" {
    flakeIgnore = [
      "E501" # long lines read fine; wrapping them hurts more than it helps here
      "W503" # black-style line breaks before binary operators
    ];
  } (builtins.readFile ./work-log/extract.py);
  nixpkgsReviewGha = writeShellApplication {
    name = "nixpkgs-review-gha";
    runtimeInputs = [
      gh
      gnugrep
    ];
    text = builtins.readFile ./nixpkgs-review-gha/review.sh;
  };
in
stdenvNoCC.mkDerivation {
  pname = "nixfiles";
  version = "0";
  src = ./.;
  # The hook installs our skills from src by itself.
  nativeBuildInputs = [ installAgentSkills ];
  dontBuild = true;
  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    ln -s ${lib.getExe workLogExtract} ${lib.getExe nixpkgsReviewGha} $out/bin/
    runHook postInstall
  '';
}

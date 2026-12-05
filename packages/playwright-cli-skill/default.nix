# playwright-cli's skill, with a playwright-cli in bin/ that drives `browser`
# with `browserEnv`. nixpkgs' playwright-core ships the CLI and its matching
# skill.
{
  lib,
  stdenvNoCC,
  installAgentSkills,
  writeShellApplication,
  nodejs,
  playwright,
  browser,
  browserEnv,
}:
let
  playwrightCli = writeShellApplication {
    name = "playwright-cli";
    runtimeInputs = [ nodejs ];
    text = ''
      export PLAYWRIGHT_MCP_EXECUTABLE_PATH=${lib.getExe browser}
      ${lib.concatLines (lib.mapAttrsToList (n: v: "export ${n}=${lib.escapeShellArg v}") browserEnv)}
      exec node ${playwright}/cli.js cli "$@"
    '';
  };
in
stdenvNoCC.mkDerivation {
  pname = "playwright-cli";
  version = "0";
  dontUnpack = true;
  nativeBuildInputs = [ installAgentSkills ];
  dontBuild = true;
  installPhase = ''
    runHook preInstall
    installSkill ${playwright}/lib/tools/skills/playwright-cli
    mkdir -p $out/bin
    ln -s ${lib.getExe playwrightCli} $out/bin/
    runHook postInstall
  '';
}

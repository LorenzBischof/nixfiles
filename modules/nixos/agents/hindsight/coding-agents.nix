# Upstream's coding-agent integration for Hindsight: the hooks that recall
# into a session and write it back, its MCP server and its skill. Bundled by
# upstream into dist/, so there is nothing to build.
{
  lib,
  stdenvNoCC,
  fetchurl,
}:
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "hindsight-coding-agents";
  version = "0.9.1";

  src = fetchurl {
    url = "https://registry.npmjs.org/@vectorize-io/hindsight-coding-agents/-/hindsight-coding-agents-${finalAttrs.version}.tgz";
    hash = "sha256-aQu1yJrzUr4TyVkO1M8DC0G5L6njhDyN1VzSXa0mV7Y=";
  };

  installPhase = ''
    mkdir -p $out
    cp -r dist skill package.json $out/
  '';

  meta = {
    description = "Hindsight long-term memory for coding agents";
    homepage = "https://github.com/vectorize-io/hindsight/tree/main/hindsight-integrations/coding-agents";
    license = lib.licenses.mit;
  };
})

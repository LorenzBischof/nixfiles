# DuckDuckGo's cookie-banner handler: it takes a consent dialog's own reject
# option. The npm release has a standalone build, rules included, that
# playwright-cli injects into every page as an init script. Kept current by
# nix-update (.github/workflows/update.yml).
{
  lib,
  stdenvNoCC,
  fetchzip,
}:

stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "autoconsent";
  version = "18.19.0";

  src = fetchzip {
    url = "https://registry.npmjs.org/@duckduckgo/autoconsent/-/autoconsent-${finalAttrs.version}.tgz";
    hash = "sha256-obm6ePSadWoxbly3bzxCAdEVhXa8une+eOJeHu5W/ts=";
  };

  installPhase = ''
    runHook preInstall
    install -Dm444 dist/autoconsent.standalone.js -t $out/dist
    runHook postInstall
  '';

  meta = {
    description = "Automatically handle cookie consent popups";
    homepage = "https://github.com/duckduckgo/autoconsent";
    changelog = "https://github.com/duckduckgo/autoconsent/releases/tag/v${finalAttrs.version}";
    license = lib.licenses.mpl20;
    platforms = lib.platforms.all;
  };
})

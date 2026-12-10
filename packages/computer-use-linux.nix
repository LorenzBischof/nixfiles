# Desktop control over MCP: AT-SPI trees, window focus, screenshots, input.
{
  lib,
  rustPlatform,
  fetchFromGitHub,
  makeWrapper,
  fontconfig,
  glib,
  grim,
  gsettings-desktop-schemas,
  procps,
  sway,
  wtype,
}:

rustPlatform.buildRustPackage (finalAttrs: {
  pname = "computer-use-linux";
  version = "0.7.68";

  src = fetchFromGitHub {
    owner = "agent-sh";
    repo = "computer-use-linux";
    tag = "v${finalAttrs.version}";
    hash = "sha256-5jc1IKmGtpB+fTjuqKekRTtx1vAn7QjLw0hsokRsR3k=";
  };

  cargoHash = "sha256-L2A2ht0MidRCuadFJpOZwcZ6Hd/YennhkJE/Aao4rfw=";

  nativeBuildInputs = [ makeWrapper ];

  # The tests drive a live desktop session.
  doCheck = false;

  # What it runs on Sway: swaymsg for windows, grim for screenshots (no
  # portal dialog), wtype for keys, fc-match for the indicator's font, ps for
  # the terminal lookup. The indicator is found next to the main binary.
  postInstall = ''
    for bin in $out/bin/*; do
      wrapProgram "$bin" \
        --prefix XDG_DATA_DIRS : ${gsettings-desktop-schemas}/share/gsettings-schemas/${gsettings-desktop-schemas.name} \
        --prefix PATH : ${
          lib.makeBinPath [
            fontconfig
            glib
            grim
            procps
            sway
            wtype
          ]
        }
    done
  '';

  meta = {
    description = "Native Linux desktop control over MCP and CLI";
    homepage = "https://github.com/agent-sh/computer-use-linux";
    license = lib.licenses.mit;
    mainProgram = "computer-use-linux";
    platforms = lib.platforms.linux;
  };
})

{
  lib,
  stdenv,
  pkg-config,
  wayland,
  wayland-scanner,
  wlroots_0_19,
}:
stdenv.mkDerivation {
  pname = "dictation-caret";
  version = "0.1.0";

  src = ./.;

  nativeBuildInputs = [
    pkg-config
    wayland-scanner
  ];

  buildInputs = [
    wayland
  ];

  buildPhase = ''
    runHook preBuild
    protocol=${wlroots_0_19.src}/protocol/input-method-unstable-v2.xml
    wayland-scanner client-header "$protocol" input-method-unstable-v2-client-protocol.h
    wayland-scanner private-code "$protocol" input-method-unstable-v2-protocol.c
    $CC -O2 -Wall -Wextra -Werror \
      dictation-caret.c input-method-unstable-v2-protocol.c \
      $(pkg-config --cflags --libs wayland-client) -lm \
      -o dictation-caret
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 dictation-caret "$out/bin/dictation-caret"
    runHook postInstall
  '';

  meta = {
    description = "Wayland input-method popup indicator shown at the text caret during dictation";
    mainProgram = "dictation-caret";
    platforms = lib.platforms.linux;
  };
}

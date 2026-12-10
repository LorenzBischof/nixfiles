# Suggests dictation replacements from words auto-dictate typed and that were
# corrected by hand before the prompt went to Claude Code or Codex; see the
# script. `replacements` is the JSON of those already configured.
{
  lib,
  writers,
  replacements ? null,
}:

writers.writePython3Bin "dictation-replacements" {
  flakeIgnore = [
    "E501"
    "W503" # black breaks before binary operators
  ];
  makeWrapperArgs = lib.optionals (replacements != null) [
    "--add-flags"
    "--replacements=${replacements}"
  ];
} (builtins.readFile ./dictation-replacements.py)

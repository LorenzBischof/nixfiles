---
name: galaxus-refresh-hashes
description: Refresh Galaxus/Digitec MCP operation hashes when they rotate or the Galaxus hash alert fires.
---

# Refresh Galaxus MCP hashes

The hashes live in `src/operations.json` of our fork,
[LorenzBischof/galaxus-mcp](https://github.com/LorenzBischof/galaxus-mcp),
which is the `galaxus-mcp` flake input. Its nightly workflow
`refresh-hashes.yml` re-captures them and opens a PR there. Normally:

1. Merge that PR (`chore/refresh-operation-hashes`) on the fork.
2. In nixfiles: `nix flake update galaxus-mcp`. The bump takes the fork's main
   HEAD, so check `git diff OLD..NEW` in the fork touches only
   `src/operations.json`; anything else is a code change to review.
3. Commit, and `just switch vps` when deployment is authorized.

If the workflow failed or opened no PR
(`gh run list -R LorenzBischof/galaxus-mcp -w refresh-hashes.yml`), ask the
user to rerun it with `force`; if it fails again, capture here.

## Fallback capture

`refresh.py` mirrors the fork's `npm run refresh-hashes`, but drives the
Nix-packaged `playwright-cli`, since the Chromium `npx playwright` downloads
does not run on NixOS. In a clone of the fork, on framework or vps, outside the
sandbox:

```bash
python3 .agents/skills/galaxus-refresh-hashes/scripts/refresh.py ~/galaxus-mcp
```

The script captures storefront requests and JavaScript artifacts in a headed
browser and updates the clone's `src/operations.json` only when every hash and
the client version were captured. It requires `playwright-cli`; artifacts stay
in the printed `/tmp` directory. On vps, run it under `xvfb-run -a`.

Commit it as `chore: refresh Galaxus persisted query hashes`, open a PR on the
fork, and after it is merged bump the flake input as above.

## Manual fallback

If hashes are missing, use the `playwright-cli` skill and saved `capture.json`
to investigate those operations in a headed browser. Keep artifacts in `/tmp`
and run outside the sandbox.

Read `scripts/capture.js` for the page URLs and extraction pattern, and the
fork's `scripts/refresh-hashes.mjs`, which the workflow runs.

- Attach request listeners before navigating. GraphQL URLs contain
  `/graphql/o/<hash>/<operation>`; request headers supply
  `x-dg-graphql-client-version`.
- Search loaded JavaScript bundles for Relay artifacts as well: some operations
  never fire as requests. Get bundle URLs from
  `performance.getEntriesByType("resource")`, fetch them with
  `page.context().request.get(url)`, and use the extraction pattern in the script.

Combine the saved capture with the manually recovered hashes, confirming every
operation was captured, including unchanged ones. Update the fork's
`src/operations.json`, `_capturedAt`, and `_clientVersion`. Do not silently
retain uncaptured hashes. If the storefront change would break future captures,
fix both `scripts/capture.js` here and the fork's `scripts/refresh-hashes.mjs`.

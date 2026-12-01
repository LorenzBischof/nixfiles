#!/usr/bin/env node
// Is every persisted GraphQL operation hash still accepted by the shop? When
// Galaxus deploys a new frontend it rotates them and every tool using a rotated
// one fails, so this runs daily on vps and exports the answer as a node-exporter
// textfile metric; the alert threshold lives centrally in monitoring.nix.
//
// Upstream's scripts/check-hashes.mjs does the same probe but imports
// ../dist/client.js by relative path and is not in package.json's `files`, so it
// is not installed. Its trick is the part worth keeping: post an operation with
// EMPTY variables. The shop validates the hash before the variables, so a live
// hash complains about a missing variable while a rotated one answers "The
// specified persisted operation key is invalid." - both inside an HTTP 200.
//
// No browser and no page fetch: one small GraphQL request per operation. The
// refresh, which does need the HTML and JS bundles, is the
// .agents/skills/galaxus-refresh-hashes skill and lands in
// packages/galaxus-mcp/operations.json.
import { writeFileSync } from "node:fs";
import { GalaxusClient, GalaxusError, OPERATION_NAMES } from "./dist/client.js";

const client = new GalaxusClient({});
const stale = [];
const unreachable = [];

for (const operation of OPERATION_NAMES) {
  try {
    await client.query(operation, {});
    // No error at all means the operation takes no variables - the hash is fine
    // either way.
  } catch (error) {
    // Upstream's client names its own `npm run refresh-hashes` in the hint it
    // gives for a rotated key; that text is what identifies one here.
    if (error instanceof GalaxusError && error.hint?.includes("refresh-hashes")) {
      stale.push(operation);
    } else if (error instanceof GalaxusError && /API error on/.test(error.message)) {
      // A GraphQL error that is not the rotated-key one: the hash was accepted,
      // which is all this checks.
    } else {
      unreachable.push(`${operation}: ${error instanceof Error ? error.message : String(error)}`);
    }
  }
}

// A network failure must never be reported as a rotation: that would page about
// a frontend deploy that never happened, and the fix it names would be wrong.
// Leave the last good metric in place and fail the unit instead - the timestamp
// below going stale is the signal that this stopped running.
if (unreachable.length) {
  console.error(`galaxus-mcp: ${unreachable.length}/${OPERATION_NAMES.length} operations unreachable`);
  for (const line of unreachable) console.error(`  ${line}`);
  process.exit(1);
}

const metrics = [
  "# HELP galaxus_stale_operation_hashes Persisted GraphQL operation hashes the shop no longer accepts.",
  "# TYPE galaxus_stale_operation_hashes gauge",
  `galaxus_stale_operation_hashes ${stale.length}`,
  "# HELP galaxus_hash_check_timestamp_seconds Unix time of the last completed hash check.",
  "# TYPE galaxus_hash_check_timestamp_seconds gauge",
  `galaxus_hash_check_timestamp_seconds ${Math.floor(Date.now() / 1000)}`,
  "",
].join("\n");

// The unit points this into its own runtime directory and moves the file into
// the collector's directory itself - see hosts/vps/galaxus.nix.
const file = process.env.GALAXUS_METRICS_FILE;
if (!file) {
  // Handy when running this by hand.
  process.stdout.write(metrics);
} else {
  writeFileSync(file, metrics);
}

if (stale.length) {
  console.error(
    `galaxus-mcp: ${stale.length}/${OPERATION_NAMES.length} operation hashes have rotated: ${stale.join(", ")}`,
  );
  console.error(
    "Re-capture them with the galaxus-refresh-hashes skill, which updates " +
      "packages/galaxus-mcp/operations.json, then `just switch vps`.",
  );
}

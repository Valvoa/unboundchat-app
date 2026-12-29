// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertThrows } from "@std/assert";

// Owner JSON contract: projectIdentifier, capturedAt (ISO UTC), sourceRevision
// (full commit), appliedVersions (ordered strings), optional hashes keyed by
// version, hashProvenance and hashMode. Only raw source-byte SHA-256 is supported.
// Reconstructed SQL hashes and newline-normalized exports are NOT comparable.
// Supplying an artifact is the owner's provenance attestation; this does not
// authenticate an exporter or query a remote ledger.
type Ledger = {
  projectIdentifier: string;
  capturedAt: string;
  sourceRevision: string;
  appliedVersions: string[];
  hashes?: Record<string, string>;
  hashMode?: string;
  hashProvenance?: string;
};
type Source = { versions: string[]; hashes: Record<string, string> };
function compare(ledger: Ledger | undefined, source: Source, revision: string) {
  if (ledger === undefined) return { status: "no evidence supplied" };
  assert(
    typeof ledger.projectIdentifier === "string" &&
      ledger.projectIdentifier.trim().length > 0,
    "missing project",
  );
  assert(
    typeof ledger.capturedAt === "string" && /Z$/.test(ledger.capturedAt) &&
      Number.isFinite(Date.parse(ledger.capturedAt)),
    "invalid capture time",
  );
  assert(
    /^[a-f0-9]{40}$/.test(ledger.sourceRevision),
    "invalid source revision",
  );
  assertEquals(ledger.sourceRevision, revision, "wrong source revision");
  assertEquals(
    new Set(ledger.appliedVersions).size,
    ledger.appliedVersions.length,
    "duplicate versions",
  );
  assertEquals(
    ledger.appliedVersions,
    source.versions,
    "ledger versions differ",
  );
  let compared = 0;
  if (ledger.hashes !== undefined) {
    assertEquals(
      ledger.hashMode,
      "sha256-source-bytes",
      "hash format is not comparable",
    );
    assert(
      typeof ledger.hashProvenance === "string" &&
        ledger.hashProvenance.trim().length > 0,
      "missing hash provenance",
    );
    for (const [version, hash] of Object.entries(ledger.hashes)) {
      assert(version in source.hashes, "hash has unknown version");
      assert(/^[a-f0-9]{64}$/.test(hash), "invalid checksum");
      assertEquals(hash, source.hashes[version], "trusted checksum differs");
      compared++;
    }
  }
  return { compared, completeHashes: compared === source.versions.length };
}
const revision = "a".repeat(40);
const source: Source = {
  versions: ["20260101000000", "20260102000000"],
  hashes: {
    "20260101000000": "1".repeat(64),
    "20260102000000": "2".repeat(64),
  },
};
function synthetic(): Ledger {
  return {
    projectIdentifier: "synthetic-project",
    capturedAt: "2026-09-20T00:00:00Z",
    sourceRevision: revision,
    appliedVersions: [...source.versions],
    hashes: { ...source.hashes },
    hashMode: "sha256-source-bytes",
    hashProvenance: "synthetic comparator control",
  };
}
Deno.test("Q17 comparator: matching synthetic versions and byte hashes", () => {
  assertEquals(compare(synthetic(), source, revision), {
    compared: 2,
    completeHashes: true,
  });
});
for (
  const flaw of [
    "missing",
    "extra",
    "duplicate",
    "changed hash",
    "wrong revision",
    "untrusted hash",
    "missing provenance",
  ]
) {
  Deno.test(`Q17 comparator rejects synthetic ${flaw}`, () => {
    const ledger = synthetic();
    if (flaw === "missing") ledger.appliedVersions.pop();
    if (flaw === "extra") ledger.appliedVersions.push("20260103000000");
    if (flaw === "duplicate") ledger.appliedVersions.push(source.versions[0]);
    if (flaw === "changed hash") {
      ledger.hashes![source.versions[0]] = "3".repeat(64);
    }
    if (flaw === "wrong revision") ledger.sourceRevision = "b".repeat(40);
    if (flaw === "untrusted hash") ledger.hashMode = "reconstructed-statements";
    if (flaw === "missing provenance") delete ledger.hashProvenance;
    assertThrows(() => compare(ledger, source, revision));
  });
}
Deno.test("Q17 comparator: absent checksums do not prove equality", () => {
  const ledger = synthetic();
  delete ledger.hashes;
  assertEquals(compare(ledger, source, revision), {
    compared: 0,
    completeHashes: false,
  });
});

// Pure controls only. The orchestrator owns reading and judging live evidence.
// No environment, Git layout, external artifact or machine path is inspected.
Deno.test("Q17 comparator: absent evidence explicitly has no live verdict", () => {
  assertEquals(compare(undefined, source, revision), {
    status: "no evidence supplied",
  });
});

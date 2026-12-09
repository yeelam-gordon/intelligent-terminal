import { spawnSync } from "node:child_process";
import { mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { createHash, randomUUID } from "node:crypto";

function boundedSummary(value) {
  const snapshot = value.snapshot ?? value;
  while (Buffer.byteLength(JSON.stringify(value), "utf8") > 8192) {
    value.detailTruncated = true;
    if (value.failures?.length) value.failures.pop();
    else if (Object.keys(snapshot.files ?? {}).length) {
      delete snapshot.files[Object.keys(snapshot.files).at(-1)];
      snapshot.filesTruncated = true;
    } else if (value.cleanup?.length) value.cleanup.pop();
    else throw new Error("Native localization summary exceeds output bound");
  }
  return value;
}

// This module and scope.json must be copied to protected storage before agents run.
export function invokeLocalizationTool(action, data = {}, environment = process.env) {
  if (!["Patch", "Check", "Snapshot", "Summary", "Finalize"].includes(action)) throw new Error("Unsupported action");
  const config = environment.LOCALIZATION_NATIVE_CONFIG;
  if (!config) throw new Error("Missing protected localization config");
  const scope = JSON.parse(readFileSync(config, "utf8"));
  const lock = join(scope.directory, "native-operation.lock");
  // Only these native tools can mutate resources. Serialize reads/checks with
  // patches so the checked snapshot cannot race another agent tool request.
  mkdirSync(lock);
  try {
  const result = spawnSync("pwsh", [
    "-NoProfile", "-NonInteractive", "-File",
    join(dirname(fileURLToPath(import.meta.url)), "localization_native.ps1"),
    "-Action", action, "-Config", config,
  ], {
    input: JSON.stringify(data), encoding: "utf8", shell: false,
    maxBuffer: 64 * 1024 * 1024, timeout: 600000,
  });
  if (result.error || result.status !== 0) throw new Error(result.error?.message || result.stderr.trim() || "Native operation failed");
  const native = JSON.parse(result.stdout);
  if (action === "Summary") return native;
  const compactSnapshot = snapshot => ({
    scopeId: snapshot.scopeId, digest: snapshot.digest,
    files: Object.fromEntries(scope.pairs.slice(0, 40).map(pair => [pair.target, snapshot.files[pair.target]])),
    filesTruncated: scope.pairs.length > 40,
    originalResourceCount: Object.keys(snapshot.files).length,
  });
  const artifact = join(scope.directory, `native-${action.toLowerCase()}-${randomUUID()}.json`);
  writeFileSync(artifact, result.stdout, { flag: "wx" });
  const artifactSha256 = createHash("sha256").update(result.stdout).digest("hex");
  if (action === "Finalize") return {
    version: native.version, kind: native.kind, scopeId: native.scopeId,
    candidateDigest: native.candidateDigest, outcome: native.outcome,
    branch: native.branch, commitSha: native.commitSha, parentSha: native.parentSha,
    artifact, artifactSha256,
  };
  if (action !== "Check") return boundedSummary({
    version: 1, kind: "localization.snapshot", ...compactSnapshot(native),
    artifact, artifactSha256, detailTruncated: true,
  });
  const receipt = {
    version: 1, kind: "localization.checks", scopeId: native.scopeId,
    snapshotDigest: native.snapshot.digest, status: native.status,
    exitCode: native.exitCode, artifact, artifactSha256,
  };
  const temporary = join(scope.directory, `receipt-${randomUUID()}.json`);
  writeFileSync(temporary, JSON.stringify(receipt), { flag: "wx" });
  renameSync(temporary, join(scope.directory, "latest-check.json"));
  const executions = native.native?.executions || [];
  const compact = {
    version: 1, kind: "localization.checks",
    status: native.status, exitCode: native.exitCode, scopeId: native.scopeId,
    snapshot: compactSnapshot(native.snapshot), executions: executions.length,
    failures: executions.filter(x => x.bundle.status !== "PASS").slice(0, 8).map(x => ({
      check: x.bundle.check, status: x.bundle.status,
      source: x.arguments.SourceFile, target: x.arguments.TargetFile, file: x.arguments.File,
      findingCount: x.bundle.results.length,
      findings: x.bundle.results.slice(0, 3).map(record => ({
        status: record.status, resource: record.resource,
        message: String(record.message).slice(0, 800),
      })),
    })),
    cleanup: native.cleanup?.slice(0, 20),
    artifact, artifactSha256,
    detailTruncated: executions.filter(x => x.bundle.status !== "PASS").length > 8 || native.cleanup?.length > 20,
  };
  // Explicit native omission metadata plus a complete file supports the CLI's
  // normal ranged reads, without treating its projected output as a receipt.
  return boundedSummary(compact);
  } finally { rmSync(lock, { recursive: true }); }
}

---
mcp-scripts:
  finalize-localization:
    description: 'Freeze the successful checked candidate into a protected resource-only local commit before requesting push transport. This does not publish or replace independent review.'
    inputs:
      candidate_digest:
        type: string
        required: true
    env:
      LOCALIZATION_NATIVE_DIR: ${{ runner.temp }}/gh-aw/localization-native
      LOCALIZATION_NATIVE_CONFIG: ${{ runner.temp }}/gh-aw/localization-native/state/scope.json
    script: |
      const { pathToFileURL } = await import("node:url");
      const native = await import(pathToFileURL(`${process.env.LOCALIZATION_NATIVE_DIR}/localization_tools.mjs`).href);
      return native.invokeLocalizationTool("Finalize", {candidateDigest: candidate_digest});
  patch-localized-keys:
    description: 'Apply data-only key/value edits to English-change-authorized localized resources. Source, control files and unrelated keys are rejected.'
    inputs:
      path:
        type: string
        required: true
      expected_digest:
        type: string
        required: true
      edits_json:
        type: string
        required: true
        description: 'JSON array of {key,value}; value=null removes a source-deleted key. Use the per-file SHA-256 from snapshot (or full check artifact for omitted files), not the aggregate digest. Missing files use SHA-256 of empty bytes.'
    env:
      LOCALIZATION_NATIVE_DIR: ${{ runner.temp }}/gh-aw/localization-native
      LOCALIZATION_NATIVE_CONFIG: ${{ runner.temp }}/gh-aw/localization-native/state/scope.json
    script: |
      const { pathToFileURL } = await import("node:url");
      const native = await import(pathToFileURL(`${process.env.LOCALIZATION_NATIVE_DIR}/localization_tools.mjs`).href);
      return native.invokeLocalizationTool("Patch", {path, expectedDigest: expected_digest, edits: JSON.parse(edits_json)});
  check-localization:
    description: 'Execute the six real native APIs using the complete immutable-scope-derived plan. Read returned artifact in ranges for omitted detail; no model-supplied plan accepted.'
    timeout: 600
    env:
      LOCALIZATION_NATIVE_DIR: ${{ runner.temp }}/gh-aw/localization-native
      LOCALIZATION_NATIVE_CONFIG: ${{ runner.temp }}/gh-aw/localization-native/state/scope.json
    script: |
      const { pathToFileURL } = await import("node:url");
      const native = await import(pathToFileURL(`${process.env.LOCALIZATION_NATIVE_DIR}/localization_tools.mjs`).href);
      return native.invokeLocalizationTool("Check");
  snapshot-localization:
    description: 'Return current SHA-256 resource snapshot bound to the protected original scope.'
    env:
      LOCALIZATION_NATIVE_DIR: ${{ runner.temp }}/gh-aw/localization-native
      LOCALIZATION_NATIVE_CONFIG: ${{ runner.temp }}/gh-aw/localization-native/state/scope.json
    script: |
      const { pathToFileURL } = await import("node:url");
      const native = await import(pathToFileURL(`${process.env.LOCALIZATION_NATIVE_DIR}/localization_tools.mjs`).href);
      return native.invokeLocalizationTool("Snapshot");
  write-localization-summary:
    description: 'Write model-authored Markdown to one fixed summary path. This is not checker or independent-review execution proof.'
    inputs:
      markdown:
        type: string
        required: true
    env:
      LOCALIZATION_NATIVE_DIR: ${{ runner.temp }}/gh-aw/localization-native
      LOCALIZATION_NATIVE_CONFIG: ${{ runner.temp }}/gh-aw/localization-native/state/scope.json
    script: |
      const { pathToFileURL } = await import("node:url");
      const native = await import(pathToFileURL(`${process.env.LOCALIZATION_NATIVE_DIR}/localization_tools.mjs`).href);
      return native.invokeLocalizationTool("Summary", {markdown});
---

The trusted parent must prepare scope before either agent and protect this module,
the PowerShell producer, scope, and originals from agent writes. Run primary then
independent read-only reviewer inside the existing AWF budget. Do not expose patch
or summary tools to the reviewer. The hosted driver consumes protected native
receipts, verifies unchanged candidate bytes, then runs the separate reviewer.
For repairs, native finalization creates a local commit before the primary
requests the existing push transport. The host still requires independent
review and the same finalization identity before making that transport eligible.
Native mechanical completion does not certify target-language judgment.

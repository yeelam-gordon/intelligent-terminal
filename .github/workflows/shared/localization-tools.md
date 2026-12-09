---
mcp-scripts:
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
or summary tools to the reviewer. After both stop, execute `Check` directly in the
trusted parent and consume its returned JSON, never model prose or a reread report.
Native mechanical completion does not certify target-language judgment or actual
reviewer execution. No workflow, budget, publication, or reviewer receipt is
implemented by this shared tool declaration.

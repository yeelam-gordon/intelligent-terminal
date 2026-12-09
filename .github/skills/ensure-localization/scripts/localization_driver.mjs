#!/usr/bin/env node
// Host contract: copy this module, fixed profiles, and native scope outside the
// workspace, bind them read-only in AWF, and keep the MCP server host-side.
import { createHash } from 'node:crypto';
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { isDeepStrictEqual } from 'node:util';

const MAX_OUTPUT = 16 * 1024 * 1024;
const MAX_REVIEW_BYTES = 64 * 1024;
const COMPLETION = '/tmp/gh-aw/localization-completion.json';
export const READ_TOOLS = ['view', 'grep', 'glob'];
export const PRIMARY_TOOLS = [...READ_TOOLS, 'skill', 'mcpscripts-patch_localized_keys',
  'mcpscripts-check_localization', 'mcpscripts-snapshot_localization',
  'mcpscripts-write_localization_summary', 'mcpscripts-finalize_localization',
  'safeoutputs-noop', 'safeoutputs-push_to_pull_request_branch',
  'safeoutputs-report_incomplete', 'safeoutputs-missing_tool', 'safeoutputs-missing_data'];
const fail = message => { throw new Error(`localization driver: ${message}`); };
const hash = bytes => createHash('sha256').update(bytes).digest('hex');
const inside = (parent, child) => child === parent || child.startsWith(parent + sep);
const digest = value => typeof value === 'string' && /^[a-f0-9]{64}$/.test(value);

function regular(path) {
  if (!isAbsolute(path ?? '')) fail('absolute host path required');
  const full = resolve(path);
  if (!lstatSync(full).isFile() || realpathSync(full) !== full) fail('regular non-symlink file required');
  return full;
}
function json(path) {
  if (lstatSync(regular(path)).size > MAX_OUTPUT) fail('native artifact exceeds bound');
  return JSON.parse(readFileSync(path, 'utf8'));
}
function protectedFile(path, root) {
  const full = regular(path);
  if (inside(root, full)) fail('protected file is inside candidate workspace');
  return full;
}

export function buildPhaseArguments(argv, phase, prompt = '') {
  if (!['primary', 'reviewer'].includes(phase) || !Array.isArray(argv) ||
      argv.some(x => typeof x !== 'string' || x.includes('\0'))) fail('invalid invocation');
  const output = [];
  const replace = new Set(['--agent', '--output-format', '--prefer-version', '--available-tools',
    '--excluded-tools', '--config-dir', '--log-dir', '--log-level', '--usage-output-file']);
  if (phase === 'reviewer') for (const x of ['--prompt', '--prompt-file', '-p', '--additional-mcp-config']) replace.add(x);
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i], flag = arg.split('=')[0];
    if (['--resume', '-r', '--continue', '--fleet', '--acp', '--server', '--interactive', '-i'].includes(flag)) fail('unsupported session mode');
    if (replace.has(flag)) {
      if (!arg.includes('=')) {
        if (['--available-tools', '--excluded-tools'].includes(flag)) {
          while (i + 1 < argv.length && !argv[i + 1].startsWith('-')) i++;
        } else if (++i >= argv.length) fail('missing compiler argument');
      }
    } else output.push(arg);
  }
  output.push('--no-auto-update', '--prefer-version', '1.0.90',
    '--agent', `ghaw-localization-${phase}`, '--output-format', 'json',
    '--available-tools', ...(phase === 'primary' ? PRIMARY_TOOLS : READ_TOOLS),
    '--deny-tool', 'shell', '--deny-tool', 'write', '--disable-builtin-mcps',
    '--no-custom-instructions');
  if (phase === 'reviewer') output.push('--deny-tool', 'mcpscripts', '--deny-tool', 'safeoutputs', '--prompt', prompt);
  return output;
}

// Only consume the pinned CLI event envelope; MCP content is never a receipt.
export function parseTranscript(output, allowedTools) {
  if (typeof output !== 'string' || Buffer.byteLength(output) > MAX_OUTPUT) fail('output exceeds bound');
  let events;
  try { events = output.split(/\r?\n/).filter(x => x.trim()).map(x => JSON.parse(x)); }
  catch { fail('invalid CLI JSONL'); }
  if (events.some(x => !x || typeof x.type !== 'string')) fail('invalid CLI event');
  const terminals = events.filter(x => x.type === 'result');
  const terminal = events.at(-1);
  if (terminals.length !== 1 || terminal !== terminals[0] || terminal.exitCode !== 0 ||
      typeof terminal.sessionId !== 'string' || !terminal.sessionId) fail('unsuccessful CLI terminal result');
  const starts = new Map(), requests = new Map(), completed = new Set(), calls = [], finals = [];
  let finalIndex = -1, toolIndex = -1, index = 0;
  for (const event of events) {
    const d = event.data;
    if (event.agentId || event.parentToolCallId || d?.parentToolCallId ||
        event.type.startsWith('subagent.')) fail('unexpected child agent');
    if (event.sessionId !== undefined && event.sessionId !== terminal.sessionId) fail('session mismatch');
    if (['tool.execution_start', 'tool.execution_complete'].includes(event.type)) toolIndex = index;
    if (event.type === 'assistant.message') {
      for (const r of d?.toolRequests ?? []) {
        if (!allowedTools.includes(r.name) || requests.has(r.toolCallId)) fail('unapproved or duplicate request');
        requests.set(r.toolCallId, r.name);
      }
      if (!(d?.toolRequests?.length) && d?.content) {
        finals.push(d.content);
        finalIndex = index;
      }
    }
    if (event.type === 'tool.execution_start') {
      if (!d || typeof d.toolCallId !== 'string' || starts.has(d.toolCallId) ||
          !allowedTools.includes(d.toolName) || requests.get(d.toolCallId) !== d.toolName) fail('uncorrelated tool start');
      if (d.toolName.startsWith('mcpscripts-') &&
          (d.mcpServerName !== 'mcpscripts' || `mcpscripts-${d.mcpToolName}` !== d.toolName)) fail('native tool identity mismatch');
      starts.set(d.toolCallId, d);
    }
    if (event.type === 'tool.execution_complete') {
      if (!starts.has(d?.toolCallId) || completed.has(d.toolCallId)) fail('uncorrelated tool completion');
      completed.add(d.toolCallId);
      calls.push({ name: starts.get(d.toolCallId).toolName, success: d.success === true });
    }
    index++;
  }
  if (requests.size !== starts.size || starts.size !== completed.size) fail('unfinished tool request');
  return { terminal, calls, finals, finalIndex, toolIndex };
}

export function validateJudgment(transcript, scopeId, candidateDigest) {
  if (transcript.finals.length !== 1 || transcript.finalIndex < transcript.toolIndex) fail('exactly one final reviewer judgment required');
  let value;
  try { value = JSON.parse(transcript.finals[0]); } catch { fail('reviewer judgment is not application JSON'); }
  if (!value || !isDeepStrictEqual(Object.keys(value).sort(),
    ['version', 'scopeId', 'candidateDigest', 'status', 'findings'].sort()) ||
      value.version !== 1 || value.scopeId !== scopeId || value.candidateDigest !== candidateDigest ||
      !['PASS', 'FIXABLE', 'BLOCKED', 'INVALID_INPUT'].includes(value.status) ||
      !Array.isArray(value.findings) || value.findings.length > 100 ||
      value.findings.some(x => typeof x !== 'string' || x.length > 2000) ||
      (value.status === 'PASS' && value.findings.length)) fail('invalid or unbound reviewer judgment');
  return value;
}

// Diagnostics only: this application judgment never substitutes for completion.
function reviewArtifact(judgment, sessionId) {
  const perFindingBytes = Math.floor(60000 / Math.max(1, judgment.findings.length));
  let truncatedFindings = 0;
  const findings = judgment.findings.map(finding => {
    if (Buffer.byteLength(JSON.stringify(finding)) <= perFindingBytes) return finding;
    truncatedFindings++;
    let prefix = '';
    for (const character of finding) {
      if (Buffer.byteLength(JSON.stringify(prefix + character + '…')) > perFindingBytes) break;
      prefix += character;
    }
    return prefix + '…';
  });
  const artifact = { version: 1, kind: 'localization.review',
    scopeId: judgment.scopeId, candidateDigest: judgment.candidateDigest,
    reviewerSessionDigest: hash(sessionId), status: judgment.status, findings,
    truncation: { truncated: truncatedFindings > 0, truncatedFindings,
      originalFindings: judgment.findings.length, retainedFindings: findings.length, omittedFindings: 0,
      originalFindingsUtf8Bytes: Buffer.byteLength(JSON.stringify(judgment.findings)),
      retainedFindingsUtf8Bytes: Buffer.byteLength(JSON.stringify(findings)) } };
  const serialized = JSON.stringify(artifact);
  if (Buffer.byteLength(serialized) > MAX_REVIEW_BYTES) fail('review artifact exceeds bound');
  return serialized;
}

export function verifyCheckedCandidate(scope) {
  const receipt = json(join(scope.directory, 'latest-check.json'));
  if (receipt.version !== 1 || receipt.kind !== 'localization.checks' || receipt.scopeId !== scope.scopeId ||
      !digest(receipt.snapshotDigest) || !digest(receipt.artifactSha256) || receipt.exitCode !== 0 ||
      receipt.status !== (scope.pairs.some(x => x.repair && x.keys.length) ? 'PASS' : 'NOT_APPLICABLE')) fail('invalid native checker receipt');
  const artifact = protectedFile(receipt.artifact, scope.root);
  if (!inside(scope.directory, artifact) || hash(readFileSync(artifact)) !== receipt.artifactSha256) fail('native artifact hash mismatch');
  const checked = json(artifact), snapshot = checked.snapshot;
  if (checked.scopeId !== scope.scopeId || checked.status !== receipt.status ||
      snapshot?.scopeId !== scope.scopeId || snapshot.digest !== receipt.snapshotDigest) fail('native check identity mismatch');
  if (scope.resources.length && (checked.exitCode !== 0 || checked.native?.version !== 1 ||
      checked.native.scopeId !== scope.scopeId || checked.native.status !== 'PASS' || checked.native.exitCode !== 0 ||
      !Array.isArray(checked.native.executions) || !checked.native.executions.length ||
      checked.native.executions.some(x => x.bundle?.status !== 'PASS' || x.bundle.exitCode !== 0))) fail('missing successful native executions');
  const paths = [...new Set([...Object.keys(scope.records), ...scope.pairs.map(x => x.target)])].sort();
  if (!snapshot.files || !isDeepStrictEqual(Object.keys(snapshot.files).sort(), paths)) fail('native snapshot coverage mismatch');
  for (const path of paths) {
    const full = resolve(scope.root, path);
    if (isAbsolute(path) || !inside(scope.root, full) || full === scope.root || relative(scope.root, full).startsWith('..')) fail('invalid resource path');
    const actual = existsSync(full) ? hash(readFileSync(regular(full))) : null;
    if (actual !== snapshot.files[path]) fail('candidate differs from checked snapshot');
  }
  return { candidateDigest: snapshot.digest, artifactSha256: receipt.artifactSha256 };
}

export function verifyFinalizedCandidate(scope, checked) {
  const receipt = json(join(scope.directory, 'latest-check.json'));
  const snapshot = json(receipt.artifact).snapshot;
  const changedPaths = Object.keys(snapshot.files).filter(path =>
    snapshot.files[path] !== (scope.records[path]?.head ?? null)).sort();
  const path = join(scope.directory, 'finalization.json');
  if (!changedPaths.length && !existsSync(path)) return {};
  const finalization = json(path);
  if (finalization.version !== 1 || finalization.kind !== 'localization.finalization' ||
      finalization.scopeId !== scope.scopeId || finalization.candidateDigest !== checked.candidateDigest ||
      finalization.headSha !== scope.headSha || finalization.branch !== scope.headRef ||
      !/^[a-f0-9]{40}$/.test(finalization.commitSha ?? '') ||
      finalization.outcome !== (changedPaths.length ? 'push' : 'noop') ||
      finalization.parentSha !== (changedPaths.length ? scope.headSha : null) ||
      !isDeepStrictEqual(finalization.changedPaths, changedPaths)) fail('invalid native commit finalization');
  const environment = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.toUpperCase().startsWith('GIT_')));
  const git = args => {
    const result = spawnSync('git', ['--no-pager', '--no-replace-objects',
      '-c', `safe.directory=${scope.root}`, ...args], { cwd: scope.root, env: environment,
      encoding: 'utf8', shell: false, timeout: 10000, maxBuffer: 8192 });
    if (result.error || result.status !== 0) fail('cannot verify finalized Git identity');
    return result.stdout.trim();
  };
  if (git(['rev-parse', '--verify', 'HEAD']) !== finalization.commitSha ||
      git(['symbolic-ref', '--quiet', 'HEAD']) !== `refs/heads/${scope.headRef}`) fail('finalized Git identity changed');
  return { commitSha: finalization.commitSha, branch: finalization.branch };
}

export async function runCli(binary, argv, options) {
  return await new Promise((accept, reject) => {
    const child = spawn(binary, argv, { ...options, shell: false, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '', bytes = 0, failure;
    const stop = message => { failure ??= new Error(message); child.kill('SIGKILL'); };
    const timer = setTimeout(() => stop('localization driver: shared deadline exceeded'), options.timeout);
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', chunk => {
      bytes += Buffer.byteLength(chunk);
      if (bytes > MAX_OUTPUT) stop('localization driver: stdout bound exceeded');
      else stdout += chunk;
    });
    child.stderr.on('data', chunk => {
      bytes += chunk.length;
      if (bytes > MAX_OUTPUT) stop('localization driver: output bound exceeded');
    });
    child.on('error', error => { clearTimeout(timer); reject(error); });
    child.on('close', (code, signal) => {
      clearTimeout(timer);
      if (failure || code !== 0 || signal) reject(failure ?? new Error('localization driver: CLI process failed'));
      else accept(stdout);
    });
  });
}

// timeoutMs is the remaining AWF wall-clock budget, not a second model budget.
export async function runLocalizationDriver({ binary, argv = [], environment = process.env,
  completionPath = COMPLETION, invoke = runCli, timeoutMs = Number(environment.LOCALIZATION_TIMEOUT_MS) }) {
  rmSync(completionPath, { force: true });
  const reviewPath = join(dirname(completionPath), 'localization-review.json');
  rmSync(reviewPath, { force: true });
  if (!Number.isSafeInteger(timeoutMs) || timeoutMs <= 0) fail('remaining AWF timeout required');
  const deadline = Date.now() + timeoutMs;
  const scopePath = regular(environment.LOCALIZATION_NATIVE_CONFIG);
  const scope = json(scopePath);
  if (scope.version !== 1 || !digest(scope.scopeId) || !isAbsolute(scope.root ?? '') ||
      !isAbsolute(scope.directory ?? '') || !scope.records || !Array.isArray(scope.pairs) ||
      !Array.isArray(scope.resources) || !/^[a-f0-9]{40,64}$/.test(scope.baseSha ?? '') ||
      !/^[a-f0-9]{40,64}$/.test(scope.headSha ?? '')) fail('invalid protected native scope');
  protectedFile(scopePath, scope.root);
  protectedFile(binary, scope.root);
  protectedFile(fileURLToPath(import.meta.url), scope.root);
  const profiles = {};
  for (const phase of ['primary', 'reviewer']) {
    profiles[phase] = readFileSync(protectedFile(join(environment.LOCALIZATION_PROFILE_DIR,
      `ghaw-localization-${phase}.agent.md`), scope.root));
  }
  const transportPath = environment.GH_AW_MCP_CONFIG;
  const transport = transportPath ? readFileSync(protectedFile(transportPath, scope.root)) : undefined;
  const latest = join(scope.directory, 'latest-check.json');
  if (existsSync(latest)) fail('native scope must be fresh before primary execution');
  const results = [];
  const phaseRun = async (phase, prompt = '') => {
    const home = mkdtempSync(join(dirname(completionPath), `localization-${phase}-`));
    const config = join(home, '.copilot');
    mkdirSync(join(config, 'agents'), { recursive: true, mode: 0o700 });
    writeFileSync(join(config, 'agents', `ghaw-localization-${phase}.agent.md`), profiles[phase], { flag: 'wx' });
    if (phase === 'primary' && transport) writeFileSync(join(config, 'mcp-config.json'), transport, { flag: 'wx' });
    const env = { ...environment, HOME: home, USERPROFILE: home, COPILOT_HOME: config,
      XDG_CONFIG_HOME: home, XDG_STATE_HOME: home, GH_CONFIG_DIR: home, COPILOT_AUTO_UPDATE: 'false' };
    if (phase === 'primary' && transport) env.GH_AW_MCP_CONFIG = join(config, 'mcp-config.json');
    else delete env.GH_AW_MCP_CONFIG;
    const remaining = deadline - Date.now();
    if (remaining <= 0) fail('shared deadline exceeded');
    const output = await invoke(binary, buildPhaseArguments(argv, phase, prompt),
      { cwd: scope.root, env, timeout: remaining });
    const parsed = parseTranscript(output, phase === 'primary' ? PRIMARY_TOOLS : READ_TOOLS);
    results.push(parsed.terminal);
    return parsed;
  };
  const primary = await phaseRun('primary');
  const operations = primary.calls.filter(x => ['mcpscripts-patch_localized_keys', 'mcpscripts-check_localization'].includes(x.name));
  if (operations.at(-1)?.name !== 'mcpscripts-check_localization' || !operations.at(-1).success) fail('final native check required');
  const checked = verifyCheckedCandidate(scope);
  const finalized = verifyFinalizedCandidate(scope, checked);
  const reviewer = await phaseRun('reviewer', `Independently review every scoped localization candidate using only view, grep, glob.
Read trusted skill ${join(dirname(scope.directory), 'SKILL.md')}, scope ${scopePath}, its original.patch and source/target files. Reuse protected checker receipt ${latest}.
Assess actual target-language quality, terminology, locks, scope coverage, and deletion cleanup. Do not repair or publish.
Return exactly one JSON object with ONLY these keys:
{"version":1,"scopeId":"${scope.scopeId}","candidateDigest":"${checked.candidateDigest}","status":"PASS|FIXABLE|BLOCKED|INVALID_INPUT","findings":[]}
Use bounded string findings (at most 100, each 2000 characters). PASS requires no findings. This is a declared application judgment, not a vendor attestation.`);
  const judgment = validateJudgment(reviewer, scope.scopeId, checked.candidateDigest);
  if (!isDeepStrictEqual(checked, verifyCheckedCandidate(scope)) ||
      !isDeepStrictEqual(finalized, verifyFinalizedCandidate(scope, checked))) fail('independent review did not approve unchanged candidate');
  writeFileSync(reviewPath, reviewArtifact(judgment, reviewer.terminal.sessionId), { flag: 'wx', mode: 0o600 });
  if (judgment.status !== 'PASS') fail('independent review did not approve unchanged candidate');
  const completion = { version: 1, kind: 'localization.completion', scopeId: scope.scopeId, ...checked, ...finalized,
    checkerStatus: scope.pairs.some(x => x.repair && x.keys.length) ? 'PASS' : 'NOT_APPLICABLE', reviewerStatus: judgment.status,
    reviewerSessionDigest: hash(reviewer.terminal.sessionId) };
  writeFileSync(completionPath, JSON.stringify(completion), { flag: 'wx', mode: 0o600 });
  const usage = {};
  for (const result of results) for (const [key, value] of Object.entries(result.usage ?? {})) {
    if (['premiumRequests', 'totalApiDurationMs', 'sessionDurationMs', 'inputTokens', 'outputTokens', 'totalTokens',
      'input_tokens', 'output_tokens', 'total_tokens'].includes(key) &&
      typeof value === 'number' && Number.isFinite(value) && value >= 0) usage[key] = (usage[key] ?? 0) + value;
  }
  return `${JSON.stringify({ type: 'assistant.message', data: { toolRequests: [], content: JSON.stringify(completion) } })}\n${
    JSON.stringify({ type: 'result', exitCode: 0, sessionId: hash(results.map(x => x.sessionId).join(':')), usage })}\n`;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (process.argv.includes('--help')) {
    console.log('Usage: node localization_driver.mjs <protected-copilot-binary> <compiler arguments...>\nRequired env: LOCALIZATION_NATIVE_CONFIG, LOCALIZATION_PROFILE_DIR, LOCALIZATION_TIMEOUT_MS. Optional: GH_AW_MCP_CONFIG (generated primary transport). Host must require /tmp/gh-aw/localization-completion.json and its candidate digest after the harness. Sibling localization-review.json is a bounded application judgment for diagnostics only, never authorization or completion.');
  } else {
    runLocalizationDriver({ binary: process.argv[2], argv: process.argv.slice(3) })
      .then(output => process.stdout.write(output))
      .catch(() => { console.error('localization driver: validation or runtime failure; no completion. Inspect localization-independent-review artifact when present.'); process.exitCode = 1; });
  }
}

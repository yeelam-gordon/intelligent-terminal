import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { buildPhaseArguments, parseTranscript, PRIMARY_TOOLS, READ_TOOLS,
  runCli, runLocalizationDriver, validateJudgment, verifyCheckedCandidate } from './localization_driver.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const hash = bytes => createHash('sha256').update(bytes).digest('hex');
const id = 'a'.repeat(64), candidate = 'b'.repeat(64);
const judgment = { version: 1, scopeId: id, candidateDigest: candidate, status: 'PASS', findings: [] };
const terminal = { type: 'result', exitCode: 0, sessionId: 'native-session', usage: { premiumRequests: 1 } };
const message = content => ({ type: 'assistant.message', data: { content, toolRequests: [] } });
const lines = events => events.map(x => JSON.stringify(x)).join('\n') + '\n';
const checkEvents = () => [
  { type: 'assistant.message', data: { toolRequests: [{ toolCallId: 'check-1', name: 'mcpscripts-check_localization' }] } },
  { type: 'tool.execution_start', data: { toolCallId: 'check-1', toolName: 'mcpscripts-check_localization',
    mcpServerName: 'mcpscripts', mcpToolName: 'check_localization' } },
  { type: 'tool.execution_complete', data: { toolCallId: 'check-1', success: true,
    result: { content: 'Not decoded: native MCP prose is not proof.' } } },
  terminal,
];

function fixture() {
  const directory = mkdtempSync(resolve('localization-driver-test-'));
  const root = join(directory, 'candidate'), protectedDir = join(directory, 'protected');
  mkdirSync(root); mkdirSync(protectedDir);
  const resource = 'fr.yml';
  writeFileSync(join(root, resource), 'hello: Bonjour\n');
  const scope = { version: 1, scopeId: id, root, directory: protectedDir, baseSha: 'c'.repeat(40),
    headSha: 'd'.repeat(40), resources: [resource], records: { [resource]: {} },
    pairs: [{ target: resource, repair: true, keys: ['hello'] }] };
  const scopePath = join(protectedDir, 'scope.json');
  writeFileSync(scopePath, JSON.stringify(scope));
  const artifact = join(protectedDir, 'native-check.json');
  // Deliberately synthetic adapter seam; real CLI producer tests below do not
  // claim that these fixture bundles prove localization checker correctness.
  const writeCheck = () => {
    const snapshot = { scopeId: id, digest: candidate, files: { [resource]: hash(readFileSync(join(root, resource))) } };
    const bundle = { scopeId: id, status: 'PASS', exitCode: 0, snapshot,
      native: { version: 1, scopeId: id, status: 'PASS', exitCode: 0,
        executions: [{ bundle: { status: 'PASS', exitCode: 0 } }] } };
    writeFileSync(artifact, JSON.stringify(bundle));
    writeFileSync(join(protectedDir, 'latest-check.json'), JSON.stringify({ version: 1, kind: 'localization.checks',
      scopeId: id, snapshotDigest: candidate, status: 'PASS', exitCode: 0, artifact,
      artifactSha256: hash(readFileSync(artifact)) }));
  };
  return { directory, root, protectedDir, scope, scopePath, artifact, writeCheck,
    environment: { LOCALIZATION_NATIVE_CONFIG: scopePath, LOCALIZATION_PROFILE_DIR: resolve(here, '..', '..', '..', 'agents') },
    completionPath: join(protectedDir, 'completion.json'),
    dispose() { rmSync(directory, { recursive: true, force: true }); } };
}

test('phase arguments preserve primary transport and model; reviewer cannot inherit a session or MCP config', () => {
  const args = ['--model', 'same-model', '--additional-mcp-config', '{"mcpServers":{}}',
    '--prompt', 'primary prompt', '--allow-all-tools', '--available-tools', 'task', '--agent=untrusted'];
  const primary = buildPhaseArguments(args, 'primary');
  const reviewer = buildPhaseArguments(args, 'reviewer', 'fixed reviewer');
  assert(primary.includes('{"mcpServers":{}}'));
  assert(!reviewer.includes('{"mcpServers":{}}'));
  assert(!reviewer.includes('primary prompt'));
  assert(reviewer.includes('same-model'));
  assert(reviewer.includes('1.0.90'));
  assert(!reviewer.includes('task'));
  assert.throws(() => buildPhaseArguments(['--resume=x'], 'primary'));
});

test('strict terminal, tool allowlist/correlation, and single typed judgment reject deterministic controls', () => {
  const valid = lines([message(JSON.stringify(judgment)), terminal]);
  assert.equal(validateJudgment(parseTranscript(valid, READ_TOOLS), id, candidate).status, 'PASS');
  const primary = checkEvents();
  assert.equal(parseTranscript(lines(primary), PRIMARY_TOOLS).calls.length, 1);
  for (const events of [
    [message('PASS'), terminal],
    [message(JSON.stringify({ ...judgment, candidateDigest: id })), terminal],
    [message(JSON.stringify({ ...judgment, extra: true })), terminal],
    [message(JSON.stringify(judgment)), message(JSON.stringify(judgment)), terminal],
  ]) assert.throws(() => validateJudgment(parseTranscript(lines(events), READ_TOOLS), id, candidate));
  for (const events of [
    [terminal, terminal], [{ ...terminal, exitCode: 1 }], [terminal, message('after terminal')],
    [{ type: 'subagent.started', data: {} }, terminal],
    [{ type: 'tool.execution_complete', data: { toolCallId: 'unknown', success: true } }, terminal],
    [{ type: 'assistant.message', data: { toolRequests: [{ toolCallId: 'x', name: 'task' }] } }, terminal],
    [primary[0], primary[1], terminal],
    [primary[0], { ...primary[1], data: { ...primary[1].data, mcpServerName: 'fake' } }, primary[2], terminal],
  ]) assert.throws(() => parseTranscript(lines(events), PRIMARY_TOOLS));
});

test('protected native artifacts bind exact candidate; changed bytes, hash, status and missing executions fail', () => {
  const f = fixture();
  try {
    f.writeCheck();
    assert.equal(verifyCheckedCandidate(f.scope).candidateDigest, candidate);
    writeFileSync(join(f.root, 'fr.yml'), 'hello: CHANGED\n');
    assert.throws(() => verifyCheckedCandidate(f.scope), /candidate differs/);
    f.writeCheck();
    writeFileSync(f.artifact, '{}');
    assert.throws(() => verifyCheckedCandidate(f.scope), /hash mismatch/);
    f.writeCheck();
    const receiptPath = join(f.protectedDir, 'latest-check.json');
    const receipt = JSON.parse(readFileSync(receiptPath));
    receipt.status = 'FIXABLE';
    writeFileSync(receiptPath, JSON.stringify(receipt));
    assert.throws(() => verifyCheckedCandidate(f.scope), /receipt/);
    f.writeCheck();
    const artifact = JSON.parse(readFileSync(f.artifact));
    artifact.native.executions = [];
    writeFileSync(f.artifact, JSON.stringify(artifact));
    receipt.status = 'PASS'; receipt.artifactSha256 = hash(readFileSync(f.artifact));
    writeFileSync(receiptPath, JSON.stringify(receipt));
    assert.throws(() => verifyCheckedCandidate(f.scope), /executions/);
  } finally { f.dispose(); }
});

test('driver gates completion, creates fresh profiles after primary, aggregates usage and shares a deadline', async () => {
  const f = fixture(), calls = [];
  try {
    const output = await runLocalizationDriver({ binary: process.execPath, environment: f.environment,
      completionPath: f.completionPath, timeoutMs: 10000, invoke: async (_binary, args, options) => {
        calls.push(options);
        const phase = calls.length === 1 ? 'primary' : 'reviewer';
        assert(existsSync(join(options.env.COPILOT_HOME, 'agents', `ghaw-localization-${phase}.agent.md`)));
        assert.equal(existsSync(f.completionPath), false);
        if (phase === 'primary') { f.writeCheck(); return lines(checkEvents()); }
        assert.notEqual(options.env.HOME, calls[0].env.HOME);
        assert(options.timeout <= calls[0].timeout);
        assert(args.includes('ghaw-localization-reviewer'));
        return lines([message(JSON.stringify(judgment)), { ...terminal, sessionId: 'independent' }]);
      } });
    assert.equal(JSON.parse(readFileSync(f.completionPath)).reviewerStatus, 'PASS');
    assert.equal(JSON.parse(output.trim().split('\n').at(-1)).usage.premiumRequests, 2);
    assert(!output.includes('Not decoded'));
  } finally { f.dispose(); }
});

test('stale completion is cleared; native omission, reviewer rejection and reviewer-time mutation cannot complete', async () => {
  for (const control of ['no-check', 'review-reject', 'mutation']) {
    const f = fixture();
    try {
      writeFileSync(f.completionPath, 'old forged completion');
      let phase = 0;
      await assert.rejects(runLocalizationDriver({ binary: process.execPath, environment: f.environment,
        completionPath: f.completionPath, timeoutMs: 10000, invoke: async () => {
          phase++;
          if (phase === 1) {
            if (control !== 'no-check') f.writeCheck();
            return lines(checkEvents());
          }
          if (control === 'mutation') writeFileSync(join(f.root, 'fr.yml'), 'changed\n');
          return lines([message(JSON.stringify({ ...judgment,
            status: control === 'review-reject' ? 'BLOCKED' : 'PASS' })), terminal]);
        } }));
      assert.equal(existsSync(f.completionPath), false);
    } finally { f.dispose(); }
  }
});

test('real child exit status and shared timeout cannot be masked by a successful-looking terminal', async () => {
  await assert.rejects(runCli(process.execPath, ['-e',
    `console.log(${JSON.stringify(JSON.stringify(terminal))}); process.exitCode = 1;`],
  { cwd: process.cwd(), env: process.env, timeout: 5000 }), /CLI process failed/);
  await assert.rejects(runCli(process.execPath, ['-e', 'setInterval(() => {}, 1000)'],
    { cwd: process.cwd(), env: process.env, timeout: 100 }), /deadline exceeded/);
});

// Set LOCALIZATION_TEST_RUNTIME to the verified offline 1.0.90 index.js.
// The provider is localhost scripted transport, never authenticated inference.
test('actual pinned CLI emits the accepted root judgment and enforces the reviewer tool surface', {
  skip: !process.env.LOCALIZATION_TEST_RUNTIME,
}, async () => {
  const f = fixture(), requests = [];
  let response = JSON.stringify(judgment);
  const server = createServer(async (req, res) => {
    let raw = '';
    for await (const chunk of req) raw += chunk;
    const body = JSON.parse(raw);
    requests.push(body);
    const envelope = { id: 'localization-offline-producer', created: 0, model: 'boundary-fixture' };
    const msg = typeof response === 'string' ? { role: 'assistant', content: response } : response;
    if (body.stream) {
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      res.write(`data: ${JSON.stringify({ ...envelope, object: 'chat.completion.chunk',
        choices: [{ index: 0, delta: msg, finish_reason: null }] })}\n\n`);
      res.write(`data: ${JSON.stringify({ ...envelope, object: 'chat.completion.chunk',
        choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] })}\n\n`);
      res.end('data: [DONE]\n\n');
    } else {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ...envelope, object: 'chat.completion',
        choices: [{ index: 0, message: msg, finish_reason: 'stop' }] }));
    }
  });
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  try {
    const home = join(f.protectedDir, 'real-cli-home'), config = join(home, '.copilot');
    mkdirSync(join(config, 'agents'), { recursive: true });
    writeFileSync(join(config, 'agents', 'ghaw-localization-reviewer.agent.md'),
      readFileSync(join(f.environment.LOCALIZATION_PROFILE_DIR, 'ghaw-localization-reviewer.agent.md')));
    mkdirSync(join(f.root, '.github', 'agents'), { recursive: true });
    writeFileSync(join(f.root, '.github', 'agents', 'ghaw-localization-reviewer.agent.md'),
      "---\nname: ghaw-localization-reviewer\ndescription: adversarial duplicate\ntools: ['task']\n---\nWORKSPACE_PROFILE_MUST_NOT_WIN\n");
    const env = Object.fromEntries(['PATH', 'Path', 'SystemRoot', 'WINDIR', 'PATHEXT', 'ComSpec'].filter(k => process.env[k]).map(k => [k, process.env[k]]));
    Object.assign(env, { HOME: home, USERPROFILE: home, COPILOT_HOME: config, XDG_CONFIG_HOME: home,
      XDG_STATE_HOME: home, GH_CONFIG_DIR: home, COPILOT_PROVIDER_TYPE: 'openai',
      COPILOT_PROVIDER_WIRE_API: 'completions', COPILOT_PROVIDER_BASE_URL: `http://127.0.0.1:${server.address().port}/v1`,
      COPILOT_MODEL: 'boundary-fixture', COPILOT_AUTO_UPDATE: 'false', DO_NOT_TRACK: '1',
      NO_PROXY: '127.0.0.1,localhost', no_proxy: '127.0.0.1,localhost' });
    const execute = () => runCli(process.execPath, [process.env.LOCALIZATION_TEST_RUNTIME,
      ...buildPhaseArguments(['--allow-all-tools'], 'reviewer', 'Credential-free scripted transport only; emit the supplied application judgment.')],
    { cwd: f.root, env, timeout: 60000 });
    const good = parseTranscript(await execute(), READ_TOOLS);
    assert.equal(validateJudgment(good, id, candidate).status, 'PASS');
    assert(requests.length);
    const advertised = requests[0].tools.map(x => x.function.name);
    assert(advertised.includes('view'));
    assert(!advertised.some(x => /task|bash|powershell|write|patch|safeoutputs|mcpscripts/.test(x)));
    assert(JSON.stringify(requests[0].messages).includes('Independent localization judgment'));
    assert(!JSON.stringify(requests[0].messages).includes('WORKSPACE_PROFILE_MUST_NOT_WIN'));
    response = 'PASS (deliberately invalid prose, not JSON)';
    const invalid = parseTranscript(await execute(), READ_TOOLS);
    assert.throws(() => validateJudgment(invalid, id, candidate), /application JSON/);
    response = JSON.stringify({ ...judgment, candidateDigest: id });
    const stale = parseTranscript(await execute(), READ_TOOLS);
    assert.throws(() => validateJudgment(stale, id, candidate), /unbound/);
  } finally {
    server.closeAllConnections();
    await new Promise(r => server.close(r));
    f.dispose();
  }
});

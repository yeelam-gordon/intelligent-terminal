import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { createServer } from 'node:http';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { runCli, runLocalizationDriver, parseTranscript, PRIMARY_TOOLS, READ_TOOLS,
  validateJudgment, verifyCheckedCandidate } from './localization_driver.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const repository = resolve(here, '..', '..', '..', '..');
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const load = path => JSON.parse(readFileSync(path, 'utf8'));
const runtimeInput = process.env.LOCALIZATION_TEST_RUNTIME;
const pins = {
  schema: 'c1b43f27c015b87bbb74072c6591227e860d6b1862aed9edecfe5aacd29a16c3',
  wrapper: '4024a75c37693740f8456e32ce5b5ba0f556a79c35bc49165646554be2540b51',
};

test('real Git -> native Prepare -> pinned gh-aw envelope -> released primary -> production driver -> separate reviewer', {
  skip: !runtimeInput, timeout: 240000,
}, async () => {
  const runtime = resolve(runtimeInput, runtimeInput.endsWith('.js') ? '' : 'index.js');
  const runtimeRoot = dirname(runtime);
  const wrapper = resolve(process.env.LOCALIZATION_TEST_GHAW_WRAPPER ??
    join(runtimeRoot, '..', '..', 'mcp_handler_process.cjs'));
  assert.equal(load(join(runtimeRoot, 'package.json')).version, '1.0.90');
  assert.equal(sha(readFileSync(join(runtimeRoot, 'schemas', 'session-events.schema.json'))), pins.schema);
  assert.equal(sha(readFileSync(wrapper)), pins.wrapper);
  const generated = join(repository, 'Generated Files', 'localization-producer');
  mkdirSync(generated, { recursive: true });
  const directory = mkdtempSync(join(generated, 'chain-'));
  const root = join(directory, 'candidate'), host = join(directory, 'host'), state = join(host, 'state');
  mkdirSync(join(root, 'tools', 'wta', 'locales'), { recursive: true });
  mkdirSync(host);
  const target = 'tools/wta/locales/fr-FR.yml', source = 'tools/wta/locales/en-US.yml';
  const git = (...args) => {
    const result = spawnSync('git', ['--no-pager', ...args], { cwd: root, encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    return result.stdout.trim();
  };
  git('init', '--quiet'); git('config', 'user.name', 'Local producer fixture');
  git('config', 'user.email', 'localization-producer@example.invalid');
  git('config', 'core.autocrlf', 'false');
  writeFileSync(join(root, source), 'hello: Hello %{name}\n');
  writeFileSync(join(root, target), 'hello: Bonjour %{name}\n');
  git('add', '.'); git('commit', '--quiet', '-m', 'English and French baseline');
  const base = git('rev-parse', 'HEAD');
  writeFileSync(join(root, source), 'hello: Welcome %{name}\n');
  // Deliberate real placeholder mismatch in the immutable authored patch.
  writeFileSync(join(root, target), 'hello: Bienvenue\n');
  git('add', '.'); git('commit', '--quiet', '-m', 'Change welcome text');
  const head = git('rev-parse', 'HEAD');
  const prepared = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File',
    join(here, 'localization_native.ps1'), '-Action', 'Prepare', '-Repository', root,
    '-Base', base, '-Head', head, '-PrivateDirectory', state], { encoding: 'utf8', timeout: 60000 });
  assert.equal(prepared.status, 0, prepared.stderr);
  const scopePath = join(state, 'scope.json'), scope = load(scopePath);
  assert.equal(scope.baseSha, base); assert.equal(scope.headSha, head);
  assert.deepEqual(scope.pairs[0].keys, ['hello']);
  const requests = [], transcripts = [], phaseHomes = [];
  let phase, providerFailure, reviewMode = 'valid', primaryStep = 0, reviewerStep = 0;
  const advertised = (body, name) => {
    const tool = body.tools.find(t => t.function.name === name);
    assert(tool, `${name} absent; advertised: ${body.tools.map(t => t.function.name)}`);
    return tool.function.name;
  };
  const toolReply = (body, name, args) => {
    const selected = advertised(body, name);
    const schema = body.tools.find(t => t.function.name === selected).function.parameters;
    for (const key of Object.keys(args)) assert(Object.hasOwn(schema.properties, key), `${selected}: unadvertised argument ${key}`);
    for (const key of schema.required ?? []) assert(Object.hasOwn(args, key), `${selected}: missing argument ${key}`);
    return { role: 'assistant', content: null, tool_calls: [{
      id: `native-${requests.length}`, type: 'function',
      function: { name: selected, arguments: JSON.stringify(args) },
    }] };
  };
  const server = createServer(async (req, res) => {
    try {
      assert.equal(req.headers.authorization, undefined, 'Provider must be credential-free');
      let raw = ''; for await (const chunk of req) raw += chunk;
      const body = JSON.parse(raw);
      requests.push({ phase, body });
      const names = body.tools.map(t => t.function.name);
      assert(!names.some(n => /^(task|bash|powershell|write|apply_patch|create_file)$/.test(n)));
      let msg;
      if (phase === 'primary') {
        const step = primaryStep++;
        if (step === 0) msg = toolReply(body, 'view', { path: join(state, 'original.patch') });
        else if (step === 1) msg = toolReply(body, 'mcpscripts-check_localization', {});
        else if (step === 2) {
          const before = load(join(state, 'latest-check.json'));
          assert.equal(before.status, 'FIXABLE');
          const artifact = load(before.artifact);
          assert(artifact.native.executions.some(x => x.bundle.check === 'Test-PlaceholderParity' && x.bundle.status === 'FIXABLE'));
          msg = toolReply(body, 'mcpscripts-patch_localized_keys', { path: target,
            expected_digest: sha(readFileSync(join(root, target))),
            edits_json: JSON.stringify([{ key: 'hello', value: 'Bienvenue %{name}' }]) });
        } else if (step === 3) msg = toolReply(body, 'mcpscripts-write_localization_summary',
          { markdown: '# Local native producer\nFrench welcome repaired; real placeholder parity rerun follows.\n' });
        else if (step === 4) msg = toolReply(body, 'safeoutputs-noop', {});
        else if (step === 5) msg = toolReply(body, 'mcpscripts-check_localization', {});
        else msg = { role: 'assistant', content: 'Native repair completed. This prose is not authorization.' };
      } else {
        assert(!names.some(n => /mcpscripts|safeoutputs|task|powershell|patch/.test(n)));
        const reads = reviewMode === 'valid' ? [scopePath, join(state, 'original.patch'),
          join(root, source), join(root, target), join(state, 'latest-check.json')] : [join(root, target)];
        if (reviewerStep < reads.length) msg = toolReply(body, 'view', { path: reads[reviewerStep++] });
        else {
          assert(body.messages.some(m => m.role === 'tool' && JSON.stringify(m.content).includes('Bienvenue')),
            'Reviewer must receive actual French file bytes through its readonly tool');
          const checked = verifyCheckedCandidate(scope);
          const value = { version: 1, scopeId: scope.scopeId, candidateDigest: checked.candidateDigest,
            status: 'PASS', findings: [] };
          if (reviewMode === 'wrong-scope') value.scopeId = '0'.repeat(64);
          if (reviewMode === 'wrong-digest') value.candidateDigest = '0'.repeat(64);
          msg = { role: 'assistant', content: reviewMode === 'prose' ? 'PASS: checks and independent review succeeded'
            : reviewMode === 'bad-json' ? '{"status":' : JSON.stringify(value) };
        }
      }
      const envelope = { id: 'localization-native-producer', created: 0, model: 'boundary-fixture' };
      if (body.stream) {
        res.writeHead(200, { 'content-type': 'text/event-stream' });
        const delta = msg.tool_calls ? { ...msg, tool_calls: msg.tool_calls.map((c, index) => ({ index, ...c })) } : msg;
        res.write(`data: ${JSON.stringify({ ...envelope, object: 'chat.completion.chunk',
          choices: [{ index: 0, delta, finish_reason: null }] })}\n\n`);
        res.write(`data: ${JSON.stringify({ ...envelope, object: 'chat.completion.chunk',
          choices: [{ index: 0, delta: {}, finish_reason: msg.tool_calls ? 'tool_calls' : 'stop' }] })}\n\n`);
        res.end('data: [DONE]\n\n');
      } else {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ ...envelope, object: 'chat.completion',
          choices: [{ index: 0, message: msg, finish_reason: msg.tool_calls ? 'tool_calls' : 'stop' }] }));
      }
    } catch (error) {
      providerFailure ??= error;
      res.writeHead(500); res.end(JSON.stringify({ error: { message: error.stack } }));
    }
  });
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  const env = Object.fromEntries(['PATH', 'Path', 'SystemRoot', 'WINDIR', 'PATHEXT', 'ComSpec']
    .filter(k => process.env[k]).map(k => [k, process.env[k]]));
  const configPath = join(host, 'mcp-config.json'), log = join(host, 'mcp-calls.jsonl');
  const serverConfig = name => ({ type: 'stdio', command: process.execPath,
    args: [join(here, 'localization_producer_mcp.mjs'), name], tools: ['*'],
    env: { LOCALIZATION_NATIVE_CONFIG: scopePath, LOCALIZATION_TEST_GHAW_WRAPPER: wrapper,
      LOCALIZATION_TEST_MCP_LOG: log } });
  writeFileSync(configPath, JSON.stringify({ mcpServers: {
    mcpscripts: serverConfig('mcpscripts'), safeoutputs: serverConfig('safeoutputs'),
  } }));
  Object.assign(env, { LOCALIZATION_NATIVE_CONFIG: scopePath, GH_AW_MCP_CONFIG: configPath,
    LOCALIZATION_PROFILE_DIR: join(repository, '.github', 'agents'),
    COPILOT_PROVIDER_TYPE: 'openai', COPILOT_PROVIDER_WIRE_API: 'completions',
    COPILOT_PROVIDER_BASE_URL: `http://127.0.0.1:${server.address().port}/v1`,
    COPILOT_MODEL: 'boundary-fixture', COPILOT_AUTO_UPDATE: 'false', DO_NOT_TRACK: '1',
    NO_PROXY: '127.0.0.1,localhost', no_proxy: '127.0.0.1,localhost',
    TEMP: host, TMP: host });
  const completionPath = join(host, 'completion.json');
  try {
    const version = await runCli(process.execPath, [runtime, '--version'], { cwd: root, env, timeout: 20000 });
    assert.match(version, /1\.0\.90/);
    const output = await runLocalizationDriver({ binary: process.execPath, environment: env,
      argv: [runtime, '--allow-all-tools', '--prompt', 'Run the bounded native localization repair.'],
      completionPath, timeoutMs: 150000, invoke: async (binary, args, options) => {
        phase = transcripts.length ? 'reviewer' : 'primary';
        phaseHomes.push(options.env.COPILOT_HOME);
        const text = await runCli(binary, args, options);
        transcripts.push(text);
        writeFileSync(join(host, `${phase}.jsonl`), text);
        return text;
      } });
    assert.ifError(providerFailure);
    const completion = load(completionPath);
    assert.equal(completion.reviewerStatus, 'PASS');
    assert.equal(completion.candidateDigest, verifyCheckedCandidate(scope).candidateDigest);
    assert.notEqual(phaseHomes[0], phaseHomes[1]);
    assert(existsSync(join(phaseHomes[0], 'mcp-config.json')));
    assert(!existsSync(join(phaseHomes[1], 'mcp-config.json')));
    const primary = parseTranscript(transcripts[0], PRIMARY_TOOLS);
    assert.deepEqual(primary.calls.filter(x => x.name.startsWith('mcpscripts-')).map(x => x.name), [
      'mcpscripts-check_localization', 'mcpscripts-patch_localized_keys',
      'mcpscripts-write_localization_summary', 'mcpscripts-check_localization',
    ]);
    assert(primary.calls.every(x => x.success));
    const receipt = load(join(state, 'latest-check.json')), artifact = load(receipt.artifact);
    assert.equal(artifact.native.executions.length, 7);
    assert(artifact.native.executions.every(x => x.bundle.status === 'PASS'));
    assert.equal(readFileSync(join(root, target), 'utf8'), 'hello: "Bienvenue %{name}"\n');
    assert.equal(git('diff', '--name-only'), target);
    assert(readFileSync(join(state, 'summary.md'), 'utf8').includes('French welcome'));
    // These negatives are also released CLI output, not hand-authored event fixtures.
    for (reviewMode of ['bad-json', 'wrong-scope', 'wrong-digest', 'prose']) {
      reviewerStep = 0; phase = 'reviewer';
      const { buildPhaseArguments } = await import('./localization_driver.mjs');
      const text = await runCli(process.execPath, [runtime, ...buildPhaseArguments(
        ['--allow-all-tools'], 'reviewer', 'Read the French candidate, then return the supplied bounded application judgment.')],
      { cwd: root, env: { ...env, HOME: dirname(phaseHomes[1]), USERPROFILE: dirname(phaseHomes[1]),
        COPILOT_HOME: phaseHomes[1], GH_AW_MCP_CONFIG: '' }, timeout: 30000 });
      writeFileSync(join(host, `negative-${reviewMode}.jsonl`), text);
      assert.throws(() => validateJudgment(parseTranscript(text, READ_TOOLS),
        scope.scopeId, completion.candidateDigest));
    }
    writeFileSync(join(host, 'driver.jsonl'), output);
    writeFileSync(join(host, 'provider-requests.json'), JSON.stringify(requests, null, 2));
    writeFileSync(join(host, 'proof.json'), JSON.stringify({ runtime: version.trim(), pins, base, head,
      completion, nativeExecutions: artifact.native.executions.length,
      negativeControls: ['bad-json', 'wrong-scope', 'wrong-digest', 'prose'],
      limitations: ['Scripted localhost provider: no paid model reasoning or hosted gateway proof.',
        'Safe-output noop is a local queued-request fixture, never publication.',
        'OS readonly mounts are not emulated; CLI tool surface and artifact binding are exercised.'] }, null, 2));
    console.log(`Native producer proof: ${directory}`);
  } finally {
    writeFileSync(join(host, 'provider-requests.json'), JSON.stringify(requests, null, 2));
    server.closeAllConnections(); await new Promise(r => server.close(r));
  }
});

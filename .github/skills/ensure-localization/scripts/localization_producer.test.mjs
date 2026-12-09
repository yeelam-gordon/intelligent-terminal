import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { createServer } from 'node:http';
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { basename, delimiter, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { runCli, runLocalizationDriver, parseTranscript, PRIMARY_TOOLS, READ_TOOLS,
  validateJudgment, verifyCheckedCandidate } from './localization_driver.mjs';
import { invokeLocalizationTool } from './localization_tools.mjs';
import { compiledLocalizationSteps, assertLocalizationSetupOrder } from './localization_workflow_fixture.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const repository = resolve(here, '..', '..', '..', '..');
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const load = path => JSON.parse(readFileSync(path, 'utf8'));
const runtimeInput = process.env.LOCALIZATION_TEST_RUNTIME;
const actions = process.env.LOCALIZATION_TEST_GHAW_ACTIONS;
const pins = {
  schema: 'c1b43f27c015b87bbb74072c6591227e860d6b1862aed9edecfe5aacd29a16c3',
  wrapper: '4024a75c37693740f8456e32ce5b5ba0f556a79c35bc49165646554be2540b51',
  pushHandler: '9b59060b83de9f1032f8a47fd028d63b619dbb31ec265a014f8ace08facc0f1c',
  saveSetup: 'e97c4a04a1a87f4646adedaaf43feb53d5f0388f7c007d6ddcdd5f79b1aa4c1a',
  restoreSetup: '2db03def920cc82639ce849a5c0297765739a5f37ed1ed9a30156153d629125b',
  restoreAgents: 'afc82926f00dff1738640ef962b27f2139a5b8c04045d179609aa9678d9e6443',
  restoreSkills: 'd5a9cf2e5c0a79b907eae5c0b7afeba37f682488a804c5dd9d654cf212398360',
};

for (const reviewOutcome of ['PASS', 'FIXABLE', 'BLOCKED']) test(`real native checks -> committed push transport -> released reviewer ${reviewOutcome}`, {
  skip: !runtimeInput || !actions, timeout: 240000,
}, async () => {
  const runtime = resolve(runtimeInput, runtimeInput.endsWith('.js') ? '' : 'index.js');
  const runtimeRoot = dirname(runtime);
  const wrapper = resolve(process.env.LOCALIZATION_TEST_GHAW_WRAPPER ??
    join(runtimeRoot, '..', '..', 'mcp_handler_process.cjs'));
  assert.equal(load(join(runtimeRoot, 'package.json')).version, '1.0.90');
  assert.equal(sha(readFileSync(join(runtimeRoot, 'schemas', 'session-events.schema.json'))), pins.schema);
  assert.equal(sha(readFileSync(wrapper)), pins.wrapper);
  assert.equal(sha(readFileSync(join(actions, 'safe_outputs_handlers.cjs'))), pins.pushHandler);
  const generated = join(repository, 'Generated Files', 'localization-producer');
  mkdirSync(generated, { recursive: true });
  const directory = mkdtempSync(join(generated, 'chain-'));
  const root = join(directory, 'candidate'), host = join(directory, 'host');
  const native = join(host, 'gh-aw', 'localization-native'), state = join(native, 'state');
  const compiledYaml = readFileSync(join(repository, '.github/workflows/ensure-localization.lock.yml'), 'utf8');
  const compiledSteps = compiledLocalizationSteps(compiledYaml);
  const compiledOrder = assertLocalizationSetupOrder(compiledSteps);
  const branch = `native-proof-${basename(directory)}`;
  mkdirSync(join(root, 'tools', 'wta', 'locales'), { recursive: true });
  mkdirSync(host);
  const target = 'tools/wta/locales/fr-FR.yml', source = 'tools/wta/locales/en-US.yml';
  const setupFile = '.github/setup.txt', trustedOnly = '.github/trusted-only.txt';
  const git = (...args) => {
    const result = spawnSync('git', ['--no-pager', ...args], { cwd: root, encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    return result.stdout.trim();
  };
  git('init', '--quiet', '--initial-branch', branch); git('config', 'user.name', 'Local producer fixture');
  git('config', 'user.email', 'localization-producer@example.invalid');
  git('config', 'core.autocrlf', 'false');
  mkdirSync(join(root, '.github'));
  writeFileSync(join(root, setupFile), 'Trusted base setup\n');
  writeFileSync(join(root, trustedOnly), 'Trusted base-only setup\n');
  writeFileSync(join(root, 'AGENTS.md'), 'Fixture base instructions: use the supplied bounded task.\n');
  writeFileSync(join(root, source), 'hello: Hello %{name}\n');
  writeFileSync(join(root, target), 'hello: Bonjour %{name}\n');
  git('add', '.'); git('commit', '--quiet', '-m', 'English and French baseline');
  const base = git('rev-parse', 'HEAD');
  // Execute the unmodified pinned producers in a private Git Bash /tmp.
  // Fail before invoking them if /tmp did not map into this owned fixture.
  const setupTmp = join(host, 'setup-tmp');
  mkdirSync(setupTmp);
  const setupEnv = { ...process.env, TMP: setupTmp, TEMP: setupTmp,
    GITHUB_WORKSPACE: root, GH_AW_AGENT_FOLDERS: '.agents .github', GH_AW_AGENT_FILES: 'AGENTS.md' };
  const bash = process.env.LOCALIZATION_TEST_BASH ??
    (process.platform === 'win32' ? 'C:/Program Files/Git/bin/bash.exe' : 'bash');
  setupEnv.PATH = `${dirname(bash)}${delimiter}${process.env.PATH ?? ''}`;
  const tmpMapping = spawnSync(bash, ['--noprofile', '--norc', '-c', 'cygpath -w /tmp'],
    { env: setupEnv, encoding: 'utf8' });
  assert.equal(tmpMapping.status, 0, 'This local fixture requires Git Bash with a private /tmp mapping');
  assert.equal(resolve(tmpMapping.stdout.trim()), resolve(setupTmp), 'Refuse shared /tmp mutation');
  const setupScript = name => join(actions, '..', 'sh', `${name}_base_github_folders.sh`);
  assert.equal(sha(readFileSync(setupScript('save'))), pins.saveSetup);
  assert.equal(sha(readFileSync(setupScript('restore'))), pins.restoreSetup);
  const actionsDirectory = join(host, 'gh-aw', 'actions');
  mkdirSync(actionsDirectory, { recursive: true });
  for (const [file, digest] of [
    ['restore_base_github_folders.sh', pins.restoreSetup],
    ['restore_inline_sub_agents.sh', pins.restoreAgents],
    ['restore_inline_skills.sh', pins.restoreSkills],
  ]) {
    const path = join(actions, '..', 'sh', file);
    assert.equal(sha(readFileSync(path)), digest);
    copyFileSync(path, join(actionsDirectory, file));
  }
  const runSetup = name => {
    const result = spawnSync(bash, ['--noprofile', '--norc', setupScript(name)],
      { cwd: root, env: setupEnv, encoding: 'utf8', timeout: 30000 });
    assert.equal(result.status, 0, result.stderr);
    writeFileSync(join(host, `${name}-setup.txt`), result.stdout);
  };
  runSetup('save');
  writeFileSync(join(root, source), 'hello: Welcome %{name}\n');
  // Deliberate real placeholder mismatch in the immutable authored patch.
  writeFileSync(join(root, target), 'hello: Bienvenue\n');
  writeFileSync(join(root, setupFile), 'PR-authored setup\n');
  rmSync(join(root, trustedOnly));
  writeFileSync(join(root, 'AGENTS.md'), 'Fixture PR-authored instructions.\n');
  writeFileSync(join(root, '.mcp.json'), '{}\n');
  git('add', '.'); git('commit', '--quiet', '-m', 'Change welcome text');
  const head = git('rev-parse', 'HEAD');
  const origin = join(directory, 'origin.git');
  git('clone', '--quiet', '--bare', root, origin);
  git('remote', 'add', 'origin', origin);
  git('update-ref', `refs/remotes/origin/${branch}`, head);
  const sourceGit = (...args) => {
    const result = spawnSync('git', args, { cwd: repository, encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    return result.stdout.trim();
  };
  const trustedSha = sourceGit('rev-parse', 'HEAD');
  const bindings = {
    '${{ github.workflow_sha }}': trustedSha,
    '${{ github.event.inputs.comparison_base_sha }}': base,
    '${{ github.event.inputs.expected_head_sha }}': head,
    '${{ github.event.inputs.head_ref }}': branch,
  };
  // Populate real activation-artifact inputs for both always-run inline restores.
  const inlineRoot = join(setupTmp, 'gh-aw', '.github');
  mkdirSync(join(inlineRoot, 'agents'), { recursive: true });
  writeFileSync(join(inlineRoot, 'agents', 'fixture-inline.agent.md'),
    '---\nname: Fixture Inline\ndescription: Local fixture only\n---\nFollow the supplied bounded task.\n');
  mkdirSync(join(inlineRoot, 'skills', 'fixture-inline'), { recursive: true });
  writeFileSync(join(inlineRoot, 'skills', 'fixture-inline', 'SKILL.md'),
    '---\nname: fixture-inline\ndescription: Local fixture only\n---\nNo extra action.\n');
  const selected = [compiledOrder.extraction, ...compiledOrder.restores, compiledOrder.preparation]
    .sort((left, right) => left.index - right.index);
  for (const { step, index } of selected) {
    const variables = Object.fromEntries(Object.entries(step.env ?? {}).map(([key, value]) => {
      if (value.includes('${{')) assert(Object.hasOwn(bindings, value), `Unbound compiled input ${key}`);
      return [key, bindings[value] ?? value];
    }));
    const result = spawnSync(bash, ['--noprofile', '--norc', '-c', step.run], {
      cwd: root, encoding: 'utf8', timeout: 60000,
      env: { ...setupEnv, RUNNER_TEMP: host.replaceAll('\\', '/'),
        GITHUB_ENV: join(host, 'github-env.txt').replaceAll('\\', '/'), ...variables,
        // The fixture PR has its own tiny history. Expose trusted source objects
        // for the unchanged early git-show extraction, without a remote fetch.
        ...(index === compiledOrder.extraction.index ? {
          GIT_ALTERNATE_OBJECT_DIRECTORIES: sourceGit('rev-parse', '--path-format=absolute', '--git-path', 'objects'),
        } : {}) },
    });
    assert.equal(result.status, 0, `${step.name}: ${result.stderr}`);
    writeFileSync(join(host, `compiled-step-${index}.txt`), result.stdout);
  }
  assert.equal(sha(readFileSync(join(native, 'localization_native.ps1'))),
    sha(readFileSync(join(here, 'localization_native.ps1'))), 'Extracted immutable native code must equal tested source');
  const restoredStatus = git('status', '--porcelain');
  assert(restoredStatus.includes(setupFile) && restoredStatus.includes('AGENTS.md'));
  assert(restoredStatus.includes(trustedOnly) && restoredStatus.includes('.mcp.json'));
  assert(existsSync(join(root, '.github/agents/fixture-inline.agent.md')));
  assert(existsSync(join(root, '.github/skills/fixture-inline/SKILL.md')));
  assert.equal(git('diff', '--cached', '--name-only'), '');
  const scopePath = join(state, 'scope.json'), scope = load(scopePath);
  assert.equal(scope.baseSha, base); assert.equal(scope.headSha, head);
  assert.deepEqual(scope.pairs[0].keys, ['hello']);
  const pushArgs = { message: 'Repair scoped French welcome [localization-expert]',
    branch, pull_request_number: 1 };
  const pushEnv = { ...process.env, GITHUB_REPOSITORY: 'fixture/localization', GITHUB_WORKSPACE: root,
    LOCALIZATION_TEST_GHAW_WRAPPER: wrapper,
    GIT_CONFIG_GLOBAL: join(host, 'gitconfig'), GIT_CONFIG_NOSYSTEM: '1',
    LOCALIZATION_TEST_HEAD: head, LOCALIZATION_TEST_PUSH_LOG: join(host, 'push-entries.jsonl'),
    LOCALIZATION_TEST_GHAW_ACTIONS: actions, LOCALIZATION_TEST_PUSH_ARGS: JSON.stringify(pushArgs),
    GH_AW_PR_HEAD_BASE_BRANCH: branch, GH_AW_PR_HEAD_BASE_REPO: 'fixture/localization',
    GH_AW_PR_HEAD_BASE_SHA: head, GH_AW_PR_HEAD_BASE_PR_NUMBER: '1', GH_AW_PR_HEAD_REPO: 'fixture/localization' };
  // Real pre-fix failure: protected native Patch changes bytes, but no commit
  // exists. Exercise the exact released handler rather than a noop substitute.
  invokeLocalizationTool('Patch', { path: target, expectedDigest: sha(readFileSync(join(root, target))),
    edits: [{ key: 'hello', value: 'Bienvenue %{name}' }] }, { ...process.env, LOCALIZATION_NATIVE_CONFIG: scopePath });
  // Replay the exact reviewed pre-fix native finalizer against real restored
  // setup and a genuinely successful checker receipt; no invented dirty state.
  let setupBefore;
  if (reviewOutcome === 'PASS') {
    const check = invokeLocalizationTool('Check', {}, { ...process.env, LOCALIZATION_NATIVE_CONFIG: scopePath });
    assert.equal(check.status, 'PASS');
    const oldDirectory = join(host, 'before-native');
    mkdirSync(oldDirectory);
    for (const file of readdirSync(here).filter(name => name.endsWith('.ps1'))) {
      copyFileSync(join(here, file), join(oldDirectory, file));
    }
    const oldSource = spawnSync('git', ['show',
      'db68faab64b1341e645fd75e0fd4984f7d28451c:.github/skills/ensure-localization/scripts/localization_native.ps1'],
    { cwd: repository });
    assert.equal(oldSource.status, 0);
    writeFileSync(join(oldDirectory, 'localization_native.ps1'), oldSource.stdout);
    const oldFinalize = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File',
      join(oldDirectory, 'localization_native.ps1'), '-Action', 'Finalize', '-Config', scopePath],
    { input: JSON.stringify({ candidateDigest: check.snapshot.digest }), encoding: 'utf8', timeout: 30000 });
    assert.equal(oldFinalize.status, 1);
    assert.match(oldFinalize.stderr, /Unrelated tracked or untracked work is forbidden/);
    assert.equal(existsSync(join(state, 'finalization.json')), false);
    assert.equal(git('rev-parse', 'HEAD'), head);
    setupBefore = { nativeCommit: 'db68faab64b1341e645fd75e0fd4984f7d28451c',
      exitCode: oldFinalize.status, error: oldFinalize.stderr.trim(), restoredStatus };
    writeFileSync(join(host, 'trusted-setup-before.json'), JSON.stringify(setupBefore, null, 2));
    // The following production-driver chain starts fresh; retain the genuine
    // regression artifact, not its latest-receipt pointer from this preflight.
    rmSync(join(state, 'latest-check.json'));
  }
  const before = spawnSync(process.execPath, [join(here, 'localization_producer_mcp.mjs'), 'safeoutputs', '--push-once'],
    { cwd: root, env: pushEnv, encoding: 'utf8', timeout: 30000 });
  assert.equal(before.status, 0, before.stderr);
  const rejectedPush = JSON.parse(before.stdout);
  assert.equal(rejectedPush.isError, true);
  assert.match(JSON.stringify(rejectedPush), /No commits|No new commits|committed/i);
  assert.equal(existsSync(pushEnv.LOCALIZATION_TEST_PUSH_LOG), false);
  writeFileSync(join(host, 'push-before.json'), JSON.stringify(rejectedPush));
  invokeLocalizationTool('Patch', { path: target, expectedDigest: sha(readFileSync(join(root, target))),
    edits: [{ key: 'hello', value: 'Bienvenue' }] }, { ...process.env, LOCALIZATION_NATIVE_CONFIG: scopePath });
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
        else if (step === 4) msg = toolReply(body, 'mcpscripts-check_localization', {});
        else if (step === 5) msg = toolReply(body, 'mcpscripts-finalize_localization',
          { candidate_digest: verifyCheckedCandidate(scope).candidateDigest });
        else if (step === 6) msg = toolReply(body, 'safeoutputs-push_to_pull_request_branch', pushArgs);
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
            status: reviewOutcome, findings: reviewOutcome === 'PASS' ? [] :
              ['tools/wta/locales/fr-FR.yml:hello — use the established French welcome terminology.'] };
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
      LOCALIZATION_TEST_MCP_LOG: log,
      ...Object.fromEntries(Object.entries(pushEnv).filter(([key]) => key.startsWith('GH_AW_') ||
        key.startsWith('GITHUB_') || key.startsWith('GIT_CONFIG_') || key.startsWith('LOCALIZATION_TEST_'))) } });
  writeFileSync(configPath, JSON.stringify({ mcpServers: {
    mcpscripts: serverConfig('mcpscripts'), safeoutputs: serverConfig('safeoutputs'),
  } }));
  Object.assign(env, { LOCALIZATION_NATIVE_CONFIG: scopePath, GH_AW_MCP_CONFIG: configPath,
    LOCALIZATION_PROFILE_DIR: join(native, 'profiles'),
    COPILOT_PROVIDER_TYPE: 'openai', COPILOT_PROVIDER_WIRE_API: 'completions',
    COPILOT_PROVIDER_BASE_URL: `http://127.0.0.1:${server.address().port}/v1`,
    COPILOT_MODEL: 'boundary-fixture', COPILOT_AUTO_UPDATE: 'false', DO_NOT_TRACK: '1',
    NO_PROXY: '127.0.0.1,localhost', no_proxy: '127.0.0.1,localhost',
    TEMP: host, TMP: host });
  const completionPath = join(host, 'completion.json');
  try {
    const version = await runCli(process.execPath, [runtime, '--version'], { cwd: root, env, timeout: 20000 });
    assert.match(version, /1\.0\.90/);
    let output, failure;
    try { output = await runLocalizationDriver({ binary: process.execPath, environment: env,
      argv: [runtime, '--allow-all-tools', '--prompt', 'Run the bounded native localization repair.'],
      completionPath, timeoutMs: 150000, invoke: async (binary, args, options) => {
        phase = transcripts.length ? 'reviewer' : 'primary';
        phaseHomes.push(options.env.COPILOT_HOME);
        const text = await runCli(binary, args, options);
        transcripts.push(text);
        writeFileSync(join(host, `${phase}.jsonl`), text);
        return text;
      } }); } catch (error) { failure = error; }
    assert.ifError(providerFailure);
    const checkedCandidate = verifyCheckedCandidate(scope);
    const finalization = load(join(state, 'finalization.json'));
    const retainedReviewPath = join(host, 'localization-review.json'), retainedReview = load(retainedReviewPath);
    assert.equal(retainedReview.status, reviewOutcome);
    assert.equal(retainedReview.scopeId, scope.scopeId);
    assert.equal(retainedReview.candidateDigest, checkedCandidate.candidateDigest);
    assert(Buffer.byteLength(readFileSync(retainedReviewPath)) <= 65536);
    if (reviewOutcome === 'PASS') {
      assert.ifError(failure);
      const completion = load(completionPath);
      assert.equal(completion.reviewerStatus, 'PASS');
      assert.equal(completion.candidateDigest, checkedCandidate.candidateDigest);
      assert.equal(completion.commitSha, finalization.commitSha);
    } else {
      assert.match(failure?.message ?? '', /independent review did not approve/);
      assert.equal(existsSync(completionPath), false);
      assert(retainedReview.findings[0].includes('fr-FR.yml:hello'));
    }
    assert.notEqual(phaseHomes[0], phaseHomes[1]);
    assert(existsSync(join(phaseHomes[0], 'mcp-config.json')));
    assert(!existsSync(join(phaseHomes[1], 'mcp-config.json')));
    const primary = parseTranscript(transcripts[0], PRIMARY_TOOLS);
    assert.deepEqual(primary.calls.filter(x => x.name.startsWith('mcpscripts-')).map(x => x.name), [
      'mcpscripts-check_localization', 'mcpscripts-patch_localized_keys',
      'mcpscripts-write_localization_summary', 'mcpscripts-check_localization', 'mcpscripts-finalize_localization',
    ]);
    assert(primary.calls.every(x => x.success));
    const receipt = load(join(state, 'latest-check.json')), artifact = load(receipt.artifact);
    assert.equal(artifact.native.executions.length, 7);
    assert(artifact.native.executions.every(x => x.bundle.status === 'PASS'));
    assert.equal(readFileSync(join(root, target), 'utf8'), 'hello: "Bienvenue %{name}"\n');
    assert.equal(git('status', '--porcelain'), restoredStatus, 'Trusted setup remains unchanged and unstaged');
    assert.equal(git('diff', '--cached', '--name-only'), '');
    assert.equal(git('diff', '--name-only', 'HEAD^', 'HEAD'), target, 'Commit contains only checked resource repair');
    assert.equal(git('rev-parse', 'HEAD^'), head);
    assert.equal(finalization.commitSha, git('rev-parse', 'HEAD'));
    const queued = readFileSync(pushEnv.LOCALIZATION_TEST_PUSH_LOG, 'utf8').trim().split('\n').map(JSON.parse);
    assert.equal(queued.length, 1);
    assert.equal(queued[0].base_commit, head);
    assert.equal(queued[0].branch, branch);
    const calls = readFileSync(log, 'utf8').trim().split('\n').map(JSON.parse);
    const pushed = calls.find(x => x.name === 'push_to_pull_request_branch');
    assert(!pushed.value.isError, JSON.stringify(pushed.value));
    const transport = JSON.parse(pushed.value.content[0].text);
    assert.equal(transport.result, 'success');
    const bundlePath = join(host, 'native.bundle'), patchPath = join(host, 'native.patch');
    copyFileSync(transport.bundle.path, bundlePath);
    copyFileSync(transport.patch.path, patchPath);
    // Verify the real bundle identifies the exact reviewed commit, not merely
    // that a fabricated queue entry or an unrelated commit exists.
    assert.match(git('bundle', 'list-heads', bundlePath), new RegExp(`^${finalization.commitSha} `));
    assert.match(readFileSync(patchPath, 'utf8'), /Bienvenue %\{name\}/);
    const receiver = join(directory, 'receiver');
    git('clone', '--quiet', origin, receiver);
    git('-C', receiver, 'fetch', '--quiet', bundlePath, branch);
    assert.equal(git('-C', receiver, 'rev-parse', 'FETCH_HEAD'), finalization.commitSha);
    assert.equal(git('-C', receiver, 'rev-parse', 'FETCH_HEAD^{tree}'), git('rev-parse', 'HEAD^{tree}'));
    assert.equal(spawnSync('git', ['--git-dir', origin, 'rev-parse', `refs/heads/${branch}`],
      { encoding: 'utf8' }).stdout.trim(), head, 'No remote write is permitted');
    rmSync(transport.bundle.path);
    rmSync(transport.patch.path);
    // Baseline preservation is exact, not a dirty-path whitelist.
    const baselineBytes = readFileSync(join(root, setupFile));
    writeFileSync(join(root, setupFile), 'Unauthorized later setup change\n');
    assert.throws(() => invokeLocalizationTool('Snapshot', {},
      { ...process.env, LOCALIZATION_NATIVE_CONFIG: scopePath }));
    writeFileSync(join(root, setupFile), baselineBytes);
    const newPath = join(root, '.github', 'later.txt');
    writeFileSync(newPath, 'Unauthorized added setup\n');
    assert.throws(() => invokeLocalizationTool('Snapshot', {},
      { ...process.env, LOCALIZATION_NATIVE_CONFIG: scopePath }));
    rmSync(newPath);
    assert.equal(invokeLocalizationTool('Snapshot', {},
      { ...process.env, LOCALIZATION_NATIVE_CONFIG: scopePath }).digest, checkedCandidate.candidateDigest);
    assert(readFileSync(join(state, 'summary.md'), 'utf8').includes('French welcome'));
    // These negatives are also released CLI output, not hand-authored event fixtures.
    for (reviewMode of reviewOutcome === 'PASS' ? ['bad-json', 'wrong-scope', 'wrong-digest', 'prose'] : []) {
      reviewerStep = 0; phase = 'reviewer';
      const { buildPhaseArguments } = await import('./localization_driver.mjs');
      const text = await runCli(process.execPath, [runtime, ...buildPhaseArguments(
        ['--allow-all-tools'], 'reviewer', 'Read the French candidate, then return the supplied bounded application judgment.')],
      { cwd: root, env: { ...env, HOME: dirname(phaseHomes[1]), USERPROFILE: dirname(phaseHomes[1]),
        COPILOT_HOME: phaseHomes[1], GH_AW_MCP_CONFIG: '' }, timeout: 30000 });
      writeFileSync(join(host, `negative-${reviewMode}.jsonl`), text);
      assert.throws(() => validateJudgment(parseTranscript(text, READ_TOOLS),
        scope.scopeId, checkedCandidate.candidateDigest));
    }
    if (output) writeFileSync(join(host, 'driver.jsonl'), output);
    writeFileSync(join(host, 'provider-requests.json'), JSON.stringify(requests, null, 2));
    writeFileSync(join(host, 'proof.json'), JSON.stringify({ runtime: version.trim(), pins, base, head,
      checkerStatus: artifact.native.status, reviewOutcome, finalization,
      completion: existsSync(completionPath) ? load(completionPath) : null,
      retainedReview, nativeExecutions: artifact.native.executions.length,
      trustedSetup: { before: setupBefore ?? null, restoredStatus,
        preservedStatus: git('status', '--porcelain'), baseline: scope.nonResourceBaseline,
        laterMutationRejected: true, newPathRejected: true },
      compiledSetup: { workflowSha256: sha(compiledYaml), trustedSha,
        executed: selected.map(({ step, index }) => ({ index, name: step.name, run: step.run, env: step.env })),
        inferenceIndex: compiledOrder.inference.index, checkoutPrSuccessAssumed: true },
      pushBefore: rejectedPush, transport: { patchSha256: sha(readFileSync(patchPath)),
        bundleSha256: sha(readFileSync(bundlePath)), receivedCommit: git('-C', receiver, 'rev-parse', 'FETCH_HEAD') },
      remoteHeadBeforeAndAfter: head, publicationPerformed: false,
      negativeControls: reviewOutcome === 'PASS' ? ['bad-json', 'wrong-scope', 'wrong-digest', 'prose'] : [],
      limitations: ['Scripted localhost provider: no paid model reasoning or hosted gateway proof.',
        'Real pinned push handler, patch, bundle and local receiver; logging/queue sinks are fixture-owned. No GitHub publication.',
        'OS readonly mounts are not emulated; CLI tool surface and artifact binding are exercised.'] }, null, 2));
    console.log(`Native producer proof: ${directory}`);
  } finally {
    writeFileSync(join(host, 'provider-requests.json'), JSON.stringify(requests, null, 2));
    server.closeAllConnections(); await new Promise(r => server.close(r));
  }
});

// Credential-free stdio transport for the real native module and pinned gh-aw envelope.
import { createRequire } from 'node:module';
import { createInterface } from 'node:readline';
import { appendFileSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { invokeLocalizationTool } from './localization_tools.mjs';

const { wrapMCPContent } = createRequire(import.meta.url)(process.env.LOCALIZATION_TEST_GHAW_WRAPPER);
const native = process.argv[2] !== 'safeoutputs';
const producer = process.env.LOCALIZATION_TEST_GHAW_ACTIONS;
// github-script supplies this logging interface in production. Keep the fixture
// logger out of JSON-RPC stdout; do not replace any Git or transport operation.
if (!native) globalThis.core = Object.fromEntries(['debug', 'info', 'warning', 'error'].map(level =>
  [level, message => appendFileSync(`${process.env.LOCALIZATION_TEST_PUSH_LOG}.debug`,
    JSON.stringify({ level, message }) + '\n')]));
const queued = entry => appendFileSync(process.env.LOCALIZATION_TEST_PUSH_LOG, JSON.stringify(entry) + '\n');
const pushHandler = !native ? createRequire(import.meta.url)(
  join(producer, 'safe_outputs_handlers.cjs')).createHandlers({ debug() {} }, queued, {
    push_to_pull_request_branch: { base_branch: process.env.LOCALIZATION_TEST_HEAD,
      allowed_files: ['tools/wta/locales/*.yml'] },
  }).pushToPullRequestBranchHandler : undefined;
const tools = native ? [
  { name: 'snapshot_localization', description: 'Read protected native snapshot', inputSchema: { type: 'object', properties: {} } },
  { name: 'check_localization', description: 'Run actual native checks', inputSchema: { type: 'object', properties: {} } },
  { name: 'patch_localized_keys', description: 'Apply bounded native localized edits',
    inputSchema: { type: 'object', properties: { path: { type: 'string' },
      expected_digest: { type: 'string' }, edits_json: { type: 'string' } },
    required: ['path', 'expected_digest', 'edits_json'] } },
  { name: 'write_localization_summary', description: 'Write fixed native summary',
    inputSchema: { type: 'object', properties: { markdown: { type: 'string' } }, required: ['markdown'] } },
  { name: 'finalize_localization', description: 'Commit the checked candidate through protected native finalization',
    inputSchema: { type: 'object', properties: { candidate_digest: { type: 'string' } }, required: ['candidate_digest'] } },
] : JSON.parse(readFileSync(join(producer, 'safe_outputs_tools.json'), 'utf8'))
  .filter(tool => tool.name === 'push_to_pull_request_branch');

if (process.argv.includes('--push-once')) {
  const result = await pushHandler(JSON.parse(process.env.LOCALIZATION_TEST_PUSH_ARGS));
  process.stdout.write(JSON.stringify(result) + '\n');
  process.exit(0);
}

for await (const line of createInterface({ input: process.stdin })) {
  const request = JSON.parse(line);
  if (request.id === undefined) continue;
  let result;
  try {
    if (request.method === 'initialize') result = { protocolVersion: request.params.protocolVersion,
      capabilities: { tools: {} }, serverInfo: { name: native ? 'mcpscripts' : 'safeoutputs', version: '1' } };
    else if (request.method === 'tools/list') result = { tools };
    else if (request.method === 'tools/call') {
      const { name, arguments: args = {} } = request.params;
      if (!tools.some(x => x.name === name)) throw new Error('Unadvertised tool');
      let value;
      if (!native) value = await pushHandler(args);
      else if (name === 'check_localization') value = invokeLocalizationTool('Check');
      else if (name === 'snapshot_localization') value = invokeLocalizationTool('Snapshot');
      else if (name === 'write_localization_summary') value = invokeLocalizationTool('Summary', args);
      else if (name === 'finalize_localization') value = invokeLocalizationTool('Finalize', { candidateDigest: args.candidate_digest });
      else value = invokeLocalizationTool('Patch', { path: args.path,
        expectedDigest: args.expected_digest, edits: JSON.parse(args.edits_json) });
      appendFileSync(process.env.LOCALIZATION_TEST_MCP_LOG, JSON.stringify({ name, args, value }) + '\n');
      result = native ? wrapMCPContent(value) : value;
    } else result = {};
  } catch (error) {
    result = { ...wrapMCPContent({ error: error.message }), isError: true };
    appendFileSync(process.env.LOCALIZATION_TEST_MCP_LOG, JSON.stringify({ error: error.message }) + '\n');
  }
  process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: request.id, result }) + '\n');
}

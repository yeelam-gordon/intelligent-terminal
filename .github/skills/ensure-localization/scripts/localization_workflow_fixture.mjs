// Test-only adapter: parse compiler-owned YAML, never agent output.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';

export function compiledLocalizationSteps(yaml) {
  const parsed = spawnSync('python', ['-c',
    'import sys,json,yaml; print(json.dumps(yaml.safe_load(sys.stdin.read())["jobs"]["agent"]["steps"]))'],
  { input: yaml, encoding: 'utf8', timeout: 10000, maxBuffer: 2 * 1024 * 1024 });
  assert.equal(parsed.status, 0, `Python with PyYAML is required: ${parsed.stderr}`);
  const steps = JSON.parse(parsed.stdout);
  assert(Array.isArray(steps));
  return steps;
}

export function assertLocalizationSetupOrder(steps) {
  const one = predicate => {
    const matches = steps.map((step, index) => ({ step, index })).filter(({ step }) => predicate(step));
    assert.equal(matches.length, 1, 'Expected exactly one compiled setup boundary');
    return matches[0];
  };
  const extraction = one(step => step.run?.includes('git show "$TRUSTED_SHA:'));
  const preparation = one(step => /-Action Prepare\b/.test(step.run ?? ''));
  const restores = ['restore_base_github_folders.sh', 'restore_inline_sub_agents.sh', 'restore_inline_skills.sh']
    .map(script => one(step => step.run?.includes(`/${script}`)));
  const inference = one(step => step.name === 'Execute GitHub Copilot CLI');
  assert(extraction.index < Math.min(...restores.map(item => item.index)),
    'Trusted code extraction must precede restoration');
  assert(Math.max(...restores.map(item => item.index)) < preparation.index,
    'Protected scope must be prepared after every trusted restoration');
  assert(preparation.index < inference.index, 'Protected scope must exist before inference');
  assert.equal(preparation.step.shell, 'bash');
  assert(preparation.step.run.includes('"$native/localization_native.ps1"'));
  assert.equal(preparation.step.env.COMPARISON_BASE_SHA, '${{ github.event.inputs.comparison_base_sha }}');
  assert.equal(preparation.step.env.EXPECTED_HEAD_SHA, '${{ github.event.inputs.expected_head_sha }}');
  assert.equal(preparation.step.env.EXPECTED_HEAD_REF, '${{ github.event.inputs.head_ref }}');
  return { extraction, preparation, restores, inference };
}

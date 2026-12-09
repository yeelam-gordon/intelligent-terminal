import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { compiledLocalizationSteps, assertLocalizationSetupOrder } from './localization_workflow_fixture.mjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../../../..');
const path = '.github/workflows/ensure-localization.lock.yml';

test('actual compiled setup extracts trusted code before restores and captures scope after them, before inference', () => {
  const steps = compiledLocalizationSteps(readFileSync(join(root, path), 'utf8'));
  const order = assertLocalizationSetupOrder(steps);
  console.log(JSON.stringify({ compiledOrder: {
    extraction: order.extraction.index, restores: order.restores.map(item => item.index),
    preparation: order.preparation.index, inference: order.inference.index,
  } }));
});

test('moving the actual compiled Prepare step before restoration rejects (order mutation control)', () => {
  const steps = compiledLocalizationSteps(readFileSync(join(root, path), 'utf8'));
  const order = assertLocalizationSetupOrder(steps);
  const [prepare] = steps.splice(order.preparation.index, 1);
  steps.splice(order.restores[0].index, 0, prepare);
  assert.throws(() => assertLocalizationSetupOrder(steps),
    /scope must be prepared after every trusted restoration/);
});

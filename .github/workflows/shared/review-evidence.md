---
description: 'Shared evidence-delivery and native-verification contract for PR review workflows.'
---

## Evidence delivery and authority

Tool execution, complete files on disk, model-visible evidence, and reviewer
judgment are different facts. A successful tool call or a prose `PASS` does not
establish that every required byte reached the model or that native checks ran.

- Use the workflow's exact immutable inputs. Read prepared files with bounded
  ranges; inspect large Git output through permitted bounded reads or prepared
  files. Follow native continuation/range guidance instead of treating a preview,
  spill notice, file path, or first page as the complete evidence.
- For native artifacts with explicit omitted-detail metadata, continue through
  the referenced complete artifact using supported file ranges. Native tool
  summaries aid discovery; they do not replace required hunks or findings.
- Preserve the workflow's coverage policy: advisory sampling must identify its
  scope and gaps; exhaustive gates still require their complete native evidence.
  If required evidence cannot be obtained, use the native incomplete outcome.
  Do not convert an unavailable read into no findings, no relevance, or approval.
- Consume machine verification from the actual native producer under its
  declared schema, identity and input binding. Do not reconstruct execution
  receipts from assistant prose, rendered logs, summary headings, or a successful
  transport status. A machine receipt proves only the operation it records.
- Keep model-authored assessments explicit and separate from native execution.
  Structured reviewer judgments are application decisions, not native test
  results or a guarantee of correct reasoning. Human summaries explain the
  result; they are not a substitute publication authorization.

Existing file/range tools remain appropriate; this contract does not impose
security's exhaustive diff-page policy on advisory reviews. CLI event consumers
must use their tested producer version/schema. Workflows that do not consume
those events need not pin a CLI merely to match another workflow's version.

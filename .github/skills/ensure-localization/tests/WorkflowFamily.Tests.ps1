#Requires -Modules @{ ModuleName='Pester'; ModuleVersion='5.0.0' }

Describe 'Shared bounded evidence contract across the workflow family' -Tag 'Unit' {
    BeforeAll {
        $script:workflowRoot = Join-Path $PSScriptRoot '..\..\..\workflows'
    }

    It 'binds <Name> source and compiled runtime prompt to the shared contract' -ForEach @(
        @{ Name = 'ensure-localization' }
        @{ Name = 'ghaw-accessibility-triage' }
        @{ Name = 'ghaw-pr-accessibility' }
        @{ Name = 'ghaw-pr-architecture-design' }
        @{ Name = 'ghaw-pr-performance' }
        @{ Name = 'ghaw-pr-security' }
    ) {
        $source = Get-Content -LiteralPath (Join-Path $script:workflowRoot "$Name.md") -Raw
        $compiled = Get-Content -LiteralPath (Join-Path $script:workflowRoot "$Name.lock.yml") -Raw
        $source | Should -Match '(?m)^  - shared/review-evidence\.md\r?$'
        $compiled | Should -Match '(?m)^#     - shared/review-evidence\.md\r?$'
        # These imports are resolved at runtime, not inlined into the YAML.
        $compiled | Should -Match 'GH_AW_PROMPT_CONTENT_\d+: "\{\{#runtime-import \.github/workflows/shared/review-evidence\.md\}\}'
        $manifestLine = [regex]::Match($compiled, '(?m)^# gh-aw-manifest: (?<json>[^\r\n]+)').Groups['json'].Value
        $manifest = $manifestLine | ConvertFrom-Json
        $manifest.version | Should -Be 1
        @($manifest.mcp_servers | Where-Object name -EQ 'safeoutputs').Count | Should -Be 1
    }

    It 'distinguishes bounded delivery, native execution, and judgment without imposing exhaustive sampling defaults' {
        $contract = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'shared\review-evidence.md') -Raw
        foreach ($requirement in @(
            'complete files on disk, model-visible evidence, and reviewer',
            'bounded\s+ranges', 'Native tool\s+summaries.*do not replace required hunks',
            'advisory sampling must identify its\s+scope and gaps',
            'exhaustive gates still require their complete native evidence',
            'use the native incomplete outcome', 'declared schema, identity and input binding',
            'Do not reconstruct execution\s+receipts from assistant prose',
            'Structured reviewer judgments are application decisions, not native test',
            'this contract does not impose\s+security''s exhaustive diff-page policy on advisory reviews'
        )) {
            $contract | Should -Match $requirement
        }
        $contract | Should -Match 'Workflows that do not consume\s+those events need not pin a CLI'
    }

    It 'pins the localization event consumer and binds its compiled driver and native completion gate' {
        $source = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'ensure-localization.md') -Raw
        $compiled = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'ensure-localization.lock.yml') -Raw
        $source | Should -Match '(?m)^  version: ''1\.0\.90'''
        $compiled | Should -Match 'GH_AW_ENGINE_VERSION: "1\.0\.90"'
        foreach ($binding in @(
            'localization_driver\.mjs', 'LOCALIZATION_NATIVE_CONFIG',
            'localization-completion\.json', 'reviewerSessionDigest', 'reviewerStatus',
            'scopeId', 'candidateDigest', 'Require complete localization outcome before publication'
        )) {
            $compiled | Should -Match $binding
        }
        $compiled | Should -Match 'localization_native\.ps1'
        $compiled | Should -Match 'Snapshot'
    }
}

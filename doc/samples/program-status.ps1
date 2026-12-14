#Requires -Version 7.0

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Get-Command python -CommandType Application | Out-Null

function Write-Report($State, $Text) {
    $msg = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text))
    [Console]::Write("`e]7501;id=checks:state=${State}:msg=$msg`e\")
}

function Invoke-Step($Progress, $Label, $Arguments) {
    Write-Report "working:progress=$Progress" $Label
    python @Arguments
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        Write-Report error "$Label failed (exit $code)"
        exit $code
    }
}

$tests = 'build\scripts\test_ci_accessibility_payload.py'
Invoke-Step 0 'Bytecode build' @('-m', 'py_compile', 'build\scripts\ci-accessibility-payload.py')
Invoke-Step 50 'Smoke test' @($tests, 'PayloadTests.test_actual_sdk_recipe_and_after_build_content_are_portable')

Write-Report 'blocked:kind=permission' 'Run the full payload test suite?'
if ((Read-Host 'Run the full payload test suite? [y/N]') -eq 'y') {
    Invoke-Step 75 'Full payload tests' @($tests)
    Write-Report done 'All payload tests passed'
} else {
    Write-Report done 'Smoke test passed; full suite skipped'
}

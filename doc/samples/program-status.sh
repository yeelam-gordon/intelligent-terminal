#!/usr/bin/env bash

report() {
    local msg
    msg=$(printf '%s' "$2" | base64 | tr -d '\r\n')
    printf '\033]7501;id=checks:state=%s:msg=%s\033\\' "$1" "$msg"
}

step() {
    local progress=$1 label=$2 code
    shift 2
    report "working:progress=$progress" "$label"
    python "$@" || {
        code=$?
        report error "$label failed (exit $code)"
        exit "$code"
    }
}

tests=build/scripts/test_ci_accessibility_payload.py
step 0 'Bytecode build' -m py_compile build/scripts/ci-accessibility-payload.py
step 50 'Smoke test' "$tests" PayloadTests.test_actual_sdk_recipe_and_after_build_content_are_portable

report 'blocked:kind=permission' 'Run the full payload test suite?'
printf 'Run the full payload test suite? [y/N] '
if IFS= read -r answer && [[ $answer == [yY] ]]; then
    step 75 'Full payload tests' "$tests"
    report done 'All payload tests passed'
else
    report done 'Smoke test passed; full suite skipped'
fi

#!/usr/bin/env bats
# Unit tests for tools/bruno-to-allure.js. The cases live in the node:test file this script runs;
# the bats wrapper keeps them inside the single `bats --recursive tests` entry that tests.yaml runs.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
}

@test "bruno-to-allure.js node:test suite passes" {
    run node "$REPO_ROOT/tests/unit/bruno-to-allure.test.js"
    [ "$status" -eq 0 ]
}

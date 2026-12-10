#!/usr/bin/env bash
# Behavior test for the GitLab main-pipeline condition and evidence action.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCRIPT="$ROOT/bin/fm-gitlab-main-pipeline-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-gitlab-main-pipeline-watch)
FAKE="$TMP_ROOT/bin"
mkdir -p "$FAKE"
cat > "$FAKE/glab" <<'SH'
#!/usr/bin/env bash
if [ "${FAKE_RC:-0}" != 0 ]; then
  printf 'glab: (HTTP 404) project not found\n' >&2
  exit "$FAKE_RC"
fi
printf '%s' "${FAKE_JSON-}"
SH
chmod 0755 "$FAKE/glab"

FAILED='[{"id":9,"status":"failed","ref":"main","web_url":"https://gitlab.example/g/p/-/pipelines/9"}]'

cond() {
  local json=$1 rc=$2
  shift 2
  ( PATH="$FAKE:$PATH" FAKE_JSON="$json" FAKE_RC="$rc" bash "$SCRIPT" "$@" )
}

test_failed_pipeline_is_true() {
  local rc
  cond "$FAILED" 0 'g%2Fp' >/dev/null 2>&1
  rc=$?
  expect_code 0 "$rc" "a failed main pipeline must be true"
  pass "a failed main pipeline is true"
}

test_success_and_running_are_false() {
  local rc
  cond '[{"id":9,"status":"success","ref":"main","web_url":"u"}]' 0 'g%2Fp' >/dev/null 2>&1
  rc=$?
  expect_code 1 "$rc" "a successful main pipeline must be false"
  cond '[{"id":9,"status":"running","ref":"main","web_url":"u"}]' 0 'g%2Fp' >/dev/null 2>&1
  rc=$?
  expect_code 1 "$rc" "a running main pipeline must be false"
  pass "success and running read as clean false"
}

test_empty_and_canceled_are_false() {
  local rc
  cond '[]' 0 'g%2Fp' >/dev/null 2>&1
  rc=$?
  expect_code 1 "$rc" "a project with no main pipeline must be false"
  cond '[{"id":9,"status":"canceled","ref":"main","web_url":"u"}]' 0 'g%2Fp' >/dev/null 2>&1
  rc=$?
  expect_code 1 "$rc" "a canceled main pipeline must be false"
  pass "empty and canceled read as clean false"
}

test_query_and_parse_failures_are_errors() {
  local rc
  cond '' 1 'g%2Fp' >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "a failing glab call must be an error"
  cond 'not-json' 0 'g%2Fp' >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "an unparseable response must be an error"
  cond '{"message":"404 Not Found"}' 0 'g%2Fp' >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "a non-array response must be an error"
  cond '[{"id":9,"ref":"main"}]' 0 'g%2Fp' >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "a pipeline without a status must be an error"
  pass "query and parse failures take the error path"
}

test_invalid_project_arguments_are_errors() {
  local rc
  cond "$FAILED" 0 >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "a missing project argument must be an error"
  cond "$FAILED" 0 'g/p' >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "an unencoded slash must be refused"
  cond "$FAILED" 0 'g%2Fp&ref=other' >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "query characters must be refused"
  pass "invalid project arguments are refused"
}

test_detail_prints_the_pipeline() {
  local out rc
  out=$(cond "$FAILED" 0 --detail 'g%2Fp' 2>&1)
  rc=$?
  expect_code 0 "$rc" "the evidence action must succeed"
  assert_contains "$out" 'project=g%2Fp' "the evidence names the project"
  assert_contains "$out" 'status=failed' "the evidence names the status"
  assert_contains "$out" 'url=https://gitlab.example/g/p/-/pipelines/9' "the evidence carries the pipeline URL"
  out=$(cond '[]' 0 --detail 'g%2Fp' 2>&1)
  rc=$?
  expect_code 0 "$rc" "the evidence action must succeed without a pipeline"
  assert_contains "$out" 'no pipeline on main' "an empty history is stated"
  pass "the evidence action prints the failing pipeline"
}

fm_test_run \
  test_failed_pipeline_is_true \
  test_success_and_running_are_false \
  test_empty_and_canceled_are_false \
  test_query_and_parse_failures_are_errors \
  test_invalid_project_arguments_are_errors \
  test_detail_prints_the_pipeline

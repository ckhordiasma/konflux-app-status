#!/bin/bash
# Offline regression tests: all kubectl and curl calls use local fixtures.
set -euo pipefail
CLI="$(cd "$(dirname "$0")/.." && pwd)/kubectl-konflux"
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
mkdir "$TEST_DIR/bin"
export PATH="$TEST_DIR/bin:$PATH"
export TEKTON_RESULTS_BATCH_SIZE=2 KUBEARCHIVE_BATCH_SIZE=2

cat > "$TEST_DIR/bin/kubectl" <<'MOCK'
#!/bin/bash
case "$*" in
  'config current-context') echo fixture ;;
  'config view'*)
    # Synthetic data only, including for the plugin's --raw request.
    echo '{"contexts":[{"name":"fixture","context":{"namespace":"test","cluster":"fixture","user":"fixture"}}],"clusters":[{"name":"fixture","cluster":{"server":"https://api.fixture.invalid:6443"}}],"users":[{"name":"fixture","user":{"token":"FAKE-TOKEN"}}]}' ;;
  *'get component.appstudio.redhat.com'*) printf 'component1\ncomponent2\ncomponent3\n' ;;
  *'get pipelinerun'*) echo '{"items":[]}' ;;
  *) echo "Unexpected kubectl arguments" >&2; exit 99 ;;
esac
MOCK
cat > "$TEST_DIR/bin/curl" <<'MOCK'
#!/bin/bash
scenario=$SCENARIO
if [ "$scenario" = partial ]; then
  case "$*" in
    *component2*) scenario=http ;;
    *) scenario=empty ;;
  esac
fi
case "$scenario" in
  http) printf 'upstream unavailable PRIVATE-BODY\n503' ;;
  auth) printf '{"message":"PRIVATE-BODY"}\n401' ;;
  invalid) printf 'upstream unavailable PRIVATE-BODY\n200' ;;
  blank) printf '\n200' ;;
  array) printf '[]\n200' ;;
  transport) exit 7 ;;
  empty)
    if [ "$BACKEND" = kubearchive ]; then printf '{"items":[]}\n200'; else printf '{}\n200'; fi ;;
  success)
    pr='{"metadata":{"name":"build-fixture","creationTimestamp":"2026-01-01T00:00:00Z","labels":{"appstudio.openshift.io/component":"component1"}},"status":{"conditions":[{"reason":"Succeeded"}]}}'
    if [ "$BACKEND" = kubearchive ]; then
      printf '{"items":[%s]}\n200' "$pr"
    else
      value=$(printf '%s' "$pr" | base64 | tr -d '\n')
      printf '{"records":[{"data":{"value":"%s"}}]}\n200' "$value"
    fi ;;
  *) exit 99 ;;
esac
MOCK
chmod +x "$TEST_DIR/bin/kubectl" "$TEST_DIR/bin/curl"

passed=0
for BACKEND in tekton-results kubearchive; do
  export BACKEND
  for SCENARIO in http auth invalid blank array transport partial empty success; do
    export SCENARIO
    result=0
    bash "$CLI" app-status --results "$BACKEND" -o json fixture-app > "$TEST_DIR/out" 2> "$TEST_DIR/err" || result=$?
    case "$SCENARIO" in
      empty)
        [ "$result" -eq 0 ]
        jq -e 'length == 3 and all(.[]; .status.conditions[0].reason == "NoBuildFound")' "$TEST_DIR/out" > /dev/null
        [ ! -s "$TEST_DIR/err" ] ;;
      success)
        [ "$result" -eq 0 ]
        jq -e 'length == 3 and all(.[]; .metadata.name == "build-fixture")' "$TEST_DIR/out" > /dev/null
        [ ! -s "$TEST_DIR/err" ] ;;
      *)
        [ "$result" -ne 0 ]
        [ ! -s "$TEST_DIR/out" ]
        grep -q "Error: $BACKEND" "$TEST_DIR/err"
        if [ "$SCENARIO" = partial ]; then count=1; else count=3; fi
        grep -q "for $count component(s); app status is incomplete" "$TEST_DIR/err"
        [ "$(grep -c '^Error:' "$TEST_DIR/err")" -eq 2 ]
        ! grep -Eq 'parse error|PRIVATE-BODY|FAKE-TOKEN|NoBuildFound' "$TEST_DIR/err"
        case "$SCENARIO" in
          http|partial) grep -q 'HTTP 503' "$TEST_DIR/err" ;;
          auth) grep -q 'HTTP 401' "$TEST_DIR/err" ;;
          invalid|blank|array) grep -q 'invalid JSON response' "$TEST_DIR/err" ;;
          transport) grep -q 'transport error' "$TEST_DIR/err" ;;
        esac ;;
    esac
    echo "PASS: $BACKEND / $SCENARIO"
    passed=$((passed + 1))
  done
done
echo "$passed offline regression cases passed."

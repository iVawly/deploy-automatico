#!/usr/bin/env bats
# CLI-level tests for ops-deploy. Docker and curl are replaced by shims.

setup() {
  TEST_ROOT="$(mktemp -d)"
  export OPS_DEPLOY_ROOT="$TEST_ROOT"
  export OPS_DEPLOY_APPS_DIR="$BATS_TEST_DIRNAME/fixtures/apps"
  export OPS_DEPLOY_DYNAMIC_DIR="$TEST_ROOT/dynamic"
  export OPS_DEPLOY_STATE_DIR="$TEST_ROOT/state"
  export OPS_DEPLOY_PROBE_MODE=local
  export OPS_DEPLOY_DRAIN_SECONDS=0
  export OPS_DEPLOY_PUBLIC_RETRIES=1
  export OPS_DEPLOY_PUBLIC_INTERVAL=0
  export OPS_DEPLOY_ACTOR=tester
  export OPS_DEPLOY_COMMIT=deadbeef
  export TEST_DIGEST="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  export OPS_DEPLOY_IMAGE_DIGEST="$TEST_DIGEST"
  export SHIM_STATE="$TEST_ROOT/state"
  export SHIM_LOG="$TEST_ROOT/shim.log"
  mkdir -p "$SHIM_STATE" "$TEST_ROOT/dynamic"
  export PATH="$BATS_TEST_DIRNAME/shims:$PATH"
  OPS="$BATS_TEST_DIRNAME/../scripts/ops-deploy"
  chmod +x "$BATS_TEST_DIRNAME/shims/"* "$OPS"
}

teardown() {
  rm -rf "$TEST_ROOT"
}

bootstrap() {
  run "$OPS" bootstrap test-app "${1:-1.0.0}"
  [ "$status" -eq 0 ]
}

init_setup() {
  mkdir -p "$TEST_ROOT/os" "$TEST_ROOT/scripts/server"
  cat >"$TEST_ROOT/os/os-release" <<'EOF'
ID=ubuntu
VERSION_ID="24.04"
EOF
  printf 'MemTotal:        4096000 kB\n' >"$TEST_ROOT/os/meminfo"
  printf '203.0.113.10 traefik.lab.example.test\n203.0.113.10 monitor.lab.example.test\n203.0.113.10 grafana.lab.example.test\n' >"$SHIM_STATE/dns"
  : >"$TEST_ROOT/init-calls.log"
  export OPS_DEPLOY_INIT_OS_RELEASE="$TEST_ROOT/os/os-release"
  export OPS_DEPLOY_INIT_MEMINFO="$TEST_ROOT/os/meminfo"
  export OPS_DEPLOY_INIT_DEPLOY_ROOT="$TEST_ROOT/deploy-root"
  export OPS_DEPLOY_INIT_PORT80_PROBE_URL="https://probe.example.test/port80"
  export OPS_DEPLOY_INIT_SWARM_CIDR="10.20.0.0/24"
  export SHIM_CURL_PROBE_OK=1
  export SHIM_DOCKER_INIT_MODE=1
  export SHIM_PUBLIC_IP="203.0.113.10"
  export SHIM_LOCAL_IP="203.0.113.10"
  export SHIM_DF_AVAIL_KB=52428800
  export INIT_CALL_LOG="$TEST_ROOT/init-calls.log"
  INIT_COMMON=(--domain lab.example.test --acme-email ops@lab.example.test --grafana-admin-user grafana-admin --traefik-admin-user traefik-admin)

  local name
  for name in harden-system harden-ssh firewall install-docker init-swarm; do
    cat >"$TEST_ROOT/scripts/server/$name.sh" <<EOF
#!/usr/bin/env bash
printf '$name args=%s SSH_PORT=%s SWARM_CIDR=%s\n' "\$*" "\${SSH_PORT:-}" "\${SWARM_CIDR:-}" >>"\$INIT_CALL_LOG"
[[ "\${INIT_FAIL_STEP:-}" == "$name" ]] && exit 1
exit 0
EOF
    chmod +x "$TEST_ROOT/scripts/server/$name.sh"
  done
  cat >"$TEST_ROOT/scripts/server/install-runner.sh" <<'EOF'
#!/usr/bin/env bash
printf 'install-runner args=%s RUNNER_URL=%s TOKEN_SET=%s\n' "$*" "${RUNNER_URL:-}" "$([[ -n "${RUNNER_TOKEN:-}" ]] && printf yes || printf no)" >>"$INIT_CALL_LOG"
[[ "${INIT_FAIL_STEP:-}" == "install-runner" ]] && exit 1
exit 0
EOF
  cat >"$TEST_ROOT/scripts/install.sh" <<'EOF'
#!/usr/bin/env bash
printf 'install-package INSTALL_DIR=%s STATE_DIR=%s\n' "${INSTALL_DIR:-}" "${STATE_DIR:-}" >>"$INIT_CALL_LOG"
[[ "${INIT_FAIL_STEP:-}" == "install-package" ]] && exit 1
exit 0
EOF
  cat >"$TEST_ROOT/scripts/bootstrap-platform.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bootstrap-platform DEPLOY_ROOT=%s args=%s\n' "${DEPLOY_ROOT:-}" "$*" >>"$INIT_CALL_LOG"
[[ "${INIT_FAIL_STEP:-}" == "bootstrap-platform" ]] && exit 1
exit 0
EOF
  chmod +x "$TEST_ROOT/scripts/server/install-runner.sh" "$TEST_ROOT/scripts/install.sh" "$TEST_ROOT/scripts/bootstrap-platform.sh"
}

@test "bootstrap creates the blue slot, records success and writes the route" {
  run "$OPS" bootstrap test-app 1.0.0
  [ "$status" -eq 0 ]
  [ -f "$SHIM_STATE/services/app-test-app-blue" ]
  grep -q '"app":"test-app".*"version":"1.0.0".*"slot":"blue".*"action":"bootstrap".*"result":"success"' "$SHIM_STATE/releases.jsonl"
  grep -q 'app-test-app-blue:8080' "$TEST_ROOT/dynamic/test-app.yml"
  grep -q 'Host(`test-app.internal.example.com`)' "$TEST_ROOT/dynamic/test-app.yml"
}

@test "bootstrap is refused when a stable release already exists" {
  bootstrap
  run "$OPS" bootstrap test-app 2.0.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"já existe release estável"* ]]
}

@test "bootstrap is refused when any route file already exists" {
  printf 'http:\n  routers: {}\n' >"$TEST_ROOT/dynamic/test-app.yml"

  run "$OPS" bootstrap test-app 1.0.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"já existe arquivo de rota"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-blue" ]
  [ ! -f "$SHIM_STATE/releases.jsonl" ]
}

@test "bootstrap records a failure when the initial service cannot be created" {
  run env SHIM_DOCKER_FAIL_CREATE=1 OPS_DEPLOY_RETRY_MAX=1 "$OPS" bootstrap test-app 1.0.0
  [ "$status" -eq 1 ]
  grep -q '"action":"bootstrap".*"result":"failed".*"falha ao criar o serviço inicial"' "$SHIM_STATE/releases.jsonl"
  [ ! -f "$TEST_ROOT/dynamic/test-app.yml" ]
}

@test "bootstrap skips public verification when APP_VERIFY_PUBLIC=0" {
  mkdir -p "$TEST_ROOT/apps/no-public"
  sed -e 's/^APP_NAME=.*/APP_NAME=no-public/' \
    -e 's/^APP_DOMAIN=.*/APP_DOMAIN=no-public.internal.example.com/' \
    -e 's/^APP_VERIFY_PUBLIC=.*/APP_VERIFY_PUBLIC=0/' \
    "$BATS_TEST_DIRNAME/fixtures/apps/test-app/app.conf" >"$TEST_ROOT/apps/no-public/app.conf"
  touch "$SHIM_STATE/public-fail"

  run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" bootstrap no-public 1.0.0
  [ "$status" -eq 0 ]
  grep -q '"app":"no-public".*"action":"bootstrap".*"result":"success"' "$SHIM_STATE/releases.jsonl"
}

@test "recover recreates the desired slot from the route" {
  bootstrap
  rm -f "$SHIM_STATE/services/app-test-app-blue" "$SHIM_STATE/services/app-test-app-blue.replicas"
  run "$OPS" recover test-app
  [ "$status" -eq 0 ]
  [ -f "$SHIM_STATE/services/app-test-app-blue" ]
  grep -q 'app-test-app-blue:8080' "$TEST_ROOT/dynamic/test-app.yml"
  grep -q '"version":"1.0.0".*"slot":"blue".*"action":"recover".*"result":"success"' "$SHIM_STATE/releases.jsonl"
}

@test "recover inherits the ledger digest when the route matches the release" {
  bootstrap
  rm -f "$SHIM_STATE/services/app-test-app-blue" "$SHIM_STATE/services/app-test-app-blue.replicas"
  sed -i 's/ digest=sha256:[0-9a-f]*/ digest=/' "$TEST_ROOT/dynamic/test-app.yml"
  : >"$SHIM_LOG"

  run "$OPS" recover test-app
  [ "$status" -eq 0 ]
  grep -q "test-app:1.0.0@$TEST_DIGEST" "$SHIM_LOG"
}

@test "recover does not inherit a digest from a divergent ledger release" {
  bootstrap
  rm -f "$SHIM_STATE/services/app-test-app-blue" "$SHIM_STATE/services/app-test-app-blue.replicas"
  sed -i 's/^# ops-deploy route: .*/# ops-deploy route: app=test-app version=2.0.0 slot=blue digest=/' \
    "$TEST_ROOT/dynamic/test-app.yml"
  : >"$SHIM_LOG"

  run "$OPS" recover test-app
  [ "$status" -eq 1 ]
  [[ "$output" == *"ALLOW_MUTABLE_TAG"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-blue" ]

  run env OPS_DEPLOY_ALLOW_MUTABLE_TAG=1 "$OPS" recover test-app
  [ "$status" -eq 0 ]
  grep -q 'test-app:2.0.0' "$SHIM_LOG"
  ! grep -q "test-app:2.0.0@$TEST_DIGEST" "$SHIM_LOG"
}

@test "deploy without bootstrap is refused" {
  run "$OPS" deploy test-app 1.0.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"nenhuma release estável"* ]]
  [ ! -f "$TEST_ROOT/dynamic/test-app.yml" ]
}

@test "deploy rejects mutable versions such as latest" {
  run "$OPS" bootstrap test-app latest
  [ "$status" -eq 1 ]
  [[ "$output" == *"não é imutável"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-blue" ]
}

@test "bootstrap rejects version strings that are not SemVer" {
  run "$OPS" bootstrap test-app 1.2.3.4
  [ "$status" -eq 1 ]
  [[ "$output" == *"não é imutável"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-blue" ]
}

@test "bootstrap rejects SemVer build metadata that cannot be a Docker tag" {
  run "$OPS" bootstrap test-app 1.2.3+build.5
  [ "$status" -eq 1 ]
  [[ "$output" == *"não é imutável"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-blue" ]
}

@test "deploy requires an immutable digest" {
  bootstrap
  run env OPS_DEPLOY_ALLOW_MUTABLE_TAG=0 OPS_DEPLOY_IMAGE_DIGEST= "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"digest obrigatório"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-green" ]
}

@test "deploy rejects a malformed digest" {
  bootstrap
  run "$OPS" deploy test-app 1.0.1 --digest sha256:deadbeef
  [ "$status" -eq 1 ]
  [[ "$output" == *"digest inválido"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-green" ]
}

@test "deploy promotes the healthy candidate to the inactive slot" {
  bootstrap
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  [ -f "$SHIM_STATE/services/app-test-app-green" ]
  grep -q "test-app:1.0.1@$TEST_DIGEST" "$SHIM_LOG"
  grep -q 'app-test-app-green:8080' "$TEST_ROOT/dynamic/test-app.yml"
  grep -q '"version":"1.0.1".*"slot":"green".*"action":"deploy".*"result":"success".*"digest":"sha256:aaaa' "$SHIM_STATE/releases.jsonl"
  [ "$(cat "$SHIM_STATE/services/app-test-app-blue.replicas")" = "0" ]
}

@test "deploy keeps the active slot running when it is not healthy" {
  bootstrap
  echo blue >"$SHIM_STATE/unhealthy"
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"pré-condição falhou"* ]]
  grep -q 'app-test-app-blue:8080' "$TEST_ROOT/dynamic/test-app.yml"
  ! grep -q '"version":"1.0.1".*"result":"success"' "$SHIM_STATE/releases.jsonl"
}

@test "deploy rejects a sick candidate without switching traffic" {
  bootstrap
  echo green >"$SHIM_STATE/unhealthy"
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"tráfego mantido"* ]]
  grep -q 'app-test-app-blue:8080' "$TEST_ROOT/dynamic/test-app.yml"
  grep -q '"version":"1.0.1".*"slot":"green".*"action":"deploy".*"result":"failed"' "$SHIM_STATE/releases.jsonl"
  [ "$(cat "$SHIM_STATE/services/app-test-app-green.replicas")" = "0" ]
}

@test "deploy restores the previous route when the public check fails" {
  bootstrap
  echo 1.0.2 >"$SHIM_STATE/public-fail-version"
  run "$OPS" deploy test-app 1.0.2
  [ "$status" -eq 1 ]
  grep -q 'app-test-app-blue:8080' "$TEST_ROOT/dynamic/test-app.yml"
  [ "$(cat "$SHIM_STATE/services/app-test-app-green.replicas")" = "0" ]
  grep -q '"version":"1.0.2".*"result":"failed"' "$SHIM_STATE/releases.jsonl"
}

@test "verify prints machine readable health for the active slot" {
  bootstrap
  run "$OPS" verify test-app
  [ "$status" -eq 0 ]
  [[ "$output" == *'"app":"test-app"'* ]]
  [[ "$output" == *'"slot":"blue"'* ]]
  [[ "$output" == *'"healthy":true'* ]]
}

@test "verify requires a value for --slot" {
  bootstrap
  run "$OPS" verify test-app --slot
  [ "$status" -eq 2 ]
  [[ "$output" == *"faltou valor para --slot"* ]]
}

@test "status rejects unknown arguments" {
  bootstrap
  run "$OPS" status test-app --bogus
  [ "$status" -eq 2 ]
  [[ "$output" == *"argumento inválido para status"* ]]
}

@test "verify fails with exit 1 when the active slot is unhealthy" {
  bootstrap
  echo blue >"$SHIM_STATE/unhealthy"
  run "$OPS" verify test-app
  [ "$status" -eq 1 ]
  [[ "$output" == *'"healthy":false'* ]]
}

@test "verify escapes a non-JSON health body into valid JSON" {
  bootstrap
  printf '{"status":"healthy"}\nquoted "x" \\ slash\tend' >"$SHIM_STATE/weird-health-body"
  run "$OPS" verify test-app
  [ "$status" -eq 0 ]
  json_line="$(printf '%s\n' "$output" | grep '^{' | tail -n 1)"
  printf '%s' "$json_line" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["healthy"] is True; assert d["http_code"] == "200"; assert "quoted" in d["body"] and "slash" in d["body"]'
}

@test "verify fails with exit 1 when the health probe times out" {
  bootstrap
  run env SHIM_CURL_FORCE_TIMEOUT=1 "$OPS" verify test-app
  [ "$status" -eq 1 ]
  [[ "$output" == *'"healthy":false'* ]]
  [[ "$output" == *'"http_code":""'* ]]
}

@test "rollback restores the previous stable version and records the event" {
  bootstrap
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]

  run "$OPS" rollback test-app
  [ "$status" -eq 0 ]
  grep -q 'app-test-app-blue:8080' "$TEST_ROOT/dynamic/test-app.yml"
  grep -q '"version":"1.0.0".*"slot":"blue".*"action":"rollback".*"result":"success"' "$SHIM_STATE/releases.jsonl"
  grep -q '"message":"rollback de 1.0.1 para 1.0.0"' "$SHIM_STATE/releases.jsonl"
  [ "$(cat "$SHIM_STATE/services/app-test-app-green.replicas")" = "0" ]

  run "$OPS" status test-app
  [[ "$output" == *"versão ativa: 1.0.0"* ]]
}

@test "rollback refuses a version that is not in the stable history" {
  bootstrap
  run "$OPS" rollback test-app 9.9.9
  [ "$status" -eq 1 ]
  [[ "$output" == *"não consta como estável"* ]]
  grep -q 'app-test-app-blue:8080' "$TEST_ROOT/dynamic/test-app.yml"
}

@test "rollback refuses a legacy target without a digest unless explicitly allowed" {
  bootstrap
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  sed -i '/"version":"1.0.0".*"action":"bootstrap"/s/"digest":"[^"]*"/"digest":""/' \
    "$SHIM_STATE/releases.jsonl"

  run "$OPS" rollback test-app 1.0.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"ALLOW_MUTABLE_TAG"* ]]
  grep -q 'app-test-app-green:8080' "$TEST_ROOT/dynamic/test-app.yml"

  run env OPS_DEPLOY_ALLOW_MUTABLE_TAG=1 "$OPS" rollback test-app 1.0.0
  [ "$status" -eq 0 ]
  grep -q 'app-test-app-blue:8080' "$TEST_ROOT/dynamic/test-app.yml"
}

@test "rollback failure after switching keeps the restored version for diagnosis" {
  bootstrap
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  echo 1.0.0 >"$SHIM_STATE/public-fail-version"

  run "$OPS" rollback test-app
  [ "$status" -eq 1 ]
  grep -q 'app-test-app-blue:8080' "$TEST_ROOT/dynamic/test-app.yml"
  grep -q '"action":"rollback".*"result":"failed".*"verificação pública reprovada' "$SHIM_STATE/releases.jsonl"
  [[ "$output" == *"ALERTA CRÍTICO"* ]]
}

@test "status supports json output and a deploy plus rollback produce distinct records" {
  bootstrap
  run "$OPS" deploy test-app 1.1.0
  [ "$status" -eq 0 ]
  run "$OPS" rollback test-app 1.0.0
  [ "$status" -eq 0 ]

  run "$OPS" status test-app --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"active_version":"1.0.0"'* ]]
  [[ "$output" == *'"active_slot":"blue"'* ]]

  [ "$(grep -c '"action":"deploy","result":"success"' "$SHIM_STATE/releases.jsonl")" -eq 1 ]
  [ "$(grep -c '"action":"rollback","result":"success"' "$SHIM_STATE/releases.jsonl")" -eq 1 ]
  grep -q '"commit":"deadbeef".*"checksum":"[0-9a-f]\{64\}"' "$SHIM_STATE/releases.jsonl"
  grep -q '"author":"tester"' "$SHIM_STATE/releases.jsonl"
}

@test "status lists up to five stable versions with deployment date and health" {
  bootstrap
  for v in 1.0.1 1.0.2 1.0.3 1.0.4 1.0.5 1.0.6; do
    run "$OPS" deploy test-app "$v"
    [ "$status" -eq 0 ]
  done

  run "$OPS" status test-app --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"retention_limit":5'* ]]
  [[ "$output" == *'"version":"1.0.6"'* ]]
  [[ "$output" == *'"deployed_at":'* ]]
  [[ "$output" == *'"healthy":true'* ]]
  [ "$(printf '%s' "$output" | grep -o '"version":"[0-9.]*"' | wc -l)" -eq 5 ]
  [[ "$output" != *'"version":"1.0.0"'* ]]

  run "$OPS" status test-app
  [ "$status" -eq 0 ]
  [[ "$output" == *"versões estáveis disponíveis (até 5)"* ]]
  [[ "$output" == *"saudável=sim"* ]]
}

@test "deploy keeps the persistent volume mount and never removes volumes" {
  bootstrap
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  grep -q 'type=volume,source=test-app-data,target=/data' "$SHIM_LOG"
  ! grep -q 'volume rm' "$SHIM_LOG"
}

@test "deploy applies runtime hardening flags" {
  bootstrap
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  grep -q -- '--read-only' "$SHIM_LOG"
  grep -q -- '--security-opt no-new-privileges:true' "$SHIM_LOG"
  grep -q -- '--cap-drop ALL' "$SHIM_LOG"
  grep -q -- '--limit-memory 256M' "$SHIM_LOG"
  grep -q -- '--limit-cpu 0.50' "$SHIM_LOG"
  grep -q -- '--limit-pids 128' "$SHIM_LOG"
  grep -q -- '--stop-grace-period 30s' "$SHIM_LOG"
  grep -q -- '--log-opt max-size=10m' "$SHIM_LOG"
  grep -q 'type=tmpfs,destination=/tmp,tmpfs-size=16777216' "$SHIM_LOG"
}

@test "deploy falls back when service create lacks --security-opt" {
  bootstrap
  : >"$SHIM_LOG"
  run env SHIM_DOCKER_NO_SECURITY_OPT=1 "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  [[ "$output" == *"no-new-privileges"* ]]
  ! grep -q -- '--security-opt no-new-privileges:true' "$SHIM_LOG"
  grep -q -- '--cap-drop ALL' "$SHIM_LOG"
}

@test "dry-run bootstrap does not create services, routes or ledger entries" {
  run env OPS_DEPLOY_DRY_RUN=1 OPS_DEPLOY_PROBE_MODE=docker "$OPS" bootstrap test-app 1.0.0
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-blue" ]
  [ ! -f "$TEST_ROOT/dynamic/test-app.yml" ]
  [ ! -f "$SHIM_STATE/releases.jsonl" ]
}

@test "dry-run deploy previews without changing the route or ledger" {
  bootstrap
  route_before="$(cat "$TEST_ROOT/dynamic/test-app.yml")"
  ledger_before="$(cat "$SHIM_STATE/releases.jsonl")"

  run env OPS_DEPLOY_DRY_RUN=1 OPS_DEPLOY_PROBE_MODE=docker "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-green" ]
  [ "$(cat "$TEST_ROOT/dynamic/test-app.yml")" = "$route_before" ]
  [ "$(cat "$SHIM_STATE/releases.jsonl")" = "$ledger_before" ]
}

@test "deploy continues when a failed create actually created the service" {
  bootstrap
  run env SHIM_DOCKER_PARTIAL_CREATE=1 OPS_DEPLOY_RETRY_MAX=2 "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  [ -f "$SHIM_STATE/services/app-test-app-green" ]
  grep -q 'app-test-app-green:8080' "$TEST_ROOT/dynamic/test-app.yml"
  grep -q '"version":"1.0.1".*"slot":"green".*"action":"deploy".*"result":"success"' "$SHIM_STATE/releases.jsonl"
}

@test "app.conf rejects a non-boolean APP_READ_ONLY instead of enabling writes" {
  mkdir -p "$TEST_ROOT/apps/bad-read-only"
  sed 's/^APP_NAME=.*/APP_NAME=bad-read-only/' \
    "$BATS_TEST_DIRNAME/fixtures/apps/test-app/app.conf" >"$TEST_ROOT/apps/bad-read-only/app.conf"
  echo 'APP_READ_ONLY=true' >>"$TEST_ROOT/apps/bad-read-only/app.conf"

  run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" status bad-read-only
  [ "$status" -eq 1 ]
  [[ "$output" == *"APP_READ_ONLY deve ser 0 ou 1"* ]]
}

@test "app.conf rejects an invalid APP_PIDS_LIMIT instead of dropping the limit" {
  mkdir -p "$TEST_ROOT/apps/bad-pids"
  sed 's/^APP_NAME=.*/APP_NAME=bad-pids/' \
    "$BATS_TEST_DIRNAME/fixtures/apps/test-app/app.conf" >"$TEST_ROOT/apps/bad-pids/app.conf"
  echo 'APP_PIDS_LIMIT=many' >>"$TEST_ROOT/apps/bad-pids/app.conf"

  run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" status bad-pids
  [ "$status" -eq 1 ]
  [[ "$output" == *"APP_PIDS_LIMIT inválido"* ]]
}

@test "app.conf rejects a glob in APP_SECRETS instead of expanding it" {
  mkdir -p "$TEST_ROOT/apps/bad-secrets"
  sed 's/^APP_NAME=.*/APP_NAME=bad-secrets/' \
    "$BATS_TEST_DIRNAME/fixtures/apps/test-app/app.conf" >"$TEST_ROOT/apps/bad-secrets/app.conf"
  echo 'APP_SECRETS="*"' >>"$TEST_ROOT/apps/bad-secrets/app.conf"

  run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" bootstrap bad-secrets 1.0.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"nome de segredo inválido"* ]]
}

@test "recover validates APP_SECRETS before removing the active service" {
  mkdir -p "$TEST_ROOT/apps/test-app"
  cp "$BATS_TEST_DIRNAME/fixtures/apps/test-app/app.conf" "$TEST_ROOT/apps/test-app/app.conf"
  run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" bootstrap test-app 1.0.0
  [ "$status" -eq 0 ]
  [ -f "$SHIM_STATE/services/app-test-app-blue" ]

  printf 'APP_SECRETS="-broken"\n' >>"$TEST_ROOT/apps/test-app/app.conf"
  route_before="$(cat "$TEST_ROOT/dynamic/test-app.yml")"
  ledger_before="$(cat "$SHIM_STATE/releases.jsonl")"

  run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" recover test-app
  [ "$status" -eq 1 ]
  [[ "$output" == *"nome de segredo inválido"* ]]
  [ -f "$SHIM_STATE/services/app-test-app-blue" ]
  [ "$(cat "$TEST_ROOT/dynamic/test-app.yml")" = "$route_before" ]
  [ "$(cat "$SHIM_STATE/releases.jsonl")" = "$ledger_before" ]
}

@test "recover rejects unexpected extra arguments" {
  bootstrap
  run "$OPS" recover test-app --bogus
  [ "$status" -eq 2 ]
  [[ "$output" == *"argumento inválido para recover"* ]]
}

@test "rollback rejects unexpected extra arguments" {
  bootstrap
  route_before="$(cat "$TEST_ROOT/dynamic/test-app.yml")"
  run "$OPS" rollback test-app 1.0.0 --digest "$TEST_DIGEST"
  [ "$status" -eq 2 ]
  [[ "$output" == *"argumento inválido para rollback"* ]]
  [ "$(cat "$TEST_ROOT/dynamic/test-app.yml")" = "$route_before" ]
}

@test "APP_KEEP_VERSIONS accepts a decimal value with a leading zero" {
  mkdir -p "$TEST_ROOT/apps/zero-versions"
  sed 's/^APP_NAME=.*/APP_NAME=zero-versions/' \
    "$BATS_TEST_DIRNAME/fixtures/apps/test-app/app.conf" >"$TEST_ROOT/apps/zero-versions/app.conf"
  echo 'APP_KEEP_VERSIONS=08' >>"$TEST_ROOT/apps/zero-versions/app.conf"

  run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" status zero-versions --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"retention_limit":8'* ]]
}

@test "dry-run deploy does not sleep for the drain window" {
  command -v timeout >/dev/null 2>&1 || skip "timeout não disponível"
  timeout --version >/dev/null 2>&1 || skip "GNU timeout não disponível"
  bootstrap

  run timeout 3 env OPS_DEPLOY_DRY_RUN=1 OPS_DEPLOY_PROBE_MODE=docker \
    OPS_DEPLOY_DRAIN_SECONDS=30 "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
}

@test "doctor reports ok for a consistent desired, ledger, runtime and observed state" {
  bootstrap
  run "$OPS" doctor test-app --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"state":"ok"'* ]]
  [[ "$output" == *'"consistent":true'* ]]
  [[ "$output" == *'"runtime":{"status":"present","replicas":"1"}'* ]]
  [[ "$output" == *'"observed":{"status":"ok","version":"1.0.0"}'* ]]
}

@test "doctor reports apply-pending and deploy is blocked while Traefik serves a stale version" {
  bootstrap
  echo 0.9.9 >"$SHIM_STATE/public-version"
  run "$OPS" doctor test-app --json
  [ "$status" -eq 1 ]
  [[ "$output" == *'"state":"apply-pending"'* ]]

  route_before="$(cat "$TEST_ROOT/dynamic/test-app.yml")"
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"divergência observada"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-green" ]
  [ "$(cat "$TEST_ROOT/dynamic/test-app.yml")" = "$route_before" ]
}

@test "deploy requires a version-confirming probe unless explicitly overridden" {
  mkdir -p "$TEST_ROOT/apps/unverified"
  sed -e 's/^APP_NAME=.*/APP_NAME=unverified/' \
    -e 's/^APP_DOMAIN=.*/APP_DOMAIN=unverified.internal.example.com/' \
    -e 's/^APP_PUBLIC_EXPECT_VERSION=.*/APP_PUBLIC_EXPECT_VERSION=0/' \
    "$BATS_TEST_DIRNAME/fixtures/apps/test-app/app.conf" >"$TEST_ROOT/apps/unverified/app.conf"

  run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" bootstrap unverified 1.0.0
  [ "$status" -eq 0 ]

  run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" deploy unverified 1.0.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"sem confirmação de versão servida"* ]]
  [ ! -f "$SHIM_STATE/services/app-unverified-green" ]

  run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" OPS_DEPLOY_ALLOW_UNVERIFIED=1 "$OPS" deploy unverified 1.0.1
  [ "$status" -eq 0 ]
  grep -q 'app-unverified-green:8080' "$TEST_ROOT/dynamic/unverified.yml"
}

@test "deploy restores the route when the public version does not match the candidate" {
  bootstrap
  echo 1.0.1 >"$SHIM_STATE/public-stale-for-version"
  echo 0.9.9 >"$SHIM_STATE/public-stale-version"

  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"verificação pública reprovada"* ]]
  grep -q 'app-test-app-blue:8080' "$TEST_ROOT/dynamic/test-app.yml"
  grep -q '"version":"1.0.1".*"action":"deploy".*"result":"failed"' "$SHIM_STATE/releases.jsonl"
}

@test "ledger repairs an incomplete final record before appending a new one" {
  bootstrap
  printf '{"ts":"broken"' >>"$SHIM_STATE/releases.jsonl"

  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  ! grep -q 'broken' "$SHIM_STATE/releases.jsonl"
  grep -q '"version":"1.0.1".*"action":"deploy".*"result":"success"' "$SHIM_STATE/releases.jsonl"
}

@test "failed rollback blocks the next deploy and preserves the serving slot" {
  bootstrap
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  echo 1.0.0 >"$SHIM_STATE/public-fail-version"

  run "$OPS" rollback test-app
  [ "$status" -eq 1 ]
  [ -f "$SHIM_STATE/services/app-test-app-blue" ]

  run "$OPS" doctor test-app --json
  [ "$status" -eq 2 ]
  [[ "$output" == *'"state":"ledger-drift"'* ]]

  route_before="$(cat "$TEST_ROOT/dynamic/test-app.yml")"
  : >"$SHIM_LOG"
  run "$OPS" deploy test-app 2.0.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"divergência"* ]]
  [ -f "$SHIM_STATE/services/app-test-app-blue" ]
  [ "$(cat "$TEST_ROOT/dynamic/test-app.yml")" = "$route_before" ]
  ! grep -q 'test-app:2.0.0' "$SHIM_LOG"
}

@test "reconcile --accept-route unblocks deploys after a failed rollback" {
  bootstrap
  run "$OPS" deploy test-app 1.0.1
  [ "$status" -eq 0 ]
  echo 1.0.0 >"$SHIM_STATE/public-fail-version"
  run "$OPS" rollback test-app
  [ "$status" -eq 1 ]

  run "$OPS" reconcile test-app --accept-route
  [ "$status" -eq 0 ]
  grep -q '"version":"1.0.0".*"slot":"blue".*"action":"reconcile".*"result":"success"' "$SHIM_STATE/releases.jsonl"

  rm -f "$SHIM_STATE/public-fail-version"
  run "$OPS" deploy test-app 2.0.0
  [ "$status" -eq 0 ]
  grep -q 'app-test-app-green:8080' "$TEST_ROOT/dynamic/test-app.yml"
  grep -q '"version":"2.0.0".*"slot":"green".*"action":"deploy".*"result":"success"' "$SHIM_STATE/releases.jsonl"
}

@test "reconcile rejects conflicting accept flags" {
  bootstrap
  route_before="$(cat "$TEST_ROOT/dynamic/test-app.yml")"
  ledger_before="$(cat "$SHIM_STATE/releases.jsonl")"

  run "$OPS" reconcile test-app --accept-route --accept-ledger
  [ "$status" -eq 2 ]
  [[ "$output" == *"use apenas um"* ]]
  [ "$(cat "$TEST_ROOT/dynamic/test-app.yml")" = "$route_before" ]
  [ "$(cat "$SHIM_STATE/releases.jsonl")" = "$ledger_before" ]
}

@test "recover rejects invalid resource settings before touching the active service" {
  for setting in APP_LOG_MAX_SIZE=lots APP_MEMORY_LIMIT=abc APP_CPU_LIMIT=fast APP_STOP_GRACE_PERIOD=soon; do
    field="${setting%%=*}"
    app="bad-$(printf '%s' "$field" | tr '[:upper:]_' '[:lower:]-')"
    mkdir -p "$TEST_ROOT/apps/$app"
    sed -e "s/^APP_NAME=.*/APP_NAME=$app/" \
      -e "s/^APP_DOMAIN=.*/APP_DOMAIN=$app.internal.example.com/" \
      "$BATS_TEST_DIRNAME/fixtures/apps/test-app/app.conf" >"$TEST_ROOT/apps/$app/app.conf"

    run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" bootstrap "$app" 1.0.0
    [ "$status" -eq 0 ]
    echo "$setting" >>"$TEST_ROOT/apps/$app/app.conf"
    route_before="$(cat "$TEST_ROOT/dynamic/$app.yml")"
    ledger_before="$(cat "$SHIM_STATE/releases.jsonl")"

    run env OPS_DEPLOY_APPS_DIR="$TEST_ROOT/apps" "$OPS" recover "$app"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$field"* ]]
    [ -f "$SHIM_STATE/services/app-$app-blue" ]
    [ "$(cat "$TEST_ROOT/dynamic/$app.yml")" = "$route_before" ]
    [ "$(cat "$SHIM_STATE/releases.jsonl")" = "$ledger_before" ]
  done
}


@test "recover requires --from-ledger when the route is missing" {
  bootstrap
  rm -f "$TEST_ROOT/dynamic/test-app.yml" "$SHIM_STATE/services/app-test-app-blue" "$SHIM_STATE/services/app-test-app-blue.replicas"

  run "$OPS" recover test-app
  [ "$status" -eq 1 ]
  [[ "$output" == *"--from-ledger"* ]]
  [ ! -f "$SHIM_STATE/services/app-test-app-blue" ]

  run "$OPS" recover test-app --from-ledger
  [ "$status" -eq 0 ]
  [ -f "$SHIM_STATE/services/app-test-app-blue" ]
  [ -f "$TEST_ROOT/dynamic/test-app.yml" ]
}

@test "doctor detects route and ledger digest divergence" {
  bootstrap
  digest="sha256:$(printf 'b%.0s' {1..64})"
  sed -i "s/digest=sha256:[0-9a-f]*/digest=$digest/" "$TEST_ROOT/dynamic/test-app.yml"

  run "$OPS" doctor test-app --json
  [ "$status" -eq 2 ]
  [[ "$output" == *'"state":"ledger-drift"'* ]]
  [[ "$output" == *'"consistent":false'* ]]
  [[ "$output" == *'"ledger":{"version":"1.0.0","slot":"blue","digest":"'"$TEST_DIGEST"'"'* ]]

  run "$OPS" status test-app --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"consistent":false'* ]]
}

@test "recover validates Docker network and secrets before removing the service" {
  bootstrap
  route_before="$(cat "$TEST_ROOT/dynamic/test-app.yml")"
  ledger_before="$(cat "$SHIM_STATE/releases.jsonl")"

  run env SHIM_DOCKER_MISSING_NETWORK=public "$OPS" recover test-app
  [ "$status" -eq 1 ]
  [[ "$output" == *"rede Docker"* ]]
  [ -f "$SHIM_STATE/services/app-test-app-blue" ]

  run env SHIM_DOCKER_MISSING_SECRETS=test_app_token "$OPS" recover test-app
  [ "$status" -eq 1 ]
  [[ "$output" == *"segredo Docker"* ]]
  [ -f "$SHIM_STATE/services/app-test-app-blue" ]
  [ "$(cat "$TEST_ROOT/dynamic/test-app.yml")" = "$route_before" ]
  [ "$(cat "$SHIM_STATE/releases.jsonl")" = "$ledger_before" ]
}

@test "init is listed in help and init --help documents flags" {
  run "$OPS" help
  [ "$status" -eq 0 ]
  [[ "$output" == *"ops-deploy init"* ]]

  run "$OPS" init --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--domain"* ]]
  [[ "$output" == *"--acme-email"* ]]
  [[ "$output" == *"--grafana-admin-user"* ]]
  [[ "$output" == *"--traefik-admin-user"* ]]
  [[ "$output" == *"--swarm-addr"* ]]
  [[ "$output" == *"--ssh-port"* ]]
  [[ "$output" == *"--runner-url"* ]]
  [[ "$output" == *"--non-interactive"* ]]
  [[ "$output" == *"--yes"* ]]
}

@test "init rejects unknown arguments" {
  run "$OPS" init --bogus
  [ "$status" -eq 2 ]
  [[ "$output" == *"argumento inválido para init"* ]]
}

@test "init refuses non-root without calling installation scripts" {
  init_setup
  run env SHIM_NON_ROOT=1 "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"root"* ]]
  [ ! -s "$INIT_CALL_LOG" ]
  [ ! -f "$TEST_ROOT/deploy-root/.env" ]
}

@test "init refuses unsupported OS before mutating" {
  init_setup
  printf 'ID=debian\nVERSION_ID="12"\n' >"$OPS_DEPLOY_INIT_OS_RELEASE"
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Ubuntu 24.04"* ]]
  [ ! -s "$INIT_CALL_LOG" ]
}

@test "init refuses insufficient memory and low disk before mutating" {
  init_setup
  printf 'MemTotal:        512000 kB\n' >"$OPS_DEPLOY_INIT_MEMINFO"
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"memória insuficiente"* ]]
  [ ! -s "$INIT_CALL_LOG" ]

  printf 'MemTotal:        4096000 kB\n' >"$OPS_DEPLOY_INIT_MEMINFO"
  run env SHIM_DF_AVAIL_KB=1024 "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"disco livre insuficiente"* ]]
  [ ! -s "$INIT_CALL_LOG" ]
}

@test "init refuses occupied ports 80 and 443 before mutating" {
  init_setup
  for port in 80 443; do
    : >"$INIT_CALL_LOG"
    run env SHIM_SS_OCCUPIED="$port" "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"porta $port"* ]]
    [ ! -s "$INIT_CALL_LOG" ]
  done
}

@test "init validates domain, email, admin users and SSH port" {
  init_setup
  run "$OPS" init --non-interactive --yes --domain bad_domain --acme-email ops@lab.example.test \
    --grafana-admin-user grafana-admin --traefik-admin-user traefik-admin
  [ "$status" -eq 1 ]
  [[ "$output" == *"domínio inválido"* ]]

  run "$OPS" init --non-interactive --yes --domain lab.example.test --acme-email not-an-email \
    --grafana-admin-user grafana-admin --traefik-admin-user traefik-admin
  [ "$status" -eq 1 ]
  [[ "$output" == *"e-mail ACME inválido"* ]]

  run "$OPS" init --non-interactive --yes --domain lab.example.test --acme-email ops@lab.example.test \
    --grafana-admin-user 'bad user' --traefik-admin-user traefik-admin
  [ "$status" -eq 1 ]
  [[ "$output" == *"grafana-admin-user inválido"* ]]

  run "$OPS" init --non-interactive --yes --domain lab.example.test --acme-email ops@lab.example.test \
    --grafana-admin-user grafana-admin --traefik-admin-user traefik-admin --ssh-port 70000
  [ "$status" -eq 1 ]
  [[ "$output" == *"ssh-port inválido"* ]]
  [ ! -s "$INIT_CALL_LOG" ]
}

@test "init non-interactive requires mandatory values" {
  init_setup
  run "$OPS" init --non-interactive --yes --acme-email ops@lab.example.test \
    --grafana-admin-user grafana-admin --traefik-admin-user traefik-admin
  [ "$status" -eq 2 ]
  [[ "$output" == *"--domain"* ]]
  [ ! -s "$INIT_CALL_LOG" ]
}

@test "init collects inputs interactively and confirms before mutating" {
  init_setup
  run bash -c 'printf "%s\n" "lab.example.test" "ops@lab.example.test" "grafana-admin" "traefik-admin" "22" "s" "s" "n" | "$1" init' _ "$OPS"
  [ "$status" -eq 0 ]
  [ "$(awk '{print $1}' "$INIT_CALL_LOG" | paste -sd, -)" = "harden-system,harden-ssh,firewall,install-docker,init-swarm,install-package,bootstrap-platform" ]
  grep -q '^done:harden-ssh$' "$OPS_DEPLOY_STATE_DIR/init.state"
  grep -q '^skipped:install-runner$' "$OPS_DEPLOY_STATE_DIR/init.state"
}

@test "init aborts without mutating when confirmation is denied" {
  init_setup
  run bash -c 'printf "%s\n" "lab.example.test" "ops@lab.example.test" "grafana-admin" "traefik-admin" "22" "n" | "$1" init' _ "$OPS"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cancelada"* ]]
  [ ! -s "$INIT_CALL_LOG" ]
  [ ! -f "$OPS_DEPLOY_STATE_DIR/init.state" ]

  run "$OPS" init --non-interactive "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cancelada"* ]]
  [ ! -s "$INIT_CALL_LOG" ]
}

@test "init persists state without secrets and resumes without repeating steps" {
  init_setup
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  state="$OPS_DEPLOY_STATE_DIR/init.state"
  grep -q '^domain=lab.example.test$' "$state"
  grep -q '^acme_email=ops@lab.example.test$' "$state"
  grep -q '^grafana_admin_user=grafana-admin$' "$state"
  grep -q '^traefik_admin_user=traefik-admin$' "$state"
  grep -q '^done:harden-system$' "$state"
  grep -q '^done:bootstrap-platform$' "$state"
  grep -q '^skipped:install-runner$' "$state"
  ! grep -q 'shimpw' "$state"
  calls_before="$(cat "$INIT_CALL_LOG")"

  run "$OPS" init --non-interactive --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$INIT_CALL_LOG")" = "$calls_before" ]
  [[ "$output" == *"já concluída"* ]]
  [[ "$output" == *"previamente"* || "$output" == *"pulada"* ]]
  [[ "$output" != *"shimpw"* ]]
}

@test "init refuses a concurrent execution while the init lock is held" {
  init_setup
  mkdir -p "$OPS_DEPLOY_STATE_DIR"
  (
    exec 9>"$OPS_DEPLOY_STATE_DIR/init.lock"
    flock -n 9 || exit 1
    touch "$TEST_ROOT/lock-held"
    sleep 3
  ) &
  holder=$!
  for _ in $(seq 1 50); do
    [ -f "$TEST_ROOT/lock-held" ] && break
    sleep 0.1
  done
  [ -f "$TEST_ROOT/lock-held" ]

  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"em andamento"* ]]
  [ ! -s "$INIT_CALL_LOG" ]
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
}

@test "init orchestrates steps in order with firewall parameters and swarm address" {
  init_setup
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}" --ssh-port 2222 --swarm-addr 10.99.0.44
  [ "$status" -eq 0 ]
  [ "$(awk '{print $1}' "$INIT_CALL_LOG" | paste -sd, -)" = "harden-system,harden-ssh,firewall,install-docker,init-swarm,install-package,bootstrap-platform" ]
  grep -q '^firewall args= SSH_PORT=2222 SWARM_CIDR=10.20.0.0/24$' "$INIT_CALL_LOG"
  grep -q '^init-swarm args=10.99.0.44 ' "$INIT_CALL_LOG"
  grep -q "install-package INSTALL_DIR=$TEST_ROOT/deploy-root STATE_DIR=$TEST_ROOT/state" "$INIT_CALL_LOG"
  grep -q "bootstrap-platform DEPLOY_ROOT=$TEST_ROOT/deploy-root args=$" "$INIT_CALL_LOG"
  grep -q '^skipped:install-runner$' "$OPS_DEPLOY_STATE_DIR/init.state"
}

@test "init derives the swarm advertise address from the default route" {
  init_setup
  export SHIM_PUBLIC_IP="10.20.30.40"
  export SHIM_LOCAL_IP="10.20.30.40"
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  grep -q '^init-swarm args=10.20.30.40 ' "$INIT_CALL_LOG"
}

@test "init rejects an invalid swarm address override" {
  init_setup
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}" --swarm-addr 999.1.1.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"swarm-addr inválido"* ]]
  [ ! -s "$INIT_CALL_LOG" ]
}

@test "init stops on step failure and resumes from the failed step" {
  init_setup
  run env INIT_FAIL_STEP=firewall "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  state="$OPS_DEPLOY_STATE_DIR/init.state"
  grep -q '^done:harden-system$' "$state"
  grep -q '^done:harden-ssh$' "$state"
  ! grep -q '^done:firewall$' "$state"
  [ "$(awk '{print $1}' "$INIT_CALL_LOG" | paste -sd, -)" = "harden-system,harden-ssh,firewall" ]
  [ ! -f "$TEST_ROOT/deploy-root/.env" ]

  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  [ "$(awk '{print $1}' "$INIT_CALL_LOG" | paste -sd, -)" = "harden-system,harden-ssh,firewall,firewall,install-docker,init-swarm,install-package,bootstrap-platform" ]
  grep -q '^done:firewall$' "$state"
}

@test "init warns about lockout, skips harden-ssh on refusal and recommends reboot" {
  init_setup
  run bash -c 'printf "%s\n" "lab.example.test" "ops@lab.example.test" "grafana-admin" "traefik-admin" "22" "s" "n" "n" | "$1" init' _ "$OPS"
  [ "$status" -eq 0 ]
  ! grep -q '^harden-ssh ' "$INIT_CALL_LOG"
  state="$OPS_DEPLOY_STATE_DIR/init.state"
  grep -q '^done:harden-system$' "$state"
  grep -q '^skipped:harden-ssh$' "$state"
  grep -q '^reboot_recommended=1$' "$state"
  [[ "$output" == *"lockout"* ]]
  [[ "$output" == *"reiniciar"* ]]

  calls_before="$(cat "$INIT_CALL_LOG")"
  run "$OPS" init --non-interactive --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$INIT_CALL_LOG")" = "$calls_before" ]
  [[ "$output" == *"harden-ssh marcada como pulada"* ]]
}

@test "init requires confirmation when DNS diverges and accepts --yes" {
  init_setup
  sed -i 's/^203\.0\.113\.10 monitor/198.51.100.20 monitor/' "$SHIM_STATE/dns"
  run "$OPS" init --non-interactive "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"monitor.lab.example.test"* ]]
  [[ "$output" == *"esperado 203.0.113.10"* ]]
  [[ "$output" == *"198.51.100.20"* ]]
  [ ! -s "$INIT_CALL_LOG" ]

  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DNS divergente para monitor.lab.example.test"* ]]
}

@test "init alerts on CGNAT before proceeding" {
  init_setup
  sed -i 's/203\.0\.113\.10/100.64.5.20/g' "$SHIM_STATE/dns"
  export SHIM_PUBLIC_IP="100.64.5.20"
  export SHIM_LOCAL_IP="100.64.5.20"
  run "$OPS" init --non-interactive "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CGNAT"* ]]
  [ ! -s "$INIT_CALL_LOG" ]

  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"CGNAT detectado"* ]]
}

@test "init alerts on Cloudflare proxy before proceeding" {
  init_setup
  printf '104.16.1.10 traefik.lab.example.test\n104.16.1.10 monitor.lab.example.test\n104.16.1.10 grafana.lab.example.test\n' >"$SHIM_STATE/dns"
  export SHIM_CURL_CLOUDFLARE=1
  run "$OPS" init --non-interactive "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Cloudflare"* ]]
  [ ! -s "$INIT_CALL_LOG" ]

  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Proxy Cloudflare detectado"* ]]
}

@test "init requires confirmation when the public IP service is unavailable" {
  init_setup
  run env SHIM_CURL_IP_FAIL=1 "$OPS" init --non-interactive "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"IP público"* ]]
  [ ! -s "$INIT_CALL_LOG" ]

  run env SHIM_CURL_IP_FAIL=1 "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"IP público indisponível"* ]]
  [[ "$output" == *"IP público: indisponível"* ]]
}

@test "init requires confirmation when the port 80 probe is rejected" {
  init_setup
  run env SHIM_CURL_PROBE_OK=0 "$OPS" init --non-interactive "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"porta 80 reprovada"* ]]
  [ ! -s "$INIT_CALL_LOG" ]

  run env SHIM_CURL_PROBE_OK=0 "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Sonda externa da porta 80: reprovada"* ]]
}

@test "init requires confirmation when the port 80 probe is not configured" {
  init_setup
  run env OPS_DEPLOY_INIT_PORT80_PROBE_URL="" "$OPS" init --non-interactive "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"não configurada"* ]]
  [ ! -s "$INIT_CALL_LOG" ]

  run env OPS_DEPLOY_INIT_PORT80_PROBE_URL="" "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Sonda externa da porta 80: não configurada"* ]]
}

@test "init creates Docker Secrets via stdin and displays credentials only once" {
  init_setup
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  [ -f "$SHIM_STATE/secrets/traefik_dashboard_users" ]
  [ -f "$SHIM_STATE/secrets/grafana_admin_password" ]
  traefik_secret="$(cat "$SHIM_STATE/secrets/traefik_dashboard_users")"
  grafana_secret="$(cat "$SHIM_STATE/secrets/grafana_admin_password")"
  [ "$grafana_secret" = "shimpw2" ]
  [[ "$traefik_secret" == 'traefik-admin:$apr1$shim$'* ]]
  [[ "$traefik_secret" != *"shimpw1"* ]]
  [[ "$output" == *"GUARDE AGORA"* ]]
  [ "$(printf '%s' "$output" | grep -o 'shimpw1' | wc -l)" -eq 1 ]
  [ "$(printf '%s' "$output" | grep -o 'shimpw2' | wc -l)" -eq 1 ]
  ! grep -q 'shimpw' "$TEST_ROOT/deploy-root/.env"
  ! grep -q 'shimpw' "$OPS_DEPLOY_STATE_DIR/init.state"
  ! grep -q 'shimpw' "$SHIM_LOG"
  ! grep -q 'shimpw' "$INIT_CALL_LOG"
  grep -q '^done:create-secrets$' "$OPS_DEPLOY_STATE_DIR/init.state"
}

@test "init preserves existing Docker Secrets without regenerating credentials" {
  init_setup
  mkdir -p "$SHIM_STATE/secrets"
  printf 'existing-grafana-pw' >"$SHIM_STATE/secrets/grafana_admin_password"
  printf 'traefik-admin:$apr1$existing$deadbeef' >"$SHIM_STATE/secrets/traefik_dashboard_users"
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  [ "$(cat "$SHIM_STATE/secrets/grafana_admin_password")" = "existing-grafana-pw" ]
  [ "$(cat "$SHIM_STATE/secrets/traefik_dashboard_users")" = 'traefik-admin:$apr1$existing$deadbeef' ]
  [[ "$output" == *"mantendo o existente"* ]]
  [[ "$output" != *"GUARDE AGORA"* ]]
  ! grep -q 'secret create' "$SHIM_LOG"
}

@test "init does not persist generated secrets when secret creation fails" {
  init_setup
  run env SHIM_DOCKER_FAIL_SECRET_CREATE=1 "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 1 ]
  ! grep -q 'shimpw' "$TEST_ROOT/deploy-root/.env"
  ! grep -q 'shimpw' "$OPS_DEPLOY_STATE_DIR/init.state"
  ! grep -q 'shimpw' "$SHIM_LOG"
  ! grep -q '^done:create-secrets$' "$OPS_DEPLOY_STATE_DIR/init.state"
}

@test "init writes a 600 .env with only non-sensitive keys and preserves extras" {
  init_setup
  mkdir -p "$TEST_ROOT/deploy-root"
  printf 'EXTRA_SETTING=keep-me\nGRAFANA_ADMIN_PASSWORD=oldsecret\nTRAEFIK_ADMIN_PASSWORD=oldsecret\n' >"$TEST_ROOT/deploy-root/.env"
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  env_file="$TEST_ROOT/deploy-root/.env"
  [ "$(stat -c '%a' "$env_file")" = "600" ]
  grep -q '^DOMAIN=lab.example.test$' "$env_file"
  grep -q '^ACME_EMAIL=ops@lab.example.test$' "$env_file"
  grep -q "^DEPLOY_ROOT=$TEST_ROOT/deploy-root$" "$env_file"
  grep -q '^GRAFANA_ADMIN_USER=grafana-admin$' "$env_file"
  grep -q '^TRAEFIK_ADMIN_USER=traefik-admin$' "$env_file"
  grep -q '^EXTRA_SETTING=keep-me$' "$env_file"
  ! grep -q 'PASSWORD' "$env_file"
  ! grep -q 'shimpw' "$env_file"
  ! grep -q 'oldsecret' "$env_file"
}

@test "bootstrap-platform succeeds with a password-free .env when secrets already exist" {
  init_setup
  boot_root="$TEST_ROOT/bootstrap-root"
  mkdir -p "$boot_root/deploy/traefik/dynamic" "$SHIM_STATE/secrets"
  printf 'DOMAIN=lab.example.test\nACME_EMAIL=ops@lab.example.test\nDEPLOY_ROOT=%s\nGRAFANA_ADMIN_USER=grafana-admin\nTRAEFIK_ADMIN_USER=traefik-admin\n' "$boot_root" >"$boot_root/.env"
  chmod 600 "$boot_root/.env"
  cp "$BATS_TEST_DIRNAME/../deploy/traefik/dynamic/platform.yml.tpl" "$boot_root/deploy/traefik/dynamic/platform.yml.tpl"
  touch "$boot_root/deploy/docker-compose.yml"
  printf 'existing' >"$SHIM_STATE/secrets/traefik_dashboard_users"
  printf 'existing' >"$SHIM_STATE/secrets/grafana_admin_password"

  run env SHIM_DOCKER_INIT_MODE=1 DEPLOY_ROOT="$boot_root" "$BATS_TEST_DIRNAME/../scripts/bootstrap-platform.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack platform implantada"* ]]
  [ -f "$boot_root/dynamic/platform.yml" ]
  grep -q 'lab.example.test' "$boot_root/dynamic/platform.yml"
  ! grep -q 'PASSWORD' "$boot_root/.env"
}

@test "init installs the optional runner without persisting or echoing the token" {
  init_setup
  token="super-secret-runner-token-123"
  run env OPS_DEPLOY_INIT_RUNNER_TOKEN="$token" "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}" --runner-url "https://github.com/acme"
  [ "$status" -eq 0 ]
  grep -q '^install-runner args= RUNNER_URL=https://github.com/acme TOKEN_SET=yes$' "$INIT_CALL_LOG"
  [[ "$output" != *"$token"* ]]
  ! grep -q "$token" "$TEST_ROOT/deploy-root/.env"
  ! grep -q "$token" "$OPS_DEPLOY_STATE_DIR/init.state"
  ! grep -q "$token" "$SHIM_LOG"
  ! grep -q "$token" "$INIT_CALL_LOG"
  grep -q '^done:install-runner$' "$OPS_DEPLOY_STATE_DIR/init.state"
}

@test "init skips the runner when data is absent and shows how to install it later" {
  init_setup
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  ! grep -q '^install-runner ' "$INIT_CALL_LOG"
  grep -q '^skipped:install-runner$' "$OPS_DEPLOY_STATE_DIR/init.state"
  [[ "$output" == *"RUNNER_URL=https://github.com/<org> RUNNER_TOKEN=<token>"* ]]
  [[ "$output" == *"install-runner.sh"* ]]
}

@test "init handover lists URLs, admin users, checks and bootstrap command without repeating passwords" {
  init_setup
  run "$OPS" init --non-interactive --yes "${INIT_COMMON[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"https://traefik.lab.example.test"* ]]
  [[ "$output" == *"https://monitor.lab.example.test"* ]]
  [[ "$output" == *"https://grafana.lab.example.test"* ]]
  [[ "$output" == *"Grafana: grafana-admin"* ]]
  [[ "$output" == *"Traefik: traefik-admin"* ]]
  [[ "$output" == *"docker stack services platform"* ]]
  [[ "$output" == *"curl -sI https://traefik.lab.example.test"* ]]
  [[ "$output" == *"sudo -u deployer ops-deploy bootstrap demo-app 1.0.0 --digest sha256:<hash>"* ]]
  [[ "$output" == *"Sonda externa da porta 80: aprovada"* ]]
  [ "$(printf '%s' "$output" | grep -o 'shimpw2' | wc -l)" -eq 1 ]

  run "$OPS" init --non-interactive --yes
  [ "$status" -eq 0 ]
  [[ "$output" != *"shimpw"* ]]
  [[ "$output" == *"RESUMO FINAL"* ]]
  [[ "$output" == *"https://grafana.lab.example.test"* ]]
}

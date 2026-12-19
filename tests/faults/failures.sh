#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

NS=${NAMESPACE:-sports-club}
BASE_URL=${BASE_URL:-http://localhost:8080}
STATE_DIR="$(cd "$(dirname "$0")" && pwd)/state"
APP_DEPLOYMENTS=(gateway auth-service member-service rateplan-service)
PG_SELECTOR="cluster-name=sports-pg"
KAFKA_SELECTOR="strimzi.io/cluster=kafka,strimzi.io/broker-role=true"

TARGET=""
KIND=restart
COUNT=1
INTERVAL=60
DURATION=60
TIMEOUT=300
DRY_RUN=false
RESTORE=""
STATE_FILE=""

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }
die() { log "ОШИБКА: $*" >&2; exit 1; }
cluster() {
  if [[ -n "${FAULT_CONTEXT:-}" ]]; then
    kubectl --context "$FAULT_CONTEXT" "$@"
  else
    kubectl "$@"
  fi
}
k() { cluster -n "$NS" "$@"; }

usage() {
  cat <<'EOF'
Имитация отказов компонентов системы учёта посещений в Kubernetes.

Использование:
  failures.sh --target <цель> [--kind restart|pause] [--count N] [--interval SEC]
              [--duration SEC] [--timeout SEC] [--dry-run]
  failures.sh --restore <файл состояния>

Цели:
  gateway, auth-service, member-service, rateplan-service  реплика сервиса
  postgres-primary                                         текущий primary PostgreSQL
  kafka                                                    один узел Kafka (broker + controller)

--kind restart удаляет один Pod цели, --kind pause останавливает все реплики auth-service
или rateplan-service на --duration секунд. Переменные окружения: NAMESPACE (sports-club),
Адрес Ingress для контрольного запроса задаётся через BASE_URL (http://localhost:8080).
EOF
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET=$2; shift 2 ;;
    --kind) KIND=$2; shift 2 ;;
    --count) COUNT=$2; shift 2 ;;
    --interval) INTERVAL=$2; shift 2 ;;
    --duration) DURATION=$2; shift 2 ;;
    --timeout) TIMEOUT=$2; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --restore) RESTORE=$2; shift 2 ;;
    -h|--help) usage ;;
    *) log "неизвестный параметр: $1"; usage 1 ;;
  esac
done

wait_until() {
  local what=$1 deadline=$((SECONDS + TIMEOUT))
  shift
  until "$@" >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
      log "не дождались за ${TIMEOUT} с: $what"
      return 1
    fi
    sleep 3
  done
  log "проверено: $what"
}

deployment_ready() {
  local want ready
  want=$(k get deployment "$1" -o jsonpath='{.spec.replicas}')
  ready=$(k get deployment "$1" -o jsonpath='{.status.readyReplicas}')
  [[ "$want" -gt 0 && "${ready:-0}" == "$want" ]]
}

app_ready() {
  local d
  for d in "${APP_DEPLOYMENTS[@]}"; do
    deployment_ready "$d" || return 1
  done
}

pods_ready() {
  local selector=$1 want=$2 ready
  ready=$(k get pods -l "$selector" -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{"\n"}{end}' | grep -c true)
  [[ "$ready" -eq "$want" ]]
}

pg_primary() {
  k get pods -l "$PG_SELECTOR,spilo-role=master" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null
}

pg_healthy() {
  local primary members
  pods_ready "$PG_SELECTOR" 3 || return 1
  primary=$(pg_primary)
  [[ -n "$primary" ]] || return 1
  members=$(k exec "$primary" -c postgres -- patronictl list -f json) || return 1
  [[ $(grep -o '"State": "streaming"' <<<"$members" | wc -l) -eq 2 ]] && grep -q '"Role": "Sync Standby"' <<<"$members"
}

kafka_healthy() {
  local pod under_replicated
  pods_ready "$KAFKA_SELECTOR" 3 || return 1
  pod=$(k get pods -l "$KAFKA_SELECTOR" -o jsonpath='{.items[0].metadata.name}')
  under_replicated=$(k exec "$pod" -c kafka -- env KAFKA_HEAP_OPTS=-Xmx128m \
    /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --under-replicated-partitions) || return 1
  [[ -z "$under_replicated" ]]
}

outbox_drained() {
  local pending
  pending=$(k exec "$(pg_primary)" -c postgres -- \
    psql -U postgres -d rateplan_db -tAc "SELECT count(*) FROM outbox_events WHERE status = 'NEW'") || return 1
  [[ "$pending" -eq 0 ]]
}

control_request() {
  local email="faults-control@load.test" password="faults-control" token
  curl -s -X POST "$BASE_URL/api/auth/register" -H 'Content-Type: application/json' \
    -d "{\"firstName\":\"Отказ\",\"lastName\":\"Контроль\",\"birthDate\":\"1990-01-01\",\"email\":\"$email\",\"password\":\"$password\"}" >/dev/null || true
  curl -sf -X POST "$BASE_URL/api/auth/confirm" -H 'Content-Type: application/json' \
    -d "{\"email\":\"$email\"}" >/dev/null || return 1
  token=$(curl -sf -X POST "$BASE_URL/api/auth/login" -H 'Content-Type: application/json' \
    -d "{\"email\":\"$email\",\"password\":\"$password\"}" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
  [[ -n "$token" ]] && curl -sf "$BASE_URL/api/rate-plans" -H "Authorization: Bearer $token" >/dev/null
}

verify_recovery() {
  wait_until "все реплики gateway и сервисов готовы" app_ready &&
    wait_until "PostgreSQL: primary и две реплики, одна из них синхронная" pg_healthy &&
    wait_until "Kafka: три узла, все партиции полностью реплицированы" kafka_healthy &&
    wait_until "outbox: все события отправлены в Kafka" outbox_drained &&
    wait_until "контрольный запрос через gateway" control_request &&
    log "текущий primary PostgreSQL: $(pg_primary)"
}

random_line() {
  local lines
  mapfile -t lines
  (( ${#lines[@]} > 0 )) && echo "${lines[RANDOM % ${#lines[@]}]}"
}

pick_pod() {
  case "$TARGET" in
    postgres-primary) k get pods -l "$PG_SELECTOR,spilo-role=master" -o name ;;
    kafka) k get pods -l "$KAFKA_SELECTOR" --field-selector=status.phase=Running -o name | random_line ;;
    *) k get pods -l "app=$TARGET" --field-selector=status.phase=Running -o name | random_line ;;
  esac
}

inject_restart() {
  local pod
  pod=$(pick_pod) || true
  [[ -n "$pod" ]] || die "не найден работающий Pod для цели $TARGET"
  log "отказ: удаляется $pod"
  $DRY_RUN && return
  k delete "$pod" --wait=true >/dev/null
  log "$pod удалён"
}

restore_from() {
  local namespace deployment replicas
  namespace=$(sed -n 's/^NAMESPACE=//p' "$1")
  deployment=$(sed -n 's/^DEPLOYMENT=//p' "$1")
  replicas=$(sed -n 's/^REPLICAS=//p' "$1")
  [[ -n "$namespace" && -n "$deployment" && -n "$replicas" ]] || die "повреждён файл состояния $1"
  log "восстановление: $deployment, реплик $replicas"
  cluster -n "$namespace" scale deployment "$deployment" --replicas="$replicas" >/dev/null
}

no_pods_left() {
  [[ -z "$(k get pods -l "app=$TARGET" -o name)" ]]
}

inject_pause() {
  local replicas
  replicas=$(k get deployment "$TARGET" -o jsonpath='{.spec.replicas}')
  (( replicas > 0 )) || die "у $TARGET уже 0 реплик"
  log "отказ: $TARGET останавливается ($replicas → 0 реплик) на ${DURATION} с"
  $DRY_RUN && return
  mkdir -p "$STATE_DIR"
  STATE_FILE="$STATE_DIR/$(date -u +%Y%m%d-%H%M%S)-$TARGET.state"
  printf 'NAMESPACE=%s\nDEPLOYMENT=%s\nREPLICAS=%s\n' "$NS" "$TARGET" "$replicas" >"$STATE_FILE"
  trap 'restore_from "$STATE_FILE"; log "прервано, файл состояния: $STATE_FILE"; exit 130' INT TERM
  k scale deployment "$TARGET" --replicas=0 >/dev/null
  wait_until "все реплики $TARGET остановлены" no_pods_left || die "реплики $TARGET не остановились"
  sleep "$DURATION"
  restore_from "$STATE_FILE"
  trap - INT TERM
}

if [[ -n "$RESTORE" ]]; then
  [[ -f "$RESTORE" ]] || die "файл состояния не найден: $RESTORE"
  restore_from "$RESTORE"
  verify_recovery || die "восстановление не подтверждено, файл состояния сохранён: $RESTORE"
  rm -f "$RESTORE"
  log "восстановление завершено"
  exit 0
fi

case "$TARGET" in
  gateway|auth-service|member-service|rateplan-service|postgres-primary|kafka) ;;
  "") log "не задана цель --target"; usage 1 ;;
  *) die "неизвестная цель: $TARGET" ;;
esac
case "$KIND" in
  restart) ;;
  pause) [[ "$TARGET" == auth-service || "$TARGET" == rateplan-service ]] ||
    die "--kind pause поддерживается только для auth-service и rateplan-service" ;;
  *) die "неизвестный вид отказа: $KIND" ;;
esac

unfinished=$(ls "$STATE_DIR"/*.state 2>/dev/null || true)
[[ -z "$unfinished" ]] || die "есть незавершённый сценарий, сначала выполните --restore $unfinished"

if ! $DRY_RUN; then
  log "проверка исходного состояния"
  verify_recovery || die "система не готова к вводу отказов"
fi

for ((i = 1; i <= COUNT; i++)); do
  log "=== отказ $i из $COUNT: $TARGET ($KIND)"
  [[ "$TARGET" == postgres-primary ]] && log "primary PostgreSQL до отказа: $(pg_primary)"
  "inject_$KIND"
  if $DRY_RUN; then
    continue
  fi
  if ! verify_recovery; then
    [[ -n "$STATE_FILE" ]] && log "файл состояния сохранён: $STATE_FILE"
    die "восстановление после отказа $i не подтверждено"
  fi
  [[ -n "$STATE_FILE" ]] && rm -f "$STATE_FILE" && STATE_FILE=""
  if (( i < COUNT )); then
    log "ожидание ${INTERVAL} с до следующего отказа"
    sleep "$INTERVAL"
  fi
done
log "сценарий завершён"

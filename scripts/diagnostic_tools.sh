#!/usr/bin/env bash
# Завершать выполнение при любой ошибке, обращении к неустановленным переменным или ошибке в конвейере (pipe)
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
INVENTORY_FILE="${INVENTORY_FILE:-$REPO_ROOT/ansible/inventory.ini}"

get_inventory_ip() {
  local host="$1"
  [[ -f "$INVENTORY_FILE" ]] || return 1
  awk -v h="$host" '
    $1 == h {
      for (i = 2; i <= NF; i++) {
        if ($i ~ /^ansible_host=/) {
          sub(/^ansible_host=/, "", $i)
          print $i
          exit
        }
      }
    }
  ' "$INVENTORY_FILE"
}

# IP управляющего узла Kubernetes (k8s-master) и рабочего узла (k8s-worker1) из инвентаря (или из окружения)
MASTER_IP="${MASTER_IP:-$(get_inventory_ip k8s-master || true)}"
WORKER_IP="${WORKER_IP:-$(get_inventory_ip k8s-worker1 || true)}"

if [[ -z "${MASTER_IP:-}" || -z "${WORKER_IP:-}" ]]; then
  echo "Ошибка: не удалось определить MASTER_IP или WORKER_IP из '$INVENTORY_FILE' (MASTER_IP='${MASTER_IP:-}', WORKER_IP='${WORKER_IP:-}')." >&2
  exit 1
fi

# Параметры SSH-подключения к узлу управления кластером
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
SSH_USER="${SSH_USER:-ubuntu}"
# Целевой namespace и доменное имя Ingress (можно переопределить 1-м и 2-м аргументом командной строки)
NAMESPACE="${1:-app-demo}"
INGRESS_HOST="${2:-app.demo.local}"

# Вспомогательная функция выполнения kubectl на master-узле через sudo -n и явный KUBECONFIG
run_master() {
  ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -i "$SSH_KEY" "${SSH_USER}@${MASTER_IP}" \
    "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf $*"
}

echo "=== 1. Проверка доступности master-узла и состояния узлов кластера ==="
# Проверяем, что все узлы (master и workers) в статусе Ready
run_master "kubectl get nodes -o wide"

echo ""
echo "=== 2. Проверка подов, сервисов, эндпоинтов и Ingress в namespace '${NAMESPACE}' ==="
# Смотрим статус/готовность подов, селекторы/порты Service, привязанные IP в Endpoints и правила Ingress
run_master "kubectl get pods,svc,endpoints,ingress -n '${NAMESPACE}' -o wide"

echo ""
echo "=== 3. Последние события (Events) в namespace '${NAMESPACE}' ==="
# События показывают отказы readiness/liveness проб, проблемы с образами и расписанием подов
run_master "kubectl get events -n '${NAMESPACE}' --sort-by='.lastTimestamp' | tail -n 25"

echo ""
echo "=== 4. Детальное описание подов и Ingress в namespace '${NAMESPACE}' ==="
# В describe видны состояния контейнеров, причины отказов проб и привязанные бэкенды/хосты Ingress
run_master "kubectl describe pods -n '${NAMESPACE}'"
run_master "kubectl describe ingress -n '${NAMESPACE}'"

echo ""
echo "=== 5. Логи подов в namespace '${NAMESPACE}' (текущие и предыдущие) ==="
# Передаём цикл на удалённый узел через base64, чтобы локальный shell не раскрывал переменные цикла
REMOTE_LOG_SCRIPT=$(cat << EOS
set -euo pipefail
export KUBECONFIG=/etc/kubernetes/admin.conf
for p in \$(kubectl get pods -n '${NAMESPACE}' -o jsonpath='{.items[*].metadata.name}'); do
  echo "--- Pod: \$p ---"
  kubectl logs -n '${NAMESPACE}' "\$p" --all-containers=true --tail=20 || true
  kubectl logs -n '${NAMESPACE}' "\$p" --all-containers=true --previous --tail=20 2>/dev/null || true
done
EOS
)
ENCODED_LOG_SCRIPT=$(printf '%s' "$REMOTE_LOG_SCRIPT" | base64 -w 0)
ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -i "$SSH_KEY" "${SSH_USER}@${MASTER_IP}" \
  "echo '${ENCODED_LOG_SCRIPT}' | base64 -d | sudo -n bash -s"

echo ""
echo "=== 6. Проверка HTTP NodePort у ingress-nginx и запросы к '${INGRESS_HOST}' ==="
# Получаем динамически назначенный NodePort у сервиса ingress-nginx-controller
HTTP_NODEPORT=$(run_master \
  "kubectl get svc -n ingress-nginx ingress-nginx-controller -o jsonpath='{.spec.ports[?(@.name==\"http\")].nodePort}' 2>/dev/null || true")

if [[ -n "$HTTP_NODEPORT" ]]; then
  echo "Найден HTTP NodePort: ${HTTP_NODEPORT}"
  # Проверяем корневой эндпоинт / с передачей заголовка Host для маршрутизации через Ingress
  echo "--- Запрос на / через ${WORKER_IP}:${HTTP_NODEPORT} (Host: ${INGRESS_HOST}) ---"
  curl -i -s -m 5 -H "Host: ${INGRESS_HOST}" "http://${WORKER_IP}:${HTTP_NODEPORT}/" || true
  echo ""
  # Проверяем health-эндпоинт /health тем же способом
  echo "--- Запрос на /health через ${WORKER_IP}:${HTTP_NODEPORT} (Host: ${INGRESS_HOST}) ---"
  curl -i -s -m 5 -H "Host: ${INGRESS_HOST}" "http://${WORKER_IP}:${HTTP_NODEPORT}/health" || true
  echo ""
else
  echo "Сервис ingress-nginx-controller в namespace ingress-nginx не найден."
fi

echo ""
echo "=== 7. Проверка DNS и сетевой маршрутизации для '${INGRESS_HOST}' ==="
# Проверяем разрешение имени (в локальном стенде без записи в /etc/hosts или DNS имя может не резолвиться — это ожидаемо)
if command -v dig >/dev/null 2>&1; then
  dig +short "${INGRESS_HOST}" || true
elif command -v nslookup >/dev/null 2>&1; then
  nslookup "${INGRESS_HOST}" || true
else
  getent hosts "${INGRESS_HOST}" || true
fi
# Проверяем маршрут до рабочего узла, на котором открыт NodePort контроллера Ingress
ip route get "${WORKER_IP}" || true

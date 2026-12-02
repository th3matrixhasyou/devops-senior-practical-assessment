#!/usr/bin/env bash
# Строгий режим: выход при любой ошибке (-e), запрет неустановленных переменных (-u),
# ошибка в любом этапе пайплайна (-o pipefail)
set -euo pipefail

# Выводит справку по использованию скрипта и завершает работу с кодом 1
usage() {
  echo "Usage: $0 <tag> [--push]"
  echo "Example: $0 v1.0.0"
  echo "Example with registry: REGISTRY=my-registry.local:5000 $0 v1.0.0 --push"
  exit 1
}

# Проверяем число аргументов командной строки (ожидается тег и опционально --push)
if [[ $# -lt 1 || $# -gt 2 ]]; then
  usage
fi

TAG="$1"
DO_PUSH="false"

# Обрабатываем необязательный второй аргумент --push
if [[ "${2:-}" == "--push" ]]; then
  DO_PUSH="true"
elif [[ -n "${2:-}" ]]; then
  usage
fi

# Определяем абсолютный путь к директории docker/ независимо от текущей рабочей директории
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="my-app"
LOCAL_IMAGE="${IMAGE_NAME}:${TAG}"

# Если задана переменная REGISTRY, формируем полное имя образа с префиксом реестра
if [[ -n "${REGISTRY:-}" ]]; then
  TARGET_IMAGE="${REGISTRY%/}/${IMAGE_NAME}:${TAG}"
else
  TARGET_IMAGE="${LOCAL_IMAGE}"
fi

# Уникальное имя тестового контейнера и локальный порт для smoke-проверок
CONTAINER_NAME="test-${IMAGE_NAME}-${TAG//[^a-zA-Z0-9_.-]/-}-$$"
HOST_PORT="18080"
CONTAINER_PORT="8080"

# Функция очистки: гарантированно удаляет временный контейнер при выходе из скрипта
cleanup() {
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Шаг 1: сборка Docker-образа по многостадийному Dockerfile
echo "[1/4] Building Docker image: ${TARGET_IMAGE}"
docker build -t "$TARGET_IMAGE" -f "${SCRIPT_DIR}/Dockerfile" "$SCRIPT_DIR"

# Если собирали сразу под REGISTRY, дополнительно проставляем локальный тег my-app:<tag>
if [[ "$TARGET_IMAGE" != "$LOCAL_IMAGE" ]]; then
  docker tag "$TARGET_IMAGE" "$LOCAL_IMAGE"
fi

# Шаг 2: запуск временного контейнера с пробросом порта на хост
echo "[2/4] Starting temporary container for smoke tests: ${CONTAINER_NAME}"
docker run -d --name "$CONTAINER_NAME" -p "${HOST_PORT}:${CONTAINER_PORT}" "$TARGET_IMAGE" >/dev/null

# Шаг 3: ожидание готовности приложения и проверка эндпоинтов / и /health
echo "[3/4] Waiting for container and testing / and /health endpoints..."
READY="false"
for _ in $(seq 1 20); do
  # Ждём ответа /health до 10 секунд (20 попыток по 0.5 сек)
  if curl -fsS "http://127.0.0.1:${HOST_PORT}/health" >/dev/null 2>&1; then
    READY="true"
    break
  fi
  sleep 0.5
done

# Если контейнер не поднялся вовремя, выводим его логи и завершаем с ошибкой
if [[ "$READY" != "true" ]]; then
  echo "ERROR: Container did not become healthy in time." >&2
  docker logs "$CONTAINER_NAME" >&2 || true
  exit 1
fi

# Запрашиваем корневой эндпоинт / и разделяем тело ответа и HTTP-код статуса
ROOT_RESP="$(curl -fsS -w "\n%{http_code}" "http://127.0.0.1:${HOST_PORT}/")"
ROOT_CODE="$(echo "$ROOT_RESP" | tail -n1)"
ROOT_BODY="$(echo "$ROOT_RESP" | sed '$d')"

# Запрашиваем эндпоинт /health и разделяем тело ответа и HTTP-код статуса
HEALTH_RESP="$(curl -fsS -w "\n%{http_code}" "http://127.0.0.1:${HOST_PORT}/health")"
HEALTH_CODE="$(echo "$HEALTH_RESP" | tail -n1)"
HEALTH_BODY="$(echo "$HEALTH_RESP" | sed '$d')"

# Проверяем, что оба эндпоинта вернули HTTP 200 и непустое тело
if [[ "$ROOT_CODE" != "200" || -z "$ROOT_BODY" ]]; then
  echo "ERROR: '/' check failed (HTTP ${ROOT_CODE})" >&2
  exit 1
fi

if [[ "$HEALTH_CODE" != "200" || -z "$HEALTH_BODY" ]]; then
  echo "ERROR: '/health' check failed (HTTP ${HEALTH_CODE})" >&2
  exit 1
fi

echo "OK: '/' -> HTTP ${ROOT_CODE} (${ROOT_BODY})"
echo "OK: '/health' -> HTTP ${HEALTH_CODE} (${HEALTH_BODY})"

# Шаг 4: отправка образа в Docker Registry только после успешных тестов
echo "[4/4] Registry push step..."
if [[ "$DO_PUSH" == "true" ]]; then
  if [[ -z "${REGISTRY:-}" ]]; then
    echo "ERROR: --push specified, but REGISTRY environment variable is not set." >&2
    exit 1
  fi
  docker push "$TARGET_IMAGE"
  echo "Pushed image successfully: ${TARGET_IMAGE}"
else
  echo "Skipping docker push (pass --push with REGISTRY set to push ${TARGET_IMAGE})."
fi

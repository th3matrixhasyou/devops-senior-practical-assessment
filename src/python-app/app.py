"""HTTP-сервис на Flask для сортировки массивов и учёта уникальных IP за последний час.

Эндпоинты:
- POST /sort: принимает JSON {"numbers": [...]} и сортирует массив собственной
  реализацией алгоритма Quicksort.
- GET /status: возвращает количество и список уникальных IP-адресов клиента,
  зафиксированных за последние 3600 секунд (1 час), автоматически очищая
  устаревшие записи.
"""

from __future__ import annotations

import threading
import time
from typing import Any

from flask import Flask, jsonify, request

# Длительность скользящего окна статистики уникальных IP (в секундах — 1 час)
ONE_HOUR_SECONDS = 3600.0

app = Flask(__name__)

# Потокобезопасное хранилище активности клиентов:
# ключ — строка IP-адреса, значение — метка времени последнего запроса (UNIX epoch, сек).
# Блокировка защищает словарь при конкурентных запросах из нескольких потоков/воркеров.
_ip_lock = threading.Lock()
_ip_last_seen: dict[str, float] = {}


def _extract_client_ip() -> str:
    """Определяет IP-адрес клиента с учётом заголовка X-Forwarded-For.

    При работе за обратным прокси или Ingress Controller реальный адрес клиента
    обычно передаётся первым элементом в X-Forwarded-For; при прямом подключении
    используется request.remote_addr.
    """
    forwarded_for = request.headers.get("X-Forwarded-For", "").strip()
    if forwarded_for:
        first_ip = forwarded_for.split(",")[0].strip()
        if first_ip:
            return first_ip
    return request.remote_addr or "unknown"


def _record_ip_activity(client_ip: str, now: float | None = None) -> None:
    """Фиксирует обращение с указанного IP и удаляет записи старше одного часа.

    Параметр `now` вынесен опционально, чтобы логику окна времени можно было легко
    проверять как на реальном времени, так и с заданной меткой.
    """
    current_time = time.time() if now is None else now
    cutoff = current_time - ONE_HOUR_SECONDS

    with _ip_lock:
        # Удаляем записи с меткой времени строго старше границы окна (ts < cutoff)
        expired_ips = [ip for ip, ts in _ip_last_seen.items() if ts < cutoff]
        for ip in expired_ips:
            del _ip_last_seen[ip]

        # Обновляем время последнего обращения для текущего IP
        _ip_last_seen[client_ip] = current_time


def _get_hourly_ip_stats(now: float | None = None) -> dict[str, Any]:
    """Возвращает статистику уникальных IP-адресов за последний час.

    Перед формированием ответа дополнительно отфильтровывает записи старше 1 часа,
    чтобы даже при отсутствии новых запросов устаревшие IP не попадали в выдачу.
    """
    current_time = time.time() if now is None else now
    cutoff = current_time - ONE_HOUR_SECONDS

    with _ip_lock:
        active_ips = {ip: ts for ip, ts in _ip_last_seen.items() if ts >= cutoff}
        _ip_last_seen.clear()
        _ip_last_seen.update(active_ips)

    sorted_ips = sorted(active_ips.keys())
    return {
        "window_seconds": int(ONE_HOUR_SECONDS),
        "unique_ip_count": len(sorted_ips),
        "unique_ips": sorted_ips,
    }


def _median_of_three_pivot_index(arr: list[float], low: int, high: int) -> int:
    """Выбирает индекс опорного элемента (pivot) по правилу медианы трёх.

    Берём первый, средний и последний элементы диапазона [low..high] и возвращаем
    индекс медианного значения. Это снижает вероятность квадратичной деградации O(n^2)
    на уже отсортированных, обратно отсортированных или частично упорядоченных массивах.
    """
    mid = low + (high - low) // 2
    a, b, c = arr[low], arr[mid], arr[high]

    if (a <= b <= c) or (c <= b <= a):
        return mid
    if (b <= a <= c) or (c <= a <= b):
        return low
    return high


def quicksort(items: list[float]) -> list[float]:
    """Сортирует массив чисел по возрастанию собственной реализацией Quicksort.

    Используется разбиение Хоара с выбором опорного элемента по медиане трёх
    и итеративный обход с явным стеком вместо рекурсии. Явный стек защищает
    от RecursionError на крупных входных данных, а порядок пуша (сначала больший
    подотрезок, затем меньший) ограничивает глубину стека величиной O(log n).
    Исходный список `items` не мутируется — возвращается новый отсортированный список.
    """
    result = list(items)
    if len(result) <= 1:
        return result

    stack: list[tuple[int, int]] = [(0, len(result) - 1)]

    while stack:
        low, high = stack.pop()
        if low >= high:
            continue

        pivot_idx = _median_of_three_pivot_index(result, low, high)
        pivot = result[pivot_idx]

        # Указатели i и j движутся навстречу друг другу в пределах [low..high]
        i = low - 1
        j = high + 1

        while True:
            i += 1
            while result[i] < pivot:
                i += 1

            j -= 1
            while result[j] > pivot:
                j -= 1

            if i >= j:
                break

            result[i], result[j] = result[j], result[i]

        # Сначала кладём больший сегмент, чтобы меньший обработался раньше и снялся со стека
        if (j - low) > (high - j):
            stack.append((low, j))
            stack.append((j + 1, high))
        else:
            stack.append((j + 1, high))
            stack.append((low, j))

    return result


def _validate_number_array(payload: Any) -> tuple[list[float] | None, str | None]:
    """Проверяет структуру и содержимое входного JSON для POST /sort.

    Ожидается словарь с ключом `numbers`, содержащий непустой список конечных чисел
    (`int` или `float`, но не `bool`, `NaN` или `±inf`).
    """
    if not isinstance(payload, dict):
        return None, "Request body must be a JSON object"

    if "numbers" not in payload:
        return None, "Missing required field 'numbers'"

    raw_numbers = payload["numbers"]
    if not isinstance(raw_numbers, list):
        return None, "Field 'numbers' must be an array"

    if len(raw_numbers) == 0:
        return None, "Field 'numbers' must not be empty"

    validated: list[float] = []
    for idx, value in enumerate(raw_numbers):
        # В Python bool наследуется от int (isinstance(True, int) == True), поэтому проверяем явно
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            return None, f"Element at index {idx} must be a finite number"

        num = float(value)
        # Отсекаем NaN (num != num) и бесконечности
        if num != num or num in (float("inf"), float("-inf")):
            return None, f"Element at index {idx} must be a finite number"

        validated.append(value)

    return validated, None


@app.before_request
def track_request_ip() -> None:
    """Middleware-хук Flask: фиксирует IP клиента перед обработкой любого запроса."""
    _record_ip_activity(_extract_client_ip())


@app.errorhandler(400)
def handle_bad_request(error: Exception):
    """Возвращает ошибки 400 в едином JSON-формате."""
    return jsonify({"error": "Bad request", "details": str(error)}), 400


@app.errorhandler(404)
def handle_not_found(error: Exception):
    """Возвращает ошибки 404 в едином JSON-формате."""
    return jsonify({"error": "Not found", "details": str(error)}), 404


@app.errorhandler(405)
def handle_method_not_allowed(error: Exception):
    """Возвращает ошибки 405 в едином JSON-формате."""
    return jsonify({"error": "Method not allowed", "details": str(error)}), 405


@app.post("/sort")
def sort_numbers():
    """Эндпоинт сортировки: принимает JSON {"numbers": [...]} и возвращает отсортированный массив."""
    if not request.is_json:
        return jsonify({"error": "Content-Type must be application/json"}), 400

    payload = request.get_json(silent=True)
    if payload is None:
        return jsonify({"error": "Malformed JSON payload"}), 400

    numbers, err_msg = _validate_number_array(payload)
    if err_msg is not None or numbers is None:
        return jsonify({"error": err_msg}), 400

    sorted_numbers = quicksort(numbers)
    return jsonify(
        {
            "algorithm": "quicksort",
            "count": len(sorted_numbers),
            "sorted": sorted_numbers,
        }
    ), 200


@app.get("/status")
def status():
    """Эндпоинт статуса: возвращает статистику уникальных IP за последний час."""
    stats = _get_hourly_ip_stats()
    return jsonify({"status": "ok", **stats}), 200


if __name__ == "__main__":
    # Локальный запуск встроенным сервером Flask; в контейнере используется Gunicorn
    app.run(host="0.0.0.0", port=5000)

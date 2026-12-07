#!/usr/bin/env bash
# Управляет ВМ в qemu:///system и выводит их статус и IPv4-адрес:
# up      — запускает ВМ и обновляет IP в ansible/inventory.ini
# down    — штатно выключает ВМ (ACPI shutdown)
# status  — выводит текущее состояние и IPv4-адрес ВМ
# sync-ip — обновляет ansible/inventory.ini по текущим IPv4 ВМ
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
INVENTORY_FILE="$REPO_ROOT/ansible/inventory.ini"

URI="qemu:///system"
VMS=("k8s-master" "k8s-worker1" "k8s-worker2")

# Возвращает первый найденный IPv4-адрес ВМ или "-"
get_vm_ip() {
  local vm="$1"
  local ip
  ip="$(virsh -c "$URI" domifaddr "$vm" 2>/dev/null | awk '/ipv4/ {print $4}' | cut -d/ -f1 | head -n1 || true)"
  echo "${ip:--}"
}

# Ждёт появления IPv4-адреса после запуска ВМ и записывает его в ansible/inventory.ini
sync_inventory_ips() {
  [[ ! -f "$INVENTORY_FILE" ]] && {
    echo "Предупреждение: файл инвентаря не найден: $INVENTORY_FILE" >&2
    return 0
  }

  for vm in "${VMS[@]}"; do
    local ip=""
    for _ in $(seq 1 30); do
      ip="$(virsh -c "$URI" domifaddr "$vm" 2>/dev/null | awk '/ipv4/ {print $4}' | cut -d/ -f1 | head -n1 || true)"
      if [[ -n "$ip" ]]; then
        break
      fi
      sleep 2
    done

    if [[ -n "$ip" ]]; then
      local tmp_inv
      tmp_inv="$(mktemp)"
      awk -v h="$vm" -v new_ip="$ip" '
        $1 == h && $2 ~ /^ansible_host=/ {
          $2 = "ansible_host=" new_ip
        }
        { print }
      ' "$INVENTORY_FILE" > "$tmp_inv"
      mv "$tmp_inv" "$INVENTORY_FILE"
    fi
  done

  echo "Синхронизирован инвентарь: $INVENTORY_FILE"
}

# Выводит состояние и IPv4-адрес всех целевых ВМ
print_status() {
  echo ""
  echo "=== VM status ($URI) ==="
  printf "%-14s %-12s %s\n" "VM" "STATE" "IPv4"
  for vm in "${VMS[@]}"; do
    state="$(virsh -c "$URI" domstate "$vm" 2>/dev/null || echo "unknown")"
    ip="$(get_vm_ip "$vm")"
    printf "%-14s %-12s %s\n" "$vm" "$state" "$ip"
  done
}

# Запрашиваем действие у пользователя
read -r -p "Action [up/down/status/sync-ip]: " action

case "$action" in
  up)
    for vm in "${VMS[@]}"; do
      virsh -c "$URI" start "$vm"
    done
    sync_inventory_ips
    print_status
    ;;
  down)
    for vm in "${VMS[@]}"; do
      virsh -c "$URI" shutdown "$vm"
    done
    print_status
    ;;
  status)
    print_status
    ;;
  sync-ip)
    sync_inventory_ips
    print_status
    ;;
  *)
    echo "Unknown action: $action (use 'up', 'down', 'status', or 'sync-ip')" >&2
    exit 1
    ;;
esac

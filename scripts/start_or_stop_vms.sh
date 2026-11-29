#!/usr/bin/env bash
# Управляет ВМ в qemu:///system и выводит их статус и IPv4-адрес:
# up     — запускает ВМ
# down   — штатно выключает ВМ (ACPI shutdown)
# status — выводит текущее состояние и IPv4-адрес ВМ
set -euo pipefail

URI="qemu:///system"
VMS=("k8s-master" "k8s-worker1" "k8s-worker2")

# Возвращает первый найденный IPv4-адрес ВМ или "-"
get_vm_ip() {
  local vm="$1"
  local ip
  ip="$(virsh -c "$URI" domifaddr "$vm" 2>/dev/null | awk '/ipv4/ {print $4}' | cut -d/ -f1 | head -n1 || true)"
  echo "${ip:--}"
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
read -r -p "Action [up/down/status]: " action

case "$action" in
  up)
    for vm in "${VMS[@]}"; do
      virsh -c "$URI" start "$vm"
    done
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
  *)
    echo "Unknown action: $action (use 'up', 'down', or 'status')" >&2
    exit 1
    ;;
esac

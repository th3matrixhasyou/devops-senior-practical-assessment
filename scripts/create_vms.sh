#!/usr/bin/env bash
# Останавливать скрипт при любой ошибке, обращении к неинициализированной
# переменной или ошибке в любой части пайплайна

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
INVENTORY_FILE="$REPO_ROOT/ansible/inventory.ini"

# Подключение к системному libvirt и каталог для базового образа, дисков и seed-образов
URI="qemu:///system"
POOL="/var/lib/libvirt/images"

# Базовый cloud-образ Ubuntu 22.04 LTS (Jammy) и URL для скачивания
IMG="$POOL/jammy-server-cloudimg-amd64.img"
IMG_URL="https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img"

# Проверяем наличие обязательных утилит для работы с libvirt, образами и cloud-init
for cmd in virsh qemu-img cloud-localds virt-install curl; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "Ошибка: не найдена утилита '$cmd'" >&2
    exit 1
  }
done

# Обновляет ansible_host для указанного узла в ansible/inventory.ini, если IP не пуст
update_inventory_ip() {
  local host="$1"
  local ip="$2"
  [[ -z "$ip" ]] && return 0
  [[ ! -f "$INVENTORY_FILE" ]] && {
    echo "Предупреждение: файл инвентаря не найден: $INVENTORY_FILE" >&2
    return 0
  }

  local tmp_inv
  tmp_inv="$(mktemp)"
  awk -v h="$host" -v new_ip="$ip" '
    $1 == h && $2 ~ /^ansible_host=/ {
      $2 = "ansible_host=" new_ip
    }
    { print }
  ' "$INVENTORY_FILE" > "$tmp_inv"
  mv "$tmp_inv" "$INVENTORY_FILE"
}

# Выбор публичного SSH-ключа:
# 1) Если задана переменная окружения SSH_PUB_KEY — берём её без вопросов.
# 2) Иначе сканируем ~/.ssh/*.pub и предлагаем выбрать нужный ключ или ввести путь вручную.
select_ssh_pub_key() {
  if [[ -n "${SSH_PUB_KEY:-}" ]]; then
    if [[ ! -f "$SSH_PUB_KEY" ]]; then
      echo "Ошибка: указанный в SSH_PUB_KEY файл не найден: $SSH_PUB_KEY" >&2
      return 1
    fi
    printf '%s\n' "$SSH_PUB_KEY"
    return 0
  fi

  local ssh_dir="$HOME/.ssh"
  local pub_keys=()

  if [[ -d "$ssh_dir" ]]; then
    # Сохраняем текущее состояние nullglob и включаем его, чтобы при отсутствии *.pub
    # массив оставался пустым вместо строки с шаблоном
    local old_nullglob
    old_nullglob="$(shopt -p nullglob || true)"
    shopt -s nullglob
    pub_keys=("$ssh_dir"/*.pub)
    eval "$old_nullglob"
  fi

  # Если в ~/.ssh нет ни одного *.pub файла — запрашиваем путь вручную
  if [[ "${#pub_keys[@]}" -eq 0 ]]; then
    echo "В каталоге $ssh_dir не найдено ни одного публичного ключа (*.pub)." >&2
    read -r -p "Введите путь к публичному ключу (.pub): " manual_key
    if [[ -z "$manual_key" || ! -f "$manual_key" ]]; then
      echo "Ошибка: файл ключа не найден: '$manual_key'" >&2
      return 1
    fi
    printf '%s\n' "$manual_key"
    return 0
  fi

  # Если найден ровно один ключ — предлагаем подтвердить его использование по умолчанию
  if [[ "${#pub_keys[@]}" -eq 1 ]]; then
    local only_key="${pub_keys[0]}"
    read -r -p "Найден ключ '$only_key'. Использовать его? [Y/n]: " answer
    case "${answer:-Y}" in
      [Yy]*|"")
        printf '%s\n' "$only_key"
        return 0
        ;;
    esac
  fi

  # Выводим пронумерованный список всех найденных *.pub ключей и пункт для ручного ввода
  echo "Найденные публичные ключи в $ssh_dir:" >&2
  local i=1
  for key_path in "${pub_keys[@]}"; do
    echo "  $i) $key_path" >&2
    ((i++))
  done
  echo "  $i) Указать другой путь вручную" >&2

  while true; do
    read -r -p "Выберите номер ключа [1-$i]: " choice
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#pub_keys[@]} )); then
      printf '%s\n' "${pub_keys[$((choice - 1))]}"
      return 0
    elif [[ "$choice" == "$i" ]]; then
      read -r -p "Введите путь к публичному ключу (.pub): " custom_key
      if [[ -n "$custom_key" && -f "$custom_key" ]]; then
        printf '%s\n' "$custom_key"
        return 0
      fi
      echo "Файл не найден, повторите ввод." >&2
    else
      echo "Некорректный выбор. Введите число от 1 до $i." >&2
    fi
  done
}

SSH_PUB_KEY_PATH="$(select_ssh_pub_key)"
KEY="$(cat "$SSH_PUB_KEY_PATH")"
echo "Используется публичный SSH-ключ: $SSH_PUB_KEY_PATH"

# Создаём каталог пула при необходимости и скачиваем базовый образ, если его ещё нет
sudo mkdir -p "$POOL"
if [[ ! -f "$IMG" ]]; then
  echo "Скачиваем базовый образ Ubuntu 22.04 в $IMG..."
  sudo curl -fL "$IMG_URL" -o "$IMG"
fi

# Создаём временный каталог для временных файлов и гарантируем его удаление при выходе
tmp_seed="$(mktemp -d /tmp/k8s-seed.XXXXXX)"
cleanup() {
  rm -rf "$tmp_seed"
}
trap cleanup EXIT

# Проверяем наличие сети default в libvirt; при отсутствии определяем из стандартного XML
if ! virsh -c "$URI" net-info default >/dev/null 2>&1; then
  echo "Сеть 'default' не найдена в $URI — создаём..."
  cat << 'NETEOF' > "$tmp_seed/default-net.xml"
<network>
  <name>default</name>
  <forward mode='nat'/>
  <bridge name='virbr0' stp='on' delay='0'/>
  <ip address='192.168.122.1' netmask='255.255.255.0'>
    <dhcp>
      <range start='192.168.122.2' end='192.168.122.254'/>
    </dhcp>
  </ip>
</network>
NETEOF
  virsh -c "$URI" net-define "$tmp_seed/default-net.xml"
fi

# Запускаем сеть default и включаем автозапуск, если она ещё не активна
if [[ "$(virsh -c "$URI" net-info default | awk '/Active:/ {print $2}')" != "yes" ]]; then
  echo "Запускаем сеть 'default' в $URI..."
  virsh -c "$URI" net-start default
fi
virsh -c "$URI" net-autostart default >/dev/null

# Перебираем нужные ВМ в формате "имя_узла:vcpu:озу_в_МБ"
for item in "k8s-master:2:3072" "k8s-worker1:2:2048" "k8s-worker2:2:2048"; do
  # Разбиваем строку на переменные и пропускаем ВМ, если она уже существует в libvirt
  IFS=":" read -r name cpu ram <<< "$item"
  if virsh -c "$URI" dominfo "$name" >/dev/null 2>&1; then
    echo "ВМ '$name' уже существует в $URI — пропускаем."
    continue
  fi

  echo "Подготовка конфигурации cloud-init и диска для '$name' (${cpu} vCPU, ${ram} МБ RAM)..."

  # Формируем user-data: задаём hostname, пользователя ubuntu с sudo без пароля и SSH-ключ.
  cat << USER > "$tmp_seed/user-data"
#cloud-config
hostname: $name
manage_etc_hosts: true
users:
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: users, admin, sudo
    shell: /bin/bash
    lock_passwd: false
    ssh_authorized_keys:
      - $KEY
ssh_pwauth: true
package_update: false
USER

  # Записываем идентификатор инстанса и локальное имя хоста для cloud-init
  printf "instance-id: %s\nlocal-hostname: %s\n" "$name" "$name" > "$tmp_seed/meta-data"

  # Собираем загрузочный ISO-образ с данными cloud-init и переносим в пул libvirt
  cloud-localds "$tmp_seed/seed-$name.iso" "$tmp_seed/user-data" "$tmp_seed/meta-data"
  sudo cp "$tmp_seed/seed-$name.iso" "$POOL/seed-$name.iso"

  # Создаём образ диска 20G с динамическим выделением ресурсов поверх базового образа
  sudo qemu-img create -f qcow2 -F qcow2 -b "$IMG" "$POOL/$name.qcow2" 20G

  # Импортируем образ и запускаем ВМ в сети default с интерфейсом virtio
  virt-install --connect "$URI" \
    --name "$name" \
    --memory "$ram" \
    --vcpus "$cpu" \
    --disk "path=$POOL/$name.qcow2,format=qcow2" \
    --disk "path=$POOL/seed-$name.iso,device=cdrom" \
    --import \
    --os-variant ubuntu22.04 \
    --network network=default,model=virtio \
    --graphics none \
    --noautoconsole
done

# Ожидаем получения IPv4-адресов по DHCP, выводим их и обновляем ansible/inventory.ini
echo "Ожидание выдачи IPv4-адресов по DHCP..."
for name in k8s-master k8s-worker1 k8s-worker2; do
  ip=""
  for _ in $(seq 1 30); do
    ip="$(virsh -c "$URI" domifaddr "$name" 2>/dev/null | awk '/ipv4/ {print $4}' | cut -d/ -f1 | head -n1 || true)"
    if [[ -n "$ip" ]]; then
      break
    fi
    sleep 2
  done

  echo "=== $name ==="
  if [[ -n "$ip" ]]; then
    echo "IPv4: $ip"
    update_inventory_ip "$name" "$ip"
  else
    echo "IPv4 пока не получен (проверьте вручную: virsh -c $URI domifaddr $name)"
  fi
done

echo "Обновлён инвентарь: $INVENTORY_FILE"

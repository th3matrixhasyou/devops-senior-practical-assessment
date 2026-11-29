#!/usr/bin/env bash
# Останавливать скрипт при любой ошибке, обращении к пустой переменной или ошибке в пайплайне

set -euo pipefail

# Подключение к системному libvirt и каталог для образов/дисков ВМ

URI="qemu:///system"
POOL="/var/lib/libvirt/images"

# Путь к базовому cloud-образу Ubuntu 22.04 (Jammy) и чтение публичного SSH-ключа

IMG="$POOL/jammy-server-cloudimg-amd64.img"
KEY="$(cat "$HOME/.ssh/id_rsa.pub")"

# Создаём каталог пула при необходимости и скачиваем базовый образ, если его ещё нет

sudo mkdir -p "$POOL"
[[ -f "$IMG" ]] || sudo curl -fL "https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.img" -o "$IMG"


# Перебираем нужные ВМ в формате "имя:vcpu:озу_в_МБ"
for item in "k8s-master:2:3072" "k8s-worker1:2:2048" "k8s-worker2:2:2048"; do
  # Разбиваем строку на переменные и пропускаем ВМ, если она уже есть в libvirt
  IFS=":" read -r name cpu ram <<< "$item"
  virsh -c "$URI" dominfo "$name" >/dev/null 2>&1 && continue

  # Готовим временную папку с конфигами cloud-init для первой загрузки ВМ
  tmp_seed="/tmp/seed-$name"
  mkdir -p "$tmp_seed"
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

  # Собираем загрузочный ISO-образ с данными cloud-init
  
  cloud-localds "$tmp_seed/seed.iso" "$tmp_seed/user-data" "$tmp_seed/meta-data"

  # Копируем ISO в каталог libvirt, создаём тонкий диск 20G поверх базового образа и чистим временную папку

  sudo cp "$tmp_seed/seed.iso" "$POOL/seed-$name.iso"
  sudo qemu-img create -f qcow2 -F qcow2 -b "$IMG" "$POOL/$name.qcow2" 20G
  rm -rf "$tmp_seed"

  # Создаём и запускаем ВМ в сети default с подключённым диском и CD-ROM cloud-init

  virt-install --connect "$URI" \
    --name "$name" --memory "$ram" --vcpus "$cpu" \
    --disk "path=$POOL/$name.qcow2,format=qcow2" \
    --disk "path=$POOL/seed-$name.iso,device=cdrom" \
    --import --os-variant ubuntu22.04 \
    --network network=default,model=virtio \
    --graphics none --noautoconsole
done

# Ждём загрузки ОС и получения IP по DHCP, затем выводим адреса каждой ВМ

sleep 25
for name in k8s-master k8s-worker1 k8s-worker2; do
  echo "=== $name ==="
  virsh -c "$URI" domifaddr "$name" || true
done

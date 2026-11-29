# DevOps Senior Practical Assessment

Репозиторий для выполнения практического задания по автоматизации инфраструктуры. На текущем этапе подняты виртуальные машины на базе KVM/QEMU и `libvirt` и проверен доступ по SSH и `sudo`.

## Архитектура решения

Стенд поднят на гипервизоре KVM/QEMU через системный `libvirt` (`qemu:///system`) и стандартную сеть `default` (`192.168.122.0/24`), где `dnsmasq` выдаёт адреса по DHCP.

Развёрнуты три виртуальные машины на Ubuntu 22.04 LTS (`jammy-server-cloudimg-amd64.img`):

- `k8s-master` — `2 vCPU`, `3072 МБ RAM`, диск `20G` (`qcow2`), текущий IP: `192.168.122.244`
- `k8s-worker1` — `2 vCPU`, `2048 МБ RAM`, диск `20G` (`qcow2`), текущий IP: `192.168.122.165`
- `k8s-worker2` — `2 vCPU`, `2048 МБ RAM`, диск `20G` (`qcow2`), текущий IP: `192.168.122.177`

Скрипт `scripts/create_vms.sh` создаёт и запускает виртуальные машины, скрипт `scripts/vms.sh` управляет их состоянием (`up`, `down`, `status` с выводом IPv4), а дальнейшая конфигурация узлов выносится в `Ansible`.

## Ключевые решения

- **KVM/QEMU и `libvirt` (`qemu:///system`):** базовый стек виртуализации на Linux. Подключение `qemu:///system` и хранение образов в `/var/lib/libvirt/images` позволяют не менять права на домашний каталог и держать базовый образ, диски и ISO-образы `cloud-init` в системном пуле.
- **Динамические диски `qcow2` поверх базового образа (`qemu-img create -b`):** базовый образ Ubuntu 22.04 скачивается один раз, а диски ВМ создаются с виртуальным размером `20G` без мгновенного резервирования всего объёма на диске хоста.
- **Первичная подготовка через `cloud-init` (`cloud-localds`), дальнейшая конфигурация через Ansible:** `cloud-init` при первом старте читает `seed-<имя>.iso`, задаёт имя хоста, создаёт пользователя `ubuntu` с `NOPASSWD:ALL` в `sudo` и прокидывает публичный SSH-ключ. Остальная настройка узлов выполняется централизованно через Ansible.
- **Динамические IP из DHCP сети `default`:** адреса назначает `dnsmasq` из подсети `192.168.122.0/24`, поэтому при каждом новом создании или перезапуске ВМ адреса могут меняться и фиксируются по факту запуска.
- **Разделение скриптов создания и управления ВМ:** `scripts/create_vms.sh` используется только для первичного развёртывания, а `scripts/vms.sh` — для повседневного запуска, штатного выключения и проверки статуса с текущими IPv4-адресами.

## Текущая структура репозитория

```text
devops-senior-practical-assessment/
├── README.md
└── scripts/
    ├── create_vms.sh
    └── vms.sh
```

## Инструкции по развёртыванию

### 1. Указание SSH-ключа и запуск `scripts/create_vms.sh`

Скрипт `scripts/create_vms.sh` при формировании `user-data` для `cloud-init` подставляет публичный ключ из `~/.ssh/id_rsa.pub` (`KEY="$(cat "$HOME/.ssh/id_rsa.pub")"`). При запуске на другой машине убедитесь, что у вас сгенерирован свой `~/.ssh/id_rsa.pub`, либо укажите путь к нужному открытому ключу в скрипте перед созданием ВМ.

```bash
ls -la ~/.ssh/id_rsa ~/.ssh/id_rsa.pub
cd scripts
./create_vms.sh
virsh -c qemu:///system list --all
```

Проверка: все три ВМ (`k8s-master`, `k8s-worker1`, `k8s-worker2`) имеют статус `running`, а `virsh -c qemu:///system domifaddr <имя_вм>` выводит выданные IPv4-адреса.

### 2. Управление состоянием ВМ через `scripts/vms.sh`

Для запуска (`up`), штатного выключения (`down`) и просмотра состояния вместе с IPv4-адресами (`status`) уже созданных ВМ используется интерактивный скрипт `scripts/vms.sh`:

```bash
./scripts/vms.sh
```

Проверка: при выборе `status` (или после `up` / `down`) скрипт выводит состояние (`running`, `shut off`) и актуальный IPv4-адрес для `k8s-master`, `k8s-worker1` и `k8s-worker2`.

### 3. Проверка доступа по SSH и `sudo`

Если ключ защищён парольной фразой, при запросе введите её либо загрузите ключ в `ssh-agent`:

```bash
for vm in k8s-master k8s-worker1 k8s-worker2; do
  ip=$(virsh -c qemu:///system domifaddr "$vm" | awk '/ipv4/ {print $4}' | cut -d/ -f1 | head -n1)
  echo "=== $vm ($ip) ==="
  ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -i ~/.ssh/id_rsa "ubuntu@$ip" "hostname && sudo -n id -un"
done
```

Проверка: каждый узел возвращает своё имя (`k8s-master`, `k8s-worker1`, `k8s-worker2`) и `root` от `sudo -n id -un`.

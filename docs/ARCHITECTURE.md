# Архитектура решения и ключевые решения

## Описание архитектуры решения

Стенд развёрнут на локальном гипервизоре **KVM/QEMU** под управлением **libvirt** (`qemu:///system`) в стандартной сети `default` (`192.168.122.0/24`), где адресация по DHCP выполняется через `dnsmasq`.

### Узлы инфраструктуры и кластера Kubernetes

Виртуальные машины работают на **Ubuntu 22.04 LTS** (`jammy-server-cloudimg-amd64.img`) с динамическими дисками `qcow2` (20 ГБ):

- `k8s-master` — 2 vCPU, 3072 МБ RAM (`kube-apiserver`, `etcd`, `kube-scheduler`, `kube-controller-manager`, `kube-flannel`, `ingress-nginx-controller`).
- `k8s-worker1` — 2 vCPU, 2048 МБ RAM (`containerd://2.4.2`, `kubelet`, `kube-proxy`, `flanneld`).
- `k8s-worker2` — 2 vCPU, 2048 МБ RAM (`containerd://2.4.2`, `kubelet`, `kube-proxy`, `flanneld`).

### Компоненты решения

- **Управление ВМ (`scripts/create_vms.sh`, `scripts/start_or_stop_vms.sh`):** создание ВМ через `cloud-localds` (`seed-<vm>.iso`, пользователь `ubuntu` с проброшенным публичным SSH-ключом и `NOPASSWD:ALL` в `sudo`), а также операции `up`, `down` и `status` с выводом актуальных IPv4-адресов.
- **Автоматизация через Ansible (`ansible/`):**
  - `ansible/infrastructure.yml` — настройка параметров ядра и сетевых модулей, установка `containerd` (`SystemdCgroup = true`) и `kubeadm`/`kubelet`/`kubectl`, инициализация control plane, установка Flannel (`10.244.0.0/16`) и присоединение рабочих узлов.
  - `ansible/distribute_image.yml` — параметризованная выгрузка локального образа через `docker save` (по умолчанию `my-app:v1.0.0`, задаётся через `-e "app_image=..."`), копирование архива на группу `workers` и импорт в `containerd` (`k8s.io`) через `ctr -n k8s.io images import` с удалением временных `.tar`-файлов.
  - `ansible/deploy_app.yml` — синхронизация выбранного каталога манифестов (`manifests_dir`: `kubernetes/`, `kubernetes/broken` или `kubernetes/python-app`), установка `ingress-nginx` (`controller-v1.11.3`), применение манифестов с явным `KUBECONFIG=/etc/kubernetes/admin.conf` и опциональное ожидание rollout (`wait_for_rollout`).
- **Контейнеризированные сервисы:**
  - `docker/` (`my-app:v1.0.0`) — HTTP-сервис на Go (эндпоинты `/` и `/health`, порт `8080`), собираемый в два этапа (`golang:1.22-alpine` -> `alpine:3.20`) и запускаемый от непривилегированного пользователя `appuser`.
  - `src/python-app/` (`python-sort-status:v1.0.0`) — stateful-микросервис на Python (`Flask 3.1.0` + `Gunicorn 23.0.0`, базовый образ `python:3.12-slim`, пользователь `1000:1000`, порт `5000`), реализующий `POST /sort` (собственный `quicksort` с выбором опорного элемента по медиане трёх и явным стеком) и `GET /status` (потокобезопасный учёт уникальных IP-адресов в скользящем окне `3600` секунд).
- **Манифесты Kubernetes (`kubernetes/`):**
  - `kubernetes/` — `Namespace` `app-demo`, `Deployment` (`my-app`, 3 реплики), `Service` (`ClusterIP`) и `Ingress` (`app.demo.local`).
  - `kubernetes/python-app/` — `Namespace` `python-app`, `Deployment` (`python-sort-status`, 2 реплики), `Service` (`ClusterIP`) и `Ingress` (`sort-status.local`).
  - `kubernetes/broken/` — набор манифестов с тремя преднамеренными ошибками для отработки диагностики через `scripts/diagnostic_tools.sh`.

---

## Инструкции по запуску

### Управление состоянием виртуальных машин

```bash
./scripts/start_or_stop_vms.sh status
./scripts/start_or_stop_vms.sh down
./scripts/start_or_stop_vms.sh up
```

*Проверка:* команды `up`, `down` и `status` корректно меняют состояние ВМ в `libvirt` и выводят актуальные IPv4-адреса.

### Проверка и запуск `python-sort-status` в кластере

1. Проверка и запуск `python-sort-status` в кластере

IP-адреса виртуальных машин выдаются автоматически по DHCP, поэтому в примере указаны адреса текущего кластера. Перед запуском проверьте актуальные IP в `ansible/inventory.ini` или через `./scripts/start_or_stop_vms.sh status` и при необходимости подставьте свои значения.

1. Проверка и запуск `python-sort-status` в кластере

IP-адреса виртуальных машин выдаются автоматически по DHCP, поэтому в командах ниже приведены примеры с адресами текущего кластера. Чтобы понять, какой IP относится к `k8s-master`, а какой — к воркеру (`k8s-worker1` или `k8s-worker2`), посмотрите соответствие имён и адресов в `ansible/inventory.ini` (параметр `ansible_host` у нужного узла) либо сверьте имя ВМ с IP в выводе `./scripts/start_or_stop_vms.sh status` и подставьте актуальные значения в команды.

1. Возьмите IP узла `k8s-master`, проверьте ресурсы в namespace `python-app` и получите HTTP `NodePort` контроллера `ingress-nginx`:

```bash
ssh -i ~/.ssh/id_ed25519 ubuntu@192.168.122.3 \
  "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get all,endpoints,ingress -n python-app -o wide"

HTTP_NODEPORT=$(ssh -i ~/.ssh/id_ed25519 ubuntu@192.168.122.3 \
  "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get svc -n ingress-nginx ingress-nginx-controller -o jsonpath='{.spec.ports[?(@.name==\"http\")].nodePort}'")

2. Возьмите IP любого рабочего узла (`8s-worker` или `k8s-worker`) и отправьте тестовые запросы на `POST /sort` и `GET /status` через `Ingress` (`sort-status.local`):

```bash
curl -s -w "\nHTTP %{http_code}\n" -X POST "http://192.168.122.217:${HTTP_NODEPORT}/sort" \
  -H "Host: sort-status.local" \
  -H "Content-Type: application/json" \
  -d '{"numbers": [50, -12, 8, 0, 8, 2.5]}'

curl -s -w "\nHTTP %{http_code}\n" "http://192.168.122.217:${HTTP_NODEPORT}/status" \
  -H "Host: sort-status.local"
```

*Проверка:* `POST /sort` возвращает `HTTP 200` и отсортированный массив `[-12, 0, 2.5, 8, 8, 50]`, а `GET /status` — `HTTP 200` и счётчик уникальных IP за `3600` секунд.

### Сценарий диагностики неисправностей (`kubernetes/broken/`)

```bash
ansible-playbook -i ansible/inventory.ini ansible/deploy_app.yml \
  -e "manifests_dir=kubernetes/broken wait_for_rollout=false"
./scripts/diagnostic_tools.sh app-demo app.demo.local

ansible-playbook -i ansible/inventory.ini ansible/deploy_app.yml \
  -e "manifests_dir=kubernetes wait_for_rollout=true"
./scripts/diagnostic_tools.sh app-demo app.demo.local
```

*Проверка:* на проблемном стенде `diagnostic_tools.sh` фиксирует пустые `Endpoints`, ошибку `404` readiness probe и хост `broken.demo.local`, а после возврата `kubernetes/` восстанавливаются все 3 реплики `my-app` и `HTTP 200` на `/` и `/health`.

---

## Объяснение ключевых решений

- **KVM/QEMU и libvirt (`qemu:///system`):** стандартная виртуализация на Linux. Храним диски и образы в системном пуле `/var/lib/libvirt/images`, чтобы не возиться с правами на домашнюю папку и легко пересоздавать стенд.
- **Диски `qcow2` поверх базового образа:** образ Ubuntu 22.04 качаем один раз, а диски виртуальных машин делаем поверх него на `20G` — они растут по мере заполнения и не забивают диск хоста сразу.
- **`cloud-init` для первого старта, Ansible — для всего остального:** `cloud-init` при первом запуске подставляет имя машины, создаёт пользователя `ubuntu` с ключом SSH и правами `sudo` без пароля. Дальше всю настройку узлов, `containerd`, Kubernetes, Flannel и `ingress-nginx` берёт на себя Ansible, чтобы всё повторялось одинаково.
- **Выбор SSH-ключа в `scripts/create_vms.sh`:** можно передать путь через переменную `SSH_PUB_KEY` или выбрать ключ из `~/.ssh/*.pub` при запуске — не нужно жёстко зашивать одно имя ключа под разные машины.
- **IP по DHCP из сети `default`:** адреса раздаёт `dnsmasq` в подсети `192.168.122.0/24`. После подъёма или перезапуска ВМ актуальные IP выводятся скриптами управления и подставляются в `ansible/inventory.ini` и утилиты диагностики.
- **Отдельные скрипты для создания и управления ВМ:** `create_vms.sh` гоняем один раз при создании машин, а `start_or_stop_vms.sh` используем в работе — включить, выключить и глянуть текущие IP.
- **Сборка контейнеров в два этапа и запуск не от `root`:** в `my-app` собираем бинарник в одном контейнере, а в финальный кладём только сам бинарник, сертификаты и пользователя `appuser` — без лишнего хлама и компилятора. Для `python-sort-status` берём лёгкий `python:3.12-slim`, Gunicorn и запускаем процесс от `1000:1000`.
- **Сортировка и счётчик IP в `python-sort-status`:** сортировку сделали своим `quicksort` без глубокой рекурсии (через свой стек и выбор опорного элемента по трём точкам), чтобы не упасть на больших или уже отсортированных списках. Счётчик уникальных IP за последний час (`3600` секунд) защитили блокировкой потоков, чтобы параллельные запросы не ломали данные и старые IP вовремя вычищались.
- **Автопроверка перед пушем образа:** `docker/build_and_push.sh` сам запускает контейнер, дёргает `/` и `/health`, проверяет `200 OK`, убирает за собой временный контейнер и пушит образ в registry только если явно попросить (`--push` и задан `REGISTRY`).
- **Доставка локальных образов в `containerd` через Ansible:** раз реестр внешний не нужен, Ansible сам выгружает нужный образ (`app_image`), закидывает на воркеры, кладёт в `containerd` (`k8s.io`) и удаляет временные архивы. А `deploy_app.yml` умеет раскатывать разные папки манифестов (`kubernetes/`, `kubernetes/python-app/`, `kubernetes/broken/`) и при необходимости не ждать `rollout` при проверке поломок.
- **Явные `UID`/`GID` (`1000`) в манифестах:** указываем `runAsUser: 1000`, `runAsGroup: 1000` и `runAsNonRoot: true`, чтобы Kubernetes чётко видел, что контейнер идёт не от `root`, и не ругался при запуске.
- **Диагностика с локальной машины без лишнего `sudo`:** `admin.conf` на мастере лежит под `root`, поэтому `scripts/diagnostic_tools.sh` ходит по SSH на `k8s-master` под `ubuntu` и вызывает `kubectl` через `sudo -n` — не приходится руками лазать на мастер или менять права на конфиг кластера.

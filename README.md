# DevOps Senior Practical Assessment

Репозиторий для выполнения практического задания по автоматизации инфраструктуры, контейнеризации и развёртыванию приложения в Kubernetes. На текущем этапе подняты три виртуальные машины на базе KVM/QEMU и libvirt, проверен доступ по SSH и `sudo`, через Ansible развёрнут Kubernetes-кластер из трёх узлов (`k8s-master`, `k8s-worker1`, `k8s-worker2`, версия `v1.30.14`, `containerd://2.4.2`), собраны и проверены Docker-образы (`my-app:v1.0.0` и `python-sort-status:v1.0.0`), настроен воспроизводимый деплой через Ansible с Nginx Ingress Controller (`app.demo.local`), подготовлены скрипт диагностики `scripts/diagnostic_tools.sh` и сценарий поиска неисправностей в `kubernetes/broken/`, а также реализован и проверен Python-сервис в `src/python-app/` с эндпоинтами `POST /sort` (`quicksort`) и `GET /status` (уникальные IP за последний час).

## Архитектура решения

Стенд поднят на гипервизоре KVM/QEMU через системный libvirt (`qemu:///system`) и стандартную сеть `default` (`192.168.122.0/24`), где `dnsmasq` выдаёт адреса по DHCP.

Развёрнуты три виртуальные машины на Ubuntu 22.04 LTS (`jammy-server-cloudimg-amd64.img`):

- `k8s-master` — 2 vCPU, 3072 МБ RAM, диск 20G (`qcow2`), текущий IP: `192.168.122.3`
- `k8s-worker1` — 2 vCPU, 2048 МБ RAM, диск 20G (`qcow2`), текущий IP: `192.168.122.217`
- `k8s-worker2` — 2 vCPU, 2048 МБ RAM, диск 20G (`qcow2`), текущий IP: `192.168.122.207`

Компоненты решения распределены по следующим директориям:

- `scripts/create_vms.sh` и `scripts/start_or_stop_vms.sh` — создание и управление жизненным циклом виртуальных машин (`up`, `down`, `status` с выводом IPv4).
- `scripts/diagnostic_tools.sh` — комплексная диагностика узлов, подов, сервисов, эндпоинтов, `Ingress`, событий, логов (включая `--previous`), `NodePort`, HTTP-ответов через `curl` и маршрутизации/DNS.
- `ansible/inventory.ini` и `ansible/infrastructure.yml` — базовая настройка узлов, `containerd`/Docker, установка `kubeadm`/`kubelet`/`kubectl`, инициализация control plane, установка Flannel и присоединение воркеров.
- `ansible/distribute_image.yml` — доставка локального Docker-образа с хоста управления в `containerd` (`k8s.io`) на рабочих узлах (`k8s-worker1`, `k8s-worker2`) без ручного `scp`/`ctr` при работе без внешнего registry.
- `ansible/deploy_app.yml` — синхронизация манифестов (по умолчанию `kubernetes/`, либо `kubernetes/broken` / `kubernetes/python-app` через переменную `manifests_dir`) на `k8s-master`, установка Nginx Ingress Controller (`controller-v1.11.3`), применение ресурсов приложения с явным `KUBECONFIG=/etc/kubernetes/admin.conf` и опциональное ожидание rollout (`wait_for_rollout`).
- `docker/app/` (`go.mod`, `main.go`) — HTTP-сервис на Go с эндпоинтами `/` и `/health` (порт `8080`).
- `docker/Dockerfile` и `docker/build_and_push.sh` — многостадийная сборка образа `my-app:<tag>`, автоматический smoke-тест эндпоинтов `/` и `/health` и опциональная отправка в Docker Registry.
- `src/python-app/` (`app.py`, `requirements.txt`, `Dockerfile`) — сервис на Python (`Flask 3.1.0` + `Gunicorn 23.0.0`) на базе `python:3.12-slim` с запуском от `1000:1000`, реализующий `POST /sort` (ручной `quicksort` с выбором опорного элемента по медиане трёх и явным стеком) и `GET /status` (потокобезопасный учёт уникальных IP за 3600 секунд с автоматическим удалением устаревших записей).
- `kubernetes/` (`namespace.yaml`, `deployment.yaml`, `service.yaml`, `ingress.yaml`) — декларативные манифесты пространства имён `app-demo`, `Deployment` (3 реплики, liveness/readiness пробы, `requests`/`limits`, `securityContext`), `Service` (`ClusterIP`) и `Ingress` (`app.demo.local`).
- `kubernetes/python-app/` (`namespace.yaml`, `deployment.yaml`, `service.yaml`, `ingress.yaml`) — декларативные манифесты пространства имён `python-app` для сервиса `python-sort-status` (`sort-status.local`, порт `5000`).
- `kubernetes/broken/` (`deployment.yaml`, `service.yaml`, `ingress.yaml`) — манифесты с тремя преднамеренными ошибками для отработки сценария диагностики Части 4.

## Ключевые решения

- **KVM/QEMU и libvirt (`qemu:///system`):** базовый стек виртуализации на Linux. Подключение `qemu:///system` и хранение образов в `/var/lib/libvirt/images` позволяют не менять права на домашний каталог и держать базовый образ, диски и ISO-образы cloud-init в системном пуле.
- **Динамические диски `qcow2` поверх базового образа (`qemu-img create -b`):** базовый образ Ubuntu 22.04 скачивается один раз, а диски ВМ создаются с виртуальным размером 20G без мгновенного резервирования всего объёма на диске хоста.
- **Первичная подготовка через cloud-init (`cloud-localds`), конфигурация кластера через Ansible:** cloud-init при первом старте читает `seed-<имя>.iso`, задаёт имя хоста, создаёт пользователя `ubuntu` с `NOPASSWD:ALL` в `sudo` (вход по SSH-ключу, без пароля) и прокидывает выбранный публичный SSH-ключ. Далее `ansible/infrastructure.yml` настраивает ОС, `containerd`/Docker (`SystemdCgroup = true`), `kubeadm`/`kubelet`/`kubectl` (с фиксацией версий через `hold`), инициализирует control plane, ставит Flannel (`10.244.0.0/16`) и подключает воркеры.
- **Интерактивный выбор SSH-ключа в `scripts/create_vms.sh`:** скрипт поддерживает явную переменную `SSH_PUB_KEY`, а при её отсутствии сканирует `~/.ssh/*.pub` и предлагает выбрать нужный публичный ключ из списка или указать путь вручную, чтобы не зависеть от конкретного имени ключа на разных машинах.
- **Динамические IP из DHCP сети `default`:** адреса назначает `dnsmasq` из подсети `192.168.122.0/24`, поэтому при каждом новом создании или перезапуске ВМ адреса могут меняться и фиксируются в `ansible/inventory.ini` по факту запуска.
- **Разделение скриптов создания и управления ВМ:** `scripts/create_vms.sh` используется для первичного развёртывания, а `scripts/start_or_stop_vms.sh` — для запуска (`up`), штатного выключения (`down`) и проверки статуса (`status`) с актуальными IPv4-адресами.
- **Многостадийная сборка Docker и запуск от non-root (`appuser` / `1000:1000`):** стадия `builder` на `golang:1.22-alpine` собирает статический бинарник (`CGO_ENABLED=0`, `-ldflags="-s -w"`), а стадия `runtime` на `alpine:3.20` содержит только `ca-certificates`, сам бинарник и непривилегированного пользователя `appuser` (без компилятора Go и лишних утилит). Для `src/python-app/Dockerfile` используется `python:3.12-slim`, Gunicorn (`23.0.0`) и явный непривилегированный пользователь `1000:1000`.
- **Алгоритм `quicksort` и потокобезопасное окно уникальных IP в `src/python-app/app.py`:** `quicksort` реализован по схеме Хоара с выбором опорного элемента по медиане трёх (первый, средний и последний элементы) и итеративным обходом с явным стеком вместо рекурсии, чтобы избежать `RecursionError` и снизить риск квадратичной деградации; эндпоинт `GET /status` под `threading.Lock` отбрасывает записи старше `3600` секунд и возвращает количество и список уникальных IP с учётом `X-Forwarded-For`.
- **Автоматический smoke-тест перед публикацией образа:** `docker/build_and_push.sh` поднимает временный контейнер, проверяет HTTP 200 на `/` и `/health`, очищает контейнер через `trap cleanup EXIT` и выполняет `docker push` только при переданном `--push` и заданной переменной `REGISTRY`.
- **Доставка образа в `containerd` и параметризованный деплой через Ansible:** `ansible/distribute_image.yml` выгружает локальный образ с хоста управления, копирует на воркеры, импортирует в `containerd` (`k8s.io`) и удаляет временные архивы; `ansible/deploy_app.yml` синхронизирует выбранный каталог манифестов (`manifests_dir`, по умолчанию `kubernetes`) через `synchronize`, ставит bare-metal `ingress-nginx` (`controller-v1.11.3`), применяет ресурсы с `KUBECONFIG=/etc/kubernetes/admin.conf` и при необходимости пропускает ожидание rollout (`wait_for_rollout=false`) для диагностических стендов.
- **Явные числовые UID/GID при `runAsNonRoot: true`:** в манифестах `Deployment` заданы `runAsUser: 1000` и `runAsGroup: 1000` вместе с `runAsNonRoot: true`, чтобы `kubelet` однозначно проверял ненулевой UID контейнера и не блокировал запуск ошибкой `CreateContainerConfigError`.
- **Доступ к `/etc/kubernetes/admin.conf` и запуск диагностики без `sudo` локально:** на `k8s-master` файл `/etc/kubernetes/admin.conf` принадлежит `root:root`, поэтому `scripts/diagnostic_tools.sh` запускается от обычного пользователя (`neo`) с использованием ключа `~/.ssh/id_ed25519` для `ubuntu@<MASTER_IP>` и выполняет `kubectl` на мастере через `sudo -n KUBECONFIG=/etc/kubernetes/admin.conf`.

## Текущая структура репозитория

```text
devops-senior-practical-assessment/
├── .gitignore
├── README.md
├── ansible/
│   ├── deploy_app.yml
│   ├── distribute_image.yml
│   ├── infrastructure.yml
│   └── inventory.ini
├── docker/
│   ├── Dockerfile
│   ├── build_and_push.sh
│   └── app/
│       ├── go.mod
│       └── main.go
├── kubernetes/
│   ├── broken/
│   │   ├── deployment.yaml
│   │   ├── ingress.yaml
│   │   └── service.yaml
│   ├── python-app/
│   │   ├── deployment.yaml
│   │   ├── ingress.yaml
│   │   ├── namespace.yaml
│   │   └── service.yaml
│   ├── deployment.yaml
│   ├── ingress.yaml
│   ├── namespace.yaml
│   └── service.yaml
├── scripts/
│   ├── create_vms.sh
│   ├── diagnostic_tools.sh
│   └── start_or_stop_vms.sh
└── src/
    └── python-app/
        ├── Dockerfile
        ├── app.py
        └── requirements.txt
```

## Инструкции по развёртыванию и проверке

### 1. Выбор SSH-ключа и запуск `scripts/create_vms.sh`

Убедитесь, что на хосте установлены `virsh`, `qemu-img`, `cloud-localds`, `virt-install` и `curl` (на Fedora это пакеты `libvirt-client`, `qemu-img`, `cloud-image-utils`, `virt-install`, `curl`). При запуске `./create_vms.sh` скрипт предложит выбрать публичный ключ из `~/.ssh/*.pub` либо позволит передать путь через `SSH_PUB_KEY`:

```bash
cd scripts
./create_vms.sh
virsh -c qemu:///system list --all
```

> **Проверка:** все три ВМ (`k8s-master`, `k8s-worker1`, `k8s-worker2`) имеют статус `running`, а `virsh -c qemu:///system domifaddr <имя_вм>` выводит выданные IPv4-адреса.

### 2. Управление состоянием ВМ через `scripts/start_or_stop_vms.sh`

Для запуска (`up`), штатного выключения (`down`) и просмотра состояния вместе с IPv4-адресами (`status`) уже созданных ВМ используется интерактивный скрипт `scripts/start_or_stop_vms.sh`:

```bash
./scripts/start_or_stop_vms.sh
```

> **Проверка:** при выборе `status` (или после `up` / `down`) скрипт выводит состояние (`running`, `shut off`) и актуальный IPv4-адрес для `k8s-master`, `k8s-worker1` и `k8s-worker2`.

### 3. Проверка доступа по SSH и sudo

Подставьте актуальные IP-адреса и путь к соответствующему приватному ключу (например, `~/.ssh/id_ed25519` или `~/.ssh/id_rsa`):

```bash
for ip in 192.168.122.3 192.168.122.217 192.168.122.207; do
  echo "=== $ip ==="
  ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -i ~/.ssh/id_ed25519 "ubuntu@$ip" "hostname && sudo -n id -un"
done
```

> **Проверка:** каждый узел возвращает своё имя (`k8s-master`, `k8s-worker1`, `k8s-worker2`) и `root` от `sudo -n id -un`.

### 4. Развёртывание и проверка кластера Kubernetes через Ansible

Зафиксируйте актуальные IP-адреса в `ansible/inventory.ini`, проверьте связность, синтаксис и запустите плейбук `ansible/infrastructure.yml`:

```bash
ansible -i ansible/inventory.ini all -m ping
ansible-playbook -i ansible/inventory.ini ansible/infrastructure.yml --syntax-check
ansible-playbook -i ansible/inventory.ini ansible/infrastructure.yml
ssh -i ~/.ssh/id_ed25519 ubuntu@192.168.122.3 "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get nodes -o wide && sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get pods -A"
```

> **Проверка:** плейбук завершается без ошибок (`failed=0`), повторный запуск проходит идемпотентно, `kubectl get nodes -o wide` показывает `k8s-master`, `k8s-worker1` и `k8s-worker2` в статусе `Ready`, а системные поды (включая `kube-flannel` и `coredns`) находятся в статусе `Running`.

### 5. Сборка и тестирование Docker-образа (`my-app:v1.0.0`)

Убедитесь, что демон Docker запущен, и запустите скрипт `docker/build_and_push.sh` с нужным тегом (из корня репозитория или из каталога `docker/`):

```bash
sudo systemctl enable --now docker
./docker/build_and_push.sh v1.0.0
docker image inspect --format='{{.Config.User}}' my-app:v1.0.0
docker images my-app:v1.0.0
```

Для публикации в реестр при заданном `REGISTRY`:

```bash
REGISTRY=[your-registry.example.com/namespace](https://your-registry.example.com/namespace) ./docker/build_and_push.sh v1.0.0 --push
```

> **Проверка:** скрипт собирает образ `my-app:v1.0.0`, запускает временный контейнер, проверяет ответ HTTP 200 на `/` и `/health`, удаляет временный контейнер после завершения, а `docker image inspect` выводит `appuser`.

### 6. Доставка образа на рабочие узлы и деплой приложения в Kubernetes

Проверьте YAML-манифесты в `kubernetes/`, доставьте образ `my-app:v1.0.0` в `containerd` рабочих узлов через `ansible/distribute_image.yml` и разверните Ingress Controller + приложение через `ansible/deploy_app.yml`:

```bash
python3 -c "import yaml, glob; [yaml.safe_load(open(f)) for f in glob.glob('kubernetes/*.yaml')]"
ansible-playbook -i ansible/inventory.ini ansible/distribute_image.yml --syntax-check
ansible-playbook -i ansible/inventory.ini ansible/distribute_image.yml
ansible-playbook -i ansible/inventory.ini ansible/deploy_app.yml --syntax-check
ansible-playbook -i ansible/inventory.ini ansible/deploy_app.yml
```

> **Проверка:** оба плейбука завершаются с `failed=0`, образ `docker.io/library/my-app:v1.0.0` присутствует в `ctr -n k8s.io images ls` на `k8s-worker1` и `k8s-worker2`, под `ingress-nginx-controller` готов (`Ready`), а `Deployment/my-app` в namespace `app-demo` раскатывает 3 реплики (`3/3` available).

### 7. Проверка ресурсов кластера и доступа через `app.demo.local`

Проверьте состояние ресурсов в `app-demo` и `ingress-nginx`, узнайте HTTP `NodePort` сервиса `ingress-nginx-controller` и выполните запросы с заголовком `Host: app.demo.local`:

```bash
ssh -i ~/.ssh/id_ed25519 ubuntu@192.168.122.3 \
  "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get all,ingress -n app-demo -o wide && sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get svc -n ingress-nginx -o wide"

HTTP_NODEPORT=$(ssh -i ~/.ssh/id_ed25519 ubuntu@192.168.122.3 \
  "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get svc -n ingress-nginx ingress-nginx-controller -o jsonpath='{.spec.ports[?(@.name==\"http\")].nodePort}'")

echo "HTTP NodePort: $HTTP_NODEPORT"
curl -i -H "Host: app.demo.local" "[http://192.168.122.217](http://192.168.122.217):${HTTP_NODEPORT}/"
curl -i -H "Host: app.demo.local" "[http://192.168.122.217](http://192.168.122.217):${HTTP_NODEPORT}/health"
```

> **Проверка:** все 3 пода `my-app` и под `ingress-nginx-controller` находятся в статусе `Running` (`1/1`), а оба запроса через `curl` возвращают `HTTP/1.1 200 OK` с JSON-ответами `/` и `/health`.

### 8. Диагностика неисправностей (Часть 4) через Ansible и `scripts/diagnostic_tools.sh`

Для проверки сценария недоступности приложения извне применяется набор манифестов `kubernetes/broken/` с тремя преднамеренными ошибками (неверный селектор `app: my-app-broken` в `Service/my-app`, неверный путь `/nonexistent-health` в `readinessProbe` у `Deployment/my-app` и неверный хост `broken.demo.local` в `Ingress/my-app`), после чего собирается диагностика и возвращается рабочая конфигурация:

```bash
# 1. Применение проблемных манифестов через Ansible
ansible-playbook -i ansible/inventory.ini ansible/deploy_app.yml \
  -e "manifests_dir=kubernetes/broken wait_for_rollout=false"

# 2. Запуск скрипта диагностики (запускается от обычного пользователя с ключом ~/.ssh/id_ed25519)
./scripts/diagnostic_tools.sh app-demo app.demo.local

# 3. Возврат рабочей конфигурации из kubernetes/ через Ansible и повторная проверка
ansible-playbook -i ansible/inventory.ini ansible/deploy_app.yml \
  -e "manifests_dir=kubernetes wait_for_rollout=true"
./scripts/diagnostic_tools.sh app-demo app.demo.local
```

> **Проверка:** на проблемном стенде `diagnostic_tools.sh` фиксирует пустые `Endpoints` у `service/my-app`, `Readiness probe failed: HTTP probe failed with statuscode: 404` по новому поду и хост `broken.demo.local` в `Ingress`; после возврата `kubernetes/` все 3 реплики `my-app` находятся в статусе `1/1 Running`, `endpoints/my-app` содержит IP подов, `ingress/my-app` привязан к `app.demo.local`, а запросы `curl` на `/` и `/health` возвращают `HTTP/1.1 200 OK`.

### 9. Сборка и проверка Python-сервиса (`POST /sort` и `GET /status`)

Для локальной проверки кода в `src/python-app/` используется изолированное окружение `.venv` (исключено через `.gitignore`), а для контейнера — образ `python-sort-status:v1.0.0` на базе `python:3.12-slim` и Gunicorn от `1000:1000`:

```bash
# Локальная проверка синтаксиса через .venv
python3 -m venv src/python-app/.venv
src/python-app/.venv/bin/pip install -r src/python-app/requirements.txt
src/python-app/.venv/bin/python -m py_compile src/python-app/app.py && echo "Syntax OK"

# Сборка образа и smoke-тест контейнера
docker build -t python-sort-status:v1.0.0 src/python-app
docker image inspect --format='{{.Config.User}}' python-sort-status:v1.0.0

CONTAINER_NAME="test-python-sort-status"
docker rm -f "$CONTAINER_NAME" 2>/dev/null || true
docker run -d --rm --name "$CONTAINER_NAME" -p 127.0.0.1:15000:5000 python-sort-status:v1.0.0
trap "docker rm -f $CONTAINER_NAME 2>/dev/null || true" EXIT
sleep 1

curl -s -w "\nHTTP %{http_code}\n" -X POST [http://127.0.0.1:15000/sort](http://127.0.0.1:15000/sort) \
  -H "Content-Type: application/json" \
  -H "X-Forwarded-For: 192.0.2.10" \
  -d '{"numbers": [10, -3, 7, 1, 7]}'

curl -s -w "\nHTTP %{http_code}\n" -H "X-Forwarded-For: 192.0.2.11" [http://127.0.0.1:15000/status](http://127.0.0.1:15000/status)
curl -s -w "\nHTTP %{http_code}\n" -X POST [http://127.0.0.1:15000/sort](http://127.0.0.1:15000/sort) \
  -H "Content-Type: application/json" \
  -d '{"numbers": []}'
```

> **Проверка:** `py_compile` выводит `Syntax OK`, `docker image inspect` выводит `1000:1000`, `POST /sort` с массивом чисел возвращает `HTTP 200` и отсортированный через `quicksort` список, `GET /status` возвращает `HTTP 200` с количеством и списком уникальных IP за последний час, а некорректный ввод возвращает `HTTP 400`.

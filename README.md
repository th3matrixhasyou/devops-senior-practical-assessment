# DevOps Senior Practical Assessment

Репозиторий для выполнения практического задания по автоматизации инфраструктуры, контейнеризации и развёртыванию приложения в Kubernetes. На текущем этапе подняты три виртуальные машины на базе KVM/QEMU и libvirt, проверен доступ по SSH и sudo, через Ansible развёрнут Kubernetes-кластер из трёх узлов (`k8s-master`, `k8s-worker1`, `k8s-worker2`, версия `v1.30.14`, `containerd://2.4.2`), собраны и проверены Docker-образы (`my-app:v1.0.0` и `python-sort-status:v1.0.0`), настроен воспроизводимый деплой через Ansible с Nginx Ingress Controller (`app.demo.local` и `sort-status.local`), подготовлены скрипт диагностики `scripts/diagnostic_tools.sh` и сценарий поиска неисправностей в `kubernetes/broken/`, а также реализован и проверен Python-сервис в `src/python-app/` с эндпоинтами `POST /sort` (quicksort) и `GET /status` (уникальные IP за последний час).

Описание архитектуры, дополнительные сценарии запуска и разбор ключевых решений подробно изложены в [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Структура репозитория

```text
devops-senior-practical-assessment/
├── .gitignore
├── README.md
├── ansible/
│   ├── deploy_app.yml
│   ├── distribute_image.yml
│   ├── infrastructure.yml
│   └── inventory.ini
├── docs/
│   └── ARCHITECTURE.md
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

> **Примечание по IP-адресам:** IP-адреса виртуальных машин выдаются автоматически по DHCP, поэтому в командах ниже приведены примеры с адресами текущего кластера (`192.168.122.3` для `k8s-master`, `192.168.122.217` для `k8s-worker1`, `192.168.122.207` для `k8s-worker2`). Чтобы понять, какой IP относится к `k8s-master`, а какой — к воркеру (`k8s-worker1` или `k8s-worker2`), посмотрите соответствие имён и адресов в `ansible/inventory.ini` (параметр `ansible_host` у нужного узла) либо сверьте имя ВМ с IP в выводе `./scripts/start_or_stop_vms.sh status` и подставьте актуальные значения в команды.

### 1. Выбор SSH-ключа и запуск `scripts/create_vms.sh`

Убедитесь, что на хосте установлены `virsh`, `qemu-img`, `cloud-localds`, `virt-install` и `curl` (на Fedora это пакеты `libvirt-client`, `qemu-img`, `cloud-image-utils`, `virt-install`, `curl`). При запуске `./create_vms.sh` скрипт предложит выбрать публичный ключ из `~/.ssh/*.pub` либо позволит передать путь через `SSH_PUB_KEY`:

```bash
./scripts/create_vms.sh
virsh -c qemu:///system list --all
```

*Проверка:* все три ВМ (`k8s-master`, `k8s-worker1`, `k8s-worker2`) имеют статус `running`, а `virsh -c qemu:///system domifaddr <имя_вм>` выводит выданные IPv4-адреса.

### 2. Управление состоянием ВМ через `scripts/start_or_stop_vms.sh`

Для запуска (`up`), штатного выключения (`down`) и просмотра состояния вместе с IPv4-адресами (`status`) уже созданных ВМ используется интерактивный скрипт `scripts/start_or_stop_vms.sh`:

```bash
./scripts/start_or_stop_vms.sh
```

*Проверка:* при выборе `status` (или после `up` / `down`) скрипт выводит состояние (`running`, `shut off`) и актуальный IPv4-адрес для `k8s-master`, `k8s-worker1` и `k8s-worker2`.

### 3. Проверка доступа по SSH и sudo

Подставьте актуальные IP-адреса и путь к соответствующему приватному ключу (например, `~/.ssh/id_ed25519` или `~/.ssh/id_rsa`):

```bash
for ip in 192.168.122.3 192.168.122.217 192.168.122.207; do
  echo "=== $ip ==="
  ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -i ~/.ssh/id_ed25519 "ubuntu@$ip" "hostname && sudo -n id -un"
done
```

*Проверка:* каждый узел возвращает своё имя (`k8s-master`, `k8s-worker1`, `k8s-worker2`) и `root` от `sudo -n id -un`.

### 4. Развёртывание и проверка кластера Kubernetes через Ansible

Обновите IP-адреса виртуальных машин в `ansible/inventory.ini` (подставьте актуальные адреса из вывода `start_or_stop_vms.sh` или `virsh domifaddr`), затем проверьте доступность хостов, синтаксис и примените плейбук `ansible/infrastructure.yml`:

```bash
ansible -i ansible/inventory.ini all -m ping
ansible-playbook -i ansible/inventory.ini ansible/infrastructure.yml --syntax-check
ansible-playbook -i ansible/inventory.ini ansible/infrastructure.yml
```
Для проверки идемпотентности запустите плейбук повторно, а затем по SSH на узле `k8s-master` проверьте состояние узлов и системных подов кластера (подставьте актуальный IP мастер-узла вместо `192.168.122.3`):

```bash
ansible-playbook -i ansible/inventory.ini ansible/infrastructure.yml
ssh -i ~/.ssh/id_ed25519 ubuntu@192.168.122.3 \
  "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get nodes -o wide && sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get pods -A"
```

*Проверка:* плейбук завершается без ошибок (`failed=0`), повторный запуск проходит идемпотентно, `kubectl get nodes -o wide` показывает `k8s-master`, `k8s-worker1` и `k8s-worker2` в статусе `Ready`, а системные поды (включая `kube-flannel` и `coredns`) находятся в статусе `Running`.

### 5. Сборка и тестирование Docker-образа (`my-app:v1.0.0`)

Убедитесь, что демон Docker запущен, и запустите скрипт `docker/build_and_push.sh` с нужным тегом (из корня репозитория или из каталога `docker/`):

```bash
sudo systemctl enable --now docker
./docker/build_and_push.sh v1.0.0
docker image inspect --format='{{.Config.User}}' my-app:v1.0.0
docker images my-app:v1.0.0
```

*Проверка:* скрипт собирает образ `my-app:v1.0.0`, запускает временный контейнер, проверяет ответ `HTTP 200` на `/` и `/health`, удаляет временный контейнер после завершения, а `docker image inspect` выводит `appuser`.

### 6. Доставка образа на рабочие узлы и деплой приложения в Kubernetes

Проверьте YAML-манифесты в `kubernetes/`, доставьте образ `my-app:v1.0.0` в `containerd` рабочих узлов через `ansible/distribute_image.yml` и разверните Ingress Controller + приложение через `ansible/deploy_app.yml`:

```bash
python3 -c "import yaml, glob; [yaml.safe_load(open(f)) for f in glob.glob('kubernetes/**/*.yaml', recursive=True)]"
ansible-playbook -i ansible/inventory.ini ansible/distribute_image.yml --syntax-check
ansible-playbook -i ansible/inventory.ini ansible/distribute_image.yml
ansible-playbook -i ansible/inventory.ini ansible/deploy_app.yml --syntax-check
ansible-playbook -i ansible/inventory.ini ansible/deploy_app.yml
```

*Проверка:* оба плейбука завершаются с `failed=0`, образ `docker.io/library/my-app:v1.0.0` присутствует в `ctr -n k8s.io images ls` на `k8s-worker1` и `k8s-worker2`, под `ingress-nginx-controller` готов (`Ready`), а `Deployment/my-app` в namespace `app-demo` раскатывает 3 реплики (`3/3 available`).

### 7. Проверка ресурсов кластера и доступа через `app.demo.local`

Возьмите IP узла `k8s-master` для `ssh` и `kubectl`, а для `curl` — IP рабочего узла (`k8s-worker1` или `k8s-worker2`):

```bash
ssh -i ~/.ssh/id_ed25519 ubuntu@192.168.122.3 \
  "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get all,ingress -n app-demo -o wide && sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get svc -n ingress-nginx -o wide"

HTTP_NODEPORT=$(ssh -i ~/.ssh/id_ed25519 ubuntu@192.168.122.3 \
  "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get svc -n ingress-nginx ingress-nginx-controller -o jsonpath='{.spec.ports[?(@.name==\"http\")].nodePort}'")
echo "HTTP NodePort: $HTTP_NODEPORT"
curl -i -H "Host: app.demo.local" "http://192.168.122.217:${HTTP_NODEPORT}/"
curl -i -H "Host: app.demo.local" "http://192.168.122.217:${HTTP_NODEPORT}/health"
```

*Проверка:* все 3 пода `my-app` и под `ingress-nginx-controller` находятся в статусе `Running` (`1/1`), а оба запроса через `curl` возвращают `HTTP/1.1 200 OK` с JSON-ответами `/` и `/health`.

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

*Проверка:* на проблемном стенде `diagnostic_tools.sh` фиксирует пустые `Endpoints` у `service/my-app`, `Readiness probe failed: HTTP probe failed with statuscode: 404` по новому поду и хост `broken.demo.local` в `Ingress`; после возврата `kubernetes/` все 3 реплики `my-app` находятся в статусе `1/1 Running`, `endpoints/my-app` содержит IP подов, `ingress/my-app` привязан к `app.demo.local`, а запросы `curl` на `/` и `/health` возвращают `HTTP/1.1 200 OK`.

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

curl -sS -w "\nHTTP %{http_code}\n" -X POST "http://127.0.0.1:15000/sort" \
  -H "Content-Type: application/json" \
  -H "X-Forwarded-For: 192.0.2.10" \
  -d '{"numbers": [10, -3, 7, 1, 7]}'

curl -sS -w "\nHTTP %{http_code}\n" \
  -H "X-Forwarded-For: 192.0.2.11" \
  "http://127.0.0.1:15000/status"

curl -sS -w "\nHTTP %{http_code}\n" -X POST "http://127.0.0.1:15000/sort" \
  -H "Content-Type: application/json" \
  -d '{"numbers": []}'
```

*Проверка:* `py_compile` выводит `Syntax OK`, `docker image inspect` выводит `1000:1000`, `POST /sort` с массивом чисел возвращает `HTTP 200` и отсортированный через quicksort список, `GET /status` возвращает `HTTP 200` с количеством и списком уникальных IP за последний час, а некорректный ввод возвращает `HTTP 400`.

### 10. Проверка `python-sort-status` в кластере Kubernetes

Доставьте образы (`my-app:v1.0.0` и `python-sort-status:v1.0.0`) на рабочие узлы и разверните оба приложения (`app-demo` и `python-app`) через Ansible-плейбуки (списки образов и приложений заданы декларативно в плейбуках, ручная передача `-e` не требуется):

```bash
# Доставляем локальные образы в containerd на рабочих узлах и разворачиваем оба стека в кластере
ansible-playbook -i ansible/inventory.ini ansible/distribute_image.yml
ansible-playbook -i ansible/inventory.ini ansible/deploy_app.yml
```

Возьмите IP узла k8s-master, проверьте ресурсы в namespace python-app и получите HTTP NodePort контроллера ingress-nginx:

```bash
# Проверяем ресурсы в namespace python-app и забираем HTTP NodePort контроллера ingress-nginx
ssh -i ~/.ssh/id_ed25519 ubuntu@192.168.122.3 \
  "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get all,endpoints,ingress -n python-app -o wide"

HTTP_NODEPORT=$(ssh -i ~/.ssh/id_ed25519 ubuntu@192.168.122.3 \
  "sudo -n KUBECONFIG=/etc/kubernetes/admin.conf kubectl get svc -n ingress-nginx ingress-nginx-controller -o jsonpath='{.spec.ports[?(@.name==\"http\")].nodePort}'")
```

Возьмите IP рабочего узла (k8s-worker1 или k8s-worker2) и отправьте тестовые запросы на POST /sort и GET /status через Ingress (sort-status.local):

```bash
# Отправляем тестовые запросы на /sort и /status через рабочий узел (k8s-worker1) и Host sort-status.local
curl -s -w "\nHTTP %{http_code}\n" -X POST "http://192.168.122.39:${HTTP_NODEPORT}/sort" \
  -H "Host: sort-status.local" \
  -H "Content-Type: application/json" \
  -d '{"numbers": [50, -12, 8, 0, 8, 2.5]}'

curl -s -w "\nHTTP %{http_code}\n" "http://192.168.122.39:${HTTP_NODEPORT}/status" \
  -H "Host: sort-status.local"
```

Проверка: POST /sort возвращает HTTP 200 и отсортированный массив [-12, 0, 2.5, 8, 8, 50], а GET /status — HTTP 200 и счётчик уникальных IP за 3600 секунд.

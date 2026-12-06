# my-vpn-config

Один Docker-контейнер с **AmneziaWG**, **Hysteria2** и **NaiveProxy**. Установка на чистую Ubuntu выполняется одним скриптом. Ключи, пароли, клиентские конфиги, URI и QR-коды создаются автоматически.

## Что понадобится

- Чистая Ubuntu с публичным IPv4.
- Архитектура `amd64` (x86_64) или `arm64` (aarch64).
- Пользователь с `sudo`.
- Рекомендуется не менее 2 ГБ RAM для первой сборки образа.
- Открытые порты на фаерволе облачного провайдера:
  - `51820/UDP` — AmneziaWG;
  - `443/UDP` — Hysteria2;
  - `443/TCP` — NaiveProxy.

Домен не нужен. Создаются локальный CA и TLS-сертификат с IP сервера. Установщик настраивает UFW только если UFW уже активен; настройки фаервола в панели хостинга остаются на твоей стороне.

## Быстрая установка

### 1. Скопируй проект на сервер

Команды ниже выполняются **на локальном компьютере**. Замени `USER` на SSH-пользователя и `SERVER_IP` на IP сервера.

```bash
git clone git@github.com:dmitriy-dorofeev/my-vpn-config.git
scp -r my-vpn-config USER@SERVER_IP:~/
```

Если репозиторий уже скачан, первая команда не нужна.

### 2. Подключись к серверу и запусти установку

```bash
ssh USER@SERVER_IP
cd ~/my-vpn-config
sudo bash install.sh
```

Скрипт сам установит Docker и Compose, включит IP forwarding, определит внешний IP и сетевой интерфейс, соберёт образ и запустит сервисы. При первой сборке потребуется несколько минут.

После успешной установки появятся пути к конфигам и готовые `scp`-команды с реальными IP и именем пользователя.

### Если IP не определился автоматически

```bash
cd ~/my-vpn-config
sudo SERVER_IP=ТВОЙ_ПУБЛИЧНЫЙ_IP bash install.sh
```

### Если нужны другие порты

Задай их при первой установке:

```bash
sudo AWG_PORT=51820 HYSTERIA_PORT=1443 NAIVE_PORT=2443 bash install.sh
```

`AWG_PORT` и `HYSTERIA_PORT` должны отличаться, потому что оба используют UDP. Не забудь открыть выбранные порты у хостинг-провайдера.

## Где лежат клиентские файлы

```text
/opt/my-vpn-config/clients/
├── amneziawg-client.conf
├── hysteria2-client.yaml
├── hysteria2-uri.txt
├── naiveproxy-client.json
├── naiveproxy-client.txt
├── naiveproxy-uri.txt
├── naive-ca.crt
├── credentials.txt
└── qr/
    ├── amneziawg.png
    ├── hysteria2.png
    └── naiveproxy.png
```

Каталог доступен только администратору, выполнившему установку. Права: каталоги `700`, файлы `600`. Root SSH включать не требуется.

> Вся папка `clients` содержит секреты. Не выкладывай её в GitHub, мессенджеры или публичные файлообменники.

## Как скачать конфиги через SSH

Эти команды выполняются **на локальном компьютере**, а не на сервере.

### Один QR-код

```bash
# AmneziaWG
scp USER@SERVER_IP:/opt/my-vpn-config/clients/qr/amneziawg.png .

# Hysteria2
scp USER@SERVER_IP:/opt/my-vpn-config/clients/qr/hysteria2.png .

# NaiveProxy
scp USER@SERVER_IP:/opt/my-vpn-config/clients/qr/naiveproxy.png .
```

Точка в конце означает «сохранить в текущий каталог». В Windows PowerShell используются те же команды.

### Вся папка clients

```bash
scp -r USER@SERVER_IP:/opt/my-vpn-config/clients .
```

### Если SSH работает на другом порту

У `scp` порт указывается заглавной `-P`:

```bash
scp -P 2222 USER@SERVER_IP:/opt/my-vpn-config/clients/qr/amneziawg.png .
scp -P 2222 -r USER@SERVER_IP:/opt/my-vpn-config/clients .
```

### Если нужно указать SSH-ключ

```bash
scp -i ~/.ssh/id_ed25519 USER@SERVER_IP:/opt/my-vpn-config/clients/qr/amneziawg.png .
scp -i ~/.ssh/id_ed25519 -r USER@SERVER_IP:/opt/my-vpn-config/clients .
```

## Подключение клиентов

### AmneziaWG

1. Скопируй `amneziawg-client.conf` или `qr/amneziawg.png`.
2. В совместимом AmneziaWG/AmneziaVPN-приложении выбери импорт конфигурации или сканирование QR.
3. Подключись к созданному профилю.

Профиль направляет через VPN весь IPv4-трафик. Используется один автоматически созданный клиент.

### Hysteria2

Проще всего отсканировать `qr/hysteria2.png` в клиенте с поддержкой импорта `hysteria2://`. Та же ссылка находится в `hysteria2-uri.txt`.

Для официального клиента:

```bash
hysteria client -c hysteria2-client.yaml
```

На клиентском компьютере будут доступны:

- SOCKS5: `127.0.0.1:10808`;
- HTTP-прокси: `127.0.0.1:18080`.

В конфигурации включены obfuscation `salamander`, `insecure: true` и `pinSHA256`. Проверка по отпечатку гарантирует, что клиент принимает только сертификат твоего сервера; не удаляй `pinSHA256`.

### NaiveProxy

Для Android и совместимых клиентов используй `qr/naiveproxy.png` или ссылку из `naiveproxy-uri.txt`. Поддержка QR зависит от конкретного приложения.

Для официального настольного клиента:

1. Скачай текущий клиент с [официальной страницы релизов](https://github.com/klzgrad/naiveproxy/releases).
2. Распакуй исполняемый файл `naive` в папку `clients`.
3. Запусти на Linux или macOS:

```bash
cd clients
chmod +x naive
SSL_CERT_FILE="$PWD/naive-ca.crt" ./naive ./naiveproxy-client.json
```

Локальный SOCKS5-прокси будет слушать `127.0.0.1:1080`.

`naive-ca.crt` позволяет доверять TLS-сертификат сервера. Не устанавливай CA в системное хранилище, если файл получен из недоверенного источника. В мобильной URI используется `insecure=1`, потому что у Naive-клиентов нет единого QR-формата для передачи CA; настольный вариант с `SSL_CERT_FILE` предпочтительнее.

## Управление после установки

Рабочая копия находится в `/opt/my-vpn-config`, поэтому исходную папку из домашнего каталога можно удалить после успешной установки.

### Состояние

```bash
cd /opt/my-vpn-config
sudo docker compose ps
```

Нормальное состояние контейнера — `Up` и `healthy`.

### Логи

```bash
cd /opt/my-vpn-config
sudo docker compose logs --tail=100
```

Смотреть новые записи:

```bash
cd /opt/my-vpn-config
sudo docker compose logs -f
```

Остановить вывод: `Ctrl+C`. Это не остановит VPN.

### Перезапуск, остановка и запуск

```bash
cd /opt/my-vpn-config

# Перезапуск
sudo docker compose restart

# Остановка с сохранением всех настроек
sudo docker compose stop

# Повторный запуск
sudo docker compose start
```

Контейнер также настроен на автоматический запуск после перезагрузки сервера.

### Проверка AmneziaWG внутри контейнера

```bash
sudo docker exec my-vpn-config awg show
```

### Повторная установка и обновление

Скопируй новую версию исходников на сервер и повтори:

```bash
cd ~/my-vpn-config
sudo bash install.sh
```

Существующие ключи, пароли и сертификаты сохраняются. Повторный запуск безопасен и не создаёт новые учётные данные.

Если публичный IP изменился:

```bash
cd ~/my-vpn-config
sudo SERVER_IP=НОВЫЙ_IP bash install.sh
```

TLS-сертификат, URI и QR-коды будут обновлены. Старые клиентские профили с прежним IP нужно заменить.

## Резервная копия

Перед удалением можно скачать всю папку `clients`:

```bash
scp -r USER@SERVER_IP:/opt/my-vpn-config/clients .
```

Для полного резервирования серверного состояния дополнительно сохрани `/opt/my-vpn-config/data` и `/opt/my-vpn-config/.env`. В них есть закрытые ключи, поэтому храни копию как секрет.

## Полное удаление

На сервере выполни:

```bash
sudo bash /opt/my-vpn-config/uninstall.sh
```

Скрипт покажет список действий и попросит ввести `yes`.

Без интерактивного подтверждения:

```bash
sudo bash /opt/my-vpn-config/uninstall.sh --yes
```

Будут удалены:

- контейнер и Docker-образ `my-vpn-config`;
- `/opt/my-vpn-config` со всеми ключами, конфигами и QR-кодами;
- только те правила UFW, которые добавил установщик;
- собственные NAT/forwarding-правила проекта;
- созданный файл sysctl, а IP forwarding вернётся к исходному значению.

Docker, Compose, системные пакеты, обновления Ubuntu, другие контейнеры и чужие правила фаервола не затрагиваются. Исходная копия репозитория в домашнем каталоге также не удаляется.

> Удаление на сервере не удаляет копии, скачанные на компьютеры или уже импортированные в приложения. Удали их отдельно.

Повторная установка после удаления создаст новые ключи и пароли.

## Если что-то не работает

### Контейнер не healthy

```bash
cd /opt/my-vpn-config
sudo docker compose ps
sudo docker compose logs --tail=150
```

### Проверь слушающие порты

```bash
sudo ss -lntup | grep -E ':(443|51820)\b'
```

Если были выбраны другие порты, укажи их вместо `443` и `51820`.

### Проверь внешний фаервол

В панели хостинга должны быть открыты выбранные UDP/TCP-порты. Локальный `install.sh` не может изменить Security Group или облачный фаервол.

### Проверь IP forwarding

```bash
sysctl net.ipv4.ip_forward
```

Во время работы VPN ожидается `net.ipv4.ip_forward = 1`.

### Не хватает памяти при сборке

Закрой лишние приложения или добавь swap на уровне Ubuntu. Сборка выполняется один раз; обновление можно проводить на сервере с большим объёмом RAM.

## Закреплённые версии

| Компонент | Версия |
|---|---|
| AmneziaWG Go | `v3.1.20261116` |
| AmneziaWG Tools | `v3.1.20260812` |
| Hysteria2 | `v2.14.0` |
| Caddy + Naive forwardproxy | `v2.11.7-naive2` |
| Базовый образ | Ubuntu 24.04 |

Для Hysteria2 в Dockerfile проверяются SHA256 официальных бинарников `amd64` и `arm64`. AmneziaWG и Naive Caddy собираются из закреплённых исходников; Naive Caddy использует официальные патчи forwardproxy.

## Безопасность

- Ключи и пароли генерируются локально на сервере и не входят в образ или Git-репозиторий.
- `data` доступен только root; `clients` — только администратору установки.
- NaiveProxy требует логин и пароль, скрывает `Forwarded`/`Via` и включает probe resistance.
- Caddy использует только HTTP/1.1 и HTTP/2, поэтому не конфликтует с Hysteria2 на UDP/443.
- Лишний TCP/80 не открывается: автоматические HTTPS-редиректы Caddy отключены.
- Логи Docker ограничены по размеру.
- Самоподписанная схема выбрана для работы без домена. Для NaiveProxy настольный клиент с `naive-ca.crt` безопаснее мобильного профиля с `insecure=1`.

## Проверки

GitHub Actions выполняет:

- ShellCheck для всех shell-скриптов;
- полный запуск `install.sh` на Ubuntu с проверкой healthcheck и прав доступа;
- генерацию и наличие всех QR-кодов;
- полное удаление через `uninstall.sh`;
- сборку образов `linux/amd64` и `linux/arm64`.

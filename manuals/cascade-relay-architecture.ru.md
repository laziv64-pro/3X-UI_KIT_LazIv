# Резервная архитектура Cascade Relay для RU → EU

**Статус:** архитектурное решение / спецификация следующего этапа. Это не готовый установщик и не подтверждённая рабочая конфигурация. Не устанавливайте relay по этому документу на рабочие VPS без отдельной реализации, тестов и проверки на тестовых узлах.

## 1. Задача и исходные ограничения

Сценарий: RU и EU VPS находятся за NAT, не имеют глобального IPv6, а провайдер не предоставляет прямой private network или port forwarding. Оба узла могут устанавливать исходящие TCP-соединения в Интернет.

Требования:
- не требовать входящих соединений на RU и EU;
- не переносить конечный интернет-egress с EU на relay;
- сохранить VLESS + REALITY + Vision как сквозной транспорт RU ↔ EU;
- relay должен пересылать только зашифрованный TCP-поток, не завершать REALITY и не хранить UUID/REALITY private key;
- иметь прямой путь RU → EU как приоритетный, relay как резерв;
- не менять пользовательские routing rules до отдельного этапа включения каскада;
- при потере всех путей не отправлять иностранный трафик незаметно напрямую через RU (fail-closed по умолчанию).

## 2. Топология

### Прямой путь (при наличии входящей доступности EU)

RU Xray → EU Xray inbound (VLESS/REALITY).

### Резервный путь через relay

RU Xray → публичный TCP-порт relay → обратный TCP-туннель, инициированный EU → EU Xray inbound.

Обе стороны устанавливают только исходящие соединения:
- EU запускает tunnel-client и сам подключается к relay;
- relay публикует выделенный TCP listener, который связан с локальным EU Xray inbound через tunnel-client;
- RU подключается к публичному адресу relay;
- relay переносит байты через уже установленный обратный туннель до EU.

Relay не является Xray exit node. REALITY handshake и VLESS authentication завершаются на EU Xray. На участке RU ↔ relay ↔ EU сохраняется сквозное VLESS/REALITY-шифрование; транспортный туннель EU ↔ relay дополнительно защищается собственным шифрованием выбранного reverse-tunnel implementation.

```text
Mobile client
    |
    v
RU VPS (Xray entry)
    |
    | VLESS + REALITY (end-to-end to EU)
    v
Public Relay VPS
    ^
    | persistent outbound reverse tunnel (EU initiated)
    |
EU VPS (reverse-tunnel client -> 127.0.0.1:EU_XRAY_PORT)
    |
    v
EU Xray inbound -> Internet egress
```

Важно: для этого минимального hub design постоянное исходящее соединение к relay требуется от EU. RU открывает исходящее TCP-соединение к публичному relay listener. Не нужно создавать ненужный второй reverse tunnel с RU, если отдельная задача управления/мониторинга не потребует его.

## 3. Компоненты и границы доверия

1. **RU Xray:** использует отдельный VLESS outbound с endpoint `RELAY_PUBLIC_IP:RELAY_PUBLIC_PORT`, но с теми же VLESS UUID, REALITY public key, short ID, SNI и flow, которые принадлежат EU inbound.
2. **EU Xray:** остаётся конечной точкой REALITY и интернет-egress.
3. **EU reverse-tunnel client:** устанавливает исходящую аутентифицированную сессию к relay и публикует на relay один выделенный TCP-порт, ведущий только на loopback EU Xray inbound.
4. **Relay server:** принимает tunnel-client соединение и входящий TCP на выделенном relay-порту. Не запускает панель 3X-UI и не имеет доступа к EU Xray API.
5. **Control/peer bundle:** хранит relay address/port и идентификатор режима, но не содержит tunnel token в открытом виде для не-root пользователей. UUID и REALITY public key остаются VLESS credentials, tunnel token — отдельный секрет.

Relay может видеть метаданные соединений (IP источника RU, время, объём, длительность, порт), но не должен видеть содержимое VLESS/REALITY-потока.

## 4. Выбор реализации reverse tunnel

В реализации следует использовать поддерживаемый reverse TCP tunnel с:
- клиентом под systemd на EU;
- TLS/Noise-аутентификацией клиент ↔ relay;
- отдельным случайным токеном для каждого RU/EU pair;
- привязкой опубликованного relay-порта только к нужному сервису;
- автоматическим переподключением с backoff;
- keepalive и ограничениями числа соединений;
- возможностью pinning версии и проверки контрольной суммы/подписи бинарного релиза.

Rathole можно оценить как первый кандидат для reverse TCP forwarding, но до интеграции необходимо зафиксировать конкретную версию, проверить актуальные upstream security advisories, формат конфигурации, поддержку systemd и поведение при reconnect. Не загружать бинарники по плавающему `latest` и не выполнять удалённый install script без проверки.

Альтернативы (FRP, chisel и др.) сравнивать по тем же критериям. Не смешивать несколько tunnel implementations в первой версии: сначала один backend и тестовый контракт.

## 5. Модель endpoint и приоритет

Peer bundle следующей версии должен поддерживать два логических endpoint:
- `direct`: публичный EU endpoint (IPv6/IPv4), если он реально доступен;
- `relay`: публичный relay endpoint, доступный RU.

Предлагаемый порядок:
1. прямой IPv6 EU, если задан и проходит активную проверку;
2. прямой IPv4 EU, если задан и проходит активную проверку;
3. relay IPv4/IPv6 endpoint;
4. если все варианты недоступны — ошибка передачи через EU (fail-closed).

Не считать наличие маршрута или назначенного IP доказательством доступности. Проверять фактическое соединение к VLESS endpoint и внешний health check EU egress. Возврат на direct после восстановления должен быть проверяемым и не вызывать флаппинг; предусмотреть hysteresis/cooldown.

Текущая реализация Xray balancer/fallbackTag не является готовым multi-path manager: нельзя просто добавить relay в peer JSON и считать автоматическое переключение решённым. Нужно отдельно протестировать выбор endpoint, проверку обоих путей, восстановление direct и поведение при отказе EU egress.

## 6. План реализации по этапам

### Этап A — инвентаризация и контракт
- описать схему peer bundle v2 с direct и relay endpoint;
- выбрать reverse-tunnel backend и закрепить версию/хеш;
- определить relay listener, tunnel listener и локальный EU target;
- добавить валидацию адресов, портов и секретов.

### Этап B — relay provisioning
- отдельная команда `relay-server` для подготовки relay;
- отдельная команда `relay-client` для настройки EU;
- systemd unit с непривилегированным пользователем, ограничениями filesystem/kernel capabilities и автоматическим restart;
- firewall: разрешить только tunnel control port от ожидаемых источников, если их адреса фиксированы; relay data port открыть для RU; SSH ограничить административным allowlist;
- не открывать EU Xray inbound напрямую в публичную сеть, если используется relay-only режим;
- не хранить токены в аргументах процессов или world-readable файлах;
- поддержать ротацию токена и отзыв старой пары.

### Этап C — Xray integration
- добавить relay outbound в RU template, используя EU VLESS/REALITY credentials, но relay IP/port как dial endpoint;
- оставить REALITY SNI/target/public key относящимися к EU, а не к relay;
- не добавлять user routing rules автоматически;
- не менять текущие прямые outbounds до прохождения тестов;
- backup и rollback template при ошибке API.

### Этап D — health/failover
- проверять direct и relay раздельно;
- проверять не только TCP connect, но и Xray VLESS/REALITY handshake и EU internet egress;
- direct preferred, relay standby;
- hysteresis, retry budget, cooldown и журналирование без секретов;
- fail-closed, если direct и relay не работают;
- тестировать восстановление direct после временного отказа.

### Этап E — интеграционные тесты
- RU и EU за NAT без port forwarding;
- relay доступен публично;
- EU reverse tunnel reconnect после перезапуска клиента и relay;
- потеря/восстановление связи RU ↔ relay;
- потеря/восстановление EU ↔ relay;
- неверный tunnel token и неверные VLESS credentials;
- убедиться, что relay не может завершить REALITY и что EU остаётся конечным egress;
- проверить MTU/fragmentation, длительные TCP-сессии, нагрузку, ограничения соединений;
- подтвердить, что существующие пользовательские маршруты не изменились.

## 7. Требования к безопасности

- Только исходящие tunnel-сессии с EU; никакого открытого admin API на relay.
- Уникальный случайный tunnel token на каждую пару, права файлов не шире `0600`, каталог `0700`.
- REALITY private key остаётся только на EU; relay и RU его не получают.
- VLESS UUID считать секретом; peer bundle передавать по защищённому каналу.
- Ограничить relay data listener одним сервисом и одним EU target; не делать универсальный SOCKS/HTTP proxy.
- Rate limit/connection limits и мониторинг reconnect storms.
- Не логировать токены, UUID, private keys или содержимое туннеля.
- Обновления бинарника только по pinned version + проверенная подпись/хеш.
- У relay отдельная минимальная ОС/роль; не размещать на нём панель 3X-UI.

## 8. Применимость к текущей паре VPS

Сейчас у RU и EU:
- нет рабочего глобального IPv6;
- private IPv4 между ними не проходит (ARP FAILED);
- RU достигает публичного egress IPv4 EU по ICMP, но входящий TCP на EU не подтверждён (тайм-аут).

Это подходит под сценарий reverse relay, если EU может устанавливать исходящее TCP-соединение к relay, а RU может подключаться к relay public listener. До покупки relay проверить у провайдера, не фильтрует ли он исходящие TCP-подключения с EU к внешним адресам/портам.

Минимальный relay VPS должен иметь реальный публично доступный IPv4 или IPv6, входящий TCP и достаточный сетевой лимит. Он должен находиться в сети, до которой есть связность и у RU, и у EU. Его географию и тариф выбирать после теста задержки/маршрута, а не по одному ping из RU.

## 9. Ограничения и критерии готовности

Архитектура считается готовой только после:
- pinned reverse-tunnel implementation и reproducible install;
- автоматического запуска и восстановления после reboot;
- успешного VLESS/REALITY соединения RU → relay → EU при отсутствии входящих портов на RU/EU;
- подтверждения, что внешний IP egress остаётся EU;
- тестов отказа/восстановления обоих участков;
- проверки, что при полном отказе каскада иностранный трафик не утекает в прямой RU egress;
- успешного CI и теста на отдельной тестовой паре.

До выполнения этих критериев relay-режим должен оставаться экспериментальным и выключенным по умолчанию.

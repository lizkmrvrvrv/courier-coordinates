# ДЗ 4. Управление трафиком, доставка и наблюдаемость

Все пять сценариев проходят через [шлюз Istio из ДЗ 3](3-platform.md). Бюджет ошибок отслеживаем для приема координат (S1), от которого зависят карта клиента и история маршрута. Один запрос курьера считаем одним событием независимо от числа точек.

## 1. Маршруты Istio и mTLS

В dev и prod балансировщик направляет трафик TCP/443 на [входной шлюз](../infra/platform/). [Gateway courier](../deploy/templates/ingress.yaml) выбирает его по метке `istio: ingressgateway` и задает хост для [dev](../deploy/values-dev.yaml) или [prod](../deploy/values-prod.yaml). Шлюз завершает TLS с сертификатом `courier-tls` из `istio-ingress` и передает запросы только в `api-gateway:8080`, где Envoy проверяет токен и роль.

[Шаблон VirtualService](../deploy/templates/routes.yaml) строит внешние и внутренние маршруты из [общего списка операций](../deploy/values.yaml). На входе запросы различаются по методу и пути из [OpenAPI](../api/api-gateway.openapi.yaml). Внутри `mesh` для S2–S5 они сохраняются, а для S1 прикладной шлюз вызывает `position-ingest:9090` по gRPC (`POST /courier.ingest.v1.PositionIngest/SubmitPositions`).

В `courier` [PeerAuthentication](../deploy/templates/policies.yaml) требует mTLS в режиме `STRICT` везде, кроме порта метрик 9091 у подов с меткой `app.kubernetes.io/part-of=courier`. Пробы готовности на порту 8081 переписывает Istio.

### MAPPING

| Связь из [CONTRACTS](2-architecture.md#contracts) | Операция и идемпотентность | [Бюджет, попытки, таймаут, пауза](2-architecture.md#5-бюджет-задержки) | VirtualService / `http.name` | `timeout` | `retries` |
|---|---|---|---|---|---|
| 1a | `submitPositions`, да, по паре `courier_id, point_id` | 300 мс, 1 попытка, 300 мс, без паузы | `courier / submit-positions` | `300ms` | `attempts: 0` |
| 1b | `getOrderPosition`, да, чтение | 250 мс, 1 попытка, 250 мс, без паузы | `courier / order-position` | `250ms` | `attempts: 0` |
| 1c | `listAreaPositions`, да, чтение | 600 мс, 1 попытка, 600 мс, без паузы | `courier / area-positions` | `600ms` | `attempts: 0` |
| 1d | `getRecentRoute`, да, чтение | 800 мс, 1 попытка, 800 мс, без паузы | `courier / recent-route` | `800ms` | `attempts: 0` |
| 1e | `getRouteReport`, да, чтение | 30 000 мс, 1 попытка, 30 000 мс, без паузы | `courier / route-report` | `30s` | `attempts: 0` |
| 2 | `SubmitPositions`, да, по паре `courier_id, point_id` | 280 мс, 1 попытка, 280 мс, без паузы | `position-ingest / submit-positions` | `280ms` | `attempts: 0` |
| 6a | `getOrderPosition`, да, чтение | 230 мс, 1 попытка, 230 мс, без паузы | `position-read / order-position` | `230ms` | `attempts: 0` |
| 6b | `listAreaPositions`, да, чтение | 560 мс, 1 попытка, 560 мс, без паузы | `position-read / area-positions` | `560ms` | `attempts: 0` |
| 6c | `getRecentRoute`, да, чтение | 760 мс, 1 попытка, 760 мс, без паузы | `position-read / recent-route` | `760ms` | `attempts: 0` |
| 9 | `getRouteReport`, да, чтение | 29 700 мс, 1 попытка, 29 700 мс, без паузы | `analytics / route-report` | `29700ms` | `attempts: 0` |

В S1 из 300 мс на работу шлюза отведено 20 мс, на `SubmitPositions` – 280 мс. Для всех десяти маршрутов предусмотрена одна попытка клиента, поэтому [повторы в Istio](https://istio.io/latest/docs/reference/config/networking/virtual-service/#HTTPRetry) отключены. При потере ack курьер может отправить новый запрос с теми же идентификаторами точек.

**Связи вне mesh**

- **7.** В `position-read` gRPC-клиент [сервиса заказов](../api/orders.proto) отводит на вызов `ResolveActiveCourier` по TLS 125 мс (две попытки по 60 мс с паузой 5 мс). Повтор допустим только при `UNAVAILABLE`, `DEADLINE_EXCEEDED` или временном `RESOURCE_EXHAUSTED`. Без подтверждения заказа координаты не выдаются.
- **3, 8a–8c, 10a–10b.** SQL-клиент отводит на запись 245 мс, на чтение – 80, 460 и 660 мс соответственно, на аналитику – 27 с. Все шарды используют общий дедлайн без повторов. `statement_timeout` ограничивает запрос оставшимся временем.
- **4 и 5.** Из 245 мс на запись 100 мс отведено на синхронное подтверждение WAL при `COMMIT`. Читающая копия получает WAL асинхронно. Соединения восстанавливают PostgreSQL и управляемый сервис. Если к дедлайну результат `COMMIT` неизвестен, сервис не отправляет ack.

### POOL

В S2–S4 чтение одной позиции и выборка по области занимают разное время, поэтому [DestinationRule для position-read](../deploy/templates/policies.yaml) учитывает текущую нагрузку реплик.

| Поле DestinationRule | Значение | Как меняется обработка запросов |
|---|---|---|
| `trafficPolicy.loadBalancer.simple` | `LEAST_REQUEST` | При равных весах прокси выбирает из двух случайных реплик ту, у которой меньше активных запросов. |
| `trafficPolicy.connectionPool.tcp.maxConnections` | 256 | Каждый вызывающий прокси открывает до 256 соединений с сервисом. Если все заняты, запросы HTTP/1.1 ждут в очереди. |
| `trafficPolicy.connectionPool.http.http1MaxPendingRequests` | 64 | При полной очереди новые запросы получают ответ 503. |
| `trafficPolicy.outlierDetection.consecutive5xxErrors` | 5 | После пяти ответов 5xx подряд от одной реплики прокси может временно исключить ее из пула. |
| `trafficPolicy.outlierDetection.baseEjectionTime` | `30s` | Первое исключение длится около 30 с, при повторных сбоях срок растет. Интервал проверок – 5 с. |
| `trafficPolicy.outlierDetection.maxEjectionPercent` | 25 | В prod можно исключить одну из шести реплик. В dev реплика одна, поэтому перенаправить запросы некуда. |
| `trafficPolicy.outlierDetection.minHealthPercent` | 50 | Если здоровы менее половины реплик, прокси снова распределяет запросы по всему пулу. |

При [пиковом потоке из ДЗ 2](2-architecture.md#исходные-данные) и задержках на уровне таймаутов получаем `6 600 * 0,23 + 100 * 0,56 + 20 * 0,76 = 1 589,2` запроса в работе. После отказа зоны на каждый из восьми оставшихся подов API-шлюза приходится в среднем 199 запросов. Лимит в 256 соединений HTTP/1.1 дает запас около 29%, а очередь вмещает еще 64 запроса.

## 2. Синхронизация dev и prod в Argo CD

В [dev](../deploy/argocd/dev.yaml) и [prod](../deploy/argocd/prod.yaml) три пары AppProject и Application используют один репозиторий `courier-coordinates`. В каждом AppProject указано одно назначение, а список разрешенных ресурсов уровня кластера пуст (`clusterResourceWhitelist: []`).

- `courier-apps` развертывает чарт `deploy` с `values-dev.yaml` или `values-prod.yaml`. Релиз и пространство имен – `courier`. В prod проект дополнительно разрешает HPA и PDB.
- `courier-telemetry` управляет только [Telemetry](../deploy/telemetry/ingress.yaml) в `istio-ingress`.
- `courier-monitoring` доставляет в `monitoring` объекты PodMonitor и PrometheusRule. Фильтр `{scrape/*.yaml,rules/*.yaml}` в `monitoring/` оставляет тесты и файлы для promtool вне синхронизации.

Все шесть Application отслеживают `refs/heads/hw-4`. Для синхронизации нужны опубликованная ветка и реальные адреса зарегистрированных кластеров.

В dev `prune` автоматически удаляет устаревшие ресурсы, а `selfHeal` исправляет отклонения от Git. Так случайное удаление можно заметить до выпуска. В prod оператор вручную синхронизирует все три Application с проверенным в dev SHA и отдельно подтверждает `prune`, чтобы не удалить работающий ресурс по ошибке. Отключенный `selfHeal` позволяет сохранить ручные изменения при инциденте.

В dev число реплик задает Helm. В prod HPA масштабирует `position-ingest` от 15 до 18 реплик по загрузке CPU контейнера `app`, поэтому Helm пропускает `spec.replicas` у этого Deployment. В Argo CD `ignoreDifferences` исключает `/spec/replicas` из сравнения с Git, а [RespectIgnoreDifferences=true](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/#respect-ignore-differences-configs) сохраняет значение HPA при синхронизации.

## 3. Источники метрик Prometheus

Селекторы `podMonitorSelector` и `ruleSelector` в kube-prometheus-stack используют метку `release: monitoring`. По ней Prometheus Operator находит PodMonitor и PrometheusRule во всех пространствах имен. [PodMonitor](../monitoring/scrape/podmonitors.yaml) из `monitoring` выбирают поды по `namespaceSelector.matchNames` и меткам.

### SCRAPE

Обозначения меток из [шаблона пода](../deploy/templates/_workload.tpl) – A для `app.kubernetes.io/part-of=courier`, P для `sidecar.istio.io/inject=true`.

| Источник | Ресурс сбора | Пространство имен и метки | Порт | Путь | Интервал |
|---|---|---|---|---|---|
| Входной шлюз Istio | PodMonitor `courier-ingress` | `istio-ingress`, `istio=ingressgateway`, `app=istio-ingressgateway` | `http-envoy-prom` 15090 | `/stats/prometheus` | 15s |
| api-gateway | PodMonitor `courier-apps` | `courier`, A | `metrics` 9091 | `/metrics` | 15s |
| position-ingest | PodMonitor `courier-apps` | `courier`, A | `metrics` 9091 | `/metrics` | 15s |
| position-read | PodMonitor `courier-apps` | `courier`, A | `metrics` 9091 | `/metrics` | 15s |
| analytics | PodMonitor `courier-apps` | `courier`, A | `metrics` 9091 | `/metrics` | 15s |
| Прокси api-gateway | PodMonitor `courier-proxies` | `courier`, A и P | `http-envoy-prom` 15090 | `/stats/prometheus` | 15s |
| Прокси position-ingest | PodMonitor `courier-proxies` | `courier`, A и P | `http-envoy-prom` 15090 | `/stats/prometheus` | 15s |
| Прокси position-read | PodMonitor `courier-proxies` | `courier`, A и P | `http-envoy-prom` 15090 | `/stats/prometheus` | 15s |
| Прокси analytics | PodMonitor `courier-proxies` | `courier`, A и P | `http-envoy-prom` 15090 | `/stats/prometheus` | 15s |

Prometheus обращается напрямую к IP пода. Для приложений, включая прикладной Envoy, предусмотрен `GET /metrics` на порту 9091. У прокси порт 15090 исключен из перехвата Istio. Шлюз объявляет его в Deployment, у приложений он появляется при инъекции `istio-proxy`.

У приложений и шлюза отключены [объединение метрик](https://istio.io/latest/docs/ops/integrations/prometheus/) и сбор по аннотации `prometheus.io/scrape`, поэтому те же ряды не собираются повторно с порта 15020.

Обработчиков очередей в проекте нет. На под приложения приходится два адреса сбора, на под шлюза – один. Поэтому в dev получаем `4 * 2 + 1 = 9` адресов, в prod при максимуме HPA – `(12 + 18 + 6 + 3) * 2 + 3 = 81`.

При интервале 15 с в пятиминутное окно `rate` попадает `300 / 15 = 20` измерений. Даже при нескольких пропусках можно оценить скорость роста счетчика.

## 4. Доступность и задержка S1

Вместо журнала прикладного Envoy из [METRICS ДЗ 2](2-architecture.md#metrics) используем метрики входного шлюза `istio_requests_total` и `istio_request_duration_milliseconds_bucket`. Они охватывают весь путь от проверки токена до передачи ответа.

[Telemetry](../deploy/telemetry/ingress.yaml) помечает `POST /positions/batch` как `scenario="S1"` в REQUEST_COUNT и REQUEST_DURATION, остальные запросы – как `other`. Параметры строки запроса не учитываются. Чтобы исключить дубли на прокси приложений, [правила](../monitoring/rules/s1.yaml) отбирают трафик шлюза по `reporter="source"` и метке PodMonitor `scrape_source="courier-ingress"`.

Для обоих [SLO из ДЗ 2](2-architecture.md#6-slo-и-бюджет-ошибок) учитываем запросы с кодами 2xx, 408, 429, 5xx и 0 (нет HTTP-ответа). Фильтр исключает ожидаемые 400, 401, 403 и 404, но лишь приближенно определяет корректность запроса. Например, при обрыве связи до проверки токена по коду 0 нельзя установить роль клиента.

Чтобы учесть перезапуски и разную нагрузку реплик, сначала вычисляем `rate` каждого счетчика, затем суммируем результаты по подам.

- **Доступность.** Делим частоту ошибок (0, 408, 429 и 5xx) на частоту всех учтенных запросов. Пока ряда с ошибками нет, числитель равен нулю.
- **Задержка.** Из единицы вычитаем отношение скоростей роста бакетов 300 мс и `+Inf`. Получаем долю запросов дольше 300 мс без интерполяции p99.

В расчет попадают только ряды с положительным знаменателем. Поэтому отсутствие трафика или метрик не вызывает алерт.

В [dev](../infra/platform/gateway-dev.yaml) и [prod](../infra/platform/gateway-prod.yaml) [аннотация](https://istio.io/latest/docs/reference/config/annotations/#SidecarStatsHistogramBuckets) `sidecar.istio.io/statsHistogramBuckets` для префикса `istiocustom` добавляет границу 300 мс между 250 и 500 мс. С учетом [нормализации в Prometheus 3](https://prometheus.io/docs/concepts/metric_types/) правила принимают `le="300"` и `le="300.0"`.

### SLI

При среднем потоке 8 000 запросов/с за 30 суток получаем `8 000 * 86 400 * 30 = 20 736 000 000` запросов. В таблице бюджеты рассчитаны для этой нагрузки, в правилах – для фактической.

| НФТ (ДЗ 1) | SLO и окно | Бюджет ошибок | Ряд за 30 суток и файл | Бакет | Алерт | Условия срабатывания | `severity` |
|---|---|---|---|---|---|---|---|
| S1, доступность 99,95% | Не менее 99,95% успешных запросов за 30 суток | 0,05%, до 10 368 000 ошибок | `courier_s1:availability_bad:ratio_30d` в [monitoring/rules/s1.yaml](../monitoring/rules/s1.yaml) | – | `CourierS1AvailabilityBurnRate` | 1 ч и 5 мин, коэффициент расхода выше 14,4 (более 0,72% ошибок) | `page` |
| S1, p99 до ack не более 300 мс | За 30 суток не менее 99% запросов укладываются в 300 мс | 1%, до 207 360 000 опозданий | `courier_s1:latency_bad:ratio_30d` в [monitoring/rules/s1.yaml](../monitoring/rules/s1.yaml) | 300 мс | `CourierS1LatencyBurnRate` | 1 ч и 5 мин, коэффициент расхода выше 14,4 (более 14,4% опозданий) | `page` |

### Хранение

Для полного окна SLO в [prod](../infra/platform/monitoring-values-prod.yaml) срок хранения увеличен с 10 до 31 дня, а PVC – со 100 до 200 ГиБ. При потоке из ДЗ 3 в 30 000 отсчетов/с и [оценке в 2 байта на отсчет](https://prometheus.io/docs/prometheus/latest/storage/) за 31 день потребуется около 149,7 ГиБ (`30 000 * 2 * 86 400 * 31 / 1 073 741 824`). На WAL, индекс и уплотнение блоков остается 50,3 ГиБ.

После запуска нужно сверить оценку с `rate(prometheus_tsdb_head_samples_appended_total[5m])` и проверить расширение PVC и свободное место. Полное окно накопится за 30 суток сбора с новыми метками и бакетом. В [dev](../infra/platform/monitoring-values-dev.yaml) для коротких окон оставлены сутки хранения и 10 ГиБ.

## 5. Алерты S1

В 30 сутках 720 часов. Если при равномерном трафике за час уходит 2% бюджета, он расходуется в 14,4 раза быстрее нормы (`0,02 * 720 = 14,4`). Отсюда пороги для доступности (`14,4 * 0,05% = 0,72%` ошибок) и задержки (`14,4 * 1% = 14,4%` опозданий).

Группа `courier.s1.burn` каждые 30 с проверяет [оба окна](https://sre.google/workbook/alerting-on-slos/). Оператор `and` требует превышения порога и за 1 ч, и за 5 мин. Часовое окно сглаживает всплески, а пятиминутное позволяет быстро закрыть алерт после восстановления. Отдельная группа `courier.s1.window` обновляет SLI за 30 суток каждые 15 минут.

Argo CD доставляет PrometheusRule в `monitoring`, где Operator по метке `release: monitoring` формирует файлы правил для Prometheus. Встроенный Alertmanager отключен, а `prometheusSpec.alertingEndpoints` настроен на существующий Service `alertmanager` в `monitoring` (порт `web`, API v2).

## 6. Проверка конфигурации

Проверки запускаются из корня репозитория без подключения к кластеру.

```bash
make check-hw4
```

Проверено на macOS arm64 с OpenTofu 1.13.11, hashicorp/helm 3.3.0, Helm 4.3.3, kubeconform 0.8.0, promtool 3.16.0, Python 3.9.6 и PyYAML 6.0.3. Для запуска нужны Bash, Make, curl, tar и shasum.

[Скрипт](../scripts/check-hw4.sh) выполняет `tofu init -backend=false` и `tofu validate` во временной копии `infra/platform`, затем проверяет dev и prod.

1. Запускает `helm lint` и `helm template --include-crds` для istio-base, istiod, istio-ingressgateway, monitoring и courier.
2. [Сверяет настройки](../scripts/check_manifests.py) Istio, Argo CD, HPA и мониторинга, затем проверяет манифесты через `kubeconform -strict` по [схемам Kubernetes 1.35.0](https://github.com/yannh/kubernetes-json-schema/tree/master/v1.35.0-standalone-strict) и [OpenAPI](https://github.com/kubernetes/kubernetes/blob/v1.35.0/api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json). Схемы пользовательских ресурсов берет из CRD [Istio 1.32.1](https://blob.istio.io/istio-release/charts/base-1.32.1.tgz), [kube-prometheus-stack 95.0.0](https://github.com/prometheus-community/helm-charts/releases/tag/kube-prometheus-stack-95.0.0) и [Argo CD 3.3.0](https://github.com/argoproj/argo-cd/tree/v3.3.0/manifests/crds).
3. Извлекает `spec.groups` из PrometheusRule, запускает `promtool check rules --lint=all --lint-fatal` и `promtool test rules`. Четыре одноименных правила для кодов 2xx–5xx проходят линтер по отдельности и [тестируются вместе](../tests/apiserver.test.yaml). [Тесты S1](../tests/s1.test.yaml) проверяют оба SLI и срабатывание алертов.

Helm проверил пять релизов в каждом окружении, promtool – по 258 правил. Kubeconform принял 144 объекта в dev и 150 в prod без ошибок и пропусков.

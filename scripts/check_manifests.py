"""Схемы для kubeconform и проверки связей между релизами ДЗ 4."""
import json
import sys
from pathlib import Path

import yaml


tmp, env = Path(sys.argv[1]), sys.argv[2]
Loader = getattr(yaml, 'CSafeLoader', yaml.SafeLoader)
# В CRD Alertmanager один из операторов сравнения записан как одиночное =.
Loader.add_constructor('tag:yaml.org,2002:value', Loader.construct_scalar)


def read(*files):
    for path in files:
        with path.open() as stream:
            for obj in yaml.load_all(stream, Loader=Loader):
                if obj:
                    yield obj


def check(ok, message):
    if not ok:
        raise SystemExit(f'{env}: {message}')


def strict(schema):
    """Запрещаем лишние поля в структурах, оставляя словари и открытые ветки CRD."""
    if isinstance(schema, list):
        for item in schema:
            strict(item)
    elif isinstance(schema, dict):
        if (schema.get('type') == 'object' and 'properties' in schema
                and not schema.get('x-kubernetes-preserve-unknown-fields')):
            schema.setdefault('additionalProperties', False)
        for value in schema.values():
            strict(value)


def save_schema(group, kind, version, schema):
    path = tmp / 'schemas' / group / f'{kind.lower()}_{version}.json'
    path.parent.mkdir(exist_ok=True)
    strict(schema)
    path.write_text(json.dumps(schema))


# У стандартных схем kubeconform нет описания самого CustomResourceDefinition.
components = json.loads((tmp / 'apiextensions.json').read_text())['components']
meta = 'io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta'
crd = 'io.k8s.apiextensions-apiserver.pkg.apis.apiextensions.v1.CustomResourceDefinition'
save_schema('apiextensions.k8s.io', 'CustomResourceDefinition', 'v1',
            {'$ref': '#/components/schemas/' + crd, 'components': components})

stack = list(read(tmp / 'monitoring.yaml'))
definitions = list(read(tmp / 'istio-base.yaml', tmp / 'application.yaml', tmp / 'appproject.yaml'))
for obj in definitions + stack:
    if obj['kind'] != 'CustomResourceDefinition':
        continue
    spec = obj['spec']
    kind = spec['names']['kind']
    for version in spec['versions']:
        if not version['served']:
            continue
        schema = version['schema']['openAPIV3Schema']
        schema['properties'].update({
            'apiVersion': {'enum': [spec['group'] + '/' + version['name']]},
            'kind': {'enum': [kind]},
            'metadata': {'$ref': '#/components/schemas/' + meta},
        })
        schema['components'] = components
        save_schema(spec['group'], kind, version['name'], schema)

resources = {(d['kind'], d['metadata']['name']): d['spec'] for d in read(tmp / 'courier.yaml')}
budgets = {
    'courier': ['300ms', '250ms', '600ms', '800ms', '30s'],
    'position-ingest': ['280ms'],
    'position-read': ['230ms', '560ms', '760ms'],
    'analytics': ['29700ms'],
}
for name, limits in budgets.items():
    routes = resources['VirtualService', name]['http']
    check([r['timeout'] for r in routes] == limits, f'Нарушен BUDGET для {name}')
    check(all(r['retries'] == {'attempts': 0} for r in routes), f'Лишний повтор в {name}')

ingest = resources['Deployment', 'position-ingest']
check(('replicas' not in ingest) == (env == 'prod'), 'Проверьте replicas у position-ingest')
check((('HorizontalPodAutoscaler', 'position-ingest') in resources) == (env == 'prod'), 'Проверьте HPA')
gateway = next(d['spec']['template'] for d in read(tmp / 'istio-ingressgateway.yaml') if d['kind'] == 'Deployment')
annotations = gateway['metadata']['annotations']
buckets = json.loads(annotations['sidecar.istio.io/statsHistogramBuckets'])
check(300 in buckets['istiocustom'], 'Нет границы 300 мс')
check(any(p['name'] == 'http-envoy-prom' and p['containerPort'] == 15090
          for c in gateway['spec']['containers'] for p in c.get('ports', [])), 'Нет порта метрик шлюза')

check(any(d['kind'] == 'Deployment' and d['metadata']['name'].endswith('-operator') for d in stack),
      'Нет Prometheus Operator')
names = {d['spec']['names']['kind'] for d in stack if d['kind'] == 'CustomResourceDefinition'}
check({'Prometheus', 'ServiceMonitor', 'PodMonitor', 'PrometheusRule'} <= names, 'Не хватает CRD мониторинга')
prom = next(d['spec'] for d in stack if d['kind'] == 'Prometheus')
size = prom['storage']['volumeClaimTemplate']['spec']['resources']['requests']['storage']
check((prom['retention'], size) == (('31d', '200Gi') if env == 'prod' else ('1d', '10Gi')), 'Хранение метрик')
monitors = list(read(*Path('monitoring/scrape').glob('*.yaml')))
rules = list(read(*Path('monitoring/rules').glob('*.yaml')))
for obj in monitors + rules:
    selector = 'podMonitorSelector' if obj['kind'] == 'PodMonitor' else 'ruleSelector'
    check(prom[selector]['matchLabels'].items() <= obj['metadata']['labels'].items(), obj['metadata']['name'])


def selected(selector, pod):
    return selector.items() <= pod['metadata']['labels'].items()


app_pods = [spec['template'] for (kind, _), spec in resources.items() if kind == 'Deployment']
check(len(app_pods) == 4, 'Ожидалось четыре приложения')
check(selected(resources['Gateway', 'courier']['selector'], gateway), 'Gateway не видит входной шлюз')
telemetry, = read(Path('deploy/telemetry/ingress.yaml'))
check(selected(telemetry['spec']['selector']['matchLabels'], gateway), 'Telemetry не видит входной шлюз')
expected = {
    'courier-apps': ('courier', app_pods, 'metrics', '/metrics'),
    'courier-proxies': ('courier', app_pods, 'http-envoy-prom', '/stats/prometheus'),
    'courier-ingress': ('istio-ingress', [gateway], 'http-envoy-prom', '/stats/prometheus'),
}
for monitor in monitors:
    name = monitor['metadata']['name']
    namespace, pods, port, path = expected.pop(name)
    spec = monitor['spec']
    endpoint, = spec['podMetricsEndpoints']
    check(spec['namespaceSelector']['matchNames'] == [namespace], name)
    check(all(selected(spec['selector']['matchLabels'], pod) for pod in pods), f'Селектор {name}')
    check((endpoint['port'], endpoint['path'], endpoint['interval']) == (port, path, '15s'), name)
check(not expected, f'Отсутствуют PodMonitor {list(expected)}')
for pod in app_pods:
    ports = {p['name']: p['containerPort'] for p in pod['spec']['containers'][0]['ports']}
    check(ports['metrics'] == 9091, 'Неверный порт метрик приложения')
    check(pod['metadata']['annotations']['prometheus.istio.io/merge-metrics'] == 'false', 'Включён merge')

argo = list(read(Path(f'deploy/argocd/{env}.yaml')))
projects = {d['metadata']['name']: d['spec'] for d in argo if d['kind'] == 'AppProject'}
apps = {d['spec']['source']['path']: d['spec'] for d in argo if d['kind'] == 'Application'}
sources = {'deploy': list(read(tmp / 'courier.yaml')), 'monitoring': monitors + rules,
           'deploy/telemetry': [telemetry]}
check(apps.keys() == sources.keys() and len(argo) == 6, 'Ожидалось три пары Application и AppProject')
helm = apps['deploy']['source']['helm']
check(helm['releaseName'] == 'courier' and helm['valueFiles'] == [f'values-{env}.yaml'],
      'Параметры Helm в Argo CD отличаются от локального рендера')
for path, manifests in sources.items():
    app = apps[path]
    check(app['source']['targetRevision'] == 'refs/heads/hw-4', f'Неверная ветка Argo CD для {path}')
    project = projects[app['project']]
    check([app['destination']] == project['destinations'], f'Неверное назначение {path}')
    check([app['source']['repoURL']] == project['sourceRepos'], f'Неверный репозиторий {path}')
    allowed = {(r['group'], r['kind']) for r in project['namespaceResourceWhitelist']}
    needed = {(d['apiVersion'].rpartition('/')[0], d['kind']) for d in manifests}
    check(allowed == needed, f'Права проекта {path} не совпадают с манифестами')
if env == 'prod':
    ignore, = apps['deploy']['ignoreDifferences']
    check(ignore['name'] == 'position-ingest' and ignore['jsonPointers'] == ['/spec/replicas']
          and 'RespectIgnoreDifferences=true' in apps['deploy']['syncPolicy']['syncOptions'],
          'Синхронизация может сбросить число реплик HPA')


def write_rules(filename, groups):
    check(groups, f'Нет правил в {filename}')
    (tmp / filename).write_text(json.dumps({'groups': groups}, ensure_ascii=False))


def extract(objects):
    return [g for d in objects if d['kind'] == 'PrometheusRule' for g in d['spec']['groups']]


def check_platform_rules(groups):
    # Для promtool test сохраняем весь набор в исходном порядке.
    write_rules('platform.rules.yaml', groups)

    # Линтер сравнивает имя и статические метки. В этой группе метку code
    # сохраняет sum by, а селекторы 2xx–5xx делят коды на непересекающиеся множества.
    metric = 'code_verb:apiserver_request_total:increase1h'
    expected = {
        'sum by (cluster, code, verb) (increase(apiserver_request_total{job="apiserver",'
        'verb=~"LIST|GET|POST|PUT|PATCH|DELETE",code=~"%d.."}[1h]))' % code: code
        for code in range(2, 6)
    }
    common = []
    for group in groups:
        other = []
        for rule in group['rules']:
            if rule.get('record') != metric:
                other.append(rule)
                continue
            code = expected.pop(rule['expr'], None)
            check(group['name'] == 'kube-apiserver-availability.rules' and code is not None
                  and set(rule) == {'record', 'expr'}, f'Неожиданное или повторное правило {metric}')
            write_rules(f'lint/apiserver-{code}xx.yaml', [dict(group, rules=[rule])])
        if other:
            common.append(dict(group, rules=other))
    check(not expected, f'Нет правил для классов ответов {list(expected.values())}')
    write_rules('lint/platform.yaml', common)


check_platform_rules(extract(stack))
write_rules('s1.rules.yaml', extract(rules))

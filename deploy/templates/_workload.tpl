{{- define "courier.workload" -}}
{{- $name := .Chart.Name -}}
{{- $v := .Values -}}
apiVersion: v1
kind: Service
metadata:
  name: {{ $name }}
spec:
  selector:
    app: {{ $name }}
  ports:
    - name: {{ if eq $name "position-ingest" }}grpc{{ else }}http{{ end }}
      port: {{ $v.port }}
      targetPort: app
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ $name }}
spec:
  {{- if not $v.hpa }}
  replicas: {{ $v.replicas }}
  {{- end }}
  strategy:
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0
  selector:
    matchLabels:
      app: {{ $name }}
  template:
    metadata:
      labels:
        app: {{ $name }}
        sidecar.istio.io/inject: "true"
      annotations:
        sidecar.istio.io/nativeSidecar: "true"
        sidecar.istio.io/proxyCPU: "100m"
        sidecar.istio.io/proxyMemory: "128Mi"
        proxy.istio.io/config: '{"holdApplicationUntilProxyStarts":true,"terminationDrainDuration":"10s"}'
    spec:
      terminationGracePeriodSeconds: 90
      {{- if $v.global.production }}
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: DoNotSchedule
          nodeTaintsPolicy: Honor
          labelSelector:
            matchLabels:
              app: {{ $name }}
      {{- end }}
      containers:
        - name: app
          image: "{{ $v.global.registry }}/{{ $name }}:{{ $v.global.tag }}"
          ports:
            - name: app
              containerPort: {{ $v.port }}
            - name: health
              containerPort: 8081
          env:
            - name: SHARD_COUNT
              value: {{ $v.global.shards | quote }}
            - name: DRAIN_TIMEOUT
              value: "65s"
          {{- with $v.drTickSeconds }}
            - name: DR_TICK_SECONDS
              value: {{ . | quote }}
            - name: DR_ACK_TIMEOUT_MS
              value: {{ required "missing DR acknowledgement timeout" $v.drAckTimeoutMs | quote }}
          {{- end }}
          {{- with $v.drMaxLagSeconds }}
            - name: DR_MAX_LAG_SECONDS
              value: {{ . | quote }}
          {{- end }}
          {{- if eq $name "api-gateway" }}
            - name: INGEST_ADDR
              value: position-ingest:9090
            - name: READ_URL
              value: http://position-read:8080
            - name: ANALYTICS_URL
              value: http://analytics:8080
          {{- else }}
          envFrom:
            - secretRef:
                name: {{ $name }}-connections
          {{- end }}
          readinessProbe:
            httpGet:
              path: /ready
              port: health
            periodSeconds: 2
            failureThreshold: 3
          lifecycle:
            preStop:
              sleep:
                seconds: 5
          resources:
            {{- toYaml $v.resources | nindent 12 }}
{{- if $v.global.production }}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ $name }}
spec:
  maxUnavailable: 1
  selector:
    matchLabels:
      app: {{ $name }}
{{- end }}
{{- with $v.hpa }}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ $name }}
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: {{ $name }}
  minReplicas: {{ $v.replicas }}
  maxReplicas: {{ .max }}
  metrics:
    - type: ContainerResource
      containerResource:
        name: cpu
        container: app
        target:
          type: Utilization
          averageUtilization: {{ .target }}
{{- end }}
{{- end }}

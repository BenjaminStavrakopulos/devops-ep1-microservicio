#!/usr/bin/env bash
# Compuerta de calidad posterior al despliegue, basada en la observabilidad.
#   1. Genera tráfico real contra el Service desde un pod dentro del clúster.
#   2. Consulta Prometheus y Loki y verifica que el monitoreo funciona de punta a punta:
#      Prometheus lee todas las réplicas y la base de datos, las reglas de alerta están cargadas
#      y Loki recibe los logs estructurados del servicio. También verifica la malla de Istio: cada réplica
#      tiene su sidecar, Envoy mide el tráfico, el tráfico interno a la API va con mTLS y la conexión
#      de la API a PostgreSQL también.
#   3. Compara los indicadores con los objetivos (SLO). Si alguno no se cumple, revierte el
#      despliegue (rollout undo) y termina con error: el pipeline se detiene y no se promueve la versión.
# Deja los valores medidos en $SALIDA (JSON) y en el Job Summary.
#
# Variables: OVERLAY (obligatoria), NAMESPACE, SALIDA, DURACION_TRAFICO (s), ROLLBACK_SI_FALLA (si|no)
set -euo pipefail

: "${OVERLAY:?Definir OVERLAY}"
NS="${NAMESPACE:-productos-${OVERLAY}}"
SALIDA="${SALIDA:-$PWD/metricas-${OVERLAY}.json}"
RESUMEN="${GITHUB_STEP_SUMMARY:-/dev/null}"
DURACION_TRAFICO="${DURACION_TRAFICO:-60}"
URL="http://productos-api.${NS}.svc.cluster.local"

# Objetivos (SLO) que debe cumplir el despliegue
SLO_DISPONIBILIDAD="1"       # todas las réplicas listas deben responder a Prometheus
SLO_ERRORES_MAX="0.01"       # menos de 1% de respuestas 5xx
SLO_LATENCIA_P95_MAX="0.5"   # p95 menor a 500 ms

PIDS=()
limpiar() {
  for pid in "${PIDS[@]}"; do kill "$pid" 2> /dev/null || true; done
  kubectl -n "$NS" delete pod trafico-slo --ignore-not-found --wait=false > /dev/null 2>&1 || true
}
trap limpiar EXIT

kubectl -n monitoring port-forward svc/monitoreo-prometheus 9090:9090 > /dev/null 2>&1 & PIDS+=($!)
kubectl -n monitoring port-forward svc/loki-gateway 3100:80 > /dev/null 2>&1 & PIDS+=($!)
sleep 3

# Consulta instantánea a Prometheus; imprime el primer valor o "NaN" si no hay datos
promql() {
  curl -fsG "http://localhost:9090/api/v1/query" --data-urlencode "query=$1" \
    | jq -r '.data.result[0].value[1] // "NaN"'
}

# --- 1. Tráfico realista contra el Service ----------------------------------
echo "::group::Generar tráfico durante ${DURACION_TRAFICO}s"
kubectl -n "$NS" delete pod trafico-slo --ignore-not-found --wait=true > /dev/null
kubectl -n "$NS" apply -f - > /dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: trafico-slo
  labels: { app.kubernetes.io/name: cliente-pruebas }
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 10002
    seccompProfile: { type: RuntimeDefault }
  containers:
    - name: cliente
      image: curlimages/curl:8.11.1
      command:
        - sh
        - -c
        - |
          fin=\$((\$(date +%s) + ${DURACION_TRAFICO}))
          while [ \$(date +%s) -lt \$fin ]; do
            curl -s -o /dev/null ${URL}/api/productos
            curl -s -o /dev/null "${URL}/api/productos?categoria=perifericos&ordenar=-precio"
            curl -s -o /dev/null ${URL}/api/productos/1
            curl -s -o /dev/null ${URL}/api/productos/999
            curl -s -o /dev/null -X POST -H 'Content-Type: application/json' -d '{"nombre":""}' ${URL}/api/productos
            sleep 0.2
          done
      resources:
        requests: { cpu: 50m, memory: 16Mi }
        limits: { cpu: 300m, memory: 64Mi }
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: [ALL] }
EOF
kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded pod/trafico-slo --timeout="$((DURACION_TRAFICO + 120))s" > /dev/null
echo "::endgroup::"

# --- 2. Esperar a que Prometheus tenga las series del despliegue nuevo -------
echo "::group::Esperar el scraping de Prometheus"
REPLICAS="$(kubectl -n "$NS" get deployment productos-api -o jsonpath='{.status.readyReplicas}')"
for _ in $(seq 1 24); do
  OBJETIVOS="$(promql "count(up{job=\"productos-api\",namespace=\"${NS}\"} == 1)")"
  [[ "$OBJETIVOS" != "NaN" && "$OBJETIVOS" -ge "$REPLICAS" ]] && break
  sleep 5
done
# Dos scrapes más (15 s) para que rate() tenga puntos suficientes
sleep 30
echo "Réplicas listas: ${REPLICAS} / objetivos leídos por Prometheus: ${OBJETIVOS}"
echo "::endgroup::"

SEL="job=\"productos-api\",namespace=\"${NS}\""
VENTANA="2m"
DISPONIBILIDAD="$(promql "avg(up{${SEL}})")"
PETICIONES_S="$(promql "sum(rate(http_requests_total{${SEL}}[${VENTANA}]))")"
ERRORES="$(promql "(sum(rate(http_requests_total{${SEL},status_code=~\"5..\"}[${VENTANA}])) or vector(0)) / sum(rate(http_requests_total{${SEL}}[${VENTANA}]))")"
P95="$(promql "histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket{${SEL}}[${VENTANA}])))")"
CPU="$(promql "sum(rate(container_cpu_usage_seconds_total{namespace=\"${NS}\",container=\"api\"}[${VENTANA}]))")"
MEMORIA="$(promql "sum(container_memory_working_set_bytes{namespace=\"${NS}\",container=\"api\"})")"
ERRORES_REGISTRADOS="$(promql "sum(increase(productos_errores_total{${SEL}}[10m]))")"
RESPUESTAS_4XX="$(promql "sum(increase(http_requests_total{${SEL},status_code=~\"4..\"}[10m]))")"
DB_UP="$(promql "max(pg_up{job=\"productos-db\",namespace=\"${NS}\"})")"
REGLAS="$(curl -fs http://localhost:9090/api/v1/rules | jq '[.data.groups[] | select(.name | startswith("productos-service")) | .rules[]] | length')"
ALERTAS_CRITICAS="$(promql "count(ALERTS{alertstate=\"firing\",severity=\"critical\",servicio=\"productos-service\"}) or vector(0)")"

# Malla de servicios (Istio): métricas de los sidecars Envoy (reporter=destination: las mide el sidecar que recibe)
MALLA="reporter=\"destination\",destination_workload_namespace=\"${NS}\""
INTERNO="${MALLA},destination_workload=\"productos-api\",source_workload_namespace=\"${NS}\""
MALLA_PETICIONES_S="$(promql "sum(rate(istio_requests_total{${MALLA},destination_workload=\"productos-api\"}[${VENTANA}]))")"
MALLA_MTLS="$(promql "sum(rate(istio_requests_total{${INTERNO},connection_security_policy=\"mutual_tls\"}[${VENTANA}])) / sum(rate(istio_requests_total{${INTERNO}}[${VENTANA}]))")"
MALLA_DB_MTLS="$(promql "sum(istio_tcp_connections_opened_total{${MALLA},destination_workload=\"productos-db\",connection_security_policy=\"mutual_tls\"})")"
CON_SIDECAR="$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=productos-api -o json \
  | jq '[.items[] | select(.status.phase == "Running") | select([(.spec.initContainers // [])[], .spec.containers[]] | map(.name) | index("istio-proxy"))] | length')"

# Loki: líneas de log del servicio recibidas en los últimos 10 minutos (y cuántas son errores)
loki_total() {
  curl -fsG "http://localhost:3100/loki/api/v1/query" --data-urlencode "query=$1" \
    | jq -r '[.data.result[].value[1] | tonumber] | add // 0'
}
LOGS_TOTAL="$(loki_total "sum(count_over_time({namespace=\"${NS}\",app=\"productos-api\"}[10m]))")"
LOGS_ERROR="$(loki_total "sum(count_over_time({namespace=\"${NS}\",app=\"productos-api\",level=\"error\"}[10m]))")"
EJEMPLO_LOG="$(curl -fsG "http://localhost:3100/loki/api/v1/query_range" --data-urlencode "query={namespace=\"${NS}\",app=\"productos-api\",level=\"info\"}" \
  --data-urlencode "limit=1" | jq -r '.data.result[0].values[0][1] // "sin datos"')"

# --- 3. Evaluar los objetivos -----------------------------------------------
FALLOS=()
cumple() { awk -v a="$1" -v op="$2" -v b="$3" 'BEGIN { if (a == "NaN") exit 1; if (op == ">=") exit !(a >= b); if (op == "<") exit !(a < b); exit !(a > b) }'; }
evaluar() {
  local nombre="$1" valor="$2" op="$3" objetivo="$4"
  if cumple "$valor" "$op" "$objetivo"; then
    echo "| ✅ | ${nombre} | ${valor} | ${op} ${objetivo} |" >> "$RESUMEN"
  else
    echo "| ❌ | ${nombre} | ${valor} | ${op} ${objetivo} |" >> "$RESUMEN"
    FALLOS+=("${nombre}=${valor} (objetivo ${op} ${objetivo})")
  fi
}

{
  echo "## Observabilidad y SLO del despliegue (${OVERLAY})"
  echo "Tráfico generado durante ${DURACION_TRAFICO}s desde un pod del clúster; ventana de cálculo: ${VENTANA}."
  echo ""
  echo "| | Indicador | Medido | Objetivo |"
  echo "|---|---|---|---|"
} >> "$RESUMEN"
evaluar "Disponibilidad (réplicas leídas por Prometheus)" "$DISPONIBILIDAD" ">=" "$SLO_DISPONIBILIDAD"
evaluar "Tasa de errores 5xx" "$ERRORES" "<" "$SLO_ERRORES_MAX"
evaluar "Latencia p95 (s)" "$P95" "<" "$SLO_LATENCIA_P95_MAX"
evaluar "PostgreSQL disponible (pg_up)" "$DB_UP" ">=" "1"
evaluar "Reglas de alerta cargadas en Prometheus" "$REGLAS" ">=" "1"
evaluar "Alertas críticas activas" "$ALERTAS_CRITICAS" "<" "1"
evaluar "Líneas de log recibidas por Loki (10 min)" "$LOGS_TOTAL" ">" "0"
evaluar "Réplicas de la API con sidecar de Istio" "$CON_SIDECAR" ">=" "$REPLICAS"
evaluar "Peticiones medidas por la malla (Envoy, req/s)" "$MALLA_PETICIONES_S" ">" "0"
evaluar "Tráfico interno a la API cifrado con mTLS" "$MALLA_MTLS" ">=" "1"
evaluar "Conexiones de la API a PostgreSQL con mTLS" "$MALLA_DB_MTLS" ">" "0"
{
  echo ""
  echo "| Métrica de uso | Valor |"
  echo "|---|---|"
  echo "| Peticiones por segundo | ${PETICIONES_S} |"
  echo "| CPU usada por la API (núcleos) | ${CPU} |"
  echo "| Memoria usada por la API (bytes) | ${MEMORIA} |"
  echo "| Respuestas 4xx esperadas (validaciones y 404) | ${RESPUESTAS_4XX} |"
  echo "| Errores registrados (productos_errores_total, 10 min) | ${ERRORES_REGISTRADOS} |"
  echo "| Líneas de log con level=error (10 min) | ${LOGS_ERROR} |"
  echo ""
  echo "Ejemplo de log estructurado recibido por Loki:"
  echo '```json'
  echo "$EJEMPLO_LOG"
  echo '```'
} >> "$RESUMEN"

jq -n \
  --arg entorno "$OVERLAY" \
  --arg commit "${GITHUB_SHA:-local}" \
  --arg run "${GITHUB_RUN_ID:-local}" \
  --arg version "$(jq -r .version package.json 2> /dev/null || echo dev)" \
  --arg fecha "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --argjson disponibilidad "${DISPONIBILIDAD/NaN/null}" \
  --argjson peticiones_s "${PETICIONES_S/NaN/null}" \
  --argjson tasa_errores "${ERRORES/NaN/null}" \
  --argjson latencia_p95_s "${P95/NaN/null}" \
  --argjson cpu_nucleos "${CPU/NaN/null}" \
  --argjson memoria_bytes "${MEMORIA/NaN/null}" \
  --argjson errores_registrados "${ERRORES_REGISTRADOS/NaN/null}" \
  --argjson logs_error "${LOGS_ERROR:-0}" \
  --argjson logs_total "${LOGS_TOTAL:-0}" \
  --argjson malla_peticiones_s "${MALLA_PETICIONES_S/NaN/null}" \
  --argjson malla_mtls "${MALLA_MTLS/NaN/null}" \
  --argjson malla_db_conexiones_mtls "${MALLA_DB_MTLS/NaN/null}" \
  --argjson slo_cumplido "$([[ ${#FALLOS[@]} -eq 0 ]] && echo true || echo false)" \
  --argjson slo_fallos "$([[ ${#FALLOS[@]} -eq 0 ]] && echo '[]' || printf '%s\n' "${FALLOS[@]}" | jq -R . | jq -s .)" \
  '$ARGS.named' > "$SALIDA"
cat "$SALIDA"

if [[ ${#FALLOS[@]} -gt 0 ]]; then
  for f in "${FALLOS[@]}"; do echo "::error::SLO no cumplido: $f"; done
  if [[ "${ROLLBACK_SI_FALLA:-si}" == "si" ]]; then
    echo "::group::Rollback por incumplimiento de SLO"
    if [[ "$(kubectl -n "$NS" rollout history deployment/productos-api | grep -cE '^[0-9]+')" -gt 1 ]]; then
      kubectl -n "$NS" rollout undo deployment/productos-api
      kubectl -n "$NS" rollout status deployment/productos-api --timeout=180s
      echo "**Rollback ejecutado**: se volvió a la revisión anterior por incumplir el SLO." >> "$RESUMEN"
    else
      echo "Primera versión en este clúster: no hay revisión anterior" | tee -a "$RESUMEN"
    fi
    echo "::endgroup::"
  fi
  exit 1
fi
echo "Todos los objetivos de servicio se cumplen"

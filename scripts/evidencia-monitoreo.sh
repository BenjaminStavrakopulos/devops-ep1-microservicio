#!/usr/bin/env bash
# Reúne evidencia de que el monitoreo quedó funcionando tras el despliegue y la guarda como artefacto:
#   - objetivos de Prometheus (API y PostgreSQL) y su estado
#   - reglas de alerta del servicio y su estado actual
#   - dashboard y datasources cargados en Grafana
#   - una muestra de los logs estructurados almacenados en Loki
# No bloquea (se ejecuta siempre, incluso si un paso anterior falló, para ayudar al diagnóstico).
set -uo pipefail

: "${OVERLAY:?Definir OVERLAY}"
NS="${NAMESPACE:-productos-${OVERLAY}}"
DIR="${DIR_EVIDENCIA:-evidencia-monitoreo}"
RESUMEN="${GITHUB_STEP_SUMMARY:-/dev/null}"
mkdir -p "$DIR"

PIDS=()
trap 'for p in "${PIDS[@]}"; do kill "$p" 2> /dev/null || true; done' EXIT
kubectl -n monitoring port-forward svc/monitoreo-prometheus 9090:9090 > /dev/null 2>&1 & PIDS+=($!)
kubectl -n monitoring port-forward svc/grafana 3001:80 > /dev/null 2>&1 & PIDS+=($!)
kubectl -n monitoring port-forward svc/loki-gateway 3100:80 > /dev/null 2>&1 & PIDS+=($!)
sleep 4

kubectl -n monitoring get pods -o wide > "$DIR/pods-monitoring.txt" 2>&1
helm list -n monitoring -o json > "$DIR/helm-releases.json" 2>/dev/null

# Prometheus: objetivos y reglas
curl -fs "http://localhost:9090/api/v1/targets?state=active" \
  | jq --arg ns "$NS" '[.data.activeTargets[] | select(.labels.namespace == $ns)
      | {job: .labels.job, pod: .labels.pod, endpoint: .scrapeUrl, estado: .health, ultimo_scrape: .lastScrape, error: .lastError}]' \
  > "$DIR/prometheus-targets.json"
curl -fs "http://localhost:9090/api/v1/rules" \
  | jq '[.data.groups[] | select(.name | startswith("productos-service")) | .rules[]
      | {nombre: .name, tipo: .type, estado: (.state // "registro"), salud: .health}]' \
  > "$DIR/prometheus-reglas.json"
TOTAL_JOBS="$(curl -fs "http://localhost:9090/api/v1/targets?state=active" | jq '[.data.activeTargets[].labels.job] | unique | length')"

# Grafana: salud, datasources y dashboard
CLAVE="$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)"
[[ -n "${GITHUB_ACTIONS:-}" && -n "$CLAVE" ]] && echo "::add-mask::$CLAVE"
grafana() { curl -fs -u "admin:${CLAVE}" "http://localhost:3001$1"; }
grafana /api/health > "$DIR/grafana-health.json"
grafana /api/datasources | jq '[.[] | {nombre: .name, tipo: .type, url: .url}]' > "$DIR/grafana-datasources.json"
grafana "/api/search?query=productos-service" | jq '[.[] | {titulo: .title, uid: .uid, carpeta: .folderTitle, url: .url}]' > "$DIR/grafana-dashboards.json"
grafana /api/dashboards/uid/productos-service | jq '.dashboard' > "$DIR/grafana-dashboard-productos.json"

# Loki: muestra de logs del servicio
curl -fsG "http://localhost:3100/loki/api/v1/query_range" \
  --data-urlencode "query={namespace=\"${NS}\",app=\"productos-api\"}" --data-urlencode "limit=25" \
  | jq '[.data.result[] | .stream as $s | .values[] | {etiquetas: $s, linea: (.[1] as $l | ($l | fromjson? // $l))}]' \
  > "$DIR/loki-muestra-logs.json"

{
  echo "## Evidencia del monitoreo (${OVERLAY})"
  echo "| Componente | Resultado |"
  echo "|---|---|"
  echo "| Pods del namespace monitoring | $(grep -c Running "$DIR/pods-monitoring.txt" 2>/dev/null || echo 0) en Running |"
  echo "| Jobs que Prometheus recolecta (todo el clúster) | ${TOTAL_JOBS:-?} |"
  echo "| Objetivos del servicio | $(jq -r 'group_by(.job) | map("\(.[0].job): \(map(select(.estado == "up")) | length)/\(length) up") | join(", ")' "$DIR/prometheus-targets.json" 2>/dev/null) |"
  echo "| Reglas del servicio (alertas + registros) | $(jq -r 'length' "$DIR/prometheus-reglas.json" 2>/dev/null), alertas disparadas: $(jq -r '[.[] | select(.estado == "firing")] | length' "$DIR/prometheus-reglas.json" 2>/dev/null) |"
  echo "| Grafana | $(jq -r '"versión \(.version), base de datos \(.database)"' "$DIR/grafana-health.json" 2>/dev/null) |"
  echo "| Datasources de Grafana | $(jq -r 'map(.nombre) | join(", ")' "$DIR/grafana-datasources.json" 2>/dev/null) |"
  echo "| Dashboard versionado cargado | $(jq -r 'map("\(.titulo) (carpeta \(.carpeta))") | join(", ")' "$DIR/grafana-dashboards.json" 2>/dev/null) |"
  echo "| Líneas de log en la muestra de Loki | $(jq -r 'length' "$DIR/loki-muestra-logs.json" 2>/dev/null) |"
  echo ""
  echo "Detalle completo en el artefacto **metricas-${OVERLAY}** (carpeta evidencia-monitoreo)."
} >> "$RESUMEN"
ls -la "$DIR"
exit 0

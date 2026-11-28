#!/usr/bin/env bash
# Envía las métricas del pipeline CI/CD al Pushgateway del clúster, para verlas en Grafana
# junto a las métricas de ejecución, y las agrega al JSON del despliegue ($SALIDA) que alimenta
# el dashboard histórico publicado en GitHub Pages.
#
# Variables de entrada (las calcula el pipeline):
#   OVERLAY, IMAGE, VERSION, GITHUB_SHA, GITHUB_RUN_ID
#   RESUMEN_PRUEBAS        ruta al JSON generado por scripts/resumen-pruebas.sh
#   VULN_CRITICAL, VULN_HIGH, VULN_MEDIUM   hallazgos de Trivy en la imagen
#   DESPLIEGUE_INICIO      epoch (s) en que comenzó el despliegue
#   SALIDA                 JSON del despliegue (lo crea scripts/verificar-slo.sh)
set -euo pipefail

: "${OVERLAY:?Definir OVERLAY}"
: "${DESPLIEGUE_INICIO:?Definir DESPLIEGUE_INICIO}"
SALIDA="${SALIDA:-$PWD/metricas-${OVERLAY}.json}"
RESUMEN="${GITHUB_STEP_SUMMARY:-/dev/null}"
COMMIT="${GITHUB_SHA:-local}"
VERSION="${VERSION:-dev}"

AHORA="$(date +%s)"
DURACION=$((AHORA - DESPLIEGUE_INICIO))
COMMIT_EPOCH="$(git log -1 --format=%ct "$COMMIT" 2> /dev/null || echo "$DESPLIEGUE_INICIO")"
LEAD_TIME=$((AHORA - COMMIT_EPOCH))

PRUEBAS='{}'
[[ -f "${RESUMEN_PRUEBAS:-}" ]] && PRUEBAS="$(cat "$RESUMEN_PRUEBAS")"
leer() { jq -r "$1 // \"NaN\"" <<< "$PRUEBAS"; }
COB_LINEAS="$(leer .cobertura.lineas)"
COB_RAMAS="$(leer .cobertura.ramas)"
COB_FUNCIONES="$(leer .cobertura.funciones)"
APROBADAS="$(leer .pruebas.aprobadas)"
FALLIDAS="$(leer .pruebas.fallidas)"

ETIQUETAS="commit=\"${COMMIT:0:7}\",version=\"${VERSION}\",run=\"${GITHUB_RUN_ID:-local}\""
METRICAS="$(cat <<EOF
# HELP ci_cobertura_porcentaje Cobertura de pruebas del pipeline que desplegó
# TYPE ci_cobertura_porcentaje gauge
ci_cobertura_porcentaje{tipo="lineas",${ETIQUETAS}} ${COB_LINEAS}
ci_cobertura_porcentaje{tipo="ramas",${ETIQUETAS}} ${COB_RAMAS}
ci_cobertura_porcentaje{tipo="funciones",${ETIQUETAS}} ${COB_FUNCIONES}
# HELP ci_pruebas_aprobadas Pruebas unitarias y de integración aprobadas
# TYPE ci_pruebas_aprobadas gauge
ci_pruebas_aprobadas{${ETIQUETAS}} ${APROBADAS}
# HELP ci_pruebas_fallidas Pruebas fallidas (si es mayor a 0 el pipeline no llega a desplegar)
# TYPE ci_pruebas_fallidas gauge
ci_pruebas_fallidas{${ETIQUETAS}} ${FALLIDAS}
# HELP ci_vulnerabilidades Vulnerabilidades de la imagen desplegada según Trivy
# TYPE ci_vulnerabilidades gauge
ci_vulnerabilidades{severidad="CRITICAL",${ETIQUETAS}} ${VULN_CRITICAL:-0}
ci_vulnerabilidades{severidad="HIGH",${ETIQUETAS}} ${VULN_HIGH:-0}
ci_vulnerabilidades{severidad="MEDIUM",${ETIQUETAS}} ${VULN_MEDIUM:-0}
# HELP cd_despliegue_duracion_segundos Duración del despliegue: aplicar manifiestos, rollout, humo y SLO
# TYPE cd_despliegue_duracion_segundos gauge
cd_despliegue_duracion_segundos{${ETIQUETAS}} ${DURACION}
# HELP cd_lead_time_segundos Tiempo desde el commit hasta que el cambio quedó desplegado
# TYPE cd_lead_time_segundos gauge
cd_lead_time_segundos{${ETIQUETAS}} ${LEAD_TIME}
# HELP cd_despliegue_timestamp_segundos Momento del último despliegue exitoso
# TYPE cd_despliegue_timestamp_segundos gauge
cd_despliegue_timestamp_segundos{${ETIQUETAS}} ${AHORA}
EOF
)"

kubectl -n monitoring port-forward svc/pushgateway 9091:9091 > /dev/null 2>&1 &
PF=$!
trap 'kill $PF 2> /dev/null || true' EXIT
sleep 3
# PUT reemplaza el grupo completo: el dashboard siempre muestra el último despliegue de cada entorno
printf '%s\n' "$METRICAS" | grep -v ' NaN$' \
  | curl -fsS -X PUT --data-binary @- "http://localhost:9091/metrics/job/cicd/entorno/${OVERLAY}"
echo "Métricas del pipeline enviadas al Pushgateway (job=cicd, entorno=${OVERLAY})"

# Registro del despliegue para el dashboard histórico (GitHub Pages)
BASE='{}'
[[ -f "$SALIDA" ]] && BASE="$(cat "$SALIDA")"
jq --arg entorno "$OVERLAY" --arg commit "$COMMIT" --arg version "$VERSION" \
   --arg run "${GITHUB_RUN_ID:-local}" --arg fecha "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
   --argjson duracion "$DURACION" --argjson lead "$LEAD_TIME" \
   --argjson pruebas "$PRUEBAS" \
   --argjson vulns "{\"CRITICAL\":${VULN_CRITICAL:-0},\"HIGH\":${VULN_HIGH:-0},\"MEDIUM\":${VULN_MEDIUM:-0}}" \
   '. + {entorno: $entorno, commit: $commit, version: $version, run: $run, fecha: $fecha,
         despliegue_segundos: $duracion, lead_time_segundos: $lead,
         cobertura: $pruebas.cobertura, pruebas: $pruebas.pruebas, vulnerabilidades: $vulns}' \
   <<< "$BASE" > "${SALIDA}.tmp" && mv "${SALIDA}.tmp" "$SALIDA"

{
  echo "## Métricas del pipeline CI/CD (${OVERLAY})"
  echo "| Métrica | Valor |"
  echo "|---|---|"
  echo "| Tiempo de despliegue | ${DURACION} s |"
  echo "| Lead time (commit → desplegado) | ${LEAD_TIME} s |"
  echo "| Cobertura líneas / ramas / funciones | ${COB_LINEAS}% / ${COB_RAMAS}% / ${COB_FUNCIONES}% |"
  echo "| Pruebas aprobadas / fallidas | ${APROBADAS} / ${FALLIDAS} |"
  echo "| Vulnerabilidades CRITICAL / HIGH / MEDIUM | ${VULN_CRITICAL:-0} / ${VULN_HIGH:-0} / ${VULN_MEDIUM:-0} |"
} >> "$RESUMEN"

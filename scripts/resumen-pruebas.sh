#!/usr/bin/env bash
# Extrae de la salida de "npm run test:ci" el número de pruebas y la cobertura y los guarda en JSON.
# El JSON viaja con los reportes de cobertura y lo usan el Pushgateway y el dashboard histórico.
# Uso: scripts/resumen-pruebas.sh test-output.txt coverage/resumen.json
set -euo pipefail

ENTRADA="${1:?Indicar el archivo con la salida de las pruebas}"
SALIDA="${2:-coverage/resumen.json}"

contador() { sed -nE "s/^ℹ $1 ([0-9]+)$/\1/p" "$ENTRADA" | tail -1; }
COBERTURA="$(grep -E '^ℹ all files' "$ENTRADA" | tail -1 | tr -d ' ' | cut -d'|' -f2-4)"
IFS='|' read -r LINEAS RAMAS FUNCIONES <<< "$COBERTURA"

mkdir -p "$(dirname "$SALIDA")"
jq -n \
  --argjson total "$(contador tests)" --argjson aprobadas "$(contador pass)" --argjson fallidas "$(contador fail)" \
  --argjson lineas "$LINEAS" --argjson ramas "$RAMAS" --argjson funciones "$FUNCIONES" \
  '{pruebas: {total: $total, aprobadas: $aprobadas, fallidas: $fallidas},
    cobertura: {lineas: $lineas, ramas: $ramas, funciones: $funciones}}' | tee "$SALIDA"

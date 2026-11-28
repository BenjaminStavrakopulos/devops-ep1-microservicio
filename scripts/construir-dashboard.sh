#!/usr/bin/env bash
# Construye el sitio del dashboard histórico de CI/CD (GitHub Pages).
# El historial no se guarda en el repositorio: se descarga del sitio ya publicado, se le agregan
# los despliegues de esta ejecución (artefactos metricas-*) y se vuelve a publicar.
#
# Variables: URL_PAGES (URL del sitio publicado), NUEVAS (carpeta con los JSON nuevos), SITIO (salida)
set -euo pipefail

URL_PAGES="${URL_PAGES:?Definir URL_PAGES}"
NUEVAS="${NUEVAS:-nuevas}"
SITIO="${SITIO:-sitio}"
MAXIMO=300

mkdir -p "$SITIO"
cp dashboard/index.html "$SITIO/index.html"

URL_HISTORIAL="${URL_PAGES,,}/historial.json"
if curl -fsSL "$URL_HISTORIAL" -o historial-anterior.json 2> /dev/null && jq -e 'type == "array"' historial-anterior.json > /dev/null; then
  echo "Historial anterior: $(jq length historial-anterior.json) despliegues"
else
  echo "Sin historial publicado todavía: se crea uno nuevo"
  echo '[]' > historial-anterior.json
fi

shopt -s nullglob globstar
ARCHIVOS=("$NUEVAS"/**/metricas-*.json)
if [[ ${#ARCHIVOS[@]} -gt 0 ]]; then
  jq -s '.' "${ARCHIVOS[@]}" > nuevos.json
else
  echo '[]' > nuevos.json
fi
echo "Despliegues nuevos en esta ejecución: $(jq length nuevos.json)"

# Une, quita duplicados (misma ejecución y entorno) y conserva los más recientes
jq -s --argjson max "$MAXIMO" \
  'add | map(select(.entorno != null)) | unique_by("\(.run)-\(.entorno)") | sort_by(.fecha // "") | .[-$max:]' \
  historial-anterior.json nuevos.json > "$SITIO/historial.json"
echo "Historial publicado: $(jq length "$SITIO/historial.json") despliegues"

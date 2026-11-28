#!/usr/bin/env bash
# Auditoría automatizada de cumplimiento del repositorio. Complementa a SonarCloud, gitleaks, Trivy
# y las políticas OPA (conftest) con controles propios del proyecto:
#   - que nadie relaje los umbrales de calidad (cobertura, Quality Gate) para "pasar" el pipeline,
#   - licencias permitidas en las dependencias de producción,
#   - archivos de gobierno obligatorios, credenciales fuera del repositorio,
#   - logs estructurados (sin console.* en el código fuente) y versionado coherente.
# Si alguno falla, termina con código 1 y el pipeline se detiene.
# Requiere: node, jq y las dependencias instaladas (npm ci).
#
# Uso: scripts/auditoria-cumplimiento.sh [reporte.json]
set -uo pipefail

REPORTE="${1:-auditoria-cumplimiento.json}"
RESUMEN="${GITHUB_STEP_SUMMARY:-/dev/null}"
RESULTADOS=()
FALLOS=0

registrar() {
  local id="$1" control="$2" estado="$3" detalle="$4"
  RESULTADOS+=("$(jq -cn --arg id "$id" --arg control "$control" --arg estado "$estado" --arg detalle "$detalle" '$ARGS.named')")
  if [[ "$estado" == "FALLA" ]]; then
    FALLOS=$((FALLOS + 1))
    echo "::error title=${id}::${control}: ${detalle}"
  fi
  printf '%-6s %-7s %s — %s\n' "$id" "$estado" "$control" "$detalle"
}

controlar() {
  local id="$1" control="$2" detalle_ok="$3"; shift 3
  local salida
  if salida="$("$@" 2>&1)"; then
    registrar "$id" "$control" "OK" "$detalle_ok"
  else
    registrar "$id" "$control" "FALLA" "${salida:-sin detalle}"
  fi
}

# --- Gobierno del repositorio -------------------------------------------------
archivos_obligatorios() {
  local faltan=()
  for f in README.md SECURITY.md CONTRIBUTING.md CHANGELOG.md .github/CODEOWNERS .github/pull_request_template.md \
           .github/dependabot.yml sonar-project.properties .env.example .gitattributes; do
    [[ -f "$f" ]] || faltan+=("$f")
  done
  [[ ${#faltan[@]} -eq 0 ]] || { echo "faltan: ${faltan[*]}"; return 1; }
}
controlar AUD-01 "Archivos de gobierno obligatorios" "README, SECURITY, CONTRIBUTING, CHANGELOG, CODEOWNERS, plantilla de PR, Dependabot" archivos_obligatorios

sin_credenciales_versionadas() {
  local encontrados
  encontrados="$(git ls-files | grep -E '(^|/)\.env$|\.pem$|\.key$|id_rsa|kubeconfig' || true)"
  [[ -z "$encontrados" ]] || { echo "archivos sensibles versionados: $encontrados"; return 1; }
}
controlar AUD-02 "Sin archivos de credenciales versionados" ".env, llaves privadas y kubeconfig fuera del repositorio" sin_credenciales_versionadas

# --- Protección de los umbrales de calidad (anti-manipulación) ----------------
umbrales_cobertura() {
  local script lineas ramas funciones
  script="$(jq -r '.scripts["test:ci"]' package.json)"
  lineas="$(sed -nE 's/.*--test-coverage-lines=([0-9]+).*/\1/p' <<< "$script")"
  ramas="$(sed -nE 's/.*--test-coverage-branches=([0-9]+).*/\1/p' <<< "$script")"
  funciones="$(sed -nE 's/.*--test-coverage-functions=([0-9]+).*/\1/p' <<< "$script")"
  [[ "${lineas:-0}" -ge 90 && "${ramas:-0}" -ge 85 && "${funciones:-0}" -ge 90 ]] \
    || { echo "umbrales actuales líneas=${lineas:-?} ramas=${ramas:-?} funciones=${funciones:-?} (mínimo 90/85/90)"; return 1; }
}
controlar AUD-03 "Umbral de cobertura no relajado" "test:ci exige ≥90% líneas, ≥85% ramas, ≥90% funciones" umbrales_cobertura

quality_gate_bloqueante() {
  grep -qE '^sonar\.qualitygate\.wait=true' sonar-project.properties \
    || { echo "sonar.qualitygate.wait=true no está activo: el análisis no bloquearía el pipeline"; return 1; }
}
controlar AUD-04 "Quality Gate de SonarCloud bloqueante" "sonar.qualitygate.wait=true" quality_gate_bloqueante

controles_bloqueantes() {
  local wf=.github/workflows/ci.yml faltan=()
  grep -q -- '--audit-level=high' "$wf" || faltan+=("npm audit --audit-level=high")
  grep -q -- '--exit-code=1' "$wf" || faltan+=("gitleaks --exit-code=1")
  grep -qE 'severity HIGH,CRITICAL .*--exit-code 1' "$wf" || faltan+=("Trivy --exit-code 1")
  grep -q 'fail-on-severity: high' "$wf" || faltan+=("dependency-review fail-on-severity")
  if grep -qE '^\s*continue-on-error:\s*true' "$wf"; then faltan+=("hay pasos con continue-on-error: true"); fi
  [[ ${#faltan[@]} -eq 0 ]] || { echo "controles debilitados: ${faltan[*]}"; return 1; }
}
controlar AUD-05 "Controles de seguridad del pipeline siguen bloqueando" "npm audit, gitleaks, Trivy y Dependency Review con código de salida de error" controles_bloqueantes

# --- Dependencias -------------------------------------------------------------
LICENCIAS_PERMITIDAS='["MIT","ISC","Apache-2.0","BSD-2-Clause","BSD-3-Clause","0BSD","BlueOak-1.0.0","Python-2.0","CC0-1.0"]'
licencias_produccion() {
  local no_permitidas
  no_permitidas="$(npm ls --omit=dev --all --parseable 2> /dev/null | tail -n +2 | while read -r dir; do
      jq -r --argjson ok "$LICENCIAS_PERMITIDAS" \
        '(.license // (.licenses // [] | map(.type // .) | join(" OR ")) // "SIN-LICENCIA") as $l
         | select(($l | split(" OR ") | map(gsub("[()]"; "")) | any(. as $x | $ok | index($x))) | not)
         | "\(.name)@\(.version) (\($l))"' "$dir/package.json"
    done | sort -u)"
  [[ -z "$no_permitidas" ]] || { echo "licencias no permitidas: $(tr '\n' ' ' <<< "$no_permitidas")"; return 1; }
}
TOTAL_DEPS="$(npm ls --omit=dev --all --parseable 2> /dev/null | tail -n +2 | sort -u | wc -l | tr -d ' ')"
controlar AUD-06 "Licencias de dependencias de producción" "${TOTAL_DEPS} paquetes con licencias permisivas (MIT, ISC, Apache-2.0, BSD...)" licencias_produccion

versiones_acotadas() {
  local sueltas
  sueltas="$(jq -r '(.dependencies + .devDependencies) | to_entries[] | select(.value | test("^(\\*|latest|x)$|^>=")) | .key' package.json)"
  [[ -z "$sueltas" ]] || { echo "dependencias sin rango acotado: $sueltas"; return 1; }
  [[ -f package-lock.json ]] || { echo "falta package-lock.json"; return 1; }
}
controlar AUD-07 "Dependencias con versiones acotadas y lockfile" "sin '*', 'latest' ni '>='; package-lock.json versionado" versiones_acotadas

# --- Código y versionado ------------------------------------------------------
logs_estructurados() {
  local usos
  usos="$(grep -rnE 'console\.(log|info|warn|error|debug)\(' src/ || true)"
  [[ -z "$usos" ]] || { echo "usar el logger estructurado en lugar de console.*: $usos"; return 1; }
}
controlar AUD-08 "Logs estructurados en el código fuente" "src/ usa el logger JSON (los logs llegan a Loki con nivel y requestId)" logs_estructurados

endpoint_metricas() {
  grep -q "app.get('/metrics'" src/app.js || { echo "src/app.js no expone /metrics"; return 1; }
}
controlar AUD-09 "Endpoint de métricas presente" "GET /metrics para Prometheus" endpoint_metricas

version_en_changelog() {
  local version
  version="$(jq -r .version package.json)"
  grep -qE "^## \[${version//./\\.}\]" CHANGELOG.md || { echo "la versión ${version} de package.json no está documentada en CHANGELOG.md"; return 1; }
}
controlar AUD-10 "Versión documentada en el CHANGELOG" "package.json v$(jq -r .version package.json) tiene su entrada" version_en_changelog

node_coherente() {
  local nvmrc engines
  nvmrc="$(tr -d 'v \r\n' < .nvmrc)"
  engines="$(jq -r .engines.node package.json | tr -d '>=^~ ')"
  [[ "${nvmrc%%.*}" -ge "${engines%%.*}" ]] || { echo ".nvmrc (${nvmrc}) es menor que engines.node (${engines})"; return 1; }
  grep -qE "ARG NODE_IMAGE=node:${engines%%.*}" Dockerfile || { echo "la imagen base del Dockerfile no usa Node ${engines%%.*}"; return 1; }
}
controlar AUD-11 "Versión de Node coherente" ".nvmrc, engines y Dockerfile alineados" node_coherente

# --- Protección de ramas (requiere un token con permiso de administración de solo lectura) -----
if [[ -n "${AUDIT_TOKEN:-}" && -n "${GITHUB_REPOSITORY:-}" ]]; then
  proteccion_ramas() {
    local errores=() rama datos
    for rama in main develop; do
      if ! datos="$(GH_TOKEN="$AUDIT_TOKEN" gh api "repos/${GITHUB_REPOSITORY}/branches/${rama}/protection" 2>&1)"; then
        errores+=("${rama}: sin protección o sin acceso"); continue
      fi
      [[ "$(jq '.required_status_checks.contexts | length' <<< "$datos")" -ge 9 ]] || errores+=("${rama}: menos de 9 checks obligatorios")
      [[ "$(jq '.required_status_checks.strict' <<< "$datos")" == "true" ]] || errores+=("${rama}: no exige rama actualizada")
      [[ "$(jq '.allow_force_pushes.enabled' <<< "$datos")" == "false" ]] || errores+=("${rama}: permite force push")
      [[ "$(jq '.allow_deletions.enabled' <<< "$datos")" == "false" ]] || errores+=("${rama}: permite eliminarla")
    done
    [[ ${#errores[@]} -eq 0 ]] || { echo "${errores[*]}"; return 1; }
  }
  controlar AUD-12 "Branch protection en main y develop" "PR obligatorio, checks obligatorios, rama actualizada, sin force push ni borrado" proteccion_ramas
else
  registrar AUD-12 "Branch protection en main y develop" "OMITIDO" "requiere el secreto AUDIT_TOKEN (se audita en el workflow semanal o localmente con gh)"
fi

# --- Reporte ------------------------------------------------------------------
printf '%s\n' "${RESULTADOS[@]}" | jq -s --arg fecha "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg commit "${GITHUB_SHA:-local}" \
  '{fecha: $fecha, commit: $commit, controles: ., fallos: (map(select(.estado == "FALLA")) | length)}' > "$REPORTE"

{
  echo "## Auditoría de cumplimiento"
  echo "| Control | Estado | Detalle |"
  echo "|---|---|---|"
  jq -r '.controles[] | "| \(.id) \(.control) | \(if .estado == "OK" then "✅" elif .estado == "FALLA" then "❌" else "⏭️" end) \(.estado) | \(.detalle | gsub("\\|"; "/") | .[0:300]) |"' "$REPORTE"
} >> "$RESUMEN"

if [[ $FALLOS -gt 0 ]]; then
  echo "Auditoría de cumplimiento: ${FALLOS} control(es) fallido(s)"
  exit 1
fi
echo "Auditoría de cumplimiento: todos los controles aprobados"

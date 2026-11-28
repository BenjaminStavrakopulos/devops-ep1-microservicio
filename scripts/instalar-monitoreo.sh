#!/usr/bin/env bash
# Instala o actualiza (idempotente) el stack de observabilidad en el namespace "monitoring":
#   - kube-prometheus-stack: Prometheus, Alertmanager, Grafana, kube-state-metrics, node-exporter
#   - Loki (almacenamiento de logs) + Grafana Alloy (recolector de logs de los pods)
#   - Pushgateway (métricas que envía el pipeline CI/CD)
# Versiones de los charts fijadas: se actualizan de forma explícita mediante un PR.
#
# Variables:
#   PERFIL_MONITOREO        efimero (kind en el runner, por defecto) | nube (clúster persistente, con discos)
#   GRAFANA_ADMIN_PASSWORD  contraseña de Grafana; si no se define se genera una aleatoria la primera vez
set -euo pipefail

NS=monitoring
PERFIL="${PERFIL_MONITOREO:-efimero}"
KUBE_PROMETHEUS_STACK_VERSION="94.2.0"
LOKI_VERSION="21.6.4"
ALLOY_VERSION="1.16.0"
PUSHGATEWAY_VERSION="3.11.2"
VALORES="k8s/monitoring"

echo "::group::Repositorios de Helm"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
helm repo add grafana https://grafana.github.io/helm-charts --force-update
helm repo add grafana-community https://grafana-community.github.io/helm-charts --force-update
helm repo update
echo "::endgroup::"

# node-exporter necesita acceso al host (hostNetwork/hostPID): este namespace no usa el perfil "restricted"
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=privileged --overwrite

if ! kubectl -n "$NS" get secret grafana-admin > /dev/null 2>&1; then
  PASSWORD="${GRAFANA_ADMIN_PASSWORD:-$(openssl rand -hex 16)}"
  [[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::$PASSWORD"
  kubectl -n "$NS" create secret generic grafana-admin \
    --from-literal=admin-user=admin --from-literal=admin-password="$PASSWORD"
fi

EXTRA=()
[[ "$PERFIL" == "nube" ]] && EXTRA=(-f "$VALORES/values-nube.yaml")

echo "::group::kube-prometheus-stack ${KUBE_PROMETHEUS_STACK_VERSION}"
helm upgrade --install monitoreo prometheus-community/kube-prometheus-stack \
  --version "$KUBE_PROMETHEUS_STACK_VERSION" -n "$NS" \
  -f "$VALORES/values-kube-prometheus-stack.yaml" "${EXTRA[@]}" \
  --wait --timeout 10m
echo "::endgroup::"

echo "::group::Loki ${LOKI_VERSION} + Alloy ${ALLOY_VERSION}"
helm upgrade --install loki grafana-community/loki --version "$LOKI_VERSION" -n "$NS" \
  -f "$VALORES/values-loki.yaml" --wait --timeout 10m
helm upgrade --install alloy grafana/alloy --version "$ALLOY_VERSION" -n "$NS" \
  -f "$VALORES/values-alloy.yaml" --wait --timeout 5m
echo "::endgroup::"

echo "::group::Pushgateway ${PUSHGATEWAY_VERSION}"
helm upgrade --install pushgateway prometheus-community/prometheus-pushgateway \
  --version "$PUSHGATEWAY_VERSION" -n "$NS" -f "$VALORES/values-pushgateway.yaml" --wait --timeout 5m
echo "::endgroup::"

kubectl -n "$NS" get pods -o wide
helm list -n "$NS"

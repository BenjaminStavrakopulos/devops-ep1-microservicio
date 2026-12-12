#!/usr/bin/env bash
# Instala o actualiza (idempotente) la malla de servicios Istio en el namespace "istio-system":
#   - istio-base: CRDs de Istio (VirtualService, DestinationRule, PeerAuthentication, AuthorizationPolicy...)
#   - istio-cni:  configura la red de cada pod desde el nodo. Así los pods de la app no necesitan el
#                 contenedor init privilegiado (NET_ADMIN) y los namespaces siguen en Pod Security "restricted"
#   - istiod:     plano de control (inyección de sidecars, certificados mTLS, configuración de Envoy)
# Los namespaces con la etiqueta istio-injection=enabled reciben un sidecar Envoy en cada pod.
# Versión fijada: se actualiza de forma explícita mediante un PR (soporta Kubernetes 1.33 a 1.37).
#
# Variables:
#   PERFIL_MONITOREO   efimero (kind en el runner, por defecto) | nube (k3s en AWS: rutas de CNI propias de k3s)
set -euo pipefail

NS=istio-system
PERFIL="${PERFIL_MONITOREO:-efimero}"
ISTIO_VERSION="1.32.1"
VALORES="k8s/istio"

echo "::group::Repositorio de Helm de Istio"
helm repo add istio https://blob.istio.io/istio-release/charts --force-update
helm repo update istio
echo "::endgroup::"

# El DaemonSet de istio-cni escribe la configuración de red en cada nodo (hostPath): este namespace
# necesita el perfil "privileged". Los namespaces de la aplicación siguen en "restricted".
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=privileged --overwrite

# Si algo falla, deja en el log el estado y los logs de los pods de Istio (también los del reinicio anterior)
diagnostico() {
  echo "::group::Diagnóstico de Istio"
  kubectl -n "$NS" get pods -o wide || true
  kubectl -n "$NS" describe pods | tail -60 || true
  for pod in $(kubectl -n "$NS" get pods -o name 2> /dev/null); do
    echo "--- ${pod}"
    kubectl -n "$NS" logs "$pod" --all-containers --tail 40 --previous 2> /dev/null \
      || kubectl -n "$NS" logs "$pod" --all-containers --tail 40 || true
  done
  echo "::endgroup::"
}
trap 'diagnostico' ERR

CNI_EXTRA=()
# k3s guarda la configuración y los binarios de CNI en rutas propias; el perfil oficial "k3s" las define
[[ "$PERFIL" == "nube" ]] && CNI_EXTRA=(--set global.platform=k3s)

echo "::group::Istio ${ISTIO_VERSION}: base (CRDs)"
helm upgrade --install istio-base istio/base --version "$ISTIO_VERSION" -n "$NS" \
  --set defaultRevision=default --wait --timeout 5m
echo "::endgroup::"

echo "::group::Istio ${ISTIO_VERSION}: CNI"
helm upgrade --install istio-cni istio/cni --version "$ISTIO_VERSION" -n "$NS" \
  -f "$VALORES/values-cni.yaml" "${CNI_EXTRA[@]}" --wait --timeout 5m
echo "::endgroup::"

echo "::group::Istio ${ISTIO_VERSION}: istiod (plano de control)"
helm upgrade --install istiod istio/istiod --version "$ISTIO_VERSION" -n "$NS" \
  -f "$VALORES/values-istiod.yaml" --wait --timeout 10m
echo "::endgroup::"

kubectl -n "$NS" get pods -o wide
helm list -n "$NS"

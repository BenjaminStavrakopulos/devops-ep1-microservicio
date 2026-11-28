#!/usr/bin/env bash
# Crea el clúster de producción en Azure Kubernetes Service (AKS) y conecta el pipeline con él.
# Se ejecuta UNA vez, de forma local, con una cuenta de Azure (sirve "Azure for Students").
#
# Requisitos: Azure CLI (az login hecho), GitHub CLI (gh auth login hecho), kubectl.
# Uso:        bash scripts/nube/crear-aks.sh
# Costo:      el plano de control en el tier "Free" no tiene costo; se pagan solo los 2 nodos
#             (Standard_B2s ≈ USD 0,05/hora cada uno). Para detener el gasto: bash scripts/nube/eliminar-aks.sh
set -euo pipefail

GRUPO="${GRUPO:-rg-productos-devops}"
CLUSTER="${CLUSTER:-aks-productos}"
REGION="${REGION:-brazilsouth}"         # región más cercana a Chile con AKS
TAMANO_NODO="${TAMANO_NODO:-Standard_B2s}"
NODOS="${NODOS:-2}"
REPO="${REPO:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}"

echo "Suscripción activa: $(az account show --query name -o tsv)"
echo "Creando ${CLUSTER} en ${REGION} (${NODOS} x ${TAMANO_NODO}) para ${REPO}"

az group create --name "$GRUPO" --location "$REGION" --output none

# --network-policy azure: el clúster aplica las NetworkPolicy del proyecto (segmentación API / base de datos)
# --tier free: plano de control sin costo; metrics-server viene incluido (lo usa el HPA)
az aks create \
  --resource-group "$GRUPO" \
  --name "$CLUSTER" \
  --tier free \
  --node-count "$NODOS" \
  --node-vm-size "$TAMANO_NODO" \
  --network-plugin azure \
  --network-policy azure \
  --enable-managed-identity \
  --generate-ssh-keys \
  --output none

# Credenciales para el pipeline: kubeconfig del clúster guardado como secreto cifrado del repositorio.
# El archivo temporal se borra al terminar; nunca se versiona.
KUBECONFIG_TMP="$(mktemp)"
trap 'rm -f "$KUBECONFIG_TMP"' EXIT
az aks get-credentials --resource-group "$GRUPO" --name "$CLUSTER" --admin --file "$KUBECONFIG_TMP" --overwrite-existing
KUBECONFIG="$KUBECONFIG_TMP" kubectl get nodes -o wide

base64 -w0 "$KUBECONFIG_TMP" | gh secret set KUBE_CONFIG_NUBE --repo "$REPO"
gh variable set NUBE_PROVEEDOR --repo "$REPO" --body "Azure AKS (${REGION})"
echo "Secreto KUBE_CONFIG_NUBE configurado en ${REPO}"

# También queda en el kubeconfig local para usar kubectl / port-forward a Grafana
az aks get-credentials --resource-group "$GRUPO" --name "$CLUSTER" --overwrite-existing

cat <<EOF

Listo. El próximo push a main despliega production en AKS con Prometheus, Grafana y Loki.
Pasos opcionales:
  - Contraseña fija de Grafana:      gh secret set GRAFANA_ADMIN_PASSWORD --repo ${REPO}
  - Imagen pública en GHCR (para que los nodos nuevos puedan descargarla sin token):
      GitHub > Packages > productos-service > Package settings > Change visibility > Public
  - Ver Grafana:  kubectl -n monitoring port-forward svc/grafana 3001:80   ->  http://localhost:3001
EOF

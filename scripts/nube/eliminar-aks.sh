#!/usr/bin/env bash
# Elimina el clúster AKS y su grupo de recursos (detiene todo el gasto) y desconecta el pipeline,
# que vuelve a desplegar production en un clúster efímero (kind) dentro del runner.
set -euo pipefail

GRUPO="${GRUPO:-rg-productos-devops}"
REPO="${REPO:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}"

read -r -p "Se eliminará el grupo de recursos ${GRUPO} con todo su contenido. ¿Continuar? (si/no) " RESPUESTA
[[ "$RESPUESTA" == "si" ]] || { echo "Cancelado"; exit 1; }

az group delete --name "$GRUPO" --yes --no-wait
gh secret delete KUBE_CONFIG_NUBE --repo "$REPO" || true
gh variable delete NUBE_PROVEEDOR --repo "$REPO" || true
echo "Eliminación en curso. El pipeline volverá a usar kind para production."

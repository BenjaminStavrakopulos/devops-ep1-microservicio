#!/usr/bin/env bash
# Elimina el clúster EKS y todo lo que genera costo (nodos, balanceador, discos EBS) y quita el rol de GitHub.
# Después hay que borrar en GitHub el secreto AWS_ROLE_ARN y las variables AWS_REGION y EKS_CLUSTER:
# sin ellos el pipeline vuelve a desplegar production en un clúster efímero (kind) dentro del runner.
#
# Uso (AWS CloudShell, en la carpeta del repositorio): bash scripts/nube/eliminar-eks.sh
set -euo pipefail

CONFIG="infra/eks/cluster.yaml"
CLUSTER="$(awk '/^metadata:/{m=1} m && /^  name:/{print $2; exit}' "$CONFIG")"
REGION="$(awk '/^metadata:/{m=1} m && /^  region:/{print $2; exit}' "$CONFIG")"
ROL_GITHUB="${ROL_GITHUB:-github-actions-productos}"
export AWS_DEFAULT_REGION="$REGION"
export PATH="$HOME/.local/bin:$PATH"

read -r -p "Se eliminará el clúster ${CLUSTER} (${REGION}) con sus datos. ¿Continuar? (si/no) " RESPUESTA
[[ "$RESPUESTA" == "si" ]] || { echo "Cancelado"; exit 1; }

if aws eks describe-cluster --name "$CLUSTER" > /dev/null 2>&1; then
  aws eks update-kubeconfig --name "$CLUSTER"
  # Primero los namespaces: así Kubernetes borra el balanceador (Service LoadBalancer) y los discos EBS
  # de los PVC. Si se borrara el clúster directamente, quedarían cobrando fuera de él.
  kubectl delete namespace productos-production monitoring --ignore-not-found --wait --timeout=10m || true
  eksctl delete cluster -f "$CONFIG" --disable-nodegroup-eviction --wait
fi

# Rol de GitHub Actions (el proveedor OIDC no tiene costo y se conserva para otros proyectos)
if aws iam get-role --role-name "$ROL_GITHUB" > /dev/null 2>&1; then
  aws iam delete-role-policy --role-name "$ROL_GITHUB" --policy-name describir-eks || true
  aws iam delete-role --role-name "$ROL_GITHUB"
fi

# Discos huérfanos (etiquetados por la StorageClass gp3)
HUERFANOS="$(aws ec2 describe-volumes --filters Name=tag:proyecto,Values=productos-devops Name=status,Values=available \
  --query 'Volumes[].VolumeId' --output text)"
for volumen in $HUERFANOS; do
  aws ec2 delete-volume --volume-id "$volumen" && echo "Disco huérfano eliminado: $volumen"
done

echo "Listo. Borrar en GitHub: secreto AWS_ROLE_ARN y variables AWS_REGION y EKS_CLUSTER."
echo "Verificar en la consola de AWS (Billing > Bills) que no queden recursos activos."

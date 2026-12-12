#!/usr/bin/env bash
# Elimina el clúster k3s y todos sus recursos en AWS (instancias, discos, Elastic IP, security group,
# par de llaves, CloudWatch (rol del agente, logs, alarmas y dashboard) y, si existe, el rol de GitHub de la v1.4.0). Después hay que borrar en GitHub el secreto
# KUBE_CONFIG_NUBE: el pipeline vuelve a desplegar production en kind.
#
# Uso (AWS CloudShell, en la carpeta del repositorio): bash scripts/nube/eliminar-k3s.sh
set -euo pipefail

source "$(dirname "$0")/k3s-config.sh"

read -r -p "Se eliminará el clúster ${NOMBRE} (${REGION}) con todos sus datos. ¿Continuar? (si/no) " RESPUESTA
[[ "$RESPUESTA" == "si" ]] || { echo "Cancelado"; exit 1; }

# Instancias (sus discos se borran con ellas: DeleteOnTermination)
IDS="$(ids_instancias pending,running,stopping,stopped)"
if [[ -n "$IDS" ]]; then
  # shellcheck disable=SC2086
  aws ec2 terminate-instances --instance-ids $IDS > /dev/null
  echo "Eliminando instancias ${IDS}..."
  # shellcheck disable=SC2086
  aws ec2 wait instance-terminated --instance-ids $IDS
fi

# CloudWatch: rol y perfil del agente, log group, alarmas, dashboard y tema SNS (las instancias ya no existen)
bash "$(dirname "$0")/cloudwatch-k3s.sh" eliminar --sin-agente

# Elastic IP (cobra aunque no esté asociada)
for asignacion in $(aws ec2 describe-addresses --filters "Name=tag:proyecto,Values=${PROYECTO}" --query 'Addresses[].AllocationId' --output text); do
  aws ec2 release-address --allocation-id "$asignacion" && echo "Elastic IP liberada: ${asignacion}"
done

# Discos que hayan quedado sueltos
for volumen in $(aws ec2 describe-volumes --filters "Name=tag:proyecto,Values=${PROYECTO}" Name=status,Values=available --query 'Volumes[].VolumeId' --output text); do
  aws ec2 delete-volume --volume-id "$volumen" && echo "Disco eliminado: ${volumen}"
done

SG="$(id_security_group)"
if [[ -n "$SG" && "$SG" != "None" ]]; then
  # Las interfaces de red de las instancias tardan unos segundos en liberarse
  for _ in $(seq 1 12); do
    aws ec2 delete-security-group --group-id "$SG" 2> /dev/null && { echo "Security group eliminado"; break; }
    sleep 10
  done
fi
aws ec2 delete-key-pair --key-name "$NOMBRE" > /dev/null 2>&1 && rm -f "$LLAVE" && echo "Par de llaves eliminado"

# Rol de GitHub Actions (el proveedor OIDC no tiene costo y se conserva)
if aws iam get-role --role-name "$ROL_GITHUB" > /dev/null 2>&1; then
  aws iam delete-role-policy --role-name "$ROL_GITHUB" --policy-name operar-k3s || true
  aws iam delete-role --role-name "$ROL_GITHUB" && echo "Rol ${ROL_GITHUB} eliminado"
fi
rm -f "$HOME/.kube/config" "$HOME/kubeconfig-nube.b64"

echo "Listo. Borrar en GitHub el secreto KUBE_CONFIG_NUBE (y AWS_ROLE_ARN / AWS_REGION si quedaron de la v1.4.0)."

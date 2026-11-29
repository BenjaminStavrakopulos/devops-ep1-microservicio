#!/usr/bin/env bash
# Configuración y funciones comunes de los scripts del clúster k3s en AWS (se carga con "source").
# Todos los recursos llevan la etiqueta proyecto=productos-devops para encontrarlos y eliminarlos.

REGION="${REGION:-us-east-1}"                   # la región más barata; la latencia no es crítica en un entorno académico
NOMBRE="${NOMBRE:-productos-k3s}"               # nombre del security group, del par de llaves y prefijo de las instancias
PROYECTO="productos-devops"
TIPO_INSTANCIA="${TIPO_INSTANCIA:-m7i-flex.large}"   # 2 vCPU, 8 GB; apta para el plan gratuito de AWS
DISCO_GB="${DISCO_GB:-30}"
K3S_CANAL="${K3S_CANAL:-stable}"
ROL_GITHUB="${ROL_GITHUB:-github-actions-productos}"   # solo para limpiar instalaciones anteriores (v1.4.0)
LLAVE="$HOME/.ssh/${NOMBRE}.pem"
REPO="${REPO:-$(git config --get remote.origin.url | sed -E 's#.*github\.com[:/]##; s#\.git$##')}"
export AWS_DEFAULT_REGION="$REGION"

ids_instancias() {   # ids_instancias <estados separados por coma>
  aws ec2 describe-instances \
    --filters "Name=tag:proyecto,Values=${PROYECTO}" "Name=instance-state-name,Values=$1" \
    --query 'Reservations[].Instances[].InstanceId' --output text
}

id_security_group() {
  aws ec2 describe-security-groups --filters "Name=group-name,Values=${NOMBRE}" \
    --query 'SecurityGroups[0].GroupId' --output text 2> /dev/null
}

mi_ip() { curl -sf https://checkip.amazonaws.com | tr -d '[:space:]'; }

# Abre SSH (22) solo para la IP pública actual (CloudShell o tu equipo)
abrir_acceso_temporal() {
  local sg="$1" ip
  ip="$(mi_ip)"
  aws ec2 authorize-security-group-ingress --group-id "$sg" \
    --ip-permissions "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=${ip}/32,Description=acceso-temporal}]" \
    > /dev/null 2>&1 || true
  echo "Acceso SSH temporal abierto para ${ip}"
}

# Revoca todas las reglas de SSH (el 6443 no se toca: lo usa el pipeline)
cerrar_acceso_temporal() {
  local sg="$1" reglas
  reglas="$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=${sg}" \
    --query 'SecurityGroupRules[?!IsEgress && FromPort==`22`].SecurityGroupRuleId' --output text)"
  if [[ -n "$reglas" ]]; then
    # shellcheck disable=SC2086
    aws ec2 revoke-security-group-ingress --group-id "$sg" --security-group-rule-ids $reglas > /dev/null
    echo "Acceso SSH cerrado"
  fi
}

# API de Kubernetes abierta a internet: la protegen TLS y el certificado de cliente del kubeconfig
# (k3s no acepta conexiones anónimas). Se abre así porque el pipeline no puede modificar el security group:
# el plan gratuito de AWS bloquea las llamadas a EC2 desde roles federados (OIDC).
abrir_api_kubernetes() {
  aws ec2 authorize-security-group-ingress --group-id "$1" \
    --ip-permissions 'IpProtocol=tcp,FromPort=6443,ToPort=6443,IpRanges=[{CidrIp=0.0.0.0/0,Description=API de Kubernetes (certificado de cliente)}]' \
    > /dev/null 2>&1 || true
}

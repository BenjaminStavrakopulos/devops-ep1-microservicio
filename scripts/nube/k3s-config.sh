#!/usr/bin/env bash
# Configuración y funciones comunes de los scripts del clúster k3s en AWS (se carga con "source").
# Todos los recursos llevan la etiqueta proyecto=productos-devops para encontrarlos y eliminarlos.

REGION="${REGION:-us-east-1}"                   # la región más barata; la latencia no es crítica en un entorno académico
NOMBRE="${NOMBRE:-productos-k3s}"               # nombre del security group, del par de llaves y prefijo de las instancias
PROYECTO="productos-devops"
TIPO_INSTANCIA="${TIPO_INSTANCIA:-m7i-flex.large}"   # 2 vCPU, 8 GB; apta para el plan gratuito de AWS
DISCO_GB="${DISCO_GB:-30}"
K3S_CANAL="${K3S_CANAL:-stable}"
ROL_GITHUB="${ROL_GITHUB:-github-actions-productos}"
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

# Abre SSH (22) y la API de Kubernetes (6443) solo para la IP pública actual (CloudShell o tu equipo)
abrir_acceso_temporal() {
  local sg="$1" ip
  ip="$(mi_ip)"
  for puerto in 22 6443; do
    aws ec2 authorize-security-group-ingress --group-id "$sg" \
      --ip-permissions "IpProtocol=tcp,FromPort=${puerto},ToPort=${puerto},IpRanges=[{CidrIp=${ip}/32,Description=acceso-temporal}]" \
      > /dev/null 2>&1 || true
  done
  echo "Acceso temporal a los puertos 22 y 6443 abierto para ${ip}"
}

# Revoca todas las reglas de acceso temporal (las de CloudShell y las que haya dejado el pipeline)
cerrar_acceso_temporal() {
  local sg="$1" reglas
  reglas="$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=${sg}" \
    --query 'SecurityGroupRules[?!IsEgress && (FromPort==`22` || FromPort==`6443`)].SecurityGroupRuleId' --output text)"
  if [[ -n "$reglas" ]]; then
    # shellcheck disable=SC2086
    aws ec2 revoke-security-group-ingress --group-id "$sg" --security-group-rule-ids $reglas > /dev/null
    echo "Acceso a los puertos 22 y 6443 cerrado"
  fi
}

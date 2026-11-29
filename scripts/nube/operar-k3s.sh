#!/usr/bin/env bash
# Operación diaria del clúster k3s en AWS (desde CloudShell, en la carpeta del repositorio).
#
#   bash scripts/nube/operar-k3s.sh apagar     detiene las 2 instancias (deja de consumir crédito de cómputo)
#   bash scripts/nube/operar-k3s.sh encender   las vuelve a encender (el pipeline también lo hace solo)
#   bash scripts/nube/operar-k3s.sh acceso     abre 22/6443 para tu IP actual y deja kubectl listo
#   bash scripts/nube/operar-k3s.sh cerrar     revoca ese acceso
#   bash scripts/nube/operar-k3s.sh estado     instancias, IP pública y nodos
set -euo pipefail

source "$(dirname "$0")/k3s-config.sh"
SG="$(id_security_group)"
IP_PUBLICA="$(aws ec2 describe-addresses --filters "Name=tag:proyecto,Values=${PROYECTO}" --query 'Addresses[0].PublicIp' --output text)"

case "${1:-estado}" in
  apagar)
    IDS="$(ids_instancias pending,running)"
    [[ -z "$IDS" ]] && { echo "Ya están apagadas"; exit 0; }
    # shellcheck disable=SC2086
    aws ec2 stop-instances --instance-ids $IDS > /dev/null
    echo "Apagando ${IDS}. Los datos (PostgreSQL, Prometheus, Grafana, Loki) se conservan en los discos."
    ;;
  encender)
    IDS="$(ids_instancias stopped,stopping)"
    [[ -z "$IDS" ]] && { echo "Ya están encendidas"; exit 0; }
    # shellcheck disable=SC2086
    aws ec2 wait instance-stopped --instance-ids $IDS
    # shellcheck disable=SC2086
    aws ec2 start-instances --instance-ids $IDS > /dev/null
    # shellcheck disable=SC2086
    aws ec2 wait instance-running --instance-ids $IDS
    echo "Encendidas. k3s tarda ~1 minuto en quedar listo. API: http://${IP_PUBLICA}"
    ;;
  acceso)
    abrir_acceso_temporal "$SG"
    if [[ ! -f "$HOME/.kube/config" && -f "$LLAVE" ]]; then
      mkdir -p "$HOME/.kube"
      ssh -i "$LLAVE" -o StrictHostKeyChecking=accept-new "ubuntu@${IP_PUBLICA}" 'sudo cat /etc/rancher/k3s/k3s.yaml' \
        | sed "s#https://127.0.0.1:6443#https://${IP_PUBLICA}:6443#" > "$HOME/.kube/config"
      chmod 600 "$HOME/.kube/config"
    fi
    kubectl get nodes -o wide
    echo "Al terminar: bash scripts/nube/operar-k3s.sh cerrar"
    ;;
  cerrar)
    cerrar_acceso_temporal "$SG"
    ;;
  estado)
    aws ec2 describe-instances --filters "Name=tag:proyecto,Values=${PROYECTO}" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --query 'Reservations[].Instances[].{Nombre:Tags[?Key==`Name`]|[0].Value,Estado:State.Name,Tipo:InstanceType,IP:PublicIpAddress}' --output table
    echo "API pública: http://${IP_PUBLICA}"
    kubectl get nodes -o wide 2> /dev/null || echo "(kubectl sin acceso: bash scripts/nube/operar-k3s.sh acceso)"
    ;;
  *)
    echo "Uso: $0 apagar | encender | acceso | cerrar | estado"; exit 1 ;;
esac

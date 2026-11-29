#!/usr/bin/env bash
# Crea el clúster de production en AWS: Kubernetes (k3s) sobre 2 máquinas EC2, y lo conecta con el pipeline
# mediante OIDC (sin llaves de AWS). Funciona dentro del plan gratuito de AWS (m7i-flex.large es apta).
# Se ejecuta UNA vez desde AWS CloudShell:
#
#   git clone -b <rama> https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio.git
#   cd devops-ep1-microservicio && bash scripts/nube/crear-k3s.sh
#
# Crea: security group, par de llaves SSH, Elastic IP, 2 instancias EC2 (k3s server + agent),
#       proveedor OIDC de GitHub y el rol IAM que usa el pipeline.
# Consumo del crédito (us-east-1): ≈ USD 0,20/h encendido; ≈ USD 0,30/día apagado (discos + IP).
# Apagar / encender:  bash scripts/nube/operar-k3s.sh apagar | encender
# Eliminar todo:      bash scripts/nube/eliminar-k3s.sh
set -euo pipefail

source "$(dirname "$0")/k3s-config.sh"

echo "Cuenta AWS: $(aws sts get-caller-identity --query Account --output text) · Región: ${REGION} · Repositorio: ${REPO}"

if [[ -n "$(ids_instancias pending,running,stopping,stopped)" ]]; then
  echo "Ya existen instancias del clúster (${NOMBRE}). Para recrearlo: bash scripts/nube/eliminar-k3s.sh"
  exit 1
fi

# --- 1. Red: VPC por defecto y security group ------------------------------------------------------
VPC="$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)"
SUBRED="$(aws ec2 describe-subnets --filters Name=vpc-id,Values="$VPC" Name=default-for-az,Values=true \
  --query 'sort_by(Subnets,&AvailabilityZone)[0].SubnetId' --output text)"
[[ "$VPC" != "None" && "$SUBRED" != "None" ]] || { echo "La cuenta no tiene VPC por defecto"; exit 1; }

SG="$(id_security_group)"
if [[ "$SG" == "None" || -z "$SG" ]]; then
  SG="$(aws ec2 create-security-group --group-name "$NOMBRE" --vpc-id "$VPC" \
    --description "k3s productos-service (API publica en 80; 6443 solo bajo demanda)" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=proyecto,Value=${PROYECTO}}]" \
    --query GroupId --output text)"
  # Tráfico entre los nodos del clúster (API de Kubernetes, kubelet, VXLAN de flannel)
  aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol -1 --source-group "$SG" > /dev/null
  # La API del microservicio, expuesta por el ServiceLB de k3s
  aws ec2 authorize-security-group-ingress --group-id "$SG" \
    --ip-permissions 'IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0,Description=API productos-service}]' > /dev/null
fi
echo "Security group: ${SG}"

# Acceso temporal desde CloudShell (SSH y API de Kubernetes); se revoca al terminar
abrir_acceso_temporal "$SG"
trap 'cerrar_acceso_temporal "$SG"' EXIT

# --- 2. Llave SSH (solo para obtener el kubeconfig; queda en CloudShell) -----------------------------
mkdir -p "$HOME/.ssh"
if ! aws ec2 describe-key-pairs --key-names "$NOMBRE" > /dev/null 2>&1; then
  aws ec2 create-key-pair --key-name "$NOMBRE" --key-type ed25519 \
    --tag-specifications "ResourceType=key-pair,Tags=[{Key=proyecto,Value=${PROYECTO}}]" \
    --query KeyMaterial --output text > "$LLAVE"
  chmod 600 "$LLAVE"
fi
[[ -f "$LLAVE" ]] || { echo "Existe el par de llaves ${NOMBRE} en AWS pero no ${LLAVE}: borrarlo con 'aws ec2 delete-key-pair --key-name ${NOMBRE}' y reintentar"; exit 1; }

# --- 3. IP pública fija (Elastic IP) para el servidor ----------------------------------------------
ASIGNACION="$(aws ec2 describe-addresses --filters "Name=tag:proyecto,Values=${PROYECTO}" --query 'Addresses[0].AllocationId' --output text)"
if [[ "$ASIGNACION" == "None" || -z "$ASIGNACION" ]]; then
  ASIGNACION="$(aws ec2 allocate-address --domain vpc \
    --tag-specifications "ResourceType=elastic-ip,Tags=[{Key=proyecto,Value=${PROYECTO}}]" --query AllocationId --output text)"
fi
IP_PUBLICA="$(aws ec2 describe-addresses --allocation-ids "$ASIGNACION" --query 'Addresses[0].PublicIp' --output text)"
echo "IP pública del clúster: ${IP_PUBLICA}"

# --- 4. Instancias EC2 con k3s -------------------------------------------------------------------
AMI="$(aws ssm get-parameter --name /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id \
  --query Parameter.Value --output text)"
TOKEN="$(openssl rand -hex 32)"

lanzar() {   # lanzar <rol> <user-data>
  aws ec2 run-instances --image-id "$AMI" --instance-type "$TIPO_INSTANCIA" --count 1 \
    --subnet-id "$SUBRED" --security-group-ids "$SG" --key-name "$NOMBRE" --associate-public-ip-address \
    --metadata-options HttpTokens=required,HttpEndpoint=enabled \
    --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=${DISCO_GB},VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${NOMBRE}-$1},{Key=proyecto,Value=${PROYECTO}},{Key=rol-k3s,Value=$1}]" \
                         "ResourceType=volume,Tags=[{Key=proyecto,Value=${PROYECTO}}]" \
    --user-data "$2" --query 'Instances[0].InstanceId' --output text
}

# Servidor: plano de control + nodo. Traefik se desactiva (la API se expone directo por el ServiceLB en el puerto 80);
# el certificado del API server incluye la IP pública para que kubectl la valide desde GitHub Actions.
SERVIDOR="$(lanzar server "#!/bin/bash
curl -sfL https://get.k3s.io | INSTALL_K3S_CHANNEL=${K3S_CANAL} K3S_TOKEN=${TOKEN} sh -s - server \
  --disable traefik --tls-san ${IP_PUBLICA} --write-kubeconfig-mode 600 --node-label productos.devops/rol=server")"
echo "Servidor: ${SERVIDOR} (esperando que arranque)"
aws ec2 wait instance-running --instance-ids "$SERVIDOR"
aws ec2 associate-address --instance-id "$SERVIDOR" --allocation-id "$ASIGNACION" > /dev/null
IP_PRIVADA="$(aws ec2 describe-instances --instance-ids "$SERVIDOR" --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text)"

AGENTE="$(lanzar agent "#!/bin/bash
curl -sfL https://get.k3s.io | INSTALL_K3S_CHANNEL=${K3S_CANAL} K3S_URL=https://${IP_PRIVADA}:6443 K3S_TOKEN=${TOKEN} sh -s - agent \
  --node-label productos.devops/rol=agent")"
echo "Agente: ${AGENTE}"
aws ec2 wait instance-running --instance-ids "$AGENTE"

# --- 5. kubeconfig -----------------------------------------------------------------------------
echo "Esperando que k3s termine de instalarse (2 a 4 minutos)..."
for _ in $(seq 1 60); do
  if ssh -i "$LLAVE" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 "ubuntu@${IP_PUBLICA}" \
      'sudo test -f /etc/rancher/k3s/k3s.yaml' 2> /dev/null; then break; fi
  sleep 10
done
mkdir -p "$HOME/.kube"
ssh -i "$LLAVE" "ubuntu@${IP_PUBLICA}" 'sudo cat /etc/rancher/k3s/k3s.yaml' \
  | sed "s#https://127.0.0.1:6443#https://${IP_PUBLICA}:6443#" > "$HOME/.kube/config"
chmod 600 "$HOME/.kube/config"
for _ in $(seq 1 30); do
  [[ "$(kubectl get nodes --no-headers 2> /dev/null | grep -c ' Ready')" -ge 2 ]] && break
  sleep 10
done
kubectl get nodes -o wide

# --- 6. Confianza GitHub Actions -> AWS (OIDC) y permisos mínimos del rol ---------------------------
CUENTA="$(aws sts get-caller-identity --query Account --output text)"
PROVEEDOR_ARN="arn:aws:iam::${CUENTA}:oidc-provider/token.actions.githubusercontent.com"
if ! aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$PROVEEDOR_ARN" > /dev/null 2>&1; then
  aws iam create-open-id-connect-provider --url https://token.actions.githubusercontent.com \
    --client-id-list sts.amazonaws.com --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 > /dev/null
fi

# Solo este repositorio, desde el environment "production" (que corre en main tras pasar todos los controles)
CONFIANZA="{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"Federated\":\"${PROVEEDOR_ARN}\"},
\"Action\":\"sts:AssumeRoleWithWebIdentity\",\"Condition\":{\"StringEquals\":{\"token.actions.githubusercontent.com:aud\":\"sts.amazonaws.com\",
\"token.actions.githubusercontent.com:sub\":\"repo:${REPO}:environment:production\"}}}]}"
if aws iam get-role --role-name "$ROL_GITHUB" > /dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$ROL_GITHUB" --policy-document "$CONFIANZA"
else
  aws iam create-role --role-name "$ROL_GITHUB" --assume-role-policy-document "$CONFIANZA" \
    --description "GitHub Actions (${REPO}) despliega en k3s" --tags Key=proyecto,Value="$PROYECTO" > /dev/null
fi

# El pipeline solo puede: encender las instancias del proyecto y abrir/cerrar el puerto 6443 en este security group
aws iam put-role-policy --role-name "$ROL_GITHUB" --policy-name operar-k3s --policy-document "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [
    {\"Effect\": \"Allow\", \"Action\": [\"ec2:DescribeInstances\", \"ec2:DescribeSecurityGroups\", \"ec2:DescribeSecurityGroupRules\"], \"Resource\": \"*\"},
    {\"Effect\": \"Allow\", \"Action\": \"ec2:StartInstances\", \"Resource\": \"arn:aws:ec2:${REGION}:${CUENTA}:instance/*\",
     \"Condition\": {\"StringEquals\": {\"aws:ResourceTag/proyecto\": \"${PROYECTO}\"}}},
    {\"Effect\": \"Allow\", \"Action\": [\"ec2:AuthorizeSecurityGroupIngress\", \"ec2:RevokeSecurityGroupIngress\"],
     \"Resource\": \"arn:aws:ec2:${REGION}:${CUENTA}:security-group/${SG}\"}
  ]
}"
ROL_ARN="$(aws iam get-role --role-name "$ROL_GITHUB" --query Role.Arn --output text)"

KUBECONFIG_B64="$HOME/kubeconfig-nube.b64"
base64 -w0 "$HOME/.kube/config" > "$KUBECONFIG_B64"

cat <<EOF

==============================================================================================
Clúster listo: http://${IP_PUBLICA} (la API aparece después del primer despliegue del pipeline)

Conectar el repositorio (GitHub > Settings > Secrets and variables > Actions):

  Pestaña "Secrets" -> New repository secret
      AWS_ROLE_ARN      = ${ROL_ARN}
      KUBE_CONFIG_NUBE  = (contenido de ${KUBECONFIG_B64}; ver con:  cat ${KUBECONFIG_B64})

  Pestaña "Variables" -> New repository variable
      AWS_REGION        = ${REGION}

El kubeconfig da acceso de administrador al clúster: pegarlo solo como secreto y luego
borrar el archivo con:  rm ${KUBECONFIG_B64}

Recomendado: hacer público el paquete en GHCR (Packages > productos-service > Package settings).

Apagar (no consume crédito de cómputo):  bash scripts/nube/operar-k3s.sh apagar
Encender / acceso con kubectl:            bash scripts/nube/operar-k3s.sh encender | acceso
==============================================================================================
EOF

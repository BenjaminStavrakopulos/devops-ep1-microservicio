#!/usr/bin/env bash
# Crea el clúster de production en Amazon EKS y lo conecta con el pipeline mediante OIDC (sin llaves de AWS).
# Se ejecuta UNA vez desde AWS CloudShell (ya trae aws y kubectl; eksctl se descarga si falta):
#
#   git clone https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio.git
#   cd devops-ep1-microservicio && bash scripts/nube/crear-eks.sh
#
# Es idempotente: si se vuelve a ejecutar, solo completa lo que falte.
# Costo aproximado (us-east-1): plano de control USD 0,10/h + 3 x t3.medium USD 0,125/h + ELB ≈ USD 0,25/h.
# Para detener el gasto: bash scripts/nube/eliminar-eks.sh
set -euo pipefail

CONFIG="infra/eks/cluster.yaml"
CLUSTER="$(awk '/^metadata:/{m=1} m && /^  name:/{print $2; exit}' "$CONFIG")"
REGION="$(awk '/^metadata:/{m=1} m && /^  region:/{print $2; exit}' "$CONFIG")"
ROL_GITHUB="${ROL_GITHUB:-github-actions-productos}"
REPO="${REPO:-$(git config --get remote.origin.url | sed -E 's#.*github\.com[:/]##; s#\.git$##')}"
ENTORNO_GITHUB="production"   # solo el job con "environment: production" puede asumir el rol

[[ -n "$CLUSTER" && -n "$REGION" && -n "$REPO" ]] || { echo "No se pudo leer clúster, región o repositorio"; exit 1; }
export AWS_DEFAULT_REGION="$REGION"

# --- 0. Herramientas ------------------------------------------------------------------------------
export PATH="$HOME/.local/bin:$PATH"
if ! command -v eksctl > /dev/null; then
  echo "Instalando eksctl en ~/.local/bin"
  case "$(uname -m)" in aarch64 | arm64) ARQ=arm64 ;; *) ARQ=amd64 ;; esac
  mkdir -p "$HOME/.local/bin"
  curl -sSLf "https://github.com/eksctl-io/eksctl/releases/latest/download/eksctl_Linux_${ARQ}.tar.gz" \
    | tar xz -C "$HOME/.local/bin" eksctl
fi
for herramienta in aws kubectl eksctl; do
  command -v "$herramienta" > /dev/null || { echo "Falta $herramienta"; exit 1; }
done

CUENTA="$(aws sts get-caller-identity --query Account --output text)"
echo "Cuenta AWS: ${CUENTA} · Región: ${REGION} · Clúster: ${CLUSTER} · Repositorio: ${REPO}"

# --- 1. Clúster EKS (VPC, nodos y complementos según infra/eks/cluster.yaml) -----------------------
if aws eks describe-cluster --name "$CLUSTER" > /dev/null 2>&1; then
  echo "El clúster ${CLUSTER} ya existe: se omite la creación"
  aws eks update-kubeconfig --name "$CLUSTER"
else
  echo "Creando el clúster (tarda entre 15 y 20 minutos)..."
  eksctl create cluster -f "$CONFIG"
fi
kubectl apply -f infra/eks/storageclass-gp3.yaml
kubectl get nodes -o wide

# --- 2. Confianza GitHub Actions -> AWS (OIDC) ------------------------------------------------------
PROVEEDOR_ARN="arn:aws:iam::${CUENTA}:oidc-provider/token.actions.githubusercontent.com"
if ! aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$PROVEEDOR_ARN" > /dev/null 2>&1; then
  aws iam create-open-id-connect-provider \
    --url https://token.actions.githubusercontent.com \
    --client-id-list sts.amazonaws.com \
    --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 > /dev/null
  echo "Proveedor OIDC de GitHub creado"
fi

# El rol solo lo puede asumir este repositorio, desde el environment "production" (tras pasar todos los controles)
CONFIANZA="$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "${PROVEEDOR_ARN}" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
        "token.actions.githubusercontent.com:sub": "repo:${REPO}:environment:${ENTORNO_GITHUB}"
      }
    }
  }]
}
EOF
)"
if aws iam get-role --role-name "$ROL_GITHUB" > /dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$ROL_GITHUB" --policy-document "$CONFIANZA"
else
  aws iam create-role --role-name "$ROL_GITHUB" --assume-role-policy-document "$CONFIANZA" \
    --description "GitHub Actions (${REPO}) despliega en EKS ${CLUSTER}" --tags Key=proyecto,Value=productos-devops > /dev/null
fi
ROL_ARN="$(aws iam get-role --role-name "$ROL_GITHUB" --query Role.Arn --output text)"

# Permiso IAM mínimo: solo leer los datos del clúster para generar el kubeconfig
aws iam put-role-policy --role-name "$ROL_GITHUB" --policy-name describir-eks --policy-document "$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": "eks:DescribeCluster",
    "Resource": "arn:aws:eks:${REGION}:${CUENTA}:cluster/${CLUSTER}"
  }]
}
EOF
)"

# --- 3. Permisos del rol dentro de Kubernetes (access entry) ----------------------------------------
# El pipeline instala CRDs y namespaces (Prometheus, Loki...), por eso necesita administrar el clúster
aws eks create-access-entry --cluster-name "$CLUSTER" --principal-arn "$ROL_ARN" > /dev/null 2>&1 || true
aws eks associate-access-policy --cluster-name "$CLUSTER" --principal-arn "$ROL_ARN" \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy \
  --access-scope type=cluster > /dev/null

cat <<EOF

==============================================================================================
Clúster listo. Falta conectar el repositorio (GitHub > Settings > Secrets and variables > Actions):

  Pestaña "Secrets"   -> New repository secret
      AWS_ROLE_ARN = ${ROL_ARN}

  Pestaña "Variables" -> New repository variable
      AWS_REGION   = ${REGION}
      EKS_CLUSTER  = ${CLUSTER}

Recomendado: hacer público el paquete en GHCR (Packages > productos-service > Package settings >
Change visibility > Public) para que los nodos puedan descargar la imagen cuando se recrean pods.

El próximo push a main despliega production en EKS con Prometheus, Grafana y Loki.
Ver el estado:     kubectl -n productos-production get deploy,pods,svc,hpa
Detener el gasto:  bash scripts/nube/eliminar-eks.sh   (o apagar nodos: ver docs/NUBE.md)
==============================================================================================
EOF

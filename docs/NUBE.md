# Despliegue en la nube (Amazon EKS)

`production` se despliega en un clúster **Amazon Elastic Kubernetes Service (EKS)**. El clúster está definido como código ([`infra/eks/cluster.yaml`](../infra/eks/cluster.yaml)) y el pipeline entra a AWS con **OIDC**: no hay llaves de AWS guardadas en GitHub.

## Arquitectura

```mermaid
flowchart LR
  gh["GitHub Actions<br/>job deploy-production<br/>(environment production)"] -- "1. token OIDC" --> sts["AWS STS"]
  sts -- "2. credenciales temporales (1 h)<br/>rol github-actions-productos" --> gh
  gh -- "3. kubectl / helm" --> api
  ghcr["GHCR<br/>imagen por digest"] --> nodos
  subgraph aws["AWS · us-east-1"]
    api["Plano de control EKS"]
    subgraph nodos["3 nodos t3.medium (managed node group)"]
      prod["productos-production<br/>API x3 + PostgreSQL<br/>HPA 3–8"]
      mon["monitoring<br/>Prometheus, Grafana,<br/>Loki, Alertmanager"]
    end
    lb["Elastic Load Balancer<br/>DNS público"]
    disk["EBS gp3 cifrados<br/>PostgreSQL, Prometheus,<br/>Grafana, Loki"]
  end
  usuario["Cliente"] --> lb --> prod
  prod --- disk
  mon --- disk
```

| Elemento | Configuración | Motivo |
|----------|---------------|--------|
| Plano de control | EKS administrado (versión por defecto de eksctl) | AWS opera el API server, etcd y sus actualizaciones |
| Nodos | 3 × `t3.medium` (2 vCPU, 4 GB) en un *managed node group* | Las réplicas de la API se reparten entre nodos (`topologySpreadConstraints`) y entra el stack de monitoreo. Con el VPC CNI cada `t3.medium` admite 17 pods: 3 nodos dan margen para el HPA |
| Red | VPC propia, subredes públicas, **sin NAT Gateway** | El NAT costaría ≈ USD 32/mes; los nodos quedan protegidos por *security groups* |
| NetworkPolicy | VPC CNI con `enableNetworkPolicy` | El clúster aplica las NetworkPolicy del proyecto (la BD solo acepta tráfico de la API y de Prometheus) |
| Exposición | Overlay [`k8s/overlays/nube`](../k8s/overlays/nube): Service `LoadBalancer` | DNS público para la API; Grafana y Prometheus **no** se exponen |
| Almacenamiento | Driver EBS CSI + StorageClass [`gp3`](../infra/eks/storageclass-gp3.yaml) cifrada por defecto | PostgreSQL, Prometheus (15 días), Grafana y Loki persisten entre despliegues |
| metrics-server | Lo instala el pipeline | EKS no lo incluye y lo necesita el HPA |

## Cómo se conecta el pipeline con AWS (OIDC)

```mermaid
sequenceDiagram
  participant J as Job deploy-production
  participant G as GitHub (emisor OIDC)
  participant S as AWS STS
  participant K as EKS
  J->>G: pide un token (permiso id-token: write)
  G-->>J: JWT firmado con sub = repo:OWNER/REPO:environment:production
  J->>S: AssumeRoleWithWebIdentity(rol github-actions-productos, JWT)
  S-->>J: credenciales temporales (1 h)
  J->>K: aws eks update-kubeconfig + kubectl/helm
```

| Control | Dónde | Efecto |
|---------|-------|--------|
| Sin llaves de larga duración | `aws-actions/configure-aws-credentials` con `role-to-assume` | No hay `AWS_ACCESS_KEY_ID` que se pueda filtrar; las credenciales vencen en 1 hora |
| Confianza restringida | Política de confianza del rol (la crea `crear-eks.sh`) | Solo este repositorio y solo el job con `environment: production` (que corre en `main` tras todos los controles) puede asumir el rol. Un fork o una rama de feature no puede |
| Permiso IAM mínimo | Política `describir-eks` | El rol solo puede hacer `eks:DescribeCluster` sobre este clúster |
| Permisos en Kubernetes | *Access entry* de EKS con `AmazonEKSClusterAdminPolicy` | El pipeline instala CRDs y namespaces (Prometheus Operator, Loki), por eso administra el clúster |

## Puesta en marcha (una sola vez)

Se hace desde **AWS CloudShell** (ícono `>_` de la consola de AWS), que ya trae `aws` y `kubectl` con la sesión iniciada. El script descarga `eksctl` si falta.

```bash
git clone https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio.git
cd devops-ep1-microservicio
bash scripts/nube/crear-eks.sh        # 15 a 20 minutos
```

El script ([`scripts/nube/crear-eks.sh`](../scripts/nube/crear-eks.sh)) es idempotente:

1. Crea el clúster con `eksctl create cluster -f infra/eks/cluster.yaml`: VPC, nodos y complementos (VPC CNI con NetworkPolicy, CoreDNS, kube-proxy y driver EBS).
2. Aplica la StorageClass `gp3`.
3. Registra a GitHub como proveedor OIDC en IAM y crea el rol `github-actions-productos` con su política de confianza y su permiso mínimo.
4. Da acceso al rol dentro del clúster (*access entry*).
5. Muestra los valores que hay que cargar en GitHub.

Luego, en **GitHub > Settings > Secrets and variables > Actions**:

| Tipo | Nombre | Valor |
|------|--------|-------|
| Secret | `AWS_ROLE_ARN` | `arn:aws:iam::<cuenta>:role/github-actions-productos` (lo imprime el script) |
| Variable | `AWS_REGION` | `us-east-1` |
| Variable | `EKS_CLUSTER` | `eks-productos` |

Pasos opcionales recomendados:

| Ajuste | Para qué |
|--------|----------|
| Paquete público en GHCR | Que los nodos puedan descargar la imagen cuando se recrean pods. Si no, usar el secreto `GHCR_PULL_TOKEN` (token con `read:packages`), porque el `GITHUB_TOKEN` vence al terminar el job |
| `GRAFANA_ADMIN_PASSWORD` | Contraseña fija de Grafana (si no, se genera una aleatoria y queda en el Secret `grafana-admin`) |
| `AUDIT_TOKEN` | Token con permiso *Administration: read* para que la auditoría verifique la protección de ramas (AUD-12) |

## Qué hace el pipeline en cada push a `main`

1. **Seleccionar el clúster de destino**: si están `AWS_ROLE_ARN`, `AWS_REGION` y `EKS_CLUSTER`, usa EKS y el overlay `nube`; si no, crea un clúster kind efímero y lo indica con un *warning*. Así el pipeline sigue siendo verificable aunque el clúster se elimine para ahorrar crédito.
2. **Autenticar por OIDC** y obtener el kubeconfig (`aws eks update-kubeconfig`).
3. **Preparar el clúster**: StorageClass `gp3` y metrics-server (idempotente).
4. **Instalar o actualizar la observabilidad** con el perfil `nube` (discos persistentes).
5. **Desplegar** la imagen publicada en GHCR **por digest**, con rollback automático si falla el rollout o el humo.
6. **Compuerta de SLO** con Prometheus y Loki (rollback si no se cumple).
7. **Publicar métricas del pipeline** en el Pushgateway: en EKS se acumulan y Grafana muestra el historial de despliegues.
8. **DNS público del balanceador**: se publica en el *Job Summary* y como URL del environment `production`.
9. **Pruebas de orquestación**: balanceo, rolling update sin caída y HPA, sobre infraestructura real.

## Operación

Desde CloudShell (o desde un equipo con AWS CLI y `kubectl`):

```bash
aws eks update-kubeconfig --name eks-productos --region us-east-1

kubectl get nodes -o wide
kubectl -n productos-production get deploy,pods,svc,hpa,pvc
kubectl -n productos-production rollout history deployment/productos-api
kubectl -n productos-production get svc productos-api     # EXTERNAL-IP = DNS del balanceador
```

Grafana no se expone a internet. Para verlo desde un equipo propio (con AWS CLI configurado):

```bash
kubectl -n monitoring port-forward svc/grafana 3001:80    # http://localhost:3001
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

## Costos y cómo detenerlos

| Recurso | Costo aproximado (us-east-1) |
|---------|------------------------------|
| Plano de control EKS | USD 0,10 / hora |
| 3 × t3.medium | ≈ USD 0,125 / hora en total |
| Elastic Load Balancer | ≈ USD 0,025 / hora |
| IPs públicas de los nodos | ≈ USD 0,015 / hora |
| Discos EBS (≈ 80 GB entre nodos y PVC) | ≈ USD 7 / mes |
| **Total encendido** | **≈ USD 0,27 / hora (≈ USD 6,5 por día)** |

Con el crédito del plan gratuito de AWS (USD 100) alcanza para varios días de pruebas, pero **no** para dejarlo encendido un mes. Opciones:

```bash
# Apagar solo los nodos (queda el plano de control: ≈ USD 0,10/h). El pipeline fallará hasta volver a encenderlos
eksctl scale nodegroup --cluster eks-productos --region us-east-1 --name nodos --nodes 0
eksctl scale nodegroup --cluster eks-productos --region us-east-1 --name nodos --nodes 3

# Eliminar todo (clúster, balanceador, discos y rol de GitHub). Después borrar en GitHub
# AWS_ROLE_ARN, AWS_REGION y EKS_CLUSTER: el pipeline vuelve a usar kind
bash scripts/nube/eliminar-eks.sh
```

`eliminar-eks.sh` borra primero los namespaces para que Kubernetes elimine el balanceador y los discos EBS de los PVC (si se borra solo el clúster, quedarían cobrando fuera de él) y al final busca discos huérfanos con la etiqueta `proyecto=productos-devops`.

> Recomendado: crear una alerta de presupuesto en **Billing > Budgets** (por ejemplo, USD 20) para recibir un correo antes de consumir el crédito.

## Otros proveedores

El overlay `nube` y los scripts de despliegue son los mismos para cualquier Kubernetes administrado; solo cambia cómo se obtiene el kubeconfig en el paso *Conectar con el clúster*:

| Proveedor | Crear clúster | Autenticación recomendada desde GitHub Actions |
|-----------|---------------|------------------------------------------------|
| Google GKE | `gcloud container clusters create-auto productos --region southamerica-west1` | Workload Identity Federation (`google-github-actions/auth`) |
| Azure AKS | `az aks create -g rg-productos -n aks-productos --tier free` | Identidad federada (`azure/login` con OIDC) |

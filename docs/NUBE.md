# Despliegue en la nube (Kubernetes administrado)

`production` se despliega en un clúster **Azure Kubernetes Service (AKS)**. El pipeline no depende de Azure: usa un *kubeconfig* guardado como secreto cifrado, así que el mismo job funciona con GKE (Google), EKS (AWS) o cualquier Kubernetes administrado.

## Arquitectura

```mermaid
flowchart LR
  gh["GitHub Actions<br/>job deploy-production"] -- "kubeconfig<br/>(secreto KUBE_CONFIG_NUBE)" --> api
  ghcr["GHCR<br/>imagen por digest"] --> nodos
  subgraph azure["Azure · rg-productos-devops · brazilsouth"]
    api["API server AKS<br/>(tier Free)"]
    subgraph nodos["2 nodos Standard_B2s"]
      prod["productos-production<br/>API x3 + PostgreSQL<br/>HPA 3–8"]
      mon["monitoring<br/>Prometheus, Grafana,<br/>Loki, Alertmanager"]
    end
    lb["Azure Load Balancer<br/>IP pública"]
    disk["Azure Disks<br/>PostgreSQL, Prometheus,<br/>Grafana, Loki"]
  end
  usuario["Cliente"] --> lb --> prod
  prod --- disk
  mon --- disk
```

| Elemento | Configuración | Motivo |
|----------|---------------|--------|
| Plano de control | AKS tier **Free** | Sin costo; suficiente para un entorno académico |
| Nodos | 2 × `Standard_B2s` (2 vCPU, 4 GB) | Las réplicas de la API se reparten entre nodos (`topologySpreadConstraints`); entra el stack de monitoreo |
| Red | Azure CNI + **Azure Network Policy** | El clúster aplica las NetworkPolicy del proyecto (la BD solo acepta tráfico de la API y de Prometheus) |
| Exposición | Overlay [`k8s/overlays/nube`](../k8s/overlays/nube): Service `LoadBalancer` | IP pública para la API; Grafana y Prometheus **no** se exponen |
| Almacenamiento | Discos administrados (StorageClass por defecto) | PostgreSQL, Prometheus (15 días), Grafana y Loki persisten entre despliegues |
| metrics-server | Incluido en AKS | Lo usa el HPA |

## Puesta en marcha (una sola vez)

Requisitos: [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli), [GitHub CLI](https://cli.github.com/) y `kubectl`. Sirve una suscripción **Azure for Students** (USD 100 de crédito, sin tarjeta).

```bash
az login
gh auth login
bash scripts/nube/crear-aks.sh
```

El script ([`scripts/nube/crear-aks.sh`](../scripts/nube/crear-aks.sh)):

1. Crea el grupo de recursos y el clúster AKS.
2. Obtiene el kubeconfig y lo guarda **cifrado** como secreto `KUBE_CONFIG_NUBE` del repositorio (el archivo temporal se borra; nunca se versiona).
3. Registra la variable `NUBE_PROVEEDOR`, que aparece en el resumen del despliegue.

Pasos opcionales recomendados:

| Secreto / ajuste | Para qué |
|------------------|----------|
| `GRAFANA_ADMIN_PASSWORD` | Contraseña fija de Grafana (si no, se genera una aleatoria y queda en el Secret `grafana-admin`) |
| `GHCR_PULL_TOKEN` | Token de solo lectura (`read:packages`) para que los nodos puedan descargar la imagen cuando se recrean pods. Alternativa: hacer público el paquete en GHCR |
| `AUDIT_TOKEN` | Token con permiso *Administration: read* para que la auditoría verifique la protección de ramas (AUD-12) |

## Qué hace el pipeline en cada push a `main`

1. **Seleccionar el clúster de destino**: si existe `KUBE_CONFIG_NUBE`, usa AKS y el overlay `nube`; si no, crea un clúster kind efímero y lo indica con un *warning*. Así el pipeline sigue siendo verificable aunque el clúster se elimine para ahorrar crédito.
2. **Instalar o actualizar la observabilidad** con el perfil `nube` (discos persistentes).
3. **Desplegar** la imagen publicada en GHCR **por digest**, con rollback automático si falla el rollout o el humo.
4. **Compuerta de SLO** con Prometheus y Loki (rollback si no se cumple).
5. **Publicar métricas del pipeline** en el Pushgateway: en AKS se acumulan y Grafana muestra el historial de despliegues.
6. **IP pública**: se publica en el *Job Summary* y como URL del environment `production`.
7. **Pruebas de orquestación**: balanceo, rolling update sin caída y HPA, ahora sobre infraestructura real.

## Operación

```bash
az aks get-credentials --resource-group rg-productos-devops --name aks-productos

kubectl -n productos-production get deploy,pods,svc,hpa
kubectl -n productos-production rollout history deployment/productos-api
kubectl -n monitoring port-forward svc/grafana 3001:80      # dashboards
```

## Costos y cómo detenerlos

| Recurso | Costo aproximado |
|---------|------------------|
| Plano de control (tier Free) | USD 0 |
| 2 × Standard_B2s | ≈ USD 0,10 / hora en total (≈ USD 70 / mes encendidos) |
| Load Balancer + IP pública | ≈ USD 0,01 / hora |
| Discos (≈ 25 GB) | ≈ USD 2 / mes |

Para no consumir el crédito cuando no se usa:

```bash
az aks stop  --resource-group rg-productos-devops --name aks-productos   # apaga los nodos (se conservan los datos)
az aks start --resource-group rg-productos-devops --name aks-productos
bash scripts/nube/eliminar-aks.sh                                         # elimina todo y el pipeline vuelve a kind
```

## Otros proveedores

El job solo necesita un kubeconfig con permisos sobre el clúster:

| Proveedor | Crear clúster | Obtener kubeconfig |
|-----------|---------------|--------------------|
| Google GKE (Autopilot) | `gcloud container clusters create-auto productos --region southamerica-west1` | `gcloud container clusters get-credentials productos --region southamerica-west1` (requiere una cuenta de servicio para CI) |
| AWS EKS | `eksctl create cluster --name productos --region sa-east-1 --nodes 2` | `aws eks update-kubeconfig --name productos` (requiere credenciales IAM para CI) |
| DigitalOcean DOKS | `doctl kubernetes cluster create productos --count 2` | `doctl kubernetes cluster kubeconfig save productos` |

Después: `base64 -w0 kubeconfig | gh secret set KUBE_CONFIG_NUBE`.

# Despliegue en la nube (Kubernetes k3s en AWS)

`production` se despliega en un clúster **Kubernetes de 2 nodos (k3s) sobre instancias EC2 de AWS**. El pipeline entra a AWS con **OIDC** (sin llaves guardadas) y la API de Kubernetes no queda expuesta a internet: se abre solo para el runner de GitHub mientras dura el despliegue.

## Por qué k3s sobre EC2 y no EKS

La cuenta AWS del proyecto usa el **plan gratuito** (USD 100 de crédito, 6 meses). Ese plan bloquea Amazon EKS con una *Service Control Policy* (`AccessDeniedException ... explicit deny in a service control policy` al intentar crear el clúster). Pasar a plan de pago habilita EKS, pero expone a cobros en la tarjeta si se agota el crédito.

[k3s](https://k3s.io/) es una distribución de Kubernetes **certificada por la CNCF**: la misma API, los mismos manifiestos y las mismas herramientas (kubectl, Helm, Kustomize). Sobre EC2 queda dentro del plan gratuito, que **nunca genera cobros**: al agotarse el crédito la cuenta se suspende. k3s además incluye lo que el proyecto necesita y que EKS no trae por defecto: controlador de **NetworkPolicy**, **metrics-server** (HPA), almacenamiento persistente (`local-path`) y un balanceador para Services `LoadBalancer` (**ServiceLB**).

## Arquitectura

```mermaid
flowchart LR
  gh["GitHub Actions<br/>job deploy-production<br/>(environment production)"] -- "1. token OIDC" --> sts["AWS STS"]
  sts -- "2. credenciales temporales (1 h)<br/>rol github-actions-productos" --> gh
  gh -- "3. abre 6443 solo para su IP" --> sg
  gh -- "4. kubectl / helm (kubeconfig)" --> srv
  ghcr["GHCR<br/>imagen por digest"] --> srv & agt
  subgraph aws["AWS · us-east-1 · VPC por defecto"]
    sg["Security group productos-k3s<br/>80 abierto · 6443/22 bajo demanda"]
    subgraph srv["EC2 m7i-flex.large · Elastic IP<br/>k3s server (plano de control + nodo)"]
      prod1["API · PostgreSQL"]
      mon["Prometheus, Grafana,<br/>Loki, Alertmanager"]
    end
    subgraph agt["EC2 m7i-flex.large<br/>k3s agent (nodo)"]
      prod2["API"]
    end
  end
  usuario["Cliente"] -- "http://IP-elástica" --> srv
```

| Elemento | Configuración | Motivo |
|----------|---------------|--------|
| Nodos | 2 × `m7i-flex.large` (2 vCPU, 8 GB), Ubuntu 24.04, disco gp3 cifrado de 30 GB | Apta para el plan gratuito. Con el HPA al máximo, la app y el monitoreo piden ≈ 2,5 vCPU: un solo nodo no alcanza. Con 2 nodos las réplicas de la API se reparten (`topologySpreadConstraints`) |
| Plano de control | k3s server en el nodo 1 | Sin costo extra (EKS cobra USD 0,10/h solo por el plano de control) |
| IP pública | Elastic IP en el servidor | No cambia al apagar y encender, así el kubeconfig y la URL siguen siendo válidos |
| Red | Security group: **80** abierto (API del microservicio); **6443** y **22** cerrados salvo acceso temporal | La API de Kubernetes nunca queda abierta a todo internet |
| NetworkPolicy | Controlador incluido en k3s (kube-router) | El clúster aplica las NetworkPolicy del proyecto (la BD solo acepta tráfico de la API y de Prometheus) |
| Exposición | Overlay [`k8s/overlays/nube`](../k8s/overlays/nube): Service `LoadBalancer` atendido por ServiceLB | La API queda en `http://<IP elástica>/`; Grafana y Prometheus **no** se exponen |
| Almacenamiento | StorageClass `local-path` (por defecto en k3s) | PostgreSQL, Prometheus (15 días), Grafana y Loki persisten en el disco del nodo, también al apagar y encender |
| Seguridad de la instancia | IMDSv2 obligatorio, discos cifrados, Traefik desactivado | Menos superficie de ataque |

## Cómo se conecta el pipeline con AWS

```mermaid
sequenceDiagram
  participant J as Job deploy-production
  participant G as GitHub (emisor OIDC)
  participant S as AWS STS
  participant E as EC2
  participant K as k3s
  J->>G: pide un token (permiso id-token: write)
  G-->>J: JWT con sub = repo:OWNER/REPO:environment:production
  J->>S: AssumeRoleWithWebIdentity(rol github-actions-productos)
  S-->>J: credenciales temporales (1 h)
  J->>E: enciende las instancias si están apagadas
  J->>E: abre el puerto 6443 solo para la IP del runner
  J->>K: kubectl / helm con el kubeconfig (secreto KUBE_CONFIG_NUBE)
  J->>E: al terminar (siempre): cierra el puerto 6443
```

| Control | Dónde | Efecto |
|---------|-------|--------|
| Sin llaves de AWS de larga duración | `aws-actions/configure-aws-credentials` con `role-to-assume` | No hay `AWS_ACCESS_KEY_ID` que se pueda filtrar; las credenciales vencen en 1 hora |
| Confianza restringida | Política de confianza del rol | Solo este repositorio y solo el job con `environment: production` (que corre en `main` tras todos los controles) puede asumir el rol. Un fork o una rama de feature no puede |
| Permisos IAM mínimos | Política `operar-k3s` | El rol solo puede encender instancias con la etiqueta `proyecto=productos-devops` y abrir o cerrar reglas en el security group `productos-k3s`. No puede crear, borrar ni leer nada más |
| API de Kubernetes cerrada | Paso *Conectar con el clúster* / *Cerrar acceso al clúster* | El 6443 se abre para una sola IP (`/32`) y se cierra al terminar, aunque el job falle |
| Autenticación en Kubernetes | Certificado de cliente del kubeconfig, guardado como secreto cifrado | Aunque alguien llegue al puerto, sin el certificado no entra |

## Puesta en marcha (una sola vez)

Se hace desde **AWS CloudShell** (ícono `>_` de la consola de AWS), que ya trae `aws`, `kubectl` y `ssh` con la sesión iniciada:

```bash
git clone https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio.git
cd devops-ep1-microservicio
bash scripts/nube/crear-k3s.sh        # 5 a 8 minutos
```

El script ([`scripts/nube/crear-k3s.sh`](../scripts/nube/crear-k3s.sh)):

1. Crea el security group `productos-k3s` en la VPC por defecto (80 abierto; tráfico libre solo entre los nodos).
2. Crea un par de llaves SSH (queda en `~/.ssh` de CloudShell; solo se usa para leer el kubeconfig) y una Elastic IP.
3. Lanza el **servidor** k3s con la Elastic IP incluida en el certificado del API server, y luego el **agente**, que se une al clúster por la red privada.
4. Descarga el kubeconfig, lo apunta a la IP pública y verifica que los 2 nodos estén `Ready`.
5. Registra a GitHub como proveedor OIDC en IAM y crea el rol `github-actions-productos` con sus permisos mínimos.
6. Cierra el acceso temporal de CloudShell a los puertos 22 y 6443 y muestra los valores para GitHub.

Luego, en **GitHub > Settings > Secrets and variables > Actions**:

| Tipo | Nombre | Valor |
|------|--------|-------|
| Secret | `AWS_ROLE_ARN` | `arn:aws:iam::<cuenta>:role/github-actions-productos` (lo imprime el script) |
| Secret | `KUBE_CONFIG_NUBE` | Contenido de `~/kubeconfig-nube.b64` en CloudShell (`cat ~/kubeconfig-nube.b64`); después borrar el archivo |
| Variable | `AWS_REGION` | `us-east-1` |

Pasos opcionales recomendados:

| Ajuste | Para qué |
|--------|----------|
| Paquete público en GHCR | Que los nodos puedan descargar la imagen cuando se recrean pods (por ejemplo, al encender las instancias). Si no, usar el secreto `GHCR_PULL_TOKEN` (token con `read:packages`), porque el `GITHUB_TOKEN` vence al terminar el job |
| `GRAFANA_ADMIN_PASSWORD` | Contraseña fija de Grafana (si no, se genera una aleatoria y queda en el Secret `grafana-admin`) |
| `AUDIT_TOKEN` | Token con permiso *Administration: read* para que la auditoría verifique la protección de ramas (AUD-12) |

## Qué hace el pipeline en cada push a `main`

1. **Seleccionar el clúster de destino**: si están `AWS_ROLE_ARN`, `KUBE_CONFIG_NUBE` y `AWS_REGION`, usa el clúster de AWS y el overlay `nube`; si no, crea un clúster kind efímero y lo indica con un *warning*. Así el pipeline sigue siendo verificable aunque el clúster se elimine.
2. **Autenticar por OIDC**, encender las instancias si están apagadas y abrir el 6443 para la IP del runner.
3. **Instalar o actualizar la observabilidad** con el perfil `nube` (discos persistentes).
4. **Desplegar** la imagen publicada en GHCR **por digest**, con rollback automático si falla el rollout o el humo.
5. **Compuerta de SLO** con Prometheus y Loki (rollback si no se cumple).
6. **Publicar métricas del pipeline** en el Pushgateway: en el clúster persistente se acumulan y Grafana muestra el historial de despliegues.
7. **Verificar la URL pública** (`http://<IP elástica>/health` desde internet) y publicarla en el *Job Summary* y como URL del environment `production`.
8. **Pruebas de orquestación**: balanceo, rolling update sin caída y HPA, sobre infraestructura real.
9. **Cerrar el acceso** al puerto 6443 (siempre, aunque algo falle).

## Operación

Desde CloudShell, en la carpeta del repositorio ([`scripts/nube/operar-k3s.sh`](../scripts/nube/operar-k3s.sh)):

```bash
bash scripts/nube/operar-k3s.sh estado     # instancias, IP pública y nodos
bash scripts/nube/operar-k3s.sh acceso     # abre 22/6443 para tu IP y deja kubectl listo
kubectl -n productos-production get deploy,pods,svc,hpa,pvc
kubectl -n productos-production rollout history deployment/productos-api
bash scripts/nube/operar-k3s.sh cerrar     # revoca el acceso
```

Grafana no se expone a internet. Para verlo desde un equipo propio: copiar el kubeconfig, ejecutar `operar-k3s.sh acceso` desde ese equipo (abre el puerto para su IP) y luego:

```bash
kubectl -n monitoring port-forward svc/grafana 3001:80    # http://localhost:3001
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

## Consumo del crédito y cómo detenerlo

| Recurso | Consumo aproximado (us-east-1) |
|---------|--------------------------------|
| 2 × m7i-flex.large encendidas | ≈ USD 0,19 / hora |
| IPs públicas (Elastic IP + IP del agente) | ≈ USD 0,01 / hora |
| Discos gp3 (2 × 30 GB) | ≈ USD 4,8 / mes (también apagado) |
| **Encendido** | **≈ USD 0,20 / hora (≈ USD 4,8 por día)** |
| **Apagado** | **≈ USD 0,30 por día** (discos + Elastic IP) |

El plan gratuito descuenta todo del crédito de USD 100 y **no cobra a la tarjeta**. Para que el crédito dure, apagar las instancias cuando no se usan. El pipeline las enciende solo en el siguiente push a `main`:

```bash
bash scripts/nube/operar-k3s.sh apagar
bash scripts/nube/operar-k3s.sh encender

# Eliminar todo (instancias, discos, Elastic IP, security group, llaves y rol de GitHub).
# Después borrar en GitHub AWS_ROLE_ARN, KUBE_CONFIG_NUBE y AWS_REGION: el pipeline vuelve a usar kind
bash scripts/nube/eliminar-k3s.sh
```

## Migrar a un Kubernetes administrado

El overlay `nube`, los scripts de despliegue y el stack de observabilidad no dependen de k3s. Para usar EKS (cuenta de pago), GKE o AKS solo cambia el paso *Conectar con el clúster* del job: obtener el kubeconfig con la CLI del proveedor (`aws eks update-kubeconfig`, `gcloud container clusters get-credentials`, `az aks get-credentials`) y, en EKS, instalar metrics-server y una StorageClass por defecto, que no vienen incluidos.

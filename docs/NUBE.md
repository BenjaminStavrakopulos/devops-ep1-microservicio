# Despliegue en la nube (Kubernetes k3s en AWS)

`production` se despliega en un clúster **Kubernetes de 2 nodos (k3s) sobre instancias EC2 de AWS**. El pipeline se conecta directamente a la API de Kubernetes con un **kubeconfig guardado como secreto cifrado** (certificado de cliente) y no usa la API de AWS.

## Por qué k3s sobre EC2 y no EKS

La cuenta AWS del proyecto usa el **plan gratuito** (USD 100 de crédito, 6 meses). Ese plan bloquea Amazon EKS con una *Service Control Policy* (`AccessDeniedException ... explicit deny in a service control policy` al intentar crear el clúster). Pasar a plan de pago habilita EKS, pero expone a cobros en la tarjeta si se agota el crédito.

[k3s](https://k3s.io/) es una distribución de Kubernetes **certificada por la CNCF**: la misma API, los mismos manifiestos y las mismas herramientas (kubectl, Helm, Kustomize). Sobre EC2 queda dentro del plan gratuito, que **nunca genera cobros**: al agotarse el crédito la cuenta se suspende. k3s además incluye lo que el proyecto necesita y que EKS no trae por defecto: controlador de **NetworkPolicy**, **metrics-server** (HPA), almacenamiento persistente (`local-path`) y un balanceador para Services `LoadBalancer` (**ServiceLB**).

## Arquitectura

```mermaid
flowchart LR
  gh["GitHub Actions<br/>job deploy-production"] -- "kubectl / helm<br/>certificado de cliente (KUBE_CONFIG_NUBE)" --> srv
  ghcr["GHCR<br/>imagen por digest"] --> srv & agt
  subgraph aws["AWS · us-east-1 · VPC por defecto"]
    sg["Security group productos-k3s<br/>80 y 6443 abiertos · 22 bajo demanda"]
    subgraph srv["EC2 m7i-flex.large · Elastic IP<br/>k3s server (plano de control + nodo)"]
      prod1["API · PostgreSQL<br/>+ sidecars Istio"]
      mon["Prometheus, Grafana,<br/>Loki, Alertmanager, istiod"]
    end
    subgraph agt["EC2 m7i-flex.large<br/>k3s agent (nodo)"]
      prod2["API + sidecar Istio"]
    end
  end
  usuario["Cliente"] -- "http://IP-elástica" --> srv
```

| Elemento | Configuración | Motivo |
|----------|---------------|--------|
| Nodos | 2 × `m7i-flex.large` (2 vCPU, 8 GB), Ubuntu 24.04, disco gp3 cifrado de 30 GB | Apta para el plan gratuito. Con el HPA al máximo, la app y el monitoreo piden ≈ 2,5 vCPU: un solo nodo no alcanza. Con 2 nodos las réplicas de la API se reparten (`topologySpreadConstraints`) |
| Plano de control | k3s server en el nodo 1 | Sin costo extra (EKS cobra USD 0,10/h solo por el plano de control) |
| IP pública | Elastic IP en el servidor | No cambia al apagar y encender, así el kubeconfig y la URL siguen siendo válidos |
| Red | Security group: **80** (API del microservicio) y **6443** (API de Kubernetes) abiertos; **22** cerrado salvo acceso temporal | El 6443 está protegido por TLS y certificado de cliente (ver abajo) |
| NetworkPolicy | Controlador incluido en k3s (kube-router) | El clúster aplica las NetworkPolicy del proyecto (la BD solo acepta tráfico de la API y de Prometheus) |
| Exposición | Overlay [`k8s/overlays/nube`](../k8s/overlays/nube): Service `LoadBalancer` atendido por ServiceLB | La API queda en `http://<IP elástica>/`; Grafana y Prometheus **no** se exponen |
| Almacenamiento | StorageClass `local-path` (por defecto en k3s) | PostgreSQL, Prometheus (15 días), Grafana y Loki persisten en el disco del nodo, también al apagar y encender |
| Seguridad de la instancia | IMDSv2 obligatorio, discos cifrados, Traefik desactivado | Menos superficie de ataque |
| Monitoreo de los nodos | Agente de **CloudWatch** con rol IAM propio (ver [Monitoreo con AWS CloudWatch](#monitoreo-con-aws-cloudwatch)) | Métricas, logs, alarmas y dashboard de la infraestructura desde fuera del clúster |

## Cómo se conecta el pipeline con el clúster

El job `deploy-production` decodifica el secreto `KUBE_CONFIG_NUBE` y usa `kubectl` y `helm` contra `https://<IP elástica>:6443`. No llama a la API de AWS.

| Control | Dónde | Efecto |
|---------|-------|--------|
| Autenticación | Certificado de cliente del kubeconfig, guardado como secreto cifrado de GitHub | Sin el certificado no se puede usar la API: k3s no acepta conexiones anónimas |
| Cifrado y verificación del servidor | TLS con la CA del clúster; el certificado del API server incluye la IP elástica (`--tls-san`) | `kubectl` verifica que habla con el clúster correcto (sin `insecure-skip-tls-verify`) |
| Solo production | El secreto solo se usa en el job `deploy-production`, que corre en `main` tras todos los controles | Los PRs desde forks no reciben secretos |
| Si el clúster está apagado | Paso *Conectar con el clúster* | El job falla con un mensaje que indica encenderlo (`operar-k3s.sh encender`) |

### Por qué no se usa OIDC con AWS

La primera versión (1.4.0) usaba **OIDC**: el job asumía un rol IAM sin llaves, encendía las instancias y abría el 6443 solo para la IP del runner. La autenticación funcionó, pero el plan gratuito de AWS también bloquea con su *Service Control Policy* las llamadas a EC2 desde roles federados (`ec2:DescribeSecurityGroups ... explicit deny in a service control policy`). Por eso, desde la 1.4.1 el pipeline solo habla con Kubernetes y el 6443 queda abierto, protegido por el certificado de cliente, como el *endpoint* público de un Kubernetes administrado.

## Puesta en marcha (una sola vez)

Se hace desde **AWS CloudShell** (ícono `>_` de la consola de AWS), que ya trae `aws`, `kubectl` y `ssh` con la sesión iniciada:

```bash
git clone https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio.git
cd devops-ep1-microservicio
bash scripts/nube/crear-k3s.sh        # 5 a 8 minutos
```

El script ([`scripts/nube/crear-k3s.sh`](../scripts/nube/crear-k3s.sh)):

1. Crea el security group `productos-k3s` en la VPC por defecto (80 y 6443 abiertos; tráfico libre solo entre los nodos).
2. Crea un par de llaves SSH (queda en `~/.ssh` de CloudShell; solo se usa para leer el kubeconfig) y una Elastic IP.
3. Lanza el **servidor** k3s con la Elastic IP incluida en el certificado del API server, y luego el **agente**, que se une al clúster por la red privada.
4. Descarga el kubeconfig, lo apunta a la IP pública y verifica que los 2 nodos estén `Ready`.
5. Cierra el acceso SSH temporal y deja el kubeconfig codificado en `~/kubeconfig-nube.b64`.

Luego, en **GitHub > Settings > Secrets and variables > Actions**, pestaña *Secrets*:

| Nombre | Valor |
|--------|-------|
| `KUBE_CONFIG_NUBE` | Contenido de `~/kubeconfig-nube.b64` en CloudShell (`cat ~/kubeconfig-nube.b64`); después borrar el archivo |

Pasos opcionales recomendados:

| Ajuste | Para qué |
|--------|----------|
| Paquete público en GHCR | Que los nodos puedan descargar la imagen cuando se recrean pods (por ejemplo, al encender las instancias). Si no, usar el secreto `GHCR_PULL_TOKEN` (token con `read:packages`), porque el `GITHUB_TOKEN` vence al terminar el job |
| `GRAFANA_ADMIN_PASSWORD` | Contraseña fija de Grafana (si no, se genera una aleatoria y queda en el Secret `grafana-admin`) |
| `AUDIT_TOKEN` | Token con permiso *Administration: read* para que la auditoría verifique la protección de ramas (AUD-12) |

## Qué hace el pipeline en cada push a `main`

1. **Seleccionar el clúster de destino**: si está `KUBE_CONFIG_NUBE`, usa el clúster de AWS y el overlay `nube`; si no, crea un clúster kind efímero y lo indica con un *warning*. Así el pipeline sigue siendo verificable aunque el clúster se elimine.
2. **Conectar** con el kubeconfig y esperar los 2 nodos `Ready` (si las instancias están apagadas, falla con un mensaje claro).
3. **Instalar o actualizar la observabilidad** con el perfil `nube` (discos persistentes) y la **malla Istio** con el perfil `k3s` ([ISTIO.md](ISTIO.md)).
4. **Desplegar** la imagen publicada en GHCR **por digest**, con rollback automático si falla el rollout o el humo.
5. **Compuerta de SLO** con Prometheus y Loki (rollback si no se cumple).
6. **Publicar métricas del pipeline** en el Pushgateway: en el clúster persistente se acumulan y Grafana muestra el historial de despliegues.
7. **Verificar la URL pública** (`http://<IP elástica>/health` desde internet) y publicarla en el *Job Summary* y como URL del environment `production`.
8. **Pruebas de orquestación**: balanceo, rolling update sin caída y HPA, sobre infraestructura real.

## Operación

Desde CloudShell, en la carpeta del repositorio ([`scripts/nube/operar-k3s.sh`](../scripts/nube/operar-k3s.sh)):

```bash
bash scripts/nube/operar-k3s.sh estado     # instancias, IP pública y nodos
bash scripts/nube/operar-k3s.sh acceso     # deja kubectl listo
kubectl -n productos-production get deploy,pods,svc,hpa,pvc
kubectl -n productos-production rollout history deployment/productos-api
```

Grafana no se expone a internet. Para verlo desde un equipo propio con `kubectl` y el kubeconfig:

```bash
kubectl -n monitoring port-forward svc/grafana 3001:80    # http://localhost:3001
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

## Monitoreo con AWS CloudWatch

Además del stack que corre dentro del clúster (Prometheus, Grafana, Loki), los nodos EC2 de production envían métricas y logs a **Amazon CloudWatch**. Se configura una vez desde CloudShell, con las instancias encendidas:

```bash
bash scripts/nube/cloudwatch-k3s.sh instalar
# Opcional: recibir las alarmas por correo (hay que confirmar la suscripción en el correo de AWS)
ALERTA_EMAIL=correo@dominio.cl bash scripts/nube/cloudwatch-k3s.sh instalar

bash scripts/nube/cloudwatch-k3s.sh estado     # alarmas, métricas recibidas y logs
bash scripts/nube/cloudwatch-k3s.sh eliminar   # quita CloudWatch; el clúster sigue igual
```

El script ([`scripts/nube/cloudwatch-k3s.sh`](../scripts/nube/cloudwatch-k3s.sh)) es idempotente y crea:

| Elemento | Configuración |
|----------|---------------|
| Permisos | Rol IAM y perfil de instancia `productos-k3s-cloudwatch` con la política administrada `CloudWatchAgentServerPolicy`, asociado a los 2 nodos. Sin llaves de acceso: el agente obtiene credenciales temporales del IMDSv2, limitado a **1 salto** para que los pods del clúster no puedan usar el rol |
| Agente | **CloudWatch Agent** (paquete oficial de AWS) en cada nodo, con la configuración versionada en [`scripts/nube/cloudwatch-agente.json`](../scripts/nube/cloudwatch-agente.json). Queda habilitado al arranque, por lo que sigue funcionando después de `operar-k3s.sh apagar/encender` |
| Métricas | De EC2 sin agente: `CPUUtilization`, `NetworkIn/Out`, `StatusCheckFailed`. Del agente, cada 60 s: memoria (`mem_used_percent`) y disco raíz (`disk_used_percent`) por nodo |
| Logs | Los logs JSON de los contenedores del namespace `productos-production` llegan al log group `/productos-devops/productos-production` (un stream por nodo, retención de **7 días**) |
| Métrica desde los logs | Un *metric filter* suma 1 a `ProductosDevops/ErroresAPI` por cada línea con `"level":"error"` (errores 5xx y fallos no controlados). El patrón se prueba contra una línea de error y una de info antes de crearlo |
| Alarmas (7) | Por nodo: CPU > 80 % y memoria > 85 % durante 10 min, y status check fallido. Global: ≥ 5 errores de la API en 5 min. Con `ALERTA_EMAIL` se notifican por correo (SNS) |
| Dashboard | `productos-k3s`: estado de las alarmas, CPU, memoria, disco, red y status checks por nodo, errores de la API y dos consultas de **Logs Insights** (peticiones por código de estado y últimos errores) |

Qué mira cada lado:

| | Prometheus + Grafana + Loki | CloudWatch |
|---|---|---|
| Dónde corre | Dentro del clúster (staging y production) | Servicio de AWS, fuera del clúster (solo production) |
| Qué observa | La aplicación y Kubernetes: peticiones, latencia, errores, réplicas, HPA, base de datos | Las máquinas EC2: CPU, memoria, disco, red, status checks; y una copia de los logs de la API |
| Lo usa el pipeline | Sí: compuerta de SLO y métricas del CI/CD | No: el pipeline no tiene credenciales de AWS (ver [Por qué no se usa OIDC con AWS](#por-qué-no-se-usa-oidc-con-aws)); los logs de cada despliegue sí llegan a CloudWatch a través del agente |

Consultas útiles en **CloudWatch > Logs Insights** (log group `/productos-devops/productos-production`):

```text
# Peticiones por código de estado
parse @message /"status":(?<status>[0-9]+)/ | filter ispresent(status) | stats count(*) by status

# Seguir una petición por su X-Request-Id
filter @message like /"requestId":"<id>"/ | fields @timestamp, @logStream, @message
```

Costo: queda dentro de la capa gratuita permanente de CloudWatch (5 de 10 métricas personalizadas, 7 de 10 alarmas, 1 de 3 dashboards y pocos MB de los 5 GB de logs al mes). `eliminar-k3s.sh` también borra todo lo de CloudWatch.

## Consumo del crédito y cómo detenerlo

| Recurso | Consumo aproximado (us-east-1) |
|---------|--------------------------------|
| 2 × m7i-flex.large encendidas | ≈ USD 0,19 / hora |
| IPs públicas (Elastic IP + IP del agente) | ≈ USD 0,01 / hora |
| Discos gp3 (2 × 30 GB) | ≈ USD 4,8 / mes (también apagado) |
| CloudWatch (métricas, alarmas, dashboard, logs) | USD 0 dentro de la capa gratuita |
| **Encendido** | **≈ USD 0,20 / hora (≈ USD 4,8 por día)** |
| **Apagado** | **≈ USD 0,30 por día** (discos + Elastic IP) |

El plan gratuito descuenta todo del crédito de USD 100 y **no cobra a la tarjeta**. Para que el crédito dure, apagar las instancias cuando no se usan y **encenderlas antes de mergear a `main`**:

```bash
bash scripts/nube/operar-k3s.sh apagar
bash scripts/nube/operar-k3s.sh encender

# Eliminar todo (instancias, discos, Elastic IP, security group, llaves y CloudWatch).
# Después borrar en GitHub el secreto KUBE_CONFIG_NUBE: el pipeline vuelve a usar kind
bash scripts/nube/eliminar-k3s.sh
```

## Migrar a un Kubernetes administrado

El overlay `nube`, los scripts de despliegue y el stack de observabilidad no dependen de k3s. Para usar EKS (cuenta de pago), GKE o AKS solo cambia el paso *Conectar con el clúster* del job: obtener el kubeconfig con la CLI del proveedor (`aws eks update-kubeconfig`, `gcloud container clusters get-credentials`, `az aks get-credentials`) y, en EKS, instalar metrics-server y una StorageClass por defecto, que no vienen incluidos.

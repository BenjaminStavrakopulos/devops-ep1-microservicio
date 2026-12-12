# Monitoreo, observabilidad y dashboards

Este documento explica cómo se monitorea `productos-service`: qué se mide, con qué herramientas, cómo se integra con el pipeline CI/CD y, sobre todo, **qué decisión técnica se toma con cada métrica**.

## Contenido

- [Arquitectura de observabilidad](#arquitectura-de-observabilidad)
- [Los tres pilares: métricas, logs y trazabilidad](#los-tres-pilares-métricas-logs-y-trazabilidad)
- [Despliegue automatizado del monitoreo](#despliegue-automatizado-del-monitoreo)
- [Dashboards](#dashboards)
- [Integración con el pipeline CI/CD](#integración-con-el-pipeline-cicd)
- [Alertas y decisiones](#alertas-y-decisiones)
- [Cómo tomar decisiones con las métricas](#cómo-tomar-decisiones-con-las-métricas)
- [Cómo verlo en vivo](#cómo-verlo-en-vivo)

## Arquitectura de observabilidad

```mermaid
flowchart LR
  subgraph app["Namespace productos-&lt;entorno&gt;"]
    api["productos-api x N<br/>/metrics + logs JSON"]
    db["productos-db<br/>+ postgres-exporter"]
    cfg["ServiceMonitor<br/>PrometheusRule<br/>Dashboard (ConfigMap)"]
  end
  subgraph mon["Namespace monitoring"]
    prom["Prometheus"]
    am["Alertmanager"]
    graf["Grafana"]
    loki["Loki"]
    alloy["Grafana Alloy"]
    pg["Pushgateway"]
    ksm["kube-state-metrics<br/>node-exporter"]
  end
  ci["Pipeline CI/CD<br/>(GitHub Actions)"]
  pages["Dashboard histórico<br/>(GitHub Pages)"]

  api -- "scrape 15 s" --> prom
  db -- "scrape 30 s" --> prom
  ksm --> prom
  cfg -. "descubre" .-> prom
  cfg -. "carga" .-> graf
  api -- "stdout" --> alloy --> loki
  prom --> am
  prom --> graf
  loki --> graf
  ci -- "cobertura, tiempo de despliegue,<br/>vulnerabilidades" --> pg --> prom
  ci -- "consulta SLO (API)" --> prom
  ci -- "historial por despliegue" --> pages
```

| Herramienta | Versión (chart) | Rol |
|-------------|-----------------|-----|
| **Prometheus** (kube-prometheus-stack) | 94.2.0 | Recolecta y almacena métricas; evalúa las reglas de alerta |
| **Alertmanager** | incluido | Agrupa y enruta las alertas (receptor `productos`) |
| **Grafana** | incluido | Dashboards de métricas y logs; datasources Prometheus, Alertmanager y Loki |
| **kube-state-metrics / node-exporter** | incluidos | Estado de los objetos de Kubernetes (réplicas, HPA, reinicios) y recursos de los nodos |
| **Loki** | 21.6.4 | Almacena los logs y permite consultarlos con LogQL |
| **Grafana Alloy** | 1.16.0 | Agente que lee los logs de los pods y los envía a Loki |
| **Istio** (sidecars Envoy) | 1.32.1 | Métricas de red entre servicios (`istio_requests_total`, latencia, TCP, mTLS) con un PodMonitor, log de acceso de Envoy y dashboard propio. Ver [ISTIO.md](ISTIO.md) |
| **Pushgateway** | 3.11.2 | Recibe las métricas que genera el pipeline (no son de un proceso de larga duración) |
| **postgres-exporter** | v0.21.1 | Sidecar que expone las métricas de PostgreSQL |
| **AWS CloudWatch** (solo production) | CloudWatch Agent | Métricas de los nodos EC2 (CPU, memoria, disco, red, status checks), copia de los logs de la API, métrica de errores, alarmas y dashboard. Ver [NUBE.md](NUBE.md#monitoreo-con-aws-cloudwatch) |

El stack de Prometheus, Grafana y Loki es **software libre y se ejecuta dentro del clúster**: no depende de un proveedor de nube específico (funciona igual en kind, k3s, EKS, GKE o AKS) ni tiene costo de licencias. En production, **AWS CloudWatch** observa además los nodos EC2 desde fuera del clúster ([NUBE.md](NUBE.md#monitoreo-con-aws-cloudwatch)).

## Los tres pilares: métricas, logs y trazabilidad

### Métricas (`GET /metrics`)

El microservicio está instrumentado con [`prom-client`](https://github.com/siimon/prom-client) ([`src/observabilidad/metricas.js`](../src/observabilidad/metricas.js)):

| Métrica | Tipo | Qué responde |
|---------|------|--------------|
| `http_requests_total{method,route,status_code}` | counter | ¿Cuánto tráfico hay y cuántas peticiones fallan? (*Rate* y *Errors*) |
| `http_request_duration_seconds{method,route,status_code}` | histogram | ¿Qué tan rápido responde? Percentiles p50/p95/p99 (*Duration*) |
| `http_requests_in_flight` | gauge | ¿Se están acumulando peticiones? (saturación) |
| `productos_errores_total{tipo}` | counter | Errores por tipo: `interno`, `json_invalido`, `cuerpo_muy_grande` |
| `productos_app_info{version,commit}` | gauge | Qué versión y commit ejecuta cada réplica (relaciona métricas con despliegues) |
| `process_cpu_seconds_total`, `process_resident_memory_bytes`, `nodejs_heap_*`, `nodejs_eventloop_lag_*`, `nodejs_gc_*` | varios | Uso de CPU y memoria del proceso, *event loop lag* y recolección de basura |

La etiqueta `route` usa el **patrón** de la ruta (`/api/productos/:id`) y no la URL real, para que la cantidad de series no crezca con cada id (cardinalidad acotada). Las rutas inexistentes se agrupan en `no_encontrada`.

`/metrics` solo es accesible dentro del clúster: el balanceador Nginx de Docker Compose responde 404, y la prueba e2e de cada PR lo verifica.

Además, sin modificar el código:

- **kube-state-metrics**: réplicas disponibles, réplicas del HPA, reinicios de contenedores y límites de recursos.
- **cAdvisor (kubelet)**: CPU y memoria real de cada contenedor (`container_cpu_usage_seconds_total`, `container_memory_working_set_bytes`).
- **postgres-exporter**: `pg_up`, conexiones, transacciones y tamaño de la base de datos.

### Logs estructurados (Loki)

[`src/observabilidad/logger.js`](../src/observabilidad/logger.js) escribe **una línea JSON por evento**:

```json
{"timestamp":"2026-11-28T10:15:02.114Z","level":"info","msg":"petición atendida","servicio":"productos-service",
 "version":"1.3.0","commit":"f76da9d…","requestId":"3f1c…","method":"GET","path":"/api/productos/1",
 "route":"/api/productos/:id","status":200,"duracionMs":2.41}
```

- Las respuestas 5xx se registran con `level: "error"`, y los errores no controlados incluyen tipo, mensaje y *stack*.
- Las sondas del orquestador (`/health`, `/ready`, `/metrics`) se registran en nivel `debug` para no llenar los logs de ruido.
- **Grafana Alloy** lee los logs de los pods a través de la API de Kubernetes, convierte `level` en etiqueta y guarda `requestId` y `status` como metadatos. Así, en Grafana se puede consultar, por ejemplo:
  - `{namespace="productos-production", app="productos-api", level="error"}`: solo los errores.
  - `{app="productos-api"} | json | duracionMs > 200`: peticiones lentas.
  - `{app="productos-api"} | json | requestId="3f1c…"`: el recorrido completo de una petición.

La auditoría del pipeline (control `AUD-08`) rechaza cualquier `console.log` en `src/`, así todos los logs quedan estructurados.

### Trazabilidad de una petición y de un despliegue

- **Petición:** cada respuesta incluye la cabecera `X-Request-Id`. Si el cliente (o Nginx) ya trae una, se respeta; si no, se genera un UUID. El mismo id aparece en el log, así un reclamo de un usuario se puede ubicar en Loki y saber qué réplica lo atendió.
- **Despliegue:** `productos_app_info{version,commit}` en Prometheus, las anotaciones `productos.devops/commit` y `productos.devops/pipeline` en los objetos de Kubernetes y los labels OCI de la imagen permiten ir de un pico en un gráfico → al commit → al PR → a la ejecución del pipeline que lo desplegó. El dashboard de Grafana marca cada despliegue como **anotación** sobre los gráficos.

## Despliegue automatizado del monitoreo

Nada del monitoreo se configura a mano. Está declarado en el repositorio y lo aplica el pipeline en cada despliegue:

| Qué | Dónde | Cómo llega al clúster |
|-----|-------|-----------------------|
| Stack de observabilidad | [`k8s/monitoring/values-*.yaml`](../k8s/monitoring) | `scripts/instalar-monitoreo.sh` (`helm upgrade --install`, idempotente, versiones fijadas) |
| Objetivos de scraping | [`k8s/base/servicemonitor.yaml`](../k8s/base/servicemonitor.yaml) | Con la app (Kustomize); el Prometheus Operator los detecta solo |
| Indicadores y alertas | [`k8s/base/prometheusrule.yaml`](../k8s/base/prometheusrule.yaml) | Con la app (Kustomize) |
| Dashboard de Grafana | [`k8s/base/dashboards/productos-service.json`](../k8s/base/dashboards/productos-service.json) | ConfigMap generado por Kustomize con la etiqueta `grafana_dashboard: "1"`; el sidecar de Grafana lo carga solo |
| Métricas de PostgreSQL | Sidecar en [`k8s/base/postgres.yaml`](../k8s/base/postgres.yaml) | Con la app |
| Acceso de Prometheus a la BD | NetworkPolicy `permitir-metricas-db-desde-monitoreo` | Con la app: solo el namespace `monitoring` llega al puerto 9187 |

Como la configuración de monitoreo vive **junto a la app**, un PR que agregue un endpoint puede agregar en el mismo cambio su alerta y su panel, y ambos pasan por la misma revisión. La política OPA `OBS-01/02/03` **impide desplegar** un Deployment o StatefulSet sin ServiceMonitor, sin reglas de alerta o sin dashboard.

En el clúster de la nube (perfil `nube`), Prometheus y Grafana usan **discos persistentes** ([`values-nube.yaml`](../k8s/monitoring/values-nube.yaml)), así el historial sobrevive a reinicios y se acumula entre despliegues. En kind (staging), el clúster es efímero: la evidencia se guarda como artefacto de la ejecución.

## Dashboards

Hay **dos dashboards complementarios**:

### 1. Grafana: estado en tiempo real (`productos-service: observabilidad y CI/CD`)

Selector de **entorno** (staging / production) y de **nivel de log**. Se actualiza cada 30 s.

| Fila | Paneles |
|------|---------|
| **Disponibilidad y tráfico** | Disponibilidad (% de réplicas que responden), réplicas disponibles, peticiones/s, % de errores 5xx, latencia p95, estado de PostgreSQL; peticiones por código, latencia p50/p95/p99, **errores registrados por tipo**, peticiones por ruta |
| **Recursos** | **CPU por pod**, **memoria por pod**, réplicas del HPA (actuales / deseadas / máximo), heap de Node.js, *event loop lag*, reinicios |
| **Pipeline CI/CD** | **Cobertura** de líneas y ramas, pruebas aprobadas, **tiempo de despliegue**, lead time, vulnerabilidades HIGH/CRITICAL de la imagen; historial de tiempos y de cobertura; versión que ejecuta cada réplica; último pipeline que desplegó |
| **Logs y alertas** | Líneas de log por nivel, alertas activas del servicio y visor de logs (Loki) |

Los umbrales de color de cada indicador son los mismos SLO que usa la compuerta del pipeline (verde / amarillo / rojo).

### 2. GitHub Pages: historial de despliegues

**URL:** https://benjaminstavrakopulos.github.io/devops-ep1-microservicio/

Lo publica el job `dashboard-metricas` después de cada despliegue a staging o production, **incluso cuando la compuerta de SLO rechaza el despliegue** (queda registrado como fallo). Muestra, por despliegue:

- **Tiempo de despliegue** y **lead time** (commit → desplegado).
- **Cobertura de pruebas** (líneas, ramas, funciones).
- **Errores registrados** (tasa de 5xx) y **latencia p95** bajo tráfico.
- **Uso de CPU y memoria** de la API.
- **Vulnerabilidades** de la imagen por severidad.
- **Tasa de fallos de cambio**: porcentaje de despliegues rechazados por la compuerta.

El historial no se guarda en el repositorio (no genera commits): el job descarga el `historial.json` publicado, le agrega los despliegues nuevos y vuelve a publicar el sitio.

## Integración con el pipeline CI/CD

```mermaid
flowchart LR
  tests["Lint + tests<br/>cobertura → resumen.json"] --> build["Build + Trivy<br/>conteo de vulnerabilidades"]
  pol["Políticas OPA<br/>OBS-01/02/03"] --> build
  build --> inst["Instalar / actualizar<br/>stack de observabilidad"]
  inst --> deploy["Desplegar app<br/>+ ServiceMonitor, reglas, dashboard"]
  deploy --> slo{"Compuerta de SLO<br/>Prometheus + Loki"}
  slo -- "no cumple" --> rb["Rollback +<br/>pipeline detenido"]
  slo -- "cumple" --> push["Métricas del pipeline<br/>→ Pushgateway"]
  push --> orq["Pruebas de orquestación"] --> evid["Evidencia del monitoreo<br/>(artefacto)"]
  evid --> pages["Dashboard histórico<br/>(GitHub Pages)"]
  rb --> pages
```

1. **Lint y tests** generan `coverage/resumen.json` (pruebas aprobadas/fallidas y cobertura) con [`scripts/resumen-pruebas.sh`](../scripts/resumen-pruebas.sh).
2. **Build de imagen** cuenta las vulnerabilidades de Trivy por severidad y las expone como *outputs* del job.
3. **Políticas de cumplimiento** exigen que lo que se despliega sea observable (ver [CUMPLIMIENTO.md](CUMPLIMIENTO.md)).
4. **Deploy**: [`scripts/instalar-monitoreo.sh`](../scripts/instalar-monitoreo.sh) instala o actualiza el stack y luego se despliega la app con su configuración de monitoreo.
5. **Compuerta de SLO** ([`scripts/verificar-slo.sh`](../scripts/verificar-slo.sh)): genera 60 s de tráfico real desde un pod del clúster y consulta Prometheus y Loki. Verifica que:
   - Prometheus lee **todas** las réplicas (`up == 1`) y la base de datos (`pg_up == 1`),
   - la tasa de errores 5xx es **< 1%** y la latencia p95 es **< 500 ms**,
   - las reglas de alerta están cargadas y no hay alertas críticas disparadas,
   - Loki recibió logs del servicio (el pipeline de logs funciona de punta a punta).

   Si algo no se cumple, **revierte el despliegue** (`kubectl rollout undo`) y el job falla: la versión no se promueve.
6. **Métricas del pipeline** ([`scripts/publicar-metricas-cicd.sh`](../scripts/publicar-metricas-cicd.sh)): envía al Pushgateway la cobertura, las pruebas, las vulnerabilidades, el **tiempo de despliegue** y el **lead time**. Grafana las muestra junto a las métricas de ejecución.
7. **Evidencia** ([`scripts/evidencia-monitoreo.sh`](../scripts/evidencia-monitoreo.sh)): guarda como artefacto los *targets* de Prometheus, el estado de las reglas, los datasources y el dashboard cargados en Grafana, y una muestra de logs de Loki. El *Job Summary* de cada ejecución resume todo.
8. **Dashboard histórico** en GitHub Pages.

## Alertas y decisiones

Reglas en [`k8s/base/prometheusrule.yaml`](../k8s/base/prometheusrule.yaml). Cada alerta lleva una anotación `decision` con la acción técnica esperada:

| Alerta | Condición | Severidad | Decisión técnica |
|--------|-----------|-----------|------------------|
| `ProductosApiCaida` | Ninguna réplica responde durante 1 min | critical | Revisar el último despliegue (`rollout history`) y hacer rollback si coincide; revisar eventos y logs |
| `ProductosReplicasNoDisponibles` | Menos del 100% de las réplicas responde durante 5 min | warning | Capacidad reducida: revisar reinicios (OOMKilled, sondas) antes de perder el servicio |
| `ProductosTasaErroresAlta` | > 5% de respuestas 5xx durante 5 min | critical | **Congelar despliegues**; si empezó tras un despliegue, rollback. Causa en Loki con `{level="error"}` |
| `ProductosLatenciaAlta` | p95 > 500 ms durante 10 min | warning | Si la CPU está en el límite, subir `maxReplicas` o `requests`; si no, revisar las consultas a la BD |
| `ProductosErroresInternos` | > 5 errores internos en 10 min | warning | Error de código: abrir un issue con el `requestId` de los logs y priorizar el fix |
| `ProductosMemoriaCercaDelLimite` | > 90% del límite de memoria durante 10 min | warning | Riesgo de OOMKilled: revisar el heap en el dashboard o ajustar `limits.memory` |
| `ProductosReiniciosFrecuentes` | > 2 reinicios en 15 min | warning | `kubectl describe pod` y logs `--previous` |
| `ProductosHpaEnElMaximo` | HPA en el máximo durante 15 min | warning | La demanda supera la capacidad planificada: subir `maxReplicas` o nodos |
| `ProductosBaseDatosCaida` | `pg_up == 0` durante 1 min | critical | Las réplicas salen del Service (readiness); revisar `productos-db-0` y su volumen |

Además, kube-prometheus-stack trae sus reglas por defecto para el clúster (nodos, kubelet, PVC llenos, pods en *CrashLoopBackOff*, etc.).

Las alertas con la etiqueta `servicio="productos-service"` llegan al receptor `productos` de Alertmanager. Para recibirlas en Slack, Teams o por correo basta con agregar el *webhook* en [`values-kube-prometheus-stack.yaml`](../k8s/monitoring/values-kube-prometheus-stack.yaml).

## Cómo tomar decisiones con las métricas

| Pregunta | Métrica / panel | Umbral | Decisión |
|----------|-----------------|--------|----------|
| ¿Promovemos esta versión? | Compuerta de SLO: errores 5xx, p95, disponibilidad | < 1%, < 500 ms, 100% | Automática: si no cumple, rollback y el pipeline se detiene |
| ¿El último despliegue empeoró el servicio? | Anotaciones de despliegue sobre los gráficos de errores y latencia + versión por réplica | Cambio de tendencia justo después de la anotación | Rollback a la revisión anterior (`kubectl rollout undo`) y fix en un PR |
| ¿Están bien dimensionados `requests`/`limits`? | CPU y memoria por pod vs. request/limit | CPU sostenida > 70% del request → el HPA escala; memoria > 90% del límite → alerta | Ajustar `resources` en el overlay del entorno (ver *Decisiones técnicas* del README) |
| ¿Alcanza la capacidad del HPA? | Réplicas del HPA (actuales vs. máximo) | En el máximo > 15 min | Subir `maxReplicas` o agregar nodos |
| ¿Hay una fuga de memoria? | Heap de Node.js por pod | Crece sin bajar entre ciclos de GC | Investigar con perfiles; mientras, reinicios programados no son solución |
| ¿El pipeline se está volviendo lento? | Tiempo de despliegue y lead time (Grafana y GitHub Pages) | Tendencia creciente | Revisar qué etapa creció (Job Summary) y paralelizar o cachear |
| ¿Está bajando la calidad? | Historial de cobertura | Acercándose al umbral 90/85/90 | Exigir pruebas en los PRs que tocan el área sin cobertura antes de que el pipeline los bloquee |
| ¿Estamos acumulando deuda de seguridad? | Vulnerabilidades por severidad | HIGH/CRITICAL > 0 (sin parche, por eso no bloqueó) | Seguir el parche del proveedor; Dependabot propone la actualización de la imagen base |
| ¿Qué tan seguido falla un cambio? | Tasa de fallos de cambio (GitHub Pages) | > 15% (referencia DORA) | Reforzar las pruebas de integración o el tamaño de los PRs |
| ¿Un error de un cliente es real? | Logs de Loki filtrados por `requestId` | — | Ubicar la réplica, la versión y el error exacto |

## Cómo verlo en vivo

### En el clúster de la nube (production)

```bash
# Requiere acceso al clúster: bash scripts/nube/operar-k3s.sh acceso (ver docs/NUBE.md)
# Grafana (usuario admin; contraseña en el Secret grafana-admin)
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
kubectl -n monitoring port-forward svc/grafana 3001:80          # http://localhost:3001 → Dashboards → productos-service

# Prometheus y Alertmanager
kubectl -n monitoring port-forward svc/monitoreo-prometheus 9090:9090     # http://localhost:9090/targets, /alerts
kubectl -n monitoring port-forward svc/monitoreo-alertmanager 9093:9093   # http://localhost:9093
```

Grafana no se expone a internet a propósito: el acceso es por `port-forward` con las credenciales del clúster.

### En una ejecución del pipeline (staging, clúster efímero)

En la ejecución, abrir el *Job Summary* de **Deploy a staging**: tabla de SLO, métricas del pipeline, evidencia del monitoreo y estado del clúster. El artefacto **metricas-staging** incluye los JSON de *targets*, reglas, dashboard y muestra de logs.

### Localmente con kind

```bash
kind create cluster --name productos --config k8s/kind-config.yaml
bash scripts/instalar-monitoreo.sh
docker build -t productos-service:local . && kind load docker-image productos-service:local --name productos
OVERLAY=staging IMAGE=productos-service:local bash scripts/desplegar-k8s.sh
OVERLAY=staging bash scripts/verificar-slo.sh
kubectl -n monitoring port-forward svc/grafana 3001:80
```

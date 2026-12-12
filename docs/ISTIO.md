# Malla de servicios con Istio

Los pods de `productos-service` (API y PostgreSQL) corren dentro de una **malla de servicios Istio**. Cada pod lleva un sidecar **Envoy** que intercepta su tráfico de red: lo cifra con **mTLS**, aplica políticas de autorización y de tráfico (reintentos, timeouts, *circuit breaker*) y **mide** cada petición entre servicios. Istio se instala y se verifica automáticamente en cada despliegue de staging (kind) y de production (k3s en AWS).

## Contenido

- [Arquitectura](#arquitectura)
- [Instalación automatizada en el pipeline](#instalación-automatizada-en-el-pipeline)
- [Redes: seguridad y gestión del tráfico](#redes-seguridad-y-gestión-del-tráfico)
- [Métricas de la malla](#métricas-de-la-malla)
- [Verificación en la compuerta de SLO](#verificación-en-la-compuerta-de-slo)
- [Políticas de cumplimiento](#políticas-de-cumplimiento)
- [Cómo verlo en vivo](#cómo-verlo-en-vivo)

## Arquitectura

```mermaid
flowchart LR
  subgraph istio["Namespace istio-system"]
    istiod["istiod<br/>certificados mTLS<br/>configuración de Envoy"]
    cni["istio-cni<br/>(DaemonSet, 1 por nodo)"]
  end
  subgraph app["Namespace productos-&lt;entorno&gt; · istio-injection=enabled"]
    cliente["Pods cliente<br/>(pruebas, tráfico SLO)<br/>+ Envoy"]
    api["productos-api x N<br/>+ Envoy"]
    db["productos-db<br/>+ Envoy"]
  end
  subgraph mon["Namespace monitoring"]
    prom["Prometheus"]
    graf["Grafana"]
    loki["Loki"]
  end
  externo["Tráfico externo<br/>ServiceLB / port-forward"]

  istiod -. "certificados y config" .-> api & db & cliente
  cliente -- "HTTP con mTLS" --> api
  api -- "PostgreSQL con mTLS<br/>(obligatorio)" --> db
  externo -- "HTTP (PERMISSIVE)" --> api
  prom -- "métricas Envoy :15090" --> api & db
  prom -- "/metrics :3000" --> api
  prom --> graf
  api & db -- "log de acceso JSON" --> loki
```

| Componente | Versión | Rol |
|------------|---------|-----|
| `istio-base` | 1.32.1 | CRDs de Istio (`PeerAuthentication`, `AuthorizationPolicy`, `DestinationRule`, `VirtualService`...) |
| `istio-cni` | 1.32.1 | Configura la red de cada pod desde el nodo. Así el pod **no** necesita un contenedor init privilegiado (`NET_ADMIN`) y los namespaces de la app siguen en Pod Security **restricted** |
| `istiod` | 1.32.1 | Plano de control: inyecta los sidecars, emite y rota los certificados mTLS (identidad SPIFFE por cuenta de servicio) y distribuye la configuración a cada Envoy |
| Sidecar Envoy | 1.32.1 | Proxy en cada pod de la app. Corre como **native sidecar** de Kubernetes: arranca antes que la app y termina después, por lo que los rolling updates no cortan peticiones y los pods de prueba terminan normalmente |

Istio 1.32 soporta Kubernetes 1.33 a 1.37 (production usa k3s v1.37).

## Instalación automatizada en el pipeline

[`scripts/instalar-istio.sh`](../scripts/instalar-istio.sh) instala o actualiza (idempotente) los tres charts de Helm con la versión fijada y los values de [`k8s/istio/`](../k8s/istio):

| Archivo | Ajustes |
|---------|---------|
| [`values-istiod.yaml`](../k8s/istio/values-istiod.yaml) | 1 réplica sin autoescalado, Istio CNI activado, native sidecars, log de acceso de Envoy en JSON, recursos del sidecar reducidos (10m / 48Mi de *request*) |
| [`values-cni.yaml`](../k8s/istio/values-cni.yaml) | Recursos del DaemonSet. En k3s se agrega `global.platform=k3s` (perfil oficial con las rutas de CNI de k3s) |

En el pipeline:

1. **Validación de manifiestos e IaC** (en cada PR): `helm template` de los tres charts con nuestros values (también con el perfil k3s) y validación de los recursos de Istio con sus esquemas (kubeconform).
2. **Deploy a staging** y **Deploy a production**: el paso *Instalar o actualizar Istio* corre **antes** de desplegar la app, para que los pods se creen con su sidecar.
3. Los namespaces `productos-staging` y `productos-production` tienen la etiqueta `istio-injection: enabled`, y los pods de la API y de PostgreSQL la etiqueta `sidecar.istio.io/inject: "true"`.

## Redes: seguridad y gestión del tráfico

Todo está versionado en [`k8s/base/istio.yaml`](../k8s/base/istio.yaml) y se aplica con Kustomize junto a la app.

| Recurso | Configuración | Efecto |
|---------|---------------|--------|
| `PeerAuthentication/default` | mTLS **PERMISSIVE** en el namespace | Entre pods con sidecar el tráfico va **cifrado y autenticado con mTLS** de forma automática. Se aceptan también conexiones sin mTLS porque a la API le llega tráfico de fuera de la malla (ServiceLB, `port-forward`) y Prometheus no tiene sidecar |
| `PeerAuthentication/productos-db` | mTLS **STRICT** en PostgreSQL (puerto 5432); 9187 en PERMISSIVE | La base de datos **solo** acepta conexiones con certificado de la malla. El exporter de métricas sigue accesible para Prometheus |
| `AuthorizationPolicy/productos-db` | ALLOW: identidad `*/sa/productos-api` al 5432, y cualquier origen al 9187 | Autorización **por identidad** (el certificado mTLS de la cuenta de servicio de la API), además de la NetworkPolicy que filtra por IP. Cualquier otro pod de la malla que intente conectarse a la base de datos es rechazado |
| `DestinationRule/productos-api` | `LEAST_REQUEST`, límites de conexiones, `idleTimeout: 4s`, *outlier detection* (5 errores 5xx seguidos → réplica fuera del balanceo 30 s) | Balanceo hacia la réplica menos ocupada, **circuit breaker** ante una réplica que falla, y sin 503 por conexiones que Node.js ya cerró (cierra las inactivas a los 5 s) |
| `VirtualService/productos-api` | `timeout: 10s`; 2 reintentos solo con `connect-failure,refused-stream,reset-before-request` | Los reintentos ocurren solo si la petición no llegó a la app, así que también son seguros para `POST` |
| `NetworkPolicy/permitir-metricas-istio-desde-monitoreo` | Puerto 15090 desde el namespace `monitoring` | Prometheus puede leer las métricas de cada sidecar sin abrir nada más |

Los Services declaran `appProtocol` (`http` para la API, `tcp` para PostgreSQL) para que Istio no tenga que adivinar el protocolo.

## Métricas de la malla

Un `PodMonitor` (`istio-sidecars`) hace que Prometheus lea cada 15 s las métricas de todos los sidecars (puerto 15090, `/stats/prometheus`):

| Métrica | Qué mide |
|---------|----------|
| `istio_requests_total` | Peticiones HTTP por origen, destino, código de respuesta y `connection_security_policy` (`mutual_tls` o `none`) |
| `istio_request_duration_milliseconds` | Latencia vista por Envoy (histograma) |
| `istio_tcp_connections_opened_total`, `istio_tcp_received_bytes_total` | Conexiones y bytes TCP (PostgreSQL), también con el tipo de seguridad |

Son métricas **de red, medidas fuera de la app**: complementan las de `/metrics` de la API. Si la app dejara de reportar, Envoy sigue midiendo lo que entra y sale del pod.

**Dashboard de Grafana `productos-service: malla de servicios (Istio)`** ([`k8s/base/dashboards/istio-malla.json`](../k8s/base/dashboards/istio-malla.json)), versionado y desplegado junto a la app:

- Porcentaje del tráfico interno con mTLS, peticiones por segundo, tasa de éxito y latencia p95 medidas por Envoy.
- **Quién llama a quién** (origen → destino), respuestas por código y latencia p50/p95 por servicio.
- Tráfico TCP hacia PostgreSQL separado por tipo de conexión (`mutual_tls` desde la API, `none` de Prometheus al exporter).
- **Log de acceso de Envoy** (Loki): una línea JSON por petición con código, método, ruta, duración y `request_id`, que es el mismo `X-Request-Id` que registra la app. Así una petición se sigue desde la red hasta el log de la aplicación.

## Verificación en la compuerta de SLO

[`scripts/verificar-slo.sh`](../scripts/verificar-slo.sh) genera 60 s de tráfico desde un pod de la malla y, además de los SLO de la app, verifica la malla. Si algo no se cumple, **revierte el despliegue** y el pipeline se detiene:

| Indicador | Objetivo |
|-----------|----------|
| Réplicas de la API con sidecar de Istio | Todas las réplicas listas |
| Peticiones medidas por la malla (Envoy) | > 0 |
| Tráfico interno a la API cifrado con mTLS | 100% |
| Conexiones de la API a PostgreSQL con mTLS | > 0 |

Los valores quedan en el *Job Summary* y en el JSON de métricas del despliegue (`malla_peticiones_s`, `malla_mtls`, `malla_db_conexiones_mtls`).

## Políticas de cumplimiento

Tres reglas OPA ([`policies/kubernetes/kubernetes.rego`](../policies/kubernetes/kubernetes.rego)) bloquean el pipeline si un cambio saca algo de la malla:

| Id | Regla |
|----|-------|
| MESH-01 | Los namespaces tienen `istio-injection=enabled` |
| MESH-02 | Ninguna carga se excluye de la malla (`sidecar.istio.io/inject: "false"`) |
| MESH-03 | Si se despliega una base de datos (StatefulSet), hay un `PeerAuthentication` en modo STRICT |

## Cómo verlo en vivo

Con acceso al clúster (`bash scripts/nube/operar-k3s.sh acceso`, ver [NUBE.md](NUBE.md)):

```bash
kubectl -n istio-system get pods                                   # istiod e istio-cni
kubectl -n productos-production get pods                           # cada pod muestra 2/2 contenedores (app + Envoy)
kubectl -n productos-production get peerauthentication,authorizationpolicy,destinationrule,virtualservice

# Log de acceso de Envoy de una réplica de la API
kubectl -n productos-production logs deploy/productos-api -c istio-proxy --tail 5

# Grafana: dashboard "productos-service: malla de servicios (Istio)"
kubectl -n monitoring port-forward svc/grafana 3001:80
```

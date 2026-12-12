# productos-service

[![CI/CD](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/actions/workflows/ci.yml/badge.svg)](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/actions/workflows/ci.yml)
[![Quality Gate](https://sonarcloud.io/api/project_badges/measure?project=BenjaminStavrakopulos_devops-ep1-microservicio&metric=alert_status)](https://sonarcloud.io/summary/new_code?id=BenjaminStavrakopulos_devops-ep1-microservicio)
[![Coverage](https://sonarcloud.io/api/project_badges/measure?project=BenjaminStavrakopulos_devops-ep1-microservicio&metric=coverage)](https://sonarcloud.io/summary/new_code?id=BenjaminStavrakopulos_devops-ep1-microservicio)

Microservicio REST para la gestión de un catálogo de productos (**Node.js + Express + PostgreSQL**), contenerizado con **Docker**, orquestado con **Kubernetes** y **Docker Compose**, y con un pipeline **CI/CD en GitHub Actions** que automatiza todo su ciclo de vida: pruebas, análisis de seguridad, políticas de cumplimiento, construcción de la imagen, despliegue y verificación con **Prometheus, Grafana y Loki**.

[Dashboard de despliegues (GitHub Pages)](https://benjaminstavrakopulos.github.io/devops-ep1-microservicio/) · [Monitoreo](docs/MONITOREO.md) · [Malla Istio](docs/ISTIO.md) · [Cumplimiento](docs/CUMPLIMIENTO.md) · [Nube](docs/NUBE.md)

> **Ingeniería DevOps (DOY0101)** – Trabajo realizado en **pareja** por Bastián Lazo y Benjamín Stavrakopulos.
> - **EP1** *Tu primer pipeline de despliegue*: estrategia de ramificación, convenciones y primer pipeline ([ver sección](#evaluación-parcial-1-control-de-versiones-y-colaboración)).
> - **EP2** *Añadiéndole complejidad a nuestro pipeline*: contenedores, pruebas, seguridad, despliegue automático y orquestación (secciones siguientes).
> - **EP3** *Monitoreo, dashboards y cumplimiento*: Prometheus, Grafana y Loki, Kubernetes en la nube (k3s en AWS EC2), dashboards de CI/CD, políticas OPA y compuertas que detienen el pipeline ([ver sección](#evaluación-parcial-3-observabilidad-y-cumplimiento)).
> - **EFT** *Evaluación Final Transversal*: malla de servicios Istio en staging y production, pruebas dentro de un contenedor y versión 1.5.0 desplegada en AWS ([ver sección](#evaluación-final-transversal-malla-de-servicios-y-versión-150)).

## Contenido

- [Arquitectura](#arquitectura)
- [Ejecución local](#ejecución-local)
- [Pipeline CI/CD](#pipeline-cicd)
- [Contenedores](#contenedores)
- [Orquestación](#orquestación)
- [Seguridad y escalabilidad](#seguridad-y-escalabilidad)
- [Cómo se garantiza la calidad](#cómo-se-garantiza-la-calidad)
- [Cómo se garantiza la trazabilidad](#cómo-se-garantiza-la-trazabilidad)
- [Evidencias](#evidencias)
- [Decisiones técnicas](#decisiones-técnicas)
- [API](#api)
- [Evaluación Final Transversal: malla de servicios y versión 1.5.0](#evaluación-final-transversal-malla-de-servicios-y-versión-150)
- [Evaluación Parcial 3: observabilidad y cumplimiento](#evaluación-parcial-3-observabilidad-y-cumplimiento)
- [Evaluación Parcial 1: control de versiones y colaboración](#evaluación-parcial-1-control-de-versiones-y-colaboración)
- [Documentación](#documentación)
- [Declaración de uso de IA](#declaración-de-uso-de-inteligencia-artificial)
- [Conclusiones y reflexión personal](#conclusiones-y-reflexión-personal)

## Arquitectura

```mermaid
flowchart LR
  subgraph k8s["Kubernetes (namespace productos-staging / productos-production)"]
    svc["Service<br/>productos-api"] --> p1["Pod API"]
    svc --> p2["Pod API"]
    svc -.HPA escala.-> p3["Pod API ..."]
    p1 & p2 & p3 --> db[("StatefulSet<br/>PostgreSQL + PVC")]
  end
  cliente((Cliente)) --> svc
```

- **API sin estado**: todas las réplicas comparten el estado en PostgreSQL, por eso pueden escalar horizontalmente.
- **Repositorio intercambiable**: con `DATABASE_URL` se usa PostgreSQL; sin ella, un repositorio en memoria (desarrollo y pruebas).
- **Endpoints de operación**: `/health` (*liveness*) y `/ready` (*readiness*), más apagado ordenado ante `SIGTERM`, para que el orquestador gestione los pods sin cortar peticiones.
- **Observable**: `/metrics` en formato Prometheus, logs JSON estructurados y cabecera `X-Request-Id` en cada respuesta ([docs/MONITOREO.md](docs/MONITOREO.md)).

## Ejecución local

**Requisitos:** Node.js 22+ (o Docker).

```bash
git clone https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio.git
cd devops-ep1-microservicio

# Con Node (repositorio en memoria)
npm ci
npm start                 # http://localhost:3000
npm test                  # pruebas unitarias e integración
npm run test:ci           # pruebas + umbral de cobertura + reportes
npm run lint              # análisis estático

# Stack completo con Docker Compose (lb + api x3 + PostgreSQL)
cp .env.example .env      # definir POSTGRES_PASSWORD
docker compose up -d --build --wait
bash scripts/smoke-test.sh
docker compose up -d --scale api=5 --no-recreate   # escalar
docker compose down -v
```

Para Kubernetes local con [kind](https://kind.sigs.k8s.io/), ver [docs/ORQUESTACION.md](docs/ORQUESTACION.md#ejecutar-en-local).

## Pipeline CI/CD

Archivo: [`.github/workflows/ci.yml`](.github/workflows/ci.yml). Se ejecuta en cada **pull request** hacia `develop` o `main`, en cada **push** a `develop` y `main`, y de forma manual (`workflow_dispatch`).

```mermaid
flowchart LR
  subgraph CI["Integración continua (todas las ejecuciones)"]
    direction TB
    commits["Validar commits<br/>(PR)"]
    tests["Lint + tests<br/>Node 22 y 24<br/>umbral de cobertura"]
    sonar["SonarCloud<br/>Quality Gate"]
    secretos["gitleaks<br/>secretos"]
    deps["npm audit<br/>+ Dependency Review (PR)"]
    iac["kubeconform +<br/>Trivy config (IaC)"]
    tests --> sonar
  end
  subgraph IMG["Imagen"]
    ctest["Pruebas dentro<br/>del contenedor"] --> build["Build Docker<br/>labels OCI"] --> trivy["Trivy<br/>vulnerabilidades + SBOM"] --> smoke["Smoke test<br/>contenedor endurecido"]
  end
  sonar & secretos & deps --> build
  smoke --> e2e["PR: e2e Docker Compose<br/>PostgreSQL + escalado"]
  smoke --> stg["develop: deploy staging<br/>Kubernetes (kind)"]
  iac --> stg
  smoke --> ghcr["main: publicar en GHCR<br/>y Docker Hub"] --> prod["deploy production<br/>k3s en AWS EC2 por digest"]
  iac --> ghcr
```

| # | Job | Cuándo | Qué hace | Si falla |
|---|-----|--------|----------|----------|
| 1 | Validar convención de commits | PR | Verifica Conventional Commits en todos los commits del PR | Bloquea el PR |
| 2 | Lint y tests (Node 22 y 24) | Siempre | ESLint + **113 pruebas** unitarias e integración, con **umbral de cobertura** obligatorio | Bloquea |
| 3 | Análisis de código (SonarCloud) | Siempre | Bugs, vulnerabilidades, *security hotspots*, *code smells*, duplicación y cobertura; espera el **Quality Gate** | Bloquea |
| 4 | Escaneo de secretos (gitleaks) | Siempre | Busca credenciales en todo el historial | Bloquea |
| 5 | Auditoría de dependencias | Siempre | `npm audit --audit-level=high` y verificación de firmas | Bloquea |
| 6 | Revisión de dependencias del PR | PR | Detecta dependencias nuevas con vulnerabilidades *high* y comenta en el PR | Bloquea el PR |
| 7 | Validación de manifiestos e IaC | Siempre | `kustomize build`, `kubeconform -strict` y `trivy config` sobre Kubernetes y Dockerfile | Bloquea |
| 8 | Build de imagen Docker y smoke test | Siempre (si 2–5 pasan) | **Pruebas unitarias e integración dentro de un contenedor** (etapa `test` del Dockerfile, sin red), build con labels OCI, **Trivy** (SARIF a *Security*, bloqueo HIGH/CRITICAL), **SBOM**, contenedor endurecido y pruebas de humo | Bloquea el despliegue |
| 9 | Prueba e2e de la orquestación | PR | Stack Docker Compose (Nginx + API x3 + PostgreSQL), pruebas de humo, escalado a 5 réplicas | Bloquea el PR |
| 10 | Deploy a staging (Kubernetes) | Push a `develop` o manual | Clúster kind de 3 nodos, rollout, smoke test, **rollback automático**, pruebas de balanceo, rolling update sin caída y HPA | Rollback |
| 11 | Publicar imagen en GHCR y Docker Hub | Push a `main` | Publica **la misma imagen probada** (sin reconstruirla) con tags versión, `sha-*` y `latest` en GHCR y, si están los secretos `DOCKERHUB_*`, también en **Docker Hub** | — |
| 12 | Deploy a production (Kubernetes en la nube) | Tras 11 | En el clúster **k3s de AWS EC2** (overlay `nube`): mismo flujo que staging, con la imagen descargada desde GHCR **por digest** y verificación de la URL pública | Rollback |
| 13 | Alerta de seguridad | Si falla 3, 4, 5, 7, 8 o 14 en `develop`/`main` | Abre o actualiza un **issue** con la etiqueta `seguridad` | — |
| 14 | Políticas de cumplimiento (OPA + auditoría) | Siempre | **conftest** con 38 reglas sobre los manifiestos renderizados, el Dockerfile y los workflows (con autoverificación) + **auditoría** de 12 controles del repositorio | Bloquea |
| 15 | Dashboard de métricas CI/CD | Tras 10 o 12 (push) | Agrega el despliegue al historial y publica el [dashboard en GitHub Pages](https://benjaminstavrakopulos.github.io/devops-ep1-microservicio/) | — |

**Desde la EP3**, los jobs 10 y 12 además instalan **Prometheus, Grafana, Loki y Alertmanager** (Helm), despliegan la app con su ServiceMonitor, alertas y dashboard, y pasan por una **compuerta de SLO**: 60 s de tráfico real y verificación con Prometheus de errores < 1%, p95 < 500 ms y 100% de réplicas disponibles. Si no se cumple, **rollback automático**. Ambos jobs instalan además la **malla de servicios Istio** (mTLS entre pods, mTLS obligatorio hacia PostgreSQL, reintentos, timeouts, *circuit breaker* y métricas de red de Envoy), y la compuerta verifica que funcione ([docs/ISTIO.md](docs/ISTIO.md)). El job 12 despliega en un **clúster Kubernetes (k3s) de 2 nodos en AWS EC2** cuando está configurado el secreto `KUBE_CONFIG_NUBE` (kubeconfig con certificado de cliente) ([docs/NUBE.md](docs/NUBE.md)). Un workflow semanal ([`auditoria-semanal.yml`](.github/workflows/auditoria-semanal.yml)) repite la auditoría sobre `main`.

Además, **Dependabot** revisa cada semana las dependencias npm, las GitHub Actions y la imagen base de Docker, y abre PRs hacia `develop`. Las alertas de seguridad de Dependabot, el *secret scanning* y la *push protection* de GitHub están activados.

Detalle de cada etapa y su rol en CI/CD: [docs/CI-CD.md](docs/CI-CD.md).

**Sobre las ejecuciones canceladas y fallidas:** las ejecuciones marcadas como *cancelled* corresponden a la política de `concurrency` (un push nuevo cancela la ejecución anterior de la misma rama). Las ejecuciones *failed* de Dependabot (PRs #24, #25, #26) son esperadas: el bump a ESLint 10 rompía la configuración del proyecto y bloqueaba el merge. Fue resuelto manualmente en el PR #28 (`feature/actualizar-eslint-10`) y agrupado en Dependabot para evitar PRs individuales que rompan el pipeline.

### Flujo por rama y entorno

| Evento | Entorno | Qué se despliega |
|--------|---------|------------------|
| PR hacia `develop`/`main` | Runner efímero | Stack Docker Compose para la prueba e2e (no persiste) |
| Push a `develop` | **staging**: Kubernetes, namespace `productos-staging` | Imagen recién construida (tag = commit) |
| Push a `main` | **production**: Kubernetes (k3s) en AWS EC2, namespace `productos-production` | Imagen publicada en GHCR, referenciada por digest |

**staging** corre en un clúster **kind** (Kubernetes en Docker) creado dentro del runner de GitHub Actions: efímero y reproducible. **production** corre en un clúster **Kubernetes (k3s) de 2 nodos en AWS EC2**, persistente ([docs/NUBE.md](docs/NUBE.md)); si no está configurado el secreto `KUBE_CONFIG_NUBE`, el job usa kind y lo advierte. Los despliegues quedan registrados en los *environments* `staging` y `production` del repositorio.

## Contenedores

[`Dockerfile`](Dockerfile) multi-etapa sobre `node:22-alpine`:

| Práctica | Para qué |
|----------|----------|
| Multi-etapa (`deps` → `runtime`) con `npm ci --omit=dev --ignore-scripts` | Solo dependencias de producción, sin ejecutar scripts de terceros |
| Caché de npm con BuildKit (`--mount=type=cache`) | Builds más rápidos |
| Se eliminan npm, yarn y corepack de la imagen final; `apk upgrade` | Menos tamaño, menos superficie de ataque y menos CVE |
| Usuario sin privilegios (`USER node`); código como propiedad de root | Un atacante no puede modificar la aplicación |
| `HEALTHCHECK`, `STOPSIGNAL SIGTERM` y apagado ordenado en la app | El runtime sabe si el contenedor está sano y lo detiene sin cortar peticiones |
| Labels OCI `version`, `revision` (commit), `created`, `source` | Trazabilidad: cada imagen indica de qué commit viene |
| `.dockerignore` estricto | Contexto de build mínimo; tests, docs y `.env` no entran a la imagen |
| Imagen final liviana sobre `node:22-alpine` | Menos peso y menos superficie de ataque |

En ejecución, los contenedores corren con **sistema de archivos de solo lectura**, sin *capabilities* de Linux (`drop: ALL`), sin escalada de privilegios, con perfil *seccomp* y con **límites de CPU y memoria**, tanto en Compose como en Kubernetes.

## Orquestación

Dos niveles, cada uno con su propósito (detalle en [docs/ORQUESTACION.md](docs/ORQUESTACION.md)):

### Kubernetes: staging y production

Manifiestos en [`k8s/`](k8s) con **Kustomize** (`base/` + `overlays/staging`, `overlays/production` y `overlays/nube`, que es production con un Service `LoadBalancer` para el clúster de AWS):

| Recurso | Configuración |
|---------|---------------|
| `Deployment` productos-api | Rolling update `maxSurge: 1`, `maxUnavailable: 0`; probes *startup*, *liveness* (`/health`) y *readiness* (`/ready`); `preStop`; réplicas repartidas entre nodos (`topologySpreadConstraints`) |
| `HorizontalPodAutoscaler` | Escala por CPU (objetivo 70%): **2–4** réplicas en staging y **3–8** en production; subida rápida y bajada estabilizada (120 s) |
| `PodDisruptionBudget` | Mínimo 1 (staging) o 2 (production) réplicas disponibles durante mantenimientos |
| `StatefulSet` PostgreSQL | Volumen persistente (`volumeClaimTemplates`), probes `pg_isready` |
| `NetworkPolicy` | Bloquea todo el ingreso por defecto; solo la API puede conectarse a PostgreSQL |
| `Namespace` | *Pod Security Standards* en modo **restricted** (rechaza pods inseguros) |
| `Secret` | Lo crea el pipeline con una contraseña aleatoria; **no está en el repositorio** |

### Docker Compose: desarrollo local y prueba e2e de cada PR

[`docker-compose.yml`](docker-compose.yml): **Nginx** (balanceador) → **API x3** (escalable con `--scale`) → **PostgreSQL**, con healthchecks, `depends_on: service_healthy`, red de base de datos interna, límites de recursos y contenedores endurecidos.

## Seguridad y escalabilidad

**Parámetros de seguridad ajustados en el pipeline:**

| Capa | Control | Respuesta |
|------|---------|-----------|
| Código | SonarCloud (Quality Gate) | Bloqueo |
| Secretos | gitleaks en CI + secret scanning y push protection de GitHub | Bloqueo |
| Dependencias | Dependabot (alertas + PRs), `npm audit` (*high*), Dependency Review | Alerta + bloqueo |
| Imagen | Trivy: HIGH/CRITICAL con parche disponible; resultados en *Security → Code scanning*; SBOM | Alerta + bloqueo |
| Infraestructura como código | `trivy config` + `kubeconform` sobre manifiestos y Dockerfile | Bloqueo |
| Pipeline | `permissions` mínimos por job, `GITHUB_TOKEN` efímero, versiones de herramientas fijadas | — |
| Despliegue | Credenciales de BD aleatorias por despliegue, Pod Security *restricted*, NetworkPolicy | — |
| Ramas | Protección de `main`/`develop`: 10 checks obligatorios | Bloqueo del merge |
| Políticas | OPA/conftest (seguridad, operación y observabilidad obligatoria) + auditoría anti-manipulación de umbrales | Bloquea el build |
| Cualquier fallo en `develop`/`main` | Job *Alerta de seguridad* | Issue `seguridad` |

La prueba de que los bloqueos funcionan está en el [PR #19](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/19): agregaba `lodash@4.17.20` (CVE-2021-23337, severidad alta), la auditoría y la revisión de dependencias fallaron, no se construyó ni desplegó la imagen y el PR quedó **BLOCKED**. Política completa en [SECURITY.md](SECURITY.md).

**Hallazgo LOW aceptado:** Trivy reporta que la imagen oficial de PostgreSQL usa el UID 70. Es un requisito de esa imagen y está mitigado por el resto de controles (`readOnlyRootFilesystem`, `cap_drop: ALL`, seccomp, NetworkPolicy y Pod Security `restricted`). Documentado como excepción consciente.

**Parámetros de escalabilidad y desempeño:**

| Parámetro | Valor | Dónde |
|-----------|-------|-------|
| Réplicas mínimas / máximas (HPA) | 2–4 staging · 3–8 production | `k8s/overlays/*` |
| Objetivo de CPU del HPA | 70% de `requests.cpu` | `k8s/base/api-hpa.yaml` |
| Requests / limits API | 100m–500m CPU, 96–256 MiB (staging) · 200m–1 CPU, 128–384 MiB (production) | Deployment |
| Conexiones a BD por réplica | 5 (`DB_POOL_MAX`) | ConfigMap |
| Estrategia de actualización | `maxSurge 1` / `maxUnavailable 0` | Deployment |
| Disponibilidad durante mantenimientos | PDB `minAvailable` 1 / 2 | `api-pdb.yaml` |
| Réplicas en Compose | 3 (escalable a N con `--scale`) | `docker-compose.yml` |
| Tamaño máximo de petición | 10 KB (API), 16 KB (Nginx) | `app.js`, `nginx.conf` |

## Cómo se garantiza la calidad

1. **Política de pruebas obligatoria.** 113 pruebas con el test runner nativo de Node:
   - **Unitarias** (`tests/unit/`): validación (valores límite, tipos inválidos), filtros y ordenamiento, repositorio en memoria, repositorio PostgreSQL (contra una base emulada con `pg-mem`) y reintentos.
   - **Integración** (`tests/integration/`): toda la API por HTTP, readiness, apagado, cabeceras de seguridad, límite de tamaño y errores 500 sin filtrar detalles.
   - **Casos críticos**, incluida la regresión del hotfix v1.0.1 (eliminar un id inexistente borraba datos).
   - **Umbral de cobertura** que bloquea el pipeline: **≥90% de líneas, ≥85% de ramas, ≥90% de funciones** (actual: ~99,2% de líneas, ~97,9% de ramas).
   - Se ejecutan en **Node 22 y 24**; los reportes JUnit y LCOV quedan como artefactos.
2. **Análisis estático.** ESLint (0 errores) y **SonarCloud con Quality Gate**.
3. **Pruebas del artefacto real.** La imagen se prueba como contenedor endurecido; el stack completo con PostgreSQL real se prueba en cada PR (e2e Compose); en Kubernetes se verifican el balanceo, un **rolling update con tráfico continuo y 0 peticiones fallidas**, y el autoescalado.
4. **Despliegue seguro.** Rollout verificado, pruebas de humo después de cada despliegue y **rollback automático** si fallan.
5. **Revisión.** Ningún cambio llega a `develop` o `main` sin un PR con todos los checks en verde (protección de ramas) y la plantilla de PR completa.
6. **Convenciones automatizadas.** Conventional Commits validado en el CI y ramas con naming GitFlow ([guía](docs/GUIA-BUENAS-PRACTICAS.md)).

## Cómo se garantiza la trazabilidad

Cada cambio se puede seguir **desde el commit hasta el pod que lo ejecuta**, y en sentido inverso:

```mermaid
flowchart LR
  A["Issue / PR #N<br/>(plantilla + checks)"] --> B["Commits<br/>Conventional Commits"]
  B --> C["Ejecución del pipeline<br/>(run id, logs, artefactos)"]
  C --> D["Imagen<br/>tag = SHA del commit<br/>labels OCI + SBOM"]
  D --> E["GHCR<br/>versión · sha-xxxxxxx · digest"]
  E --> F["Deployment Kubernetes<br/>change-cause + anotaciones"]
  F --> G["Pod en ejecución<br/>/health → versión, commit, instancia"]
```

| Pregunta | Dónde se responde |
|----------|-------------------|
| ¿Qué PR introdujo este cambio? | `git log --merges`, mensaje `Merge pull request #N`; `gh pr view N` |
| ¿Qué commit y versión están corriendo? | `GET /health` → `version`, `commit`, `instancia` |
| ¿De qué commit viene esta imagen? | Tag `sha-xxxxxxx` en GHCR y label `org.opencontainers.image.revision` |
| ¿Qué componentes contiene la imagen? | Artefacto **SBOM** (CycloneDX) de la ejecución |
| ¿Qué se desplegó, cuándo y desde qué pipeline? | `kubectl rollout history` (`change-cause` con el commit), anotaciones `productos.devops/commit` y `productos.devops/pipeline`, artefacto `manifiesto-<entorno>.yaml` y la pestaña *Deployments* de GitHub |
| ¿Qué cambió entre versiones? | Tags `vX.Y.Z`, [GitHub Releases](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases) y [CHANGELOG](CHANGELOG.md) |
| ¿Qué controles pasó un cambio? | Checks del PR y *Job Summary* de cada ejecución (pruebas, cobertura, imagen, estado del clúster) |

El registro paso a paso del flujo de trabajo está en [docs/TRAZABILIDAD.md](docs/TRAZABILIDAD.md).

## Evidencias

Evidencias de la release [v1.2.0](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.2.0), que integra la EP2:

| Qué se demuestra | Evidencia |
|------------------|-----------|
| Pipeline completo en un PR (12 checks en verde) | [PR #22](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/22) |
| **Bloqueo** por dependencia vulnerable | [PR #19](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/19): auditoría y revisión de dependencias en rojo, sin build ni despliegue, PR **BLOCKED** |
| Calidad del código | [SonarCloud](https://sonarcloud.io/summary/overall?id=BenjaminStavrakopulos_devops-ep1-microservicio): Quality Gate aprobado, 0 bugs, 0 vulnerabilidades, 0 code smells, 0% de duplicación |
| Orquestación con Docker Compose y escalado | [PR #17](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/17), job *Prueba e2e*: las peticiones se repartieron entre **3 réplicas** y luego entre **5** después de escalar |
| Deploy automático a staging en Kubernetes | [Ejecución 38843626839](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/actions/runs/38843626839) (push a `develop`) |
| Balanceo entre pods | Misma ejecución: 40 peticiones repartidas **18 / 22** entre los 2 pods |
| Rolling update sin caída | Misma ejecución: **7.326 peticiones exitosas, 0 fallidas** mientras se reiniciaban todos los pods |
| Autoescalado (HPA) | Misma ejecución: con la CPU al 135%/70%, el HPA escaló de **2 a 4 réplicas** (máximo de staging) en 45 s |
| Publicación en GHCR y deploy a production | [Ejecuciones en `main`](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/actions/workflows/ci.yml?query=branch%3Amain) después del merge de la release |
| Historial de despliegues | [Deployments](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/deployments) (`staging` y `production`) |
| Alertas de seguridad | Pestaña [Security](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/security) (Dependabot, code scanning de Trivy, secret scanning) |
| Versionado | [Releases](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases) y [CHANGELOG](CHANGELOG.md) |
| Protección de ramas en acción | Intento de push directo a `main` rechazado con `GH006: Protected branch update failed`, exigiendo PR y los 9 checks obligatorios |

Cada ejecución del pipeline publica en su *Job Summary* el resultado de las pruebas, la cobertura, los datos de la imagen y el estado del clúster.

## Decisiones técnicas

### ¿Por qué Kubernetes para staging/producción y Docker Compose para local y PRs?

Docker Compose nos da un entorno reproducible en segundos y sin necesidad de un clúster. Es ideal para el desarrollo local y para la prueba que corre en cada PR: levanta Nginx + API ×3 + PostgreSQL, y permite escalar con `--scale` sin instalar nada extra. Kubernetes es el estándar en producción: nos aporta HPA, rolling updates con `maxUnavailable: 0`, PodDisruptionBudget, NetworkPolicy, Pod Security Standards y probes diferenciadas (startup/liveness/readiness). Usamos cada uno donde tiene sentido: Compose para velocidad, Kubernetes para robustez y gobernanza.

### ¿Por qué SonarCloud y no Snyk?

SonarCloud cubre bugs, vulnerabilidades, *security hotspots*, *code smells*, duplicación y cobertura con Quality Gate bloqueante. Snyk se enfoca principalmente en dependencias. Como ya cubrimos dependencias con `npm audit`, Dependency Review, Dependabot y Trivy (imagen + IaC), SonarCloud aporta la capa que ninguna otra herramienta cubre: análisis estático del código propio. Cada herramienta cubre un eslabón distinto de la cadena.

### ¿Por qué bloquear en severidad *high* y no *medium*?

Bloquear en *medium* genera demasiados falsos positivos y fatiga de alertas; en la práctica, eso empuja al equipo a desactivar los bloqueos. Aceptamos el riesgo residual de *medium* porque: (1) las dependencias se actualizan semanalmente con Dependabot, (2) Trivy y SonarCloud siguen reportando esos hallazgos en la pestaña Security aunque no bloqueen, y (3) el equipo revisa los issues de seguridad abiertos periódicamente. La política está declarada en `SECURITY.md`.

### ¿Por qué PostgreSQL y no mantener el estado en memoria?

Con varias réplicas de la API, un estado en memoria se duplica y se desincroniza: lo que se crea en una réplica no lo ve otra. PostgreSQL centraliza el estado y permite que todas las réplicas lean y escriban la misma fuente. El repositorio en memoria queda como *fallback* para desarrollo y pruebas, y se elige con la variable `DATABASE_URL`.

### ¿Por qué esos valores de HPA y requests/limits?

El HPA apunta al 70% de CPU sobre `requests.cpu`: por debajo de ese umbral el sistema tiene margen antes de degradarse, y por encima escala rápido. En staging usamos 2–4 réplicas (bajo costo) y en producción 3–8 (carga real). La subida es agresiva (+2 pods cada 15s) y la bajada tiene una ventana de estabilización de 120s para evitar oscilaciones por picos momentáneos. Los `requests` permiten que el scheduler ubique pods según la capacidad real de los nodos; los `limits` evitan que un pod afecte a sus vecinos.

### ¿Por qué umbral de cobertura 90/85/90?

100% de cobertura es irreal y empuja a escribir tests triviales solo para cumplir la métrica. Con 90% de líneas, 85% de ramas y 90% de funciones cubrimos rutas críticas, casos límite y ramas de error sin volvernos dogmáticos. La cobertura real del proyecto está cerca del 99% de líneas, así que el umbral no ahoga al equipo, pero sí bloquea regresiones.

### ¿Por qué publicar la MISMA imagen probada y desplegar por digest?

"Build once, deploy many": reconstruir la imagen en cada entorno introduce diferencias no verificadas. Publicamos exactamente la imagen que ya pasó pruebas, Trivy y smoke test. Desplegamos por digest (`@sha256:...`) en lugar de por tag porque el digest es inmutable: un tag como `latest` puede cambiar sin aviso, un digest no.

### ¿Por qué `preStop: sleep 5` + `terminationGracePeriodSeconds: 30`?

El `preStop` de 5 segundos da tiempo a que el pod salga de los *endpoints* del Service antes de recibir SIGTERM. Los 30 segundos de gracia cubren peticiones lentas, cierre del pool de conexiones y reintentos. Combinado con la `readinessProbe` que responde 503 durante el apagado, evitamos cortar tráfico durante un rolling update o un escalado hacia abajo.

### ¿Por qué `--ignore-scripts` en `npm ci`?

Ejecutar scripts de instalación de dependencias de terceros abre la puerta a ataques de cadena de suministro: un paquete comprometido puede ejecutar código arbitrario durante el build. `--ignore-scripts` desactiva esa ejecución y ninguna de nuestras dependencias de producción la requiere.

### ¿Por qué `readOnlyRootFilesystem` + `cap_drop: ALL` + `seccomp`?

Defensa en capas: si un atacante compromete el contenedor, no puede escribir en el sistema de archivos, no tiene capabilities de Linux ni puede escalar privilegios, y el perfil seccomp restringe las llamadas al sistema. Lo aplicamos tanto en Docker Compose como en Kubernetes.

## API

Variables de entorno:

| Variable | Por defecto | Descripción |
|----------|-------------|-------------|
| `PORT` | `3000` | Puerto HTTP |
| `DATABASE_URL` | *(vacía → memoria)* | Cadena de conexión a PostgreSQL |
| `DB_POOL_MAX` | `10` | Conexiones máximas por réplica |
| `SHUTDOWN_TIMEOUT_MS` | `10000` | Tiempo máximo del apagado ordenado |
| `GIT_SHA` | `local` | Commit desplegado (lo inyecta el pipeline en la imagen) |
| `LOG_LEVEL` | `info` | Nivel mínimo de los logs JSON: `debug`, `info`, `warn`, `error` o `silent` |

| Método | Ruta                  | Descripción                     |
|--------|-----------------------|---------------------------------|
| GET    | `/health`             | *Liveness*: estado, versión, commit, instancia y tipo de almacenamiento |
| GET    | `/ready`              | *Readiness*: `200` si puede recibir tráfico, `503` si la base de datos no responde o se está apagando |
| GET    | `/metrics`            | Métricas en formato Prometheus (solo dentro del clúster; Nginx lo oculta) |
| GET    | `/api/productos`      | Lista productos (con filtros)   |
| GET    | `/api/productos/:id`  | Obtiene un producto por id      |
| POST   | `/api/productos`      | Crea un producto                |
| PUT    | `/api/productos/:id`  | Reemplaza un producto           |
| PATCH  | `/api/productos/:id`  | Actualiza campos de un producto |
| DELETE | `/api/productos/:id`  | Elimina un producto             |

Ejemplo de producto:

```json
{ "id": 1, "nombre": "Teclado mecánico", "categoria": "perifericos", "precio": 45990, "stock": 12 }
```

`GET /api/productos` acepta los siguientes filtros opcionales (combinables):

| Parámetro   | Ejemplo            | Descripción                                   |
|-------------|--------------------|-----------------------------------------------|
| `categoria` | `?categoria=audio` | Filtra por categoría (sin distinguir mayúsculas) |
| `q`         | `?q=teclado`       | Busca el texto dentro del nombre              |
| `precioMin` | `?precioMin=10000` | Precio mínimo                                 |
| `precioMax` | `?precioMax=50000` | Precio máximo                                 |
| `ordenar`   | `?ordenar=-precio` | Ordena por `nombre`, `precio` o `stock` (prefijo `-` = descendente) |

---

## Evaluación Final Transversal: malla de servicios y versión 1.5.0

| Qué se implementó | Detalle |
|-------------------|---------|
| **Malla de servicios Istio 1.32.1** en staging y production: mTLS entre pods, mTLS obligatorio hacia PostgreSQL con autorización por identidad, balanceo, reintentos, timeouts, *circuit breaker*, métricas de red de Envoy en Prometheus, log de acceso en Loki y dashboard `productos-istio` en Grafana. La compuerta de SLO verifica que la malla funcione | [docs/ISTIO.md](docs/ISTIO.md) |
| **Pruebas dentro de un contenedor**: etapa `test` del Dockerfile que el job *Build de imagen* construye y ejecuta sin red antes de construir la imagen final | [docs/CI-CD.md](docs/CI-CD.md) |
| **Políticas de la malla**: reglas OPA MESH-01 a MESH-03 (inyección de sidecar en los namespaces y mTLS estricto para la base de datos), con lo que el total llega a 38 reglas | [docs/CUMPLIMIENTO.md](docs/CUMPLIMIENTO.md) |

### Evidencias EFT

| Qué se demuestra | Evidencia |
|------------------|-----------|
| Pruebas dentro del contenedor | [Ejecución 48920823085](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/actions/runs/48920823085/job/150459685293) (push a `main`, v1.5.0), job *Build de imagen*: `docker build --target test` y `docker run --network none` con **113 pruebas, 23 suites, 0 fallidas** |
| Istio instalado en el clúster de AWS | [Misma ejecución](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/actions/runs/48920823085/job/150460066506), job *Deploy a production*: releases de Helm `istio-base`, `istio-cni` e `istiod` 1.32.1 desplegadas en el clúster k3s de 2 nodos sobre EC2 (Kubernetes v1.37.2+k3s1) |
| Tráfico cifrado dentro de la malla | Compuerta de SLO: **10 peticiones/s** pasando por la malla, **100 %** con mTLS y **3 conexiones** mTLS hacia PostgreSQL |
| Despliegue de la 1.5.0 con la compuerta de SLO cumplida | Disponibilidad **100 %**, **0 %** de errores, p95 **4,8 ms**, 3/3 réplicas leídas por Prometheus, **3.538 líneas** de log en Loki y **17 pruebas de humo** OK |
| Orquestación con la malla activa | Balanceo entre las 3 réplicas (17 / 13 / 10 peticiones). Rolling update con tráfico continuo: **7.558 peticiones y 0 errores**. HPA: con la CPU al 77 % (objetivo 70 %) escaló de 3 a 4 réplicas |
| API pública | `http://77.112.93.197/health` responde `{"status":"ok","version":"1.5.0","almacenamiento":"postgres"}` (disponible mientras las instancias están encendidas) |
| Release | [v1.5.0](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.5.0) integrada en `main` por [#66](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/66) y de vuelta en `develop` por [#67](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/67) |

---

## Evaluación Parcial 3: observabilidad y cumplimiento

Objetivo: integrar **monitoreo, dashboards y políticas de cumplimiento automatizadas** en el pipeline CI/CD, con trazabilidad completa desde el desarrollo hasta producción.

| Apartado | Qué se implementó | Detalle |
|----------|-------------------|---------|
| **1. Monitoreo** (IE1) | **Prometheus** (métricas), **Loki + Grafana Alloy** (logs), **Alertmanager** (9 alertas propias), **postgres-exporter**, kube-state-metrics y node-exporter. La API expone `/metrics` (tráfico, errores, latencia, CPU, memoria, versión) y escribe **logs JSON** con `requestId` | [docs/MONITOREO.md](docs/MONITOREO.md) |
| **2. Kubernetes en la nube** (IE2) | `production` en **Kubernetes (k3s) sobre 2 instancias EC2 de AWS** (overlay `nube`, Service `LoadBalancer` con IP elástica, volúmenes persistentes, NetworkPolicy aplicadas por el clúster y acceso del pipeline con certificado de cliente). El pipeline instala el stack de observabilidad con Helm y despliega la app **junto con** su ServiceMonitor, reglas de alerta y dashboard: todo automatizado y versionado | [docs/NUBE.md](docs/NUBE.md) |
| **3. Dashboards** (IE3) | **Grafana** (tiempo real): disponibilidad, tráfico, errores, latencia, CPU/memoria por pod, HPA, logs, alertas y **métricas del pipeline** (cobertura, tiempo de despliegue, lead time, vulnerabilidades) vía Pushgateway. **GitHub Pages** (historial): cada despliegue con su tiempo, cobertura, CPU/memoria, errores y si pasó la compuerta | [Dashboard en GitHub Pages](https://benjaminstavrakopulos.github.io/devops-ep1-microservicio/) |
| **4. Cumplimiento** (IE5) | **SonarCloud** (Quality Gate bloqueante), **branch protection** (10 checks obligatorios), **políticas OPA/conftest** (38 reglas sobre Kubernetes, Dockerfile y workflows, con autoverificación) y **auditoría propia** de 12 controles (anti-manipulación de umbrales, licencias, logs estructurados…), más una ejecución semanal programada | [docs/CUMPLIMIENTO.md](docs/CUMPLIMIENTO.md) |
| **5. Documentación** (IE4) | Integración de cada herramienta en el pipeline y **tabla de decisiones**: qué métrica mirar, qué umbral y qué acción tomar | [docs/MONITOREO.md § decisiones](docs/MONITOREO.md#cómo-tomar-decisiones-con-las-métricas) |
| **6. El pipeline se detiene** (IE6) | Cuatro compuertas: PR → código/configuración → imagen → **ejecución (SLO medido por Prometheus con rollback automático)**. PR de demostración con fallas críticas de seguridad y calidad: bloqueado, sin build ni despliegue | [Evidencias EP3](#evidencias-ep3) |

### Pipeline con observabilidad

```mermaid
flowchart LR
  subgraph C["Controles (bloquean)"]
    t["Tests + cobertura"] --> s["SonarCloud QG"]
    o["OPA + auditoría"]
    sec["gitleaks · npm audit"]
  end
  C --> b["Build + Trivy"] --> d["Deploy K8s<br/>(kind / k3s en AWS)"]
  d --> mon["Prometheus · Grafana · Loki<br/>instalados por Helm"]
  d --> slo{"Compuerta SLO<br/>errores &lt; 1% · p95 &lt; 500 ms<br/>100% réplicas · logs en Loki"}
  slo -- "no cumple" --> rb["Rollback<br/>pipeline detenido"]
  slo -- "cumple" --> pg["Métricas CI/CD<br/>→ Pushgateway → Grafana"]
  pg --> pages["Dashboard histórico<br/>GitHub Pages"]
  rb --> pages
```

### Cómo estas herramientas permiten tomar decisiones

| Decisión | Se toma con | Cómo |
|----------|-------------|------|
| **¿Se promueve esta versión?** | Compuerta de SLO (Prometheus + Loki) | Automática: si los errores, la latencia o la disponibilidad no cumplen, rollback y el job falla |
| **¿Se puede mergear este PR?** | SonarCloud, OPA, auditoría, Trivy, npm audit, tests | Automática: un check obligatorio en rojo bloquea el merge |
| **¿El último despliegue empeoró algo?** | Anotaciones de despliegue en Grafana + `productos_app_info` | Si la curva de errores o latencia cambia justo después de la anotación: rollback a la revisión anterior |
| **¿Están bien los `requests`/`limits` y el HPA?** | CPU y memoria por pod, réplicas del HPA | Ajustar los overlays: los valores actuales se eligieron con esta evidencia (ver *Decisiones técnicas*) |
| **¿El pipeline se está volviendo lento o la calidad baja?** | Historial de tiempo de despliegue, lead time y cobertura (GitHub Pages) | Revisar la etapa que creció y exigir pruebas antes de llegar al umbral |
| **¿Qué pasó con la petición de este cliente?** | Loki filtrando por `requestId` | Réplica, versión y error exacto |

### Evidencias EP3

| Qué se demuestra | Evidencia |
|------------------|-----------|
| Integración completa en un PR (checks en verde, incluido el nuevo de políticas) | [PR #40](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/40) |
| **IE1** · Prometheus recolecta todas las réplicas y la BD | [Ejecución 46136440592](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/actions/runs/46136440592) (push a `develop`): *targets* `productos-api` 4/4 *up* y `productos-db` *up* (artefacto **metricas-staging**, `prometheus-targets.json`) |
| **IE1** · Logs centralizados en Loki | Misma ejecución: **1.306 líneas** de log estructurado del servicio en 10 minutos; muestra en `loki-muestra-logs.json` |
| **IE1** · Alertas cargadas y evaluándose | 9 alertas y 4 indicadores (SLI) del servicio en Prometheus; durante la prueba de carga `ProductosHpaEnElMaximo` pasó a *pending*: la alerta reacciona |
| **IE2** · Observabilidad desplegada de forma automatizada | Paso *Instalar observabilidad*: 6 releases de Helm. Grafana 13.3 con datasources Prometheus, Loki y Alertmanager y el dashboard `productos-service` cargado solo desde el ConfigMap (`grafana-*.json`) |
| **IE2** · Kubernetes en la nube (AWS) | [Ejecución 46215074787](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/actions/runs/46215074787/job/141197830907) (push a `main`, v1.4.1): production desplegado en el clúster **k3s de 2 nodos sobre EC2** (`us-east-1`, Kubernetes v1.37.2+k3s1), creado con [`scripts/nube/crear-k3s.sh`](scripts/nube/crear-k3s.sh) ([docs/NUBE.md](docs/NUBE.md)). En el mismo job: observabilidad instalada con Helm en el clúster, rollout por digest desde GHCR y **17 pruebas de humo** OK |
| **IE2** · Monitoreo y trazabilidad en la nube | Misma ejecución: compuerta de SLO cumplida con disponibilidad **100 %**, **0 %** de errores, p95 **4,8 ms**, 3/3 réplicas leídas por Prometheus y **1.319 líneas** de log en Loki. Rolling update con tráfico continuo: **8.857 peticiones y 0 errores**. Balanceo entre las 3 réplicas (16 / 13 / 11 peticiones). Evidencia en el artefacto **metricas-production** (targets, reglas, dashboard y muestra de logs) |
| **IE2** · API pública | `http://77.112.93.197/health` responde `{"status":"ok","version":"1.4.1","almacenamiento":"postgres"}` (disponible mientras las instancias están encendidas; se apagan para cuidar el crédito) |
| **IE3** · Dashboard histórico | [GitHub Pages](https://benjaminstavrakopulos.github.io/devops-ep1-microservicio/): tiempo de despliegue **113 s**, lead time **7,5 min**, cobertura **99,2 %**, CPU **0,028 núcleos**, memoria **53 MiB**, **0 %** de errores 5xx, **0** vulnerabilidades HIGH/CRITICAL |
| **IE3** · Dashboard en tiempo real | Grafana `productos-service: observabilidad y CI/CD` (33 paneles); JSON exportado desde Grafana en `grafana-dashboard-productos.json` |
| **IE5** · Políticas y auditoría en verde | Job *Políticas de cumplimiento (OPA + auditoría)*: 35 reglas, autoverificación con ejemplos inseguros y 12 controles de auditoría (artefacto **reporte-cumplimiento**) |
| **IE5** · La auditoría encontró una brecha real | AUD-12 detectó que `develop` no exigía la rama actualizada; se corrigió y ahora ambas ramas exigen **10 checks** |
| **IE6** · Compuerta de SLO en verde | [Ejecución 46136440592](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/actions/runs/46136440592): disponibilidad 100 %, errores 5xx 0 %, p95 **4,7 ms** con 60 s de tráfico real |
| **IE6** · **El pipeline se detiene** ante fallas críticas | [PR #41](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/41) (contenedor privilegiado + imagen `latest` + `eval` con datos del cliente; lint y tests pasan): **OPA** `SEG-02` y `SEG-03`, **Trivy** `KSV-0017` (HIGH), **SonarCloud** Quality Gate en *ERROR* (*Security Rating* E en código nuevo). Build, e2e y despliegues **no se ejecutaron**; merge **bloqueado** |

### Decisiones técnicas EP3

- **¿Prometheus + Grafana + Loki o CloudWatch?** Usamos los dos, para cosas distintas. Prometheus, Grafana y Loki son estándar en Kubernetes, gratuitos y portables: el mismo stack funciona en kind (staging, en el runner) y en k3s sobre AWS (production), y el pipeline lo consulta en la compuerta de SLO. **AWS CloudWatch** observa los nodos EC2 de production desde fuera del clúster (CPU, memoria, disco, status checks), recibe una copia de los logs de la API y tiene alarmas y un dashboard propios ([docs/NUBE.md](docs/NUBE.md#monitoreo-con-aws-cloudwatch)).
- **¿Por qué la configuración de monitoreo vive con la app?** El ServiceMonitor, las alertas y el dashboard se versionan en `k8s/base` y se despliegan con Kustomize. Un cambio de código y su monitoreo pasan por el mismo PR y la misma revisión, y la política OBS-01/02/03 impide desplegar algo que no se pueda observar.
- **¿Por qué una compuerta de SLO después del despliegue?** Las pruebas de humo verifican que la app responde, pero no *cómo* responde bajo tráfico. La compuerta mide con Prometheus la tasa de errores, la latencia y la disponibilidad reales, y además prueba que el monitoreo funciona de punta a punta (Prometheus lee todas las réplicas, Loki recibe los logs, las reglas están cargadas).
- **¿Por qué OPA/conftest además de Trivy config?** Trivy revisa configuraciones inseguras genéricas. OPA nos permite escribir **nuestras** reglas (observabilidad obligatoria, etiquetas de trazabilidad, PDB por Deployment, acciones de GitHub fijadas) y controles entre recursos.
- **¿Por qué una auditoría que vigila los propios controles?** La forma más fácil de "pasar" un pipeline es bajar un umbral o agregar `continue-on-error`. AUD-03/04/05 convierten eso en un fallo visible que también requiere PR.
- **¿Por qué el historial del dashboard en GitHub Pages?** Los clústeres de staging son efímeros. Pages conserva el historial de cada despliegue sin servidores adicionales y sin generar commits, porque el historial se reconstruye desde el sitio publicado.
- **¿Por qué el pipeline cae en kind si no hay clúster en la nube?** Para que `main` siga siendo verificable aunque se elimine el clúster para no gastar el crédito: sin el secreto `KUBE_CONFIG_NUBE` el job usa kind y el *warning* lo deja explícito en cada ejecución. Si el secreto existe pero las instancias están apagadas, el job falla con un mensaje que indica encenderlas, en vez de desplegar en otro lado sin avisar.

## Evaluación Parcial 1: control de versiones y colaboración

### Estrategia de ramificación

#### Modelos de ramificación evaluados

| Modelo | Ramas | Cómo funciona | Ventajas en equipos cloud | Desventajas | Contexto ideal |
|--------|-------|---------------|---------------------------|-------------|----------------|
| **GitFlow** | `main`, `develop`, `feature/*`, `release/*`, `hotfix/*` | Las funcionalidades se integran en `develop`; las versiones se estabilizan en `release/*` y llegan a `main` etiquetadas; los errores urgentes de producción se corrigen en `hotfix/*`. | Separa claramente producción, integración y desarrollo; permite tener un entorno *staging* (`develop`) y otro *production* (`main`); soporta versiones numeradas y parches sin arrastrar trabajo incompleto. | Más ramas y merges; las ramas largas pueden generar conflictos; el ciclo de entrega es más lento. | Productos con versiones planificadas, varios entornos o necesidad de mantener versiones en producción. |
| **GitHub Flow** | `main` + ramas de corta vida | Se crea una rama desde `main`, se abre un PR, se revisa, se mergea y se despliega de inmediato. | Muy simple; favorece despliegues frecuentes; encaja directo con PRs y GitHub Actions. | Un solo entorno de referencia; no hay un lugar natural para estabilizar una versión ni para hacer hotfixes de versiones antiguas. | Aplicaciones web/SaaS con despliegue continuo y equipos pequeños. |
| **GitLab Flow** | `main` + ramas de entorno (`staging`, `production`) o de versión | Como GitHub Flow, pero los cambios "fluyen" de `main` hacia ramas que representan entornos. | Mapea las ramas a los entornos cloud; es más simple que GitFlow. | Requiere disciplina para propagar los cambios en un solo sentido. | Equipos con entornos de despliegue fijos (dev → staging → prod). |
| **Trunk-based development** | `main` (trunk) + ramas de horas o 1–2 días | Todos integran en el trunk varias veces al día; lo incompleto se oculta con *feature flags*. | Integración realmente continua, casi sin conflictos de merge; es el modelo de los equipos DevOps de alto rendimiento. | Exige muy buena cobertura de pruebas, CI rápida, *feature flags* y madurez del equipo. | Equipos con CI/CD maduro que despliegan varias veces al día. |

#### Modelo elegido: GitFlow

```mermaid
gitGraph
  commit id: "inicial"
  branch develop
  checkout develop
  branch feature/pipeline-ci
  commit id: "ci"
  checkout develop
  merge feature/pipeline-ci
  branch feature/crud-productos
  commit id: "crud"
  checkout develop
  merge feature/crud-productos
  branch feature/filtros-busqueda
  commit id: "filtros"
  checkout develop
  merge feature/filtros-busqueda
  branch release/1.0.0
  commit id: "1.0.0"
  checkout main
  merge release/1.0.0 tag: "v1.0.0"
  checkout develop
  merge release/1.0.0
  checkout main
  branch hotfix/x
  commit id: "fix"
  checkout main
  merge hotfix/x tag: "v1.0.1"
  checkout develop
  merge hotfix/x
```

| Rama | Rol | Entorno asociado en el pipeline |
|------|-----|---------------------------------|
| `main` | Producción, solo versiones etiquetadas | `production` → imagen en GHCR + Kubernetes |
| `develop` | Integración de la próxima versión | `staging` → Kubernetes |
| `feature/*` | Una funcionalidad por rama | CI + e2e Compose en el PR |
| `release/*` | Estabilizar y versionar | CI en el PR hacia `main` |
| `hotfix/*` | Corrección urgente de producción | CI en el PR hacia `main` |

#### Justificación de la elección

Elegimos **GitFlow** sobre las otras alternativas por razones concretas de nuestro proyecto:

**Frente a GitHub Flow:** GitHub Flow despliega cada merge a `main` directo a producción. Es atractivo para SaaS con feature flags, pero no da red de seguridad cuando separas staging de producción: un cambio roto llega a prod sin pasar por staging. Con GitFlow, `develop` alimenta staging y `main` alimenta producción, con releases explícitas entre medio.

**Frente a trunk-based development:** trunk-based exige integrar en `main` varias veces al día, ocultar trabajo incompleto con feature flags y tener una CI ultrarrápida. En un trabajo en pareja, con releases semanales y sin feature flags, ese modelo agrega complejidad sin beneficio. La integración continua la cubrimos con 9 checks obligatorios en cada PR.

**Frente a GitLab Flow:** GitLab Flow crea ramas por entorno (`staging`, `production`). Eso amarra la estructura del repositorio a la infraestructura y complica tener dos entornos apuntando a la misma rama de código. Preferimos ramas por tipo de trabajo (`feature/*`, `release/*`, `hotfix/*`), que reflejan el ciclo de vida del cambio y no su destino de despliegue.

**Evidencia propia:** el hotfix v1.0.1 (`DELETE` de un id inexistente borraba el último producto) se corrigió en `hotfix/*`, se mergeó a `main` para producción y luego se hizo back-merge a `develop`. Ese es exactamente el caso de uso que justifica GitFlow: corregir producción sin arrastrar trabajo incompleto de `develop`. Con GitHub Flow, la corrección habría tenido que esperar al siguiente ciclo.

**Límite honesto:** GitFlow tiene un costo: más ramas, más merges, más disciplina. Si el equipo creciera y adoptara feature flags con una CI más rápida, migraríamos a trunk-based. Hoy, para dos personas con releases semanales, GitFlow es lo que mejor nos calza.

### Control de versiones y releases

El proyecto usa **Versionado Semántico** (`MAJOR.MINOR.PATCH`). Cada integración a `main` se publica con un **tag anotado**, un **GitHub Release** y una entrada en el [CHANGELOG](CHANGELOG.md). La versión también aparece en `GET /health` y en la etiqueta de la imagen Docker.

| Versión | Tipo | Llegó a `main` por | Contenido |
|---------|------|--------------------|-----------|
| [v1.0.0](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.0.0) | MAJOR (primera versión estable) | `release/1.0.0` ([#5](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/5)) | CRUD, filtros, pipeline CI/CD, documentación |
| [v1.0.1](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.0.1) | PATCH | `hotfix/eliminar-producto-inexistente` ([#7](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/7)) | Corrección: `DELETE` de un id inexistente borraba el último producto |
| [v1.0.2](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.0.2) | PATCH | `release/1.0.2` ([#10](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/10)) | Documentación de trazabilidad |
| [v1.1.0](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.1.0) | MINOR | `release/1.1.0` ([#13](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/13)) | Escaneo de secretos en el pipeline y documentación de credenciales |
| [v1.2.0](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.2.0) | MINOR | `release/1.2.0` ([#23](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/23)) | **EP2**: PostgreSQL, pruebas con umbral de cobertura, seguridad en el pipeline, Docker Compose y Kubernetes |
| [v1.2.1](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.2.1) | PATCH | `release/1.2.1` | Mantenimiento: ESLint 10 y agrupación en Dependabot |
| [v1.3.0](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.3.0) | MINOR | `release/1.3.0` ([#43](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/43)) | **EP3**: métricas, logs y alertas (Prometheus, Grafana, Loki), compuerta de SLO, dashboards de CI/CD y políticas de cumplimiento (OPA + auditoría) |
| [v1.3.1](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.3.1) | PATCH | `hotfix/digest-imagen-ghcr` ([#45](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/45)) | Corrección: digest de la imagen publicada en GHCR |
| [v1.4.0](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.4.0) | MINOR | `release/1.4.0` ([#49](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/49)) | **EP3**: production en Kubernetes (k3s) sobre AWS EC2 |
| [v1.4.1](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.4.1) | PATCH | `hotfix/1.4.1` ([#51](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/51)) | Corrección: el pipeline se conecta a AWS solo con el kubeconfig (el plan gratuito bloquea EC2 desde OIDC) |
| [v1.4.2](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.4.2) | PATCH | `release/1.4.2` | Documentación: evidencia del despliegue en AWS y README actualizado |
| [v1.4.3](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.4.3) | PATCH | `release/1.4.3` | Documentación: reflexión personal de la EP3 |
| [v1.5.0](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.5.0) | MINOR | `release/1.5.0` ([#66](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/pull/66)) | **EFT**: malla de servicios Istio, AWS CloudWatch, pruebas dentro del contenedor y publicación en Docker Hub |
| [v1.5.1](https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/releases/tag/v1.5.1) | PATCH | `release/1.5.1` | Documentación: evidencias de la EFT en el README |

```bash
git tag -l -n1                     # tags con su mensaje
gh release list                    # releases publicados
git log v1.0.0..v1.0.1 --oneline   # qué cambió entre dos versiones
```

El proceso para crear una release está en la [guía de buenas prácticas](docs/GUIA-BUENAS-PRACTICAS.md#6-control-de-versiones-y-releases). Todas las ramas `release/*` y `hotfix/*` usadas se conservan en el repositorio como evidencia.

### Convenciones del repositorio

Resumen (el detalle está en la [guía de buenas prácticas](docs/GUIA-BUENAS-PRACTICAS.md)):

- **Ramas:** `<tipo>/<descripcion-en-kebab-case>`, por ejemplo `feature/filtros-busqueda` o `hotfix/eliminar-producto-inexistente`.
- **Commits:** [Conventional Commits](https://www.conventionalcommits.org/es/v1.0.0/), por ejemplo `feat(productos): agregar filtro por categoría`. El pipeline lo valida automáticamente.
- **Merge:** siempre por pull request con *merge commit*; `release/*` y `hotfix/*` se integran en `main` **y** en `develop`.
- **Revisión:** CI en verde + checklist de la plantilla de PR + 1 aprobación (en equipo).
- **Versionado:** SemVer, tags `vX.Y.Z`, GitHub Releases y [CHANGELOG.md](CHANGELOG.md).

---

## Documentación

| Documento | Contenido |
|-----------|-----------|
| [docs/CI-CD.md](docs/CI-CD.md) | Cada etapa del pipeline, su rol en CI/CD y manejo de credenciales |
| [docs/ORQUESTACION.md](docs/ORQUESTACION.md) | Kubernetes y Docker Compose: recursos, escalado, estabilidad y ejecución local |
| [docs/TRAZABILIDAD.md](docs/TRAZABILIDAD.md) | Registro del flujo GitFlow: comandos, PRs, tags y cómo rastrear cada cambio |
| [docs/MONITOREO.md](docs/MONITOREO.md) | Prometheus, Grafana, Loki y Alertmanager: métricas, logs, dashboards, alertas, integración con el pipeline y **cómo tomar decisiones** con cada métrica |
| [docs/CUMPLIMIENTO.md](docs/CUMPLIMIENTO.md) | Políticas OPA, auditoría, SonarCloud, branch protection y las **compuertas que detienen el pipeline** |
| [docs/NUBE.md](docs/NUBE.md) | Despliegue de production en Kubernetes (k3s) sobre AWS EC2: creación, conexión del pipeline, CloudWatch, consumo del crédito y operación |
| [docs/ISTIO.md](docs/ISTIO.md) | Malla de servicios Istio: mTLS, autorización, gestión del tráfico, métricas de red, dashboard y verificación en el pipeline |
| [docs/GUIA-BUENAS-PRACTICAS.md](docs/GUIA-BUENAS-PRACTICAS.md) | Naming de ramas, commits, flujos de merge, revisión, versionado, estructura de carpetas |
| [SECURITY.md](SECURITY.md) | Política de seguridad y controles automáticos |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Pasos rápidos para contribuir |

## Declaración de uso de Inteligencia Artificial

De acuerdo con las indicaciones de la evaluación y la [guía de citación de IA de Bibliotecas Duoc UC](https://bibliotecas.duoc.cl/ia), declaramos lo siguiente:

### Cómo trabajamos

El proyecto lo diseñamos, construimos y validamos nosotros. La IA la usamos como **herramienta de apoyo puntual**, principalmente para resolver errores concretos, entender comportamientos inesperados del pipeline y agilizar tareas repetitivas de documentación. Las decisiones de arquitectura, las estrategias (GitFlow, contenedores, seguridad, orquestación) y las justificaciones técnicas salieron de nuestro criterio y del trabajo iterativo en el repositorio.

### Contexto

El microservicio base (`productos-service`) lo desarrollamos durante la Evaluación Parcial 1. En la EP2 el alcance creció bastante: contenedores, orquestación con Kubernetes, pipeline CI/CD de 13 jobs, pruebas automatizadas con umbral de cobertura, cinco herramientas de seguridad y despliegue automatizado. Todo ese trabajo lo hicimos nosotros, iterando en el repositorio: cada cambio pasó por un PR con revisión y por los 9 checks obligatorios antes de mergearse. La IA nos acompañó en momentos específicos, sobre todo cuando algo fallaba y necesitábamos una segunda mirada para encontrar la causa.

### Uso puntual de IA

| Evaluación | Herramienta | En qué nos apoyó |
|------------|-------------|------------------|
| EP1 | Claude Code (Anthropic, Claude Opus 5.5), octubre 2026 | Correcciones puntuales en el código base del microservicio, ajustes al workflow inicial de GitHub Actions, al Dockerfile, y redacción descriptiva de documentación técnica. |
| EP2 | Claude Code (Anthropic, Claude Opus 5.5), octubre 2026 | Apoyo en la corrección de errores puntuales del pipeline y de la configuración de Kubernetes, ajustes en las pruebas y en el Dockerfile, y redacción descriptiva de la documentación técnica (README, CI-CD, ORQUESTACION). |
| EP3 | Claude Code (Anthropic, Claude Opus 5.5), noviembre 2026 | Apoyo en el despliegue de production en AWS: scripts para crear y operar el clúster k3s en EC2, ajustes del job de despliegue y diagnóstico de los bloqueos del plan gratuito de AWS (EKS y llamadas a EC2 desde OIDC). También en la redacción descriptiva de la documentación (NUBE.md, README, CI-CD y CHANGELOG) y en la preparación de las releases 1.4.x. |
| EFT | Claude Code (Anthropic, Claude Opus 5.5), diciembre 2026 | Apoyo en la etapa `test` del Dockerfile y la publicación en Docker Hub, el script de AWS CloudWatch, la configuración de Istio (instalación con Helm, manifiestos de la malla, dashboard y reglas OPA), el diagnóstico de los fallos de staging al incorporar Istio, y la redacción descriptiva de la documentación (ISTIO.md, NUBE.md, MONITOREO.md, CI-CD, README y CHANGELOG) y de la release 1.5.0. |

### Qué hicimos sin IA

- El **diseño del pipeline** y su orden de jobs.
- Las **decisiones técnicas** de la sección *Decisiones técnicas*.
- La **elección de GitFlow** y su justificación.
- Las **conclusiones y reflexiones personales** de cada integrante (EP1, EP2 y EP3).
- La **implementación de cada cambio**: escritura de manifiestos, scripts, tests, workflow, PRs, resolución de conflictos y merges.

Esas secciones las escribimos nosotros, sin apoyo de IA, como exige la pauta.

### Validación y autoría

Todo lo que pasó por apoyo de IA lo revisamos, probamos y validamos antes de integrarlo. Nada entró al repositorio sin pasar por un PR y por los checks obligatorios. La evidencia está en el repo:

- **Más de 100 ejecuciones del pipeline** con resultados verificables.
- **PR #19 bloqueado** por una dependencia vulnerable (CVE-2021-23337), mostrando que los controles funcionan.
- **PR #22** con los 12 checks en verde.
- **113 pruebas automatizadas** con ~99% de cobertura de líneas.
- **Branch protection** en `main` y `develop`: rechaza push directo y exige PR con 10 checks obligatorios.
- **Hotfix v1.0.1** corregido en producción sin arrastrar trabajo de `develop`.

Ambos asumimos la autoría del proyecto y respondemos por su funcionamiento y por entender cada decisión técnica.

### Cita sugerida (formato APA)

Anthropic. (2026). *Claude Code* (Claude Opus 5.5) [Modelo de lenguaje de gran tamaño]. https://claude.com/claude-code

## Conclusiones y reflexión personal

### EP1

#### Reflexión de Bastián Lazo

Este trabajo me permitió aplicar conceptos que ya conocía de Git, pero con un nivel de orden mayor al que estaba utilizando anteriormente. Si bien estaba acostumbrado a utilizar diversas ramas, en este caso le di mayor importancia todavía a mantener ese orden e historial de trabajo en diversas ramas del repositorio.

El mayor desafío fue la configuración de GitHub Actions, en concreto la gestión de credenciales en Firebase sin escribirlas directamente en el código, que era algo que pasaba por alto en mis proyectos anteriores.

Esta experiencia me demostró que seguir un flujo de trabajo definido aporta demasiado valor y orden al proyecto, además de poder trabajar con más confianza al momento de implementar cambios gracias a contar con una etapa de revisión previa a su integración en producción.

#### Reflexión de Benjamín Stavrakopulos

Con este trabajo pude entender mejor varias cosas que antes conocía más que nada de teoría. Una de ellas fue el tema de las credenciales de Firebase, ya que al principio podría parecer normal dejarlas dentro del proyecto, pero al subirlo a GitHub eso puede terminar exponiendo información que no debería ser pública. Por eso fue importante usar los secretos de GitHub y así poder ocupar esas credenciales en el workflow sin dejarlas directamente en el repositorio.

También me sirvió bastante poder hacer funcionar el workflow y ver que realmente se podía automatizar el despliegue. Antes veía DevOps más relacionado con Git, GitHub y el manejo de ramas, pero haciendo este trabajo me quedó más claro que también tiene que ver con automatizar procesos, revisar los cambios antes de subirlos y tratar de mantener el proyecto más ordenado y seguro.

Más adelante se podrían agregar más pruebas automáticas al workflow y también incluir el backend, para que no solamente se revise y despliegue una parte del proyecto.

### EP2

#### Reflexión de Bastián Lazo

En esta segunda evaluación el pipeline creció bastante, pasamos de solo automatizar el despliegue a sumar contenedores, pruebas con umbral de cobertura, análisis de seguridad, despliegue a Kubernetes y orquestación. Al principio era harta información nueva, pero a medida que fuimos armando el workflow se entendió cómo se conectaba cada parte.

Lo que más me costó fue la orquestación con varias réplicas. En la EP1 el proyecto funcionaba como una sola instancia y eso no se pensaba, pero al probar el escalado apareció el problema del estado en memoria, cada réplica manejaba datos por su lado. Tuvimos que ajustar la lógica para que el estado viviera fuera del contenedor. En ese momento varias cosas teoricas pasadas en clase las comence a conectar con estos problemas que se nos fueron presentando.

También me sirvió ver cómo los controles de seguridad actúan de verdad. Un PR quedó bloqueado automáticamente al detectar una dependencia vulnerable, sin que nadie tuviera que revisarlo a mano. Eso cambia la forma de trabajar, porque permite avanzar con más confianza sabiendo que hay etapas que revisan antes de llegar a producción. Mi aporte al trabajo en pareja estuvo en la parte de orquestación con Kubernetes y en varias etapas del pipeline de pruebas y validaciones.

#### Reflexión de Benjamín Stavrakopulos

En esta segunda evaluación pude profundizar bastante más en lo que significa trabajar con DevOps, ya que pasamos de tener un pipeline relativamente sencillo a implementar un flujo mucho más completo, donde se integran pruebas automatizadas, análisis de seguridad, contenedores y despliegues con Kubernetes.

Una de las cosas que más me sirvió fue trabajar con Docker y Kubernetes, porque pude entender mejor cómo funciona una aplicación cuando necesita ejecutarse en diferentes entornos y soportar varias instancias al mismo tiempo. También aprendí la importancia de utilizar una base de datos externa, como PostgreSQL, en lugar de depender únicamente de la memoria de la aplicación, especialmente cuando se trabaja con múltiples réplicas.

Otro aspecto que considero importante fue implementar controles de seguridad dentro del pipeline. Al principio podía parecer que eran pasos adicionales, pero al ver cómo una dependencia vulnerable podía bloquear automáticamente un Pull Request, entendí que estas herramientas cumplen un papel fundamental para evitar que errores o problemas de seguridad lleguen a producción.

En general, este trabajo me permitió llevar a la práctica muchos de los conceptos vistos en clases y entender cómo se relacionan entre sí dentro de un proyecto real. Creo que uno de los mayores aprendizajes fue darme cuenta de que DevOps no consiste solamente en automatizar despliegues, sino también en mantener un proceso de desarrollo ordenado, seguro y confiable. Sin duda, hay aspectos que todavía puedo seguir mejorando, pero siento que esta experiencia me entregó una base mucho más sólida para enfrentar proyectos de este tipo en el futuro.

### EP3

#### Reflexión de Bastián Lazo

En esta tercera evaluación seguimos aumentando la complejidad del pipeline, esta vez incorporando herramientas de monitoreo como Prometheus, Grafana y Loki, además de políticas de cumplimiento y el despliegue en la nube mediante AWS. Si bien en la evaluación anterior ya contábamos con diversas etapas de validación, en esta pude entender mejor la importancia de seguir revisando el comportamiento de la aplicación incluso después de su despliegue.

Mi aporte al trabajo en pareja estuvo principalmente en la implementación del despliegue en AWS, siendo también una de las cosas que más me costó durante esta evaluación, debido a las limitaciones del plan gratuito y los problemas que tuvimos al conectar el pipeline con el entorno en la nube. Esto nos llevó a buscar distintas alternativas hasta conseguir que el despliegue funcionara correctamente.

Algo que me pareció bastante interesante fue poder visualizar las métricas de la aplicación en tiempo real, como el consumo de recursos, los tiempos de respuesta y la disponibilidad de las réplicas. También le encontré bastante sentido a incorporar validaciones en base a estas métricas, ya que un despliegue exitoso no significa necesariamente que la aplicación esté funcionando de la manera esperada.

Haciendo una comparación con la primera evaluación, considero que el proyecto evolucionó bastante y que a medida que fuimos incorporando nuevas herramientas pude conectar diversos conceptos vistos en clases. Esta experiencia también me permitió identificar varias cosas que pasaba por alto en mis proyectos anteriores. Me quedo principalmente con la importancia de mantener un flujo de trabajo automatizado, seguro y que permita detectar problemas de manera temprana, algo que espero aplicar en mis futuros proyectos.

#### Reflexión de Benjamín Stavrakopulos

Durante este trabajo fui aprendiendo varias cosas que al principio no tenía tan claras, especialmente sobre cómo se relacionan las distintas herramientas que fuimos incorporando al proyecto. A medida que avanzábamos en las evaluaciones, el trabajo se fue haciendo más complejo y tuvimos que ir resolviendo distintos problemas, lo que me ayudó a entender mejor cómo funciona todo en la práctica.

Una de las cosas que más me costó fue el despliegue en AWS, principalmente por las conexiones con la nube y las limitaciones que nos encontramos al utilizar los 100 dólares de créditos gratuitos que ofrece la plataforma al crear una cuenta. Esto nos obligó a buscar alternativas y ajustar algunas cosas para lograr que el despliegue funcionara correctamente, lo que también fue una parte importante de mi aprendizaje.

## Autores

- **Bastián Lazo** – [@BastianLazo](https://github.com/BastianLazo)
- **Benjamín Stavrakopulos** – [@BenjaminStavrakopulos](https://github.com/BenjaminStavrakopulos)

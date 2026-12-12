# Políticas de cumplimiento y compuertas del pipeline

Este documento describe las políticas de cumplimiento automatizadas del proyecto y **cómo el pipeline se detiene** ante una falla crítica de seguridad o de calidad.

## Contenido

- [Capas de cumplimiento](#capas-de-cumplimiento)
- [Políticas como código (OPA / conftest)](#políticas-como-código-opa--conftest)
- [Auditoría automatizada del repositorio](#auditoría-automatizada-del-repositorio)
- [SonarCloud y Quality Gate](#sonarcloud-y-quality-gate)
- [Protección de ramas](#protección-de-ramas)
- [Compuertas: dónde y por qué se detiene el pipeline](#compuertas-dónde-y-por-qué-se-detiene-el-pipeline)
- [Demostración: el pipeline se detiene](#demostración-el-pipeline-se-detiene)
- [Cómo agregar o cambiar una política](#cómo-agregar-o-cambiar-una-política)

## Capas de cumplimiento

| Capa | Herramienta | Qué garantiza | Momento |
|------|-------------|---------------|---------|
| Proceso | **Branch protection** + CODEOWNERS + plantilla de PR | Nada llega a `main`/`develop` sin PR y sin los checks obligatorios | Antes del merge |
| Convenciones | Validación de **Conventional Commits** | Historial legible y CHANGELOG trazable | PR |
| Calidad de código | **SonarCloud** (Quality Gate) + ESLint + umbral de cobertura | Sin bugs, vulnerabilidades ni *code smells* nuevos; cobertura ≥ 90/85/90 | Cada ejecución |
| Secretos | **gitleaks** + *secret scanning* / *push protection* de GitHub | Sin credenciales en el historial | Cada ejecución |
| Dependencias | **npm audit**, **Dependency Review**, **Dependabot**, licencias (AUD-06) | Sin vulnerabilidades altas conocidas, sin licencias incompatibles | Cada ejecución + semanal |
| Infraestructura | **kubeconform**, **Trivy config**, **políticas OPA** | Manifiestos válidos, seguros, operables y **observables** | Cada ejecución |
| Imagen | **Trivy** + SBOM | Sin vulnerabilidades HIGH/CRITICAL con parche | Cada ejecución |
| Gobierno | **Auditoría propia** ([`scripts/auditoria-cumplimiento.sh`](../scripts/auditoria-cumplimiento.sh)) | Que nadie relaje los controles anteriores | Cada ejecución + semanal |
| Ejecución | **Compuerta de SLO** (Prometheus + Loki) | La versión desplegada cumple disponibilidad, errores y latencia | Después de cada despliegue |

## Políticas como código (OPA / conftest)

[Open Policy Agent](https://www.openpolicyagent.org/) evalúa reglas escritas en Rego sobre los archivos del repositorio; [conftest](https://www.conftest.dev/) lo integra en el pipeline. Las políticas están en [`policies/`](../policies) y se ejecutan en el job **Políticas de cumplimiento (OPA + auditoría)**, que es obligatorio para construir la imagen.

### Kubernetes ([`policies/kubernetes/kubernetes.rego`](../policies/kubernetes/kubernetes.rego))

Se evalúan sobre los manifiestos **renderizados** de staging, production y nube (lo que realmente se aplica), con `--combine` para hacer controles entre recursos.

| Id | Regla | Referencia |
|----|-------|------------|
| SEG-01 / SEG-02 | Imagen con tag o digest explícito; prohibido `latest` | Trazabilidad, reproducibilidad |
| SEG-03 | Sin contenedores privilegiados | CIS 5.2.1 / Pod Security |
| SEG-04 | `allowPrivilegeEscalation: false` | CIS 5.2.5 |
| SEG-05 | Sistema de archivos raíz de solo lectura | CIS 5.7 |
| SEG-06 | `capabilities.drop: [ALL]` | CIS 5.2.7–5.2.9 |
| SEG-07 | `runAsNonRoot: true` | CIS 5.2.6 |
| SEG-08 / SEG-09 | Sin `hostNetwork`/`hostPID`/`hostIPC` ni volúmenes `hostPath` | CIS 5.2.2–5.2.4 |
| SEG-10 | Ningún `Secret` versionado en los manifiestos | Gestión de secretos |
| SEG-11 | Namespaces con Pod Security `restricted` | Pod Security Standards |
| SEG-12 | Sin Services `NodePort` | Superficie de ataque |
| OPS-01 / OPS-02 | `requests` de CPU y memoria y `limits` de memoria | Scheduler, HPA, OOM |
| OPS-03 | `livenessProbe` y `readinessProbe` | Autorreparación, rolling update sin caída |
| OPS-04 | Etiquetas `app.kubernetes.io/name`, `part-of` y `environment` | Trazabilidad, selección en monitoreo |
| OPS-05 | Deployments con ≥ 2 réplicas | Disponibilidad |
| OPS-06 | Cada Deployment con su PodDisruptionBudget | Mantenimientos sin caída |
| **OBS-01** | Cada Deployment/StatefulSet con un **ServiceMonitor** | Observabilidad obligatoria |
| **OBS-02** | El despliegue incluye **reglas de alerta** (PrometheusRule) | Observabilidad obligatoria |
| **OBS-03** | El despliegue incluye un **dashboard de Grafana** versionado | Observabilidad obligatoria |
| **MESH-01** | Namespaces con `istio-injection=enabled` | Malla de servicios: mTLS y métricas de red |
| **MESH-02** | Ninguna carga se excluye de la malla (`sidecar.istio.io/inject: "false"`) | Sin tráfico fuera del control de la malla |
| **MESH-03** | Con base de datos (StatefulSet), un `PeerAuthentication` en modo **STRICT** | Cifrado y autenticación obligatorios hacia los datos |
| OPS-07 (advertencia) | Contenedores sin límite de CPU | No bloquea |

### Dockerfile ([`policies/dockerfile/dockerfile.rego`](../policies/dockerfile/dockerfile.rego))

| Id | Regla | CIS Docker Benchmark |
|----|-------|----------------------|
| DOC-01 / DOC-02 | Imagen base con tag explícito, nunca `latest` | 4.2 / 5.27 |
| DOC-03 / DOC-04 | Declara `USER` y el último no es root | 4.1 |
| DOC-05 | No usa `ADD` con URLs remotas | 4.9 |
| DOC-06 | Declara `HEALTHCHECK` | 4.6 |
| DOC-07 | No define credenciales con `ENV`/`ARG` | 4.10 |
| DOC-08 | Incluye el label OCI `org.opencontainers.image.revision` | Trazabilidad |

### Workflows de GitHub Actions ([`policies/workflows/workflows.rego`](../policies/workflows/workflows.rego))

| Id | Regla | Riesgo que evita |
|----|-------|------------------|
| GHA-01 / GHA-02 | Acciones con versión fijada, nunca `@main`/`@master` | Cadena de suministro: una acción comprometida entra sin revisión |
| GHA-03 / GHA-04 | `permissions` declarados a nivel global, nunca `write-all` | Mínimo privilegio del `GITHUB_TOKEN` |
| GHA-05 | Prohibido `pull_request_target` | Ejecución de código de forks con secretos |
| GHA-06 | No interpolar títulos/cuerpos de PRs, issues o commits en `run` | Inyección de comandos |

### Autoverificación de las políticas

Una política que no detecta nada es peor que no tenerla, porque da una falsa sensación de seguridad. Por eso [`policies/pruebas/`](../policies/pruebas) contiene un manifiesto, un Dockerfile y un workflow **inseguros a propósito**. En cada ejecución, el pipeline comprueba que las tres familias de políticas los **rechazan**. Si alguien debilita una regla hasta que deja pasar esos ejemplos, el paso *Verificar que las políticas detectan violaciones* falla.

## Auditoría automatizada del repositorio

[`scripts/auditoria-cumplimiento.sh`](../scripts/auditoria-cumplimiento.sh) cubre lo que las herramientas genéricas no ven: que **los propios controles no se debiliten**. Genera `auditoria-cumplimiento.json` (artefacto **reporte-cumplimiento**) y una tabla en el *Job Summary*.

| Id | Control | Por qué |
|----|---------|---------|
| AUD-01 | Archivos de gobierno (README, SECURITY, CONTRIBUTING, CHANGELOG, CODEOWNERS, plantilla de PR, Dependabot…) | Proceso documentado |
| AUD-02 | Sin `.env`, llaves privadas ni kubeconfig versionados | Secretos |
| AUD-03 | El umbral de cobertura en `package.json` sigue en ≥ 90/85/90 | **Anti-manipulación**: bajar el umbral para que pase el pipeline queda bloqueado |
| AUD-04 | `sonar.qualitygate.wait=true` | **Anti-manipulación** del Quality Gate |
| AUD-05 | npm audit, gitleaks, Trivy y Dependency Review siguen con código de salida de error; ningún `continue-on-error: true` | **Anti-manipulación** de los controles de seguridad |
| AUD-06 | Licencias de las ~84 dependencias de producción en una lista permitida (MIT, ISC, Apache-2.0, BSD…) | Cumplimiento legal |
| AUD-07 | Dependencias sin `*`, `latest` ni `>=`; `package-lock.json` versionado | Builds reproducibles |
| AUD-08 | Sin `console.*` en `src/` | Logs estructurados (llegan a Loki con nivel y `requestId`) |
| AUD-09 | Endpoint `/metrics` presente | Observabilidad |
| AUD-10 | La versión de `package.json` tiene su entrada en el CHANGELOG | Trazabilidad de releases |
| AUD-11 | Node coherente entre `.nvmrc`, `engines` y el Dockerfile | Lo probado es lo desplegado |
| AUD-12 | Branch protection de `main` y `develop`: ≥ 9 checks, rama actualizada, sin force push ni borrado | Proceso (requiere el secreto `AUDIT_TOKEN`) |

El workflow [`auditoria-semanal.yml`](../.github/workflows/auditoria-semanal.yml) ejecuta cada lunes la auditoría, las políticas y `npm audit` sobre `main`, aunque no haya cambios: así se detectan vulnerabilidades nuevas publicadas para dependencias que no cambiaron. Si algo falla, abre un issue con la etiqueta `cumplimiento`.

## SonarCloud y Quality Gate

- Analiza bugs, vulnerabilidades, *security hotspots*, *code smells*, duplicación y cobertura (`sonar-project.properties`).
- `sonar.qualitygate.wait=true`: el job espera el veredicto del Quality Gate y **falla si no se aprueba**. Como la construcción de la imagen depende de este job, un Quality Gate rojo detiene todo lo que viene después.
- El Quality Gate *Sonar way* se aplica al **código nuevo**: sin bugs ni vulnerabilidades nuevas, hotspots revisados, cobertura ≥ 80% y duplicación ≤ 3%.

## Protección de ramas

`main` y `develop` están protegidas:

- **Pull request obligatorio**; los pushes directos se rechazan (`GH006: Protected branch update failed`).
- **Checks obligatorios** (10): lint y tests en Node 22 y 24, SonarCloud, gitleaks, npm audit, Dependency Review, validación de manifiestos, **políticas de cumplimiento**, build + Trivy y e2e con Docker Compose.
- **Rama actualizada** con la base antes del merge (`strict`), así los checks se ejecutan sobre el resultado real del merge.
- Las revisiones aprobadas se descartan si llegan commits nuevos.
- Sin force push ni eliminación de la rama.

La auditoría AUD-12 detectó que `develop` no exigía la rama actualizada; se corrigió al incorporar el check de políticas.

## Compuertas: dónde y por qué se detiene el pipeline

```mermaid
flowchart LR
  subgraph G1["Compuerta 1 · PR"]
    c["Commits"]; dr["Dependency Review"]
  end
  subgraph G2["Compuerta 2 · Código y configuración"]
    t["Tests + cobertura"]; s["SonarCloud QG"]; g["gitleaks"]; a["npm audit"]; o["OPA + auditoría"]; m["Manifiestos / Trivy config"]
  end
  subgraph G3["Compuerta 3 · Imagen"]
    tv["Trivy HIGH/CRITICAL"]; sm["Smoke test"]
  end
  subgraph G4["Compuerta 4 · Ejecución"]
    ro["Rollout + humo"]; slo["SLO: errores, p95,<br/>disponibilidad, logs"]
  end
  G1 --> G2 --> G3 --> G4 --> ok["Versión promovida"]
  G2 -. "falla" .-> x2["Sin build ni deploy<br/>PR bloqueado / issue de seguridad"]
  G3 -. "falla" .-> x3["Imagen no publicada"]
  G4 -. "falla" .-> x4["Rollback automático<br/>job en rojo"]
```

| Falla crítica | Quién la detecta | Efecto |
|---------------|------------------|--------|
| Vulnerabilidad alta en una dependencia | npm audit / Dependency Review | El build no se ejecuta; PR bloqueado; issue `seguridad` en develop/main |
| Credencial filtrada | gitleaks | Ídem |
| Bug o vulnerabilidad en el código nuevo | SonarCloud Quality Gate | Ídem |
| Cobertura bajo 90/85/90 o pruebas fallidas | `npm run test:ci` | Ídem |
| Contenedor privilegiado, sin límites, sin sondas o sin monitoreo | Políticas OPA | Ídem |
| Alguien relaja un umbral o un control | Auditoría AUD-03/04/05 | Ídem |
| Imagen con CVE HIGH/CRITICAL con parche | Trivy | No se publica ni se despliega |
| La app no arranca o falla el humo | Rollout + smoke test | Rollback automático |
| La versión desplegada tiene errores o latencia sobre el SLO | Compuerta de SLO (Prometheus) | Rollback automático; queda registrada en el historial como fallo de cambio |

Además, el job **Alerta de seguridad** abre o actualiza un issue `seguridad` cuando falla un control de seguridad en `develop` o `main`, con una tabla del resultado de cada control.

## Demostración: el pipeline se detiene

Las evidencias están enlazadas en la sección *Evidencias EP3* del [README](../README.md#evaluación-parcial-3-observabilidad-y-cumplimiento). La demostración principal es un PR que **nunca se mergea** e introduce a propósito:

1. **Una falla de seguridad en la infraestructura**: el Deployment de la API pasa a ser privilegiado y usa la imagen `latest`.
2. **Una falla de calidad y seguridad en el código**: un endpoint que evalúa con `eval()` texto enviado por el cliente (inyección de código).

Resultado esperado y verificado:

- *Políticas de cumplimiento* en rojo con `SEG-02` y `SEG-03`.
- *SonarCloud* en rojo: Quality Gate rechazado por la vulnerabilidad nueva.
- *Build de imagen*, *e2e* y cualquier despliegue: **no se ejecutan** (`skipped`).
- El PR queda **bloqueado**: no se puede mergear porque los checks obligatorios fallaron.

## Cómo agregar o cambiar una política

1. Agregar la regla `deny` (bloquea) o `warn` (solo informa) en el `.rego` que corresponda, con un id y un mensaje que diga qué corregir.
2. Agregar un caso que la viole en `policies/pruebas/` para que la autoverificación la cubra.
3. Probar localmente:

   ```bash
   kustomize build k8s/overlays/staging > /tmp/staging.yaml
   conftest test --combine -p policies/kubernetes --namespace kubernetes /tmp/staging.yaml
   conftest test --combine -p policies/kubernetes --namespace kubernetes policies/pruebas/k8s-inseguro.yaml   # debe fallar
   bash scripts/auditoria-cumplimiento.sh
   ```

4. Abrir un PR. Las excepciones también se hacen por PR, modificando la regla con una justificación en el código: no existen excepciones invisibles.

# Changelog

Todos los cambios relevantes de este proyecto se documentan en este archivo.

El formato se basa en [Keep a Changelog](https://keepachangelog.com/es-ES/1.1.0/) y el proyecto usa [Versionado Semántico](https://semver.org/lang/es/).

## [No publicado]

## [1.5.1] - 2026-12-12

### Documentación
- Sección de la EFT en el README con las evidencias de la versión 1.5.0 en production: pruebas dentro del contenedor, Istio en el clúster de AWS, mTLS medido por la compuerta de SLO y pruebas de orquestación (#68).

## [1.5.0] - 2026-12-11

### Agregado
- **Malla de servicios Istio 1.32.1** en staging y production ([docs/ISTIO.md](docs/ISTIO.md)): instalación con Helm en el pipeline (`scripts/instalar-istio.sh`, Istio CNI para mantener Pod Security *restricted*, native sidecars); mTLS en el namespace y **obligatorio** hacia PostgreSQL con autorización por identidad; `DestinationRule` y `VirtualService` con balanceo, reintentos seguros, timeouts y *circuit breaker*; métricas de Envoy en Prometheus (PodMonitor), log de acceso en Loki y dashboard de Grafana; verificación de la malla en la compuerta de SLO; reglas OPA MESH-01 a MESH-03.
- **AWS CloudWatch** para el clúster de production ([`scripts/nube/cloudwatch-k3s.sh`](scripts/nube/cloudwatch-k3s.sh)): agente en los 2 nodos EC2 con rol IAM propio, métricas de memoria y disco, logs de la API en CloudWatch Logs, métrica de errores desde los logs, 7 alarmas (con correo opcional por SNS) y dashboard `productos-k3s`. `eliminar-k3s.sh` también lo elimina.
- Pruebas unitarias e integración **dentro de un contenedor**: etapa `test` en el Dockerfile que el job *Build de imagen* construye y ejecuta sin red antes de construir la imagen final.
- Publicación de la imagen en **Docker Hub** (además de GHCR) en el job *Publicar imagen*, con los secretos `DOCKERHUB_USERNAME` y `DOCKERHUB_TOKEN`; si no están, se avisa y se sigue.

### Seguridad
- `npm audit fix`: `cross-spawn` 7.1.2 (vulnerabilidad crítica) y `minimatch` 11.0.12, ambas dependencias de desarrollo.

### Documentación
- Reflexión personal de la EP3 de Benjamín Stavrakopulos en *Conclusiones y reflexión personal* (tomada del #59).
- README: tabla de versiones hasta la 1.5.0 y uso de IA en la EFT.

## [1.4.3] - 2026-11-29

### Documentación
- Reflexión personal de la EP3 de Bastián Lazo en *Conclusiones y reflexión personal* (#56).

## [1.4.2] - 2026-11-28

### Documentación
- Evidencia del primer despliegue de production en AWS en el README (IE2): clúster k3s de 2 nodos, compuerta de SLO, rolling update sin errores y URL pública (#53).
- README y CI-CD.md actualizados: production en AWS en el diagrama y la tabla de jobs, overlay `nube`, tabla de versiones hasta la 1.4.2 y cifras actuales de pruebas, cobertura y checks.

## [1.4.1] - 2026-11-28

### Corregido
- El despliegue de production en AWS fallaba: el plan gratuito de AWS bloquea con una *Service Control Policy* las llamadas a EC2 desde el rol que asume el pipeline por OIDC. El job ahora se conecta solo con el kubeconfig (`KUBE_CONFIG_NUBE`, certificado de cliente) y ya no usa la API de AWS; el puerto 6443 queda abierto, protegido por TLS y el certificado.
- `crear-k3s.sh` ya no crea el rol IAM de GitHub ni pide `AWS_ROLE_ARN` / `AWS_REGION`; las instancias deben estar encendidas antes de desplegar (`operar-k3s.sh encender`).

## [1.4.0] - 2026-11-28

### Cambiado
- Production se despliega en **Kubernetes (k3s) sobre 2 instancias EC2 de AWS** en lugar de Azure AKS. El clúster se crea con `scripts/nube/crear-k3s.sh` y se opera con `operar-k3s.sh` (apagar, encender, acceso) y `eliminar-k3s.sh`. Se eligió k3s porque el plan gratuito de AWS bloquea EKS (#48).
- El pipeline se autentica en AWS por **OIDC** (rol IAM restringido al environment `production` de este repositorio, con permisos mínimos), sin llaves de larga duración; enciende las instancias si están apagadas y abre la API de Kubernetes solo para la IP del runner durante el despliegue (#48).

### Eliminado
- Scripts de Azure AKS (`crear-aks.sh`, `eliminar-aks.sh`) y la variable `NUBE_PROVEEDOR`.

## [1.3.1] - 2026-11-28

### Corregido
- El job *Publicar imagen en GHCR* tomaba el primer `RepoDigests` de la imagen; en los runners con Docker y *containerd image store* ese es el digest local, y production intentaba descargar `productos-service@sha256:…` sin el registro. Ahora el digest se obtiene de la respuesta de `docker push`. El rollout fallido se detuvo con rollback automático (falló antes de la compuerta de SLO, por eso no aparece en el historial del dashboard, que registra los despliegues que llegan a la compuerta).

## [1.3.0] - 2026-11-28

### Agregado
- Métricas Prometheus en `GET /metrics` (tráfico, errores, latencia, CPU, memoria, event loop y versión desplegada), logs JSON estructurados y cabecera `X-Request-Id` para seguir cada petición (#40).
- Stack de observabilidad instalado por el pipeline con Helm: Prometheus, Alertmanager, Grafana, Loki, Grafana Alloy y Pushgateway, más postgres-exporter como sidecar de la base de datos (#40).
- ServiceMonitor, 9 alertas con su decisión técnica, indicadores SLI y dashboard de Grafana versionados junto a la app (#40).
- Compuerta de SLO después de cada despliegue (errores < 1%, p95 < 500 ms, 100% de réplicas, logs en Loki) con rollback automático (#40).
- Métricas del pipeline (cobertura, pruebas, tiempo de despliegue, lead time y vulnerabilidades) en Grafana y dashboard histórico en GitHub Pages (#40).
- Despliegue de production en Azure Kubernetes Service (overlay `nube`), con kind como respaldo si no hay clúster configurado (#40).
- Políticas de cumplimiento con OPA/conftest (35 reglas, con autoverificación) y auditoría automatizada del repositorio con 12 controles; nuevo check obligatorio (#40).
- Auditoría de cumplimiento semanal programada sobre `main` (#40).

### Corregido
- Vulnerabilidad alta de `body-parser` (GHSA-27r3-jxmh-p828) que hacía fallar `npm audit` (#40).

### Seguridad
- `/metrics` no se expone a través del balanceador Nginx; la prueba e2e lo verifica (#40).
- `develop` exige la rama actualizada antes del merge, igual que `main` (detectado por la auditoría AUD-12).

### Documentación
- `docs/MONITOREO.md`, `docs/CUMPLIMIENTO.md`, `docs/NUBE.md` y la sección EP3 del README con las evidencias (#40, #41).

## [1.2.2] - 2026-10-16

### Documentación
- README completo con autoría en pareja (Bastián Lazo y Benjamín Stavrakopulos).
- Sección *Decisiones técnicas* con las justificaciones de cada elección.
- Justificación de la elección de GitFlow frente a otros modelos.
- Declaración de uso de IA reescrita con el alcance real.
- Reflexiones personales de EP1 y EP2 de cada integrante.
- Evidencias adicionales: tamaño de imagen, runs cancelled/failed, hallazgo LOW aceptado y branch protection.

## [1.2.1] - 2026-10-16

### Mantenimiento
- `eslint` y `@eslint/js` actualizados a la versión 10, juntos por ser peer dependencies (#28). Reemplaza los PRs de Dependabot #24 y #25, que fallaban por separado.
- Grupo `eslint` en Dependabot para proponer ambos paquetes en un solo PR (#28).

## [1.2.0] - 2026-10-16

### Agregado
- Persistencia en PostgreSQL seleccionable por `DATABASE_URL`, con inicialización segura entre réplicas (advisory lock) y restricciones en la base de datos (#16).
- Endpoint `/ready` (readiness), apagado ordenado ante `SIGTERM`, reintentos de conexión con espera exponencial, cabeceras de seguridad (helmet) y límite de 10 KB por petición (#16, #20).
- `/health` informa commit, instancia y tipo de almacenamiento (#16, #20).
- Pruebas unitarias separadas de las de integración y umbral de cobertura obligatorio (90/85/90) (#15).
- Dockerfile optimizado: labels OCI, caché de BuildKit, sin npm/yarn en la imagen final (#17).
- Orquestación con Docker Compose: Nginx + API x3 + PostgreSQL, con prueba e2e en cada PR (#17).
- Orquestación con Kubernetes (Kustomize): Deployment, HPA, PDB, StatefulSet, NetworkPolicy y Pod Security *restricted*; deploy automático a staging y production con rollback (#20).
- Seguridad en el pipeline: Dependabot, `npm audit`, Dependency Review, Trivy (imagen e IaC), SBOM, kubeconform y alertas por issue (#18, #20).
- Análisis de código con SonarCloud y Quality Gate bloqueante (#21).

### Documentación
- README con el pipeline, la calidad y la trazabilidad; `docs/ORQUESTACION.md`; `docs/CI-CD.md` y guía actualizados (#22).

## [1.1.0] - 2026-10-15

### Agregado
- Escaneo de secretos con gitleaks en el pipeline: revisa todo el historial y bloquea el build si encuentra credenciales (#12).

### Documentación
- Manejo de credenciales con GitHub Secrets en `docs/CI-CD.md` (#12).
- Sección de control de versiones y releases en el README (#12).

## [1.0.2] - 2026-10-15

### Documentación
- Registro de la simulación del flujo GitFlow y guía de trazabilidad en `docs/TRAZABILIDAD.md` (#9).

## [1.0.1] - 2026-10-15

### Corregido
- `DELETE /api/productos/:id` con un id inexistente respondía `204` y eliminaba el último producto del catálogo (`splice(-1, 1)`). Ahora responde `404` sin modificar los datos.

## [1.0.0] - 2026-10-15

### Agregado
- Endpoints `PUT`, `PATCH` y `DELETE` para completar el CRUD de productos (#2).
- Filtros por categoría, texto y rango de precio, y ordenamiento en `GET /api/productos` (#3).
- Pipeline CI/CD en GitHub Actions: validación de commits, lint, tests en Node 22/24, build de imagen Docker con smoke tests, deploy a staging simulado y publicación en GHCR (#1).
- Dockerfile multi-etapa y `docker-compose.yml` como entorno cloud simulado (#1).
- Guía de buenas prácticas, documentación del pipeline, plantilla de PR y CODEOWNERS (#4).

## [0.1.0] - 2026-10-15

### Agregado
- Versión inicial del microservicio: `GET /health`, `GET /api/productos`, `GET /api/productos/:id` y `POST /api/productos`.

[No publicado]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.5.1...HEAD
[1.5.1]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.5.0...v1.5.1
[1.5.0]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.4.3...v1.5.0
[1.4.3]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.4.2...v1.4.3
[1.4.2]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.4.1...v1.4.2
[1.4.1]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.3.1...v1.4.0
[1.3.1]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.2.1...v1.3.0
[1.2.1]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.0.2...v1.1.0
[1.0.2]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/compare/616772e...v1.0.0
[0.1.0]: https://github.com/BenjaminStavrakopulos/devops-ep1-microservicio/commit/616772e

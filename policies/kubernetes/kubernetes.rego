# Políticas de cumplimiento para los manifiestos de Kubernetes renderizados (staging, production, nube).
# Se evalúan con conftest en el pipeline: cualquier "deny" detiene el pipeline antes del build.
# Se ejecuta con --combine para poder hacer controles entre recursos (p. ej. que cada Deployment tenga monitoreo).
package kubernetes

import rego.v1

# Todos los documentos YAML, sin importar de qué archivo vienen
documentos contains doc if {
	some archivo in input
	some doc in archivo.contents
	is_object(doc)
}

documentos contains doc if {
	some archivo in input
	doc := archivo.contents
	is_object(doc)
	doc.kind
}

cargas := {"Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob"}

pod_spec(doc) := doc.spec.template.spec if doc.kind != "CronJob"

pod_spec(doc) := doc.spec.jobTemplate.spec.template.spec if doc.kind == "CronJob"

contenedores(doc) := array.concat(object.get(pod_spec(doc), "containers", []), object.get(pod_spec(doc), "initContainers", []))

nombre(doc) := sprintf("%s/%s", [doc.kind, doc.metadata.name])

# --- Seguridad de los contenedores (CIS Kubernetes Benchmark / Pod Security "restricted") ---

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some c in contenedores(doc)
	not regex.match(`(:[\w.-]+|@sha256:[a-f0-9]{64})$`, c.image)
	msg := sprintf("[SEG-01] %s, contenedor '%s': la imagen '%s' debe tener un tag o digest explícito", [nombre(doc), c.name, c.image])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some c in contenedores(doc)
	endswith(c.image, ":latest")
	msg := sprintf("[SEG-02] %s, contenedor '%s': no se permite el tag 'latest' (no es reproducible ni trazable)", [nombre(doc), c.name])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some c in contenedores(doc)
	c.securityContext.privileged == true
	msg := sprintf("[SEG-03] %s, contenedor '%s': no se permiten contenedores privilegiados", [nombre(doc), c.name])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some c in contenedores(doc)
	not c.securityContext.allowPrivilegeEscalation == false
	msg := sprintf("[SEG-04] %s, contenedor '%s': debe declarar allowPrivilegeEscalation: false", [nombre(doc), c.name])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some c in contenedores(doc)
	not c.securityContext.readOnlyRootFilesystem == true
	msg := sprintf("[SEG-05] %s, contenedor '%s': el sistema de archivos raíz debe ser de solo lectura", [nombre(doc), c.name])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some c in contenedores(doc)
	not "ALL" in object.get(c, ["securityContext", "capabilities", "drop"], [])
	msg := sprintf("[SEG-06] %s, contenedor '%s': debe eliminar todas las capabilities (drop: [ALL])", [nombre(doc), c.name])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	not pod_spec(doc).securityContext.runAsNonRoot == true
	msg := sprintf("[SEG-07] %s: el pod debe ejecutarse como usuario no root (runAsNonRoot: true)", [nombre(doc)])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some campo in ["hostNetwork", "hostPID", "hostIPC"]
	pod_spec(doc)[campo] == true
	msg := sprintf("[SEG-08] %s: no se permite %s", [nombre(doc), campo])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some v in object.get(pod_spec(doc), "volumes", [])
	v.hostPath
	msg := sprintf("[SEG-09] %s: no se permiten volúmenes hostPath ('%s')", [nombre(doc), v.name])
}

deny contains msg if {
	some doc in documentos
	doc.kind == "Secret"
	msg := sprintf("[SEG-10] Secret/%s: las credenciales no se versionan; las crea el pipeline en cada despliegue", [doc.metadata.name])
}

deny contains msg if {
	some doc in documentos
	doc.kind == "Namespace"
	not doc.metadata.labels["pod-security.kubernetes.io/enforce"] == "restricted"
	msg := sprintf("[SEG-11] Namespace/%s: debe aplicar el perfil Pod Security 'restricted'", [doc.metadata.name])
}

deny contains msg if {
	some doc in documentos
	doc.kind == "Service"
	doc.spec.type == "NodePort"
	msg := sprintf("[SEG-12] Service/%s: no se permiten Services NodePort (exponen todos los nodos)", [doc.metadata.name])
}

# --- Confiabilidad y operación ---

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some c in object.get(pod_spec(doc), "containers", [])
	some campo in ["requests", "limits"]
	not c.resources[campo].memory
	msg := sprintf("[OPS-01] %s, contenedor '%s': debe declarar resources.%s.memory", [nombre(doc), c.name, campo])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some c in object.get(pod_spec(doc), "containers", [])
	not c.resources.requests.cpu
	msg := sprintf("[OPS-02] %s, contenedor '%s': debe declarar resources.requests.cpu (lo usa el HPA y el scheduler)", [nombre(doc), c.name])
}

deny contains msg if {
	some doc in documentos
	doc.kind in {"Deployment", "StatefulSet"}
	some c in object.get(pod_spec(doc), "containers", [])
	some sonda in ["livenessProbe", "readinessProbe"]
	not c[sonda]
	msg := sprintf("[OPS-03] %s, contenedor '%s': debe declarar %s", [nombre(doc), c.name, sonda])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	some etiqueta in ["app.kubernetes.io/name", "app.kubernetes.io/part-of", "app.kubernetes.io/environment"]
	not doc.metadata.labels[etiqueta]
	msg := sprintf("[OPS-04] %s: falta la etiqueta de trazabilidad '%s'", [nombre(doc), etiqueta])
}

deny contains msg if {
	some doc in documentos
	doc.kind == "Deployment"
	object.get(doc.spec, "replicas", 1) < 2
	msg := sprintf("[OPS-05] %s: se requieren al menos 2 réplicas para tolerar la caída de un pod", [nombre(doc)])
}

# --- Observabilidad obligatoria: todo lo que se despliega debe poder monitorearse ---

service_monitors := {sm.metadata.name | some sm in documentos; sm.kind == "ServiceMonitor"}

deny contains msg if {
	some doc in documentos
	doc.kind in {"Deployment", "StatefulSet"}
	not doc.metadata.name in service_monitors
	msg := sprintf("[OBS-01] %s: no tiene un ServiceMonitor con el mismo nombre (sus métricas no llegarían a Prometheus)", [nombre(doc)])
}

deny contains msg if {
	some doc in documentos
	doc.kind == "Deployment"
	not count([r | some r in documentos; r.kind == "PrometheusRule"]) > 0
	msg := sprintf("[OBS-02] %s: el despliegue no incluye reglas de alerta (PrometheusRule)", [nombre(doc)])
}

deny contains msg if {
	some doc in documentos
	doc.kind == "Deployment"
	not count([d | some d in documentos; d.kind == "ConfigMap"; d.metadata.labels.grafana_dashboard == "1"]) > 0
	msg := sprintf("[OBS-03] %s: el despliegue no incluye un dashboard de Grafana versionado", [nombre(doc)])
}

deny contains msg if {
	some doc in documentos
	doc.kind == "Deployment"
	not count([p | some p in documentos; p.kind == "PodDisruptionBudget"; p.spec.selector.matchLabels == doc.spec.selector.matchLabels]) > 0
	msg := sprintf("[OPS-06] %s: no tiene un PodDisruptionBudget (los mantenimientos del nodo podrían bajar todas las réplicas)", [nombre(doc)])
}

# --- Malla de servicios (Istio): mTLS y métricas de red para todo lo que se despliega ---

deny contains msg if {
	some doc in documentos
	doc.kind == "Namespace"
	not doc.metadata.labels["istio-injection"] == "enabled"
	msg := sprintf("[MESH-01] Namespace/%s: debe tener istio-injection=enabled (los pods entran a la malla de servicios)", [doc.metadata.name])
}

deny contains msg if {
	some doc in documentos
	doc.kind in cargas
	object.get(object.get(object.get(doc.spec.template, "metadata", {}), "labels", {}), "sidecar.istio.io/inject", "") == "false"
	msg := sprintf("[MESH-02] %s: no se permite excluir la carga de la malla (sidecar.istio.io/inject: \"false\")", [nombre(doc)])
}

deny contains msg if {
	some doc in documentos
	doc.kind == "StatefulSet"
	not count([p | some p in documentos; p.kind == "PeerAuthentication"; p.spec.mtls.mode == "STRICT"]) > 0
	msg := sprintf("[MESH-03] %s: el despliegue debe exigir mTLS (PeerAuthentication STRICT) hacia los datos", [nombre(doc)])
}

# Advertencias: no detienen el pipeline pero quedan en el reporte
warn contains msg if {
	some doc in documentos
	doc.kind in cargas
	some c in object.get(pod_spec(doc), "containers", [])
	not c.resources.limits.cpu
	msg := sprintf("[OPS-07] %s, contenedor '%s': sin límite de CPU", [nombre(doc), c.name])
}

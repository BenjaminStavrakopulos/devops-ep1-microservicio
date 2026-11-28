# Políticas de cumplimiento para los workflows de GitHub Actions (seguridad de la cadena de suministro).
package workflows

import rego.v1

pasos contains [job_id, paso] if {
	some job_id, job in input.jobs
	some paso in object.get(job, "steps", [])
}

deny contains msg if {
	some [job_id, paso] in pasos
	accion := paso.uses
	not startswith(accion, "./")
	not contains(accion, "@")
	msg := sprintf("[GHA-01] job '%s': la acción '%s' debe fijar una versión", [job_id, accion])
}

deny contains msg if {
	some [job_id, paso] in pasos
	accion := paso.uses
	some rama in ["@main", "@master", "@HEAD"]
	endswith(accion, rama)
	msg := sprintf("[GHA-02] job '%s': la acción '%s' apunta a una rama móvil; usar un tag o SHA", [job_id, accion])
}

deny contains msg if {
	not input.permissions
	msg := "[GHA-03] El workflow debe declarar 'permissions' a nivel global (mínimo privilegio del GITHUB_TOKEN)"
}

deny contains msg if {
	input.permissions == "write-all"
	msg := "[GHA-04] El workflow no puede usar permissions: write-all"
}

deny contains msg if {
	# El parser YAML 1.1 de conftest convierte la clave "on" en "true"
	disparadores := object.get(input, "on", object.get(input, "true", {}))
	is_object(disparadores)
	"pull_request_target" in object.keys(disparadores)
	msg := "[GHA-05] No se permite pull_request_target: ejecuta código de forks con secretos"
}

deny contains msg if {
	some [job_id, paso] in pasos
	regex.match(`\$\{\{\s*github\.event\.(pull_request\.(title|body)|issue\.(title|body)|comment\.body|head_commit\.message)`, object.get(paso, "run", ""))
	msg := sprintf("[GHA-06] job '%s': texto controlado por el usuario interpolado en 'run' (inyección de comandos); pasarlo por env", [job_id])
}

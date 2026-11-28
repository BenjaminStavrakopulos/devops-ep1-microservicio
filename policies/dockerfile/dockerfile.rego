# Políticas de cumplimiento para el Dockerfile (CIS Docker Benchmark, sección 4).
package dockerfile

import rego.v1

instrucciones := input[0] if is_array(input[0])

instrucciones := input if not is_array(input[0])

froms := [i | some i in instrucciones; i.Cmd == "from"]

deny contains msg if {
	some i in froms
	imagen := i.Value[0]
	not startswith(imagen, "$")
	not contains(imagen, ":")
	msg := sprintf("[DOC-01] FROM %s: la imagen base debe tener un tag explícito", [imagen])
}

deny contains msg if {
	some i in froms
	endswith(i.Value[0], ":latest")
	msg := sprintf("[DOC-02] FROM %s: no se permite el tag 'latest' en la imagen base", [i.Value[0]])
}

deny contains msg if {
	usuarios := [i | some i in instrucciones; i.Cmd == "user"]
	count(usuarios) == 0
	msg := "[DOC-03] El Dockerfile debe declarar USER: la imagen no puede ejecutarse como root"
}

deny contains msg if {
	usuarios := [i | some i in instrucciones; i.Cmd == "user"]
	count(usuarios) > 0
	ultimo := usuarios[count(usuarios) - 1]
	ultimo.Value[0] in {"root", "0", "0:0", "root:root"}
	msg := "[DOC-04] El último USER del Dockerfile es root"
}

deny contains msg if {
	some i in instrucciones
	i.Cmd == "add"
	some v in i.Value
	regex.match(`^https?://`, v)
	msg := sprintf("[DOC-05] ADD %s: descargar archivos remotos con ADD no es verificable; usar COPY", [v])
}

deny contains msg if {
	not count([i | some i in instrucciones; i.Cmd == "healthcheck"]) > 0
	msg := "[DOC-06] El Dockerfile debe declarar HEALTHCHECK"
}

deny contains msg if {
	some i in instrucciones
	i.Cmd in {"env", "arg"}
	some v in i.Value
	regex.match(`(?i)(password|secret|token|api_?key)`, v)
	msg := sprintf("[DOC-07] %s %s: no se definen credenciales en la imagen", [upper(i.Cmd), v])
}

deny contains msg if {
	not count([i | some i in instrucciones; i.Cmd == "label"; some v in i.Value; v == "org.opencontainers.image.revision"]) > 0
	msg := "[DOC-08] La imagen debe incluir el label OCI org.opencontainers.image.revision (trazabilidad al commit)"
}

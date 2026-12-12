#!/usr/bin/env bash
# AWS CloudWatch para el clúster k3s de production (desde AWS CloudShell, en la carpeta del repositorio).
#
#   bash scripts/nube/cloudwatch-k3s.sh instalar          agente en los 2 nodos + métricas, logs, alarmas y dashboard
#   ALERTA_EMAIL=correo@dominio bash scripts/nube/cloudwatch-k3s.sh instalar   además envía las alarmas por correo (SNS)
#   bash scripts/nube/cloudwatch-k3s.sh estado            alarmas, métricas recibidas y logs
#   bash scripts/nube/cloudwatch-k3s.sh eliminar          borra todo lo de CloudWatch (el clúster sigue funcionando)
#
# Qué crea (todo con la etiqueta proyecto=productos-devops):
#   - Rol IAM + perfil de instancia "productos-k3s-cloudwatch" con la política administrada CloudWatchAgentServerPolicy.
#     Se limita el IMDS a 1 salto: el agente (en el host) obtiene las credenciales, los pods del clúster no.
#   - Agente de CloudWatch en cada nodo (scripts/nube/cloudwatch-agente.json): memoria y disco cada 60 s
#     (CPU, red y status checks ya los entrega EC2 sin agente) y los logs de los contenedores del namespace
#     productos-production en el log group /productos-devops/productos-production (retención 7 días).
#   - Filtro de métricas sobre los logs: cada línea con "level":"error" suma 1 a ProductosDevops/ErroresAPI.
#   - 7 alarmas: CPU > 80% y memoria > 85% (10 min), status check fallido (por nodo) y ≥ 5 errores de la API en 5 min.
#   - Dashboard "productos-k3s" con CPU, memoria, disco, red, status checks, errores, alarmas y consultas de logs.
#
# Costo: dentro de la capa gratuita permanente de CloudWatch (5 de 10 métricas personalizadas, 7 de 10 alarmas,
# 1 de 3 dashboards, pocos MB de los 5 GB de logs al mes). Lo que excediera se descuenta del crédito.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/k3s-config.sh"

ROL_CW="${NOMBRE}-cloudwatch"
GRUPO_LOGS="/productos-devops/productos-production"
NS_APP="ProductosDevops"
METRICA_ERRORES="ErroresAPI"
FILTRO="errores-api"
TABLERO="${NOMBRE}"
TEMA_SNS="${NOMBRE}-alertas"
PREFIJO_ALARMA="${NOMBRE}-"
CTL=/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl

rol_de() {   # rol_de <instance-id>  -> server | agent
  aws ec2 describe-instances --instance-ids "$1" \
    --query 'Reservations[0].Instances[0].Tags[?Key==`rol-k3s`]|[0].Value' --output text
}

ip_de() {
  aws ec2 describe-instances --instance-ids "$1" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text
}

perfil_asociado() {   # ARN del perfil de instancia asociado, o None
  aws ec2 describe-iam-instance-profile-associations \
    --filters "Name=instance-id,Values=$1" "Name=state,Values=associating,associated" \
    --query 'IamInstanceProfileAssociations[0].IamInstanceProfile.Arn' --output text
}

tema_sns() {
  aws sns list-topics --query "Topics[?ends_with(TopicArn, ':${TEMA_SNS}')].TopicArn | [0]" --output text
}

# Script que se ejecuta con sudo en cada nodo: instala el agente (paquete oficial de AWS) y carga la configuración
script_remoto() {
  cat <<EOF
set -euo pipefail
CTL=${CTL}
EOF
  cat <<'EOF'
if [[ ! -x "$CTL" ]]; then
  curl -fsSL -o /tmp/cwagent.deb https://amazoncloudwatch-agent.s3.amazonaws.com/ubuntu/amd64/latest/amazon-cloudwatch-agent.deb
  dpkg -i -E /tmp/cwagent.deb > /dev/null
  rm -f /tmp/cwagent.deb
fi
mkdir -p /opt/aws/amazon-cloudwatch-agent/etc
cat > /opt/aws/amazon-cloudwatch-agent/etc/productos.json <<'JSON'
EOF
  cat "$DIR/cloudwatch-agente.json"
  cat <<'EOF'
JSON
# -s: arranca el agente y lo deja habilitado al iniciar la máquina (sobrevive a operar-k3s.sh apagar/encender)
"$CTL" -a fetch-config -m ec2 -s -c file:/opt/aws/amazon-cloudwatch-agent/etc/productos.json > /dev/null
"$CTL" -a status | grep -E '"status"|"version"'
EOF
}

instalar() {
  local ids id rol ip cuenta
  ids="$(ids_instancias running)"
  [[ -n "$ids" ]] || { echo "No hay instancias encendidas: bash scripts/nube/operar-k3s.sh encender"; exit 1; }
  [[ -z "$(ids_instancias stopped,stopping,pending)" ]] || { echo "Hay instancias apagadas o arrancando: encenderlas y reintentar"; exit 1; }
  [[ -f "$LLAVE" ]] || { echo "Falta la llave SSH ${LLAVE} (se crea con crear-k3s.sh en este mismo CloudShell)"; exit 1; }
  cuenta="$(aws sts get-caller-identity --query Account --output text)"
  echo "Cuenta AWS: ${cuenta} · Región: ${REGION} · Instancias: ${ids}"

  # --- 1. Rol IAM y perfil de instancia --------------------------------------------------------------
  if ! aws iam get-role --role-name "$ROL_CW" > /dev/null 2>&1; then
    aws iam create-role --role-name "$ROL_CW" --tags "Key=proyecto,Value=${PROYECTO}" \
      --description "Agente de CloudWatch en los nodos k3s de productos-service" \
      --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
      > /dev/null
  fi
  aws iam attach-role-policy --role-name "$ROL_CW" --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy
  if ! aws iam get-instance-profile --instance-profile-name "$ROL_CW" > /dev/null 2>&1; then
    aws iam create-instance-profile --instance-profile-name "$ROL_CW" --tags "Key=proyecto,Value=${PROYECTO}" > /dev/null
  fi
  if [[ "$(aws iam get-instance-profile --instance-profile-name "$ROL_CW" --query 'length(InstanceProfile.Roles)' --output text)" == "0" ]]; then
    aws iam add-role-to-instance-profile --instance-profile-name "$ROL_CW" --role-name "$ROL_CW"
  fi
  echo "Rol y perfil de instancia: ${ROL_CW}"

  for id in $ids; do
    local actual asociado=no
    actual="$(perfil_asociado "$id")"
    if [[ "$actual" == */"$ROL_CW" ]]; then
      asociado=si
    elif [[ "$actual" != "None" ]]; then
      echo "La instancia ${id} ya tiene otro perfil de instancia (${actual}); no se reemplaza"; exit 1
    else
      # IAM tarda unos segundos en propagar un perfil recién creado
      for _ in $(seq 1 12); do
        aws ec2 associate-iam-instance-profile --instance-id "$id" --iam-instance-profile "Name=${ROL_CW}" > /dev/null 2>&1 \
          && { asociado=si; break; }
        sleep 5
      done
    fi
    [[ "$asociado" == si ]] || { echo "No se pudo asociar el perfil a ${id}"; exit 1; }
    # IMDSv2 con 1 salto: solo procesos del host (el agente) llegan a las credenciales del rol; los pods no
    aws ec2 modify-instance-metadata-options --instance-id "$id" \
      --http-tokens required --http-endpoint enabled --http-put-response-hop-limit 1 > /dev/null
    echo "Perfil asociado a ${id} ($(rol_de "$id"))"
  done

  # --- 2. Log group y métrica de errores a partir de los logs ----------------------------------------
  aws logs create-log-group --log-group-name "$GRUPO_LOGS" --tags "proyecto=${PROYECTO}" 2> /dev/null || true
  aws logs put-retention-policy --log-group-name "$GRUPO_LOGS" --retention-in-days 7

  # Kubernetes guarda cada línea como "<fecha> <stream> F <json>": se prueba el patrón contra una línea real
  # de error y una de info antes de crearlo, y se usa el primero que distingue correctamente las dos.
  local error_ej info_ej patron="" candidato resultado
  error_ej='2026-01-01T00:00:00.000000000Z stderr F {"timestamp":"2026-01-01T00:00:00.000Z","level":"error","msg":"petición atendida","servicio":"productos-service","status":500}'
  info_ej='2026-01-01T00:00:00.000000000Z stdout F {"timestamp":"2026-01-01T00:00:00.000Z","level":"info","msg":"petición atendida","servicio":"productos-service","path":"/productos/error","status":200}'
  for candidato in '%"level":"error"%' '"\"level\":\"error\""'; do
    resultado="$(aws logs test-metric-filter --filter-pattern "$candidato" --log-event-messages "$error_ej" "$info_ej" \
      --query 'matches[].eventMessage' --output json 2> /dev/null || echo '[]')"
    if [[ "$(jq 'length == 1 and (.[0] | contains("\"level\":\"error\""))' <<< "$resultado")" == "true" ]]; then
      patron="$candidato"; break
    fi
  done
  [[ -n "$patron" ]] || { echo "Ningún patrón de filtro distingue los errores; revisar el formato de los logs"; exit 1; }
  aws logs put-metric-filter --log-group-name "$GRUPO_LOGS" --filter-name "$FILTRO" --filter-pattern "$patron" \
    --metric-transformations "metricName=${METRICA_ERRORES},metricNamespace=${NS_APP},metricValue=1,defaultValue=0"
  echo "Log group ${GRUPO_LOGS} y métrica ${NS_APP}/${METRICA_ERRORES} (patrón ${patron})"

  # --- 3. Agente de CloudWatch en cada nodo (SSH temporal desde CloudShell) --------------------------
  local sg
  sg="$(id_security_group)"
  abrir_acceso_temporal "$sg"
  trap 'cerrar_acceso_temporal "'"$sg"'"' EXIT
  for id in $ids; do
    ip="$(ip_de "$id")"
    echo "Instalando el agente en ${id} ($(rol_de "$id"), ${ip})..."
    for _ in $(seq 1 6); do
      ssh -i "$LLAVE" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "ubuntu@${ip}" true 2> /dev/null && break
      sleep 5
    done
    script_remoto | ssh -i "$LLAVE" -o StrictHostKeyChecking=accept-new "ubuntu@${ip}" 'sudo bash -s'
  done

  # --- 4. Notificaciones por correo (opcional) -------------------------------------------------------
  local tema acciones=()
  tema="$(tema_sns)"
  if [[ -n "${ALERTA_EMAIL:-}" ]]; then
    tema="$(aws sns create-topic --name "$TEMA_SNS" --tags "Key=proyecto,Value=${PROYECTO}" --query TopicArn --output text)"
    aws sns subscribe --topic-arn "$tema" --protocol email --notification-endpoint "$ALERTA_EMAIL" > /dev/null
    echo "Suscripción enviada a ${ALERTA_EMAIL}: confirmarla desde el correo de AWS Notifications"
  fi
  [[ -n "$tema" && "$tema" != "None" ]] && acciones=(--alarm-actions "$tema" --ok-actions "$tema")

  # --- 5. Alarmas ----------------------------------------------------------------------------------
  alarma() {   # alarma <nombre> <descripción> <argumentos de put-metric-alarm...>
    local nombre="${PREFIJO_ALARMA}$1" descripcion="$2"; shift 2
    aws cloudwatch put-metric-alarm --alarm-name "$nombre" --alarm-description "$descripcion" \
      --tags "Key=proyecto,Value=${PROYECTO}" "$@" "${acciones[@]}"
    echo "Alarma: ${nombre}"
  }
  for id in $ids; do
    rol="$(rol_de "$id")"
    alarma "cpu-${rol}" "CPU del nodo ${rol} sobre 80% por 10 minutos: el HPA no alcanza o falta un nodo" \
      --namespace AWS/EC2 --metric-name CPUUtilization --dimensions "Name=InstanceId,Value=${id}" \
      --statistic Average --period 300 --evaluation-periods 2 --threshold 80 --comparison-operator GreaterThanThreshold
    alarma "memoria-${rol}" "Memoria del nodo ${rol} sobre 85% por 10 minutos: riesgo de desalojo de pods" \
      --namespace CWAgent --metric-name mem_used_percent --dimensions "Name=InstanceId,Value=${id}" \
      --statistic Average --period 300 --evaluation-periods 2 --threshold 85 --comparison-operator GreaterThanThreshold
    alarma "estado-${rol}" "Status check de EC2 fallido en el nodo ${rol} (hardware, red o sistema operativo)" \
      --namespace AWS/EC2 --metric-name StatusCheckFailed --dimensions "Name=InstanceId,Value=${id}" \
      --statistic Maximum --period 300 --evaluation-periods 1 --threshold 0 --comparison-operator GreaterThanThreshold
  done
  alarma "errores-api" "5 o más errores (level=error) de productos-service en 5 minutos según los logs" \
    --namespace "$NS_APP" --metric-name "$METRICA_ERRORES" --statistic Sum --period 300 --evaluation-periods 1 \
    --threshold 5 --comparison-operator GreaterThanOrEqualToThreshold --treat-missing-data notBreaching

  # --- 6. Dashboard -------------------------------------------------------------------------------
  local cpu=() mem=() red=() estado=() alarmas=()
  for id in $ids; do
    rol="$(rol_de "$id")"
    cpu+=("[\"AWS/EC2\",\"CPUUtilization\",\"InstanceId\",\"${id}\",{\"label\":\"${rol}\"}]")
    mem+=("[\"CWAgent\",\"mem_used_percent\",\"InstanceId\",\"${id}\",{\"label\":\"${rol}\"}]")
    red+=("[\"AWS/EC2\",\"NetworkIn\",\"InstanceId\",\"${id}\",{\"label\":\"${rol} entrada\"}]")
    red+=("[\"AWS/EC2\",\"NetworkOut\",\"InstanceId\",\"${id}\",{\"label\":\"${rol} salida\"}]")
    estado+=("[\"AWS/EC2\",\"StatusCheckFailed\",\"InstanceId\",\"${id}\",{\"label\":\"${rol}\",\"stat\":\"Maximum\"}]")
    for tipo in cpu memoria estado; do
      alarmas+=("\"arn:aws:cloudwatch:${REGION}:${cuenta}:alarm:${PREFIJO_ALARMA}${tipo}-${rol}\"")
    done
  done
  alarmas+=("\"arn:aws:cloudwatch:${REGION}:${cuenta}:alarm:${PREFIJO_ALARMA}errores-api\"")
  unir() { local IFS=,; echo "[$*]"; }

  local consulta_errores consulta_estados busqueda_disco cuerpo
  busqueda_disco="SEARCH('{CWAgent,InstanceId,fstype,path} MetricName=\"disk_used_percent\"', 'Average', 300)"
  consulta_errores="SOURCE '${GRUPO_LOGS}' | fields @timestamp, @logStream, @message | filter @message like /\"level\":\"error\"/ | sort @timestamp desc | limit 20"
  consulta_estados="SOURCE '${GRUPO_LOGS}' | parse @message /\"status\":(?<status>[0-9]+)/ | filter ispresent(status) | stats count(*) as peticiones by status | sort status"
  cuerpo="$(jq -n \
    --arg region "$REGION" --arg ns "$NS_APP" --arg metrica "$METRICA_ERRORES" \
    --arg qerr "$consulta_errores" --arg qest "$consulta_estados" --arg disco "$busqueda_disco" \
    --argjson cpu "$(unir "${cpu[@]}")" --argjson mem "$(unir "${mem[@]}")" --argjson red "$(unir "${red[@]}")" \
    --argjson estado "$(unir "${estado[@]}")" --argjson alarmas "$(unir "${alarmas[@]}")" '
    def grafico(t; m; x; y; extra): {type:"metric", x:x, y:y, width:8, height:6,
      properties: ({title:t, region:$region, metrics:m, view:"timeSeries", period:300, stat:"Average"} + extra)};
    {widgets: [
      {type:"alarm", x:0, y:0, width:24, height:3, properties:{title:"Alarmas del clúster k3s de production", alarms:$alarmas}},
      grafico("CPU por nodo (%)"; $cpu; 0; 3; {yAxis:{left:{min:0, max:100}}}),
      grafico("Memoria por nodo (%) · agente"; $mem; 8; 3; {yAxis:{left:{min:0, max:100}}}),
      grafico("Disco raíz por nodo (%) · agente"; [[{expression:$disco, id:"disco"}]]; 16; 3; {yAxis:{left:{min:0, max:100}}}),
      grafico("Red por nodo (bytes)"; $red; 0; 9; {stat:"Sum"}),
      grafico("Status checks fallidos"; $estado; 8; 9; {stat:"Maximum"}),
      grafico("Errores de la API (logs con level=error)"; [[$ns, $metrica, {stat:"Sum"}]]; 16; 9; {stat:"Sum", view:"bar"}),
      {type:"log", x:0, y:15, width:12, height:6, properties:{title:"Peticiones por código de estado", region:$region, query:$qest, view:"table"}},
      {type:"log", x:12, y:15, width:12, height:6, properties:{title:"Últimos errores de productos-service", region:$region, query:$qerr, view:"table"}}
    ]}')"
  aws cloudwatch put-dashboard --dashboard-name "$TABLERO" --dashboard-body "$cuerpo" > /dev/null
  echo "Dashboard: ${TABLERO}"

  cat <<EOF

==============================================================================================
CloudWatch configurado. Las métricas del agente y los primeros logs aparecen en 1 a 3 minutos.

Dashboard: https://${REGION}.console.aws.amazon.com/cloudwatch/home?region=${REGION}#dashboards/dashboard/${TABLERO}
Logs:      https://${REGION}.console.aws.amazon.com/cloudwatch/home?region=${REGION}#logsV2:log-groups
Alarmas:   https://${REGION}.console.aws.amazon.com/cloudwatch/home?region=${REGION}#alarmsV2:

Revisar:   bash scripts/nube/cloudwatch-k3s.sh estado
==============================================================================================
EOF
}

estado() {
  echo "--- Alarmas"
  aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIJO_ALARMA" \
    --query 'MetricAlarms[].{Alarma:AlarmName,Estado:StateValue,Desde:StateUpdatedTimestamp}' --output table
  echo "--- Métricas del agente (CWAgent) recibidas"
  aws cloudwatch list-metrics --namespace CWAgent --query 'Metrics[].[MetricName, Dimensions[?Name==`InstanceId`]|[0].Value]' --output text
  echo "--- Logs (${GRUPO_LOGS})"
  aws logs describe-log-streams --log-group-name "$GRUPO_LOGS" --order-by LastEventTime --descending \
    --query 'logStreams[].{Stream:logStreamName,UltimoEvento:lastEventTimestamp}' --output table 2> /dev/null \
    || echo "(el log group no existe)"
}

eliminar() {   # eliminar [--sin-agente]  (--sin-agente: las instancias ya no existen; lo usa eliminar-k3s.sh)
  local id nombres tema asociacion ip
  if [[ "${1:-}" != "--sin-agente" ]]; then
    # Detener el agente para que no siga intentando enviar datos sin permisos
    local ids sg
    ids="$(ids_instancias running)"
    if [[ -n "$ids" && -f "$LLAVE" ]]; then
      sg="$(id_security_group)"
      abrir_acceso_temporal "$sg"
      trap 'cerrar_acceso_temporal "'"$sg"'"' EXIT
      for id in $ids; do
        ip="$(ip_de "$id")"
        ssh -i "$LLAVE" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "ubuntu@${ip}" \
          "sudo ${CTL} -a stop > /dev/null 2>&1 && sudo systemctl disable amazon-cloudwatch-agent > /dev/null 2>&1" \
          && echo "Agente detenido en ${id}" || echo "No se pudo detener el agente en ${id}"
      done
    fi
    for id in $(ids_instancias pending,running,stopping,stopped); do
      asociacion="$(aws ec2 describe-iam-instance-profile-associations --filters "Name=instance-id,Values=${id}" \
        --query "IamInstanceProfileAssociations[?ends_with(IamInstanceProfile.Arn, '/${ROL_CW}')].AssociationId | [0]" --output text)"
      if [[ -n "$asociacion" && "$asociacion" != "None" ]]; then
        aws ec2 disassociate-iam-instance-profile --association-id "$asociacion" > /dev/null && echo "Perfil desasociado de ${id}"
      fi
    done
  fi

  nombres="$(aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIJO_ALARMA" --query 'MetricAlarms[].AlarmName' --output text)"
  if [[ -n "$nombres" ]]; then
    # shellcheck disable=SC2086
    aws cloudwatch delete-alarms --alarm-names $nombres && echo "Alarmas eliminadas"
  fi
  aws cloudwatch delete-dashboards --dashboard-names "$TABLERO" > /dev/null 2>&1 && echo "Dashboard eliminado" || true
  aws logs delete-metric-filter --log-group-name "$GRUPO_LOGS" --filter-name "$FILTRO" 2> /dev/null || true
  aws logs delete-log-group --log-group-name "$GRUPO_LOGS" 2> /dev/null && echo "Log group eliminado" || true
  tema="$(tema_sns)"
  if [[ -n "$tema" && "$tema" != "None" ]]; then
    aws sns delete-topic --topic-arn "$tema" && echo "Tema SNS eliminado"
  fi

  if aws iam get-instance-profile --instance-profile-name "$ROL_CW" > /dev/null 2>&1; then
    aws iam remove-role-from-instance-profile --instance-profile-name "$ROL_CW" --role-name "$ROL_CW" 2> /dev/null || true
    aws iam delete-instance-profile --instance-profile-name "$ROL_CW" && echo "Perfil de instancia eliminado"
  fi
  if aws iam get-role --role-name "$ROL_CW" > /dev/null 2>&1; then
    aws iam detach-role-policy --role-name "$ROL_CW" --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy || true
    aws iam delete-role --role-name "$ROL_CW" && echo "Rol ${ROL_CW} eliminado"
  fi
}

case "${1:-}" in
  instalar) instalar ;;
  estado)   estado ;;
  eliminar) shift; eliminar "$@" ;;
  *) echo "Uso: $0 instalar | estado | eliminar"; exit 1 ;;
esac

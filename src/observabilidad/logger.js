// Logger estructurado: una línea JSON por evento en stdout/stderr.
// Kubernetes guarda la salida de cada contenedor y el agente de logs (Grafana Alloy) la envía a Loki,
// donde se filtra por campos (level, requestId, status...) sin depender de expresiones regulares.
const { version } = require('../../package.json');

const NIVELES = { debug: 10, info: 20, warn: 30, error: 40, silent: 100 };

function nivelConfigurado() {
  const pedido = (process.env.LOG_LEVEL || '').toLowerCase();
  if (pedido in NIVELES) return NIVELES[pedido];
  // Dentro de "node --test" los logs de cada petición ensucian la salida de las pruebas
  return process.env.NODE_TEST_CONTEXT ? NIVELES.silent : NIVELES.info;
}

function serializarError(error) {
  return { tipo: error.name, mensaje: error.message, stack: error.stack };
}

function crearLogger({ salida = process.stdout, salidaError = process.stderr, contexto = {} } = {}) {
  const base = {
    servicio: 'productos-service',
    version,
    commit: process.env.GIT_SHA || 'local',
    ...contexto,
  };

  function escribir(nivel, mensaje, campos = {}) {
    if (NIVELES[nivel] < nivelConfigurado()) return;
    const registro = { timestamp: new Date().toISOString(), level: nivel, msg: mensaje, ...base };
    for (const [clave, valor] of Object.entries(campos)) {
      registro[clave] = valor instanceof Error ? serializarError(valor) : valor;
    }
    const destino = NIVELES[nivel] >= NIVELES.warn ? salidaError : salida;
    destino.write(`${JSON.stringify(registro)}\n`);
  }

  return {
    debug: (mensaje, campos) => escribir('debug', mensaje, campos),
    info: (mensaje, campos) => escribir('info', mensaje, campos),
    warn: (mensaje, campos) => escribir('warn', mensaje, campos),
    error: (mensaje, campos) => escribir('error', mensaje, campos),
  };
}

module.exports = { crearLogger, logger: crearLogger(), NIVELES };

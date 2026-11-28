// Métricas en formato Prometheus, expuestas en GET /metrics.
//   - Métricas por defecto de Node.js: CPU, memoria (RSS / heap), event loop lag, GC, descriptores abiertos.
//   - Métricas RED del servicio: Rate (peticiones), Errors (códigos 5xx / errores internos), Duration (latencia).
//   - productos_app_info: versión y commit desplegados, para relacionar cada cambio de métricas con un despliegue.
const client = require('prom-client');
const { version } = require('../../package.json');

const registro = new client.Registry();
registro.setDefaultLabels({ servicio: 'productos-service' });
client.collectDefaultMetrics({ register: registro });

const peticionesTotales = new client.Counter({
  name: 'http_requests_total',
  help: 'Peticiones HTTP atendidas, por método, ruta y código de estado',
  labelNames: ['method', 'route', 'status_code'],
  registers: [registro],
});

const duracionPeticiones = new client.Histogram({
  name: 'http_request_duration_seconds',
  help: 'Duración de las peticiones HTTP en segundos',
  labelNames: ['method', 'route', 'status_code'],
  // Buckets ajustados a una API REST: el SLO de latencia es p95 < 500 ms
  buckets: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5],
  registers: [registro],
});

const peticionesEnCurso = new client.Gauge({
  name: 'http_requests_in_flight',
  help: 'Peticiones HTTP que se están procesando en este momento',
  registers: [registro],
});

const erroresTotales = new client.Counter({
  name: 'productos_errores_total',
  help: 'Errores registrados por el servicio, por tipo',
  labelNames: ['tipo'],
  registers: [registro],
});

const infoAplicacion = new client.Gauge({
  name: 'productos_app_info',
  help: 'Versión y commit de la instancia en ejecución (valor siempre 1)',
  labelNames: ['version', 'commit'],
  registers: [registro],
});
infoAplicacion.set({ version, commit: process.env.GIT_SHA || 'local' }, 1);

// Inicializa las series de error en 0 para que las consultas de tasa no queden vacías antes del primer error
for (const tipo of ['interno', 'json_invalido', 'cuerpo_muy_grande']) erroresTotales.inc({ tipo }, 0);

module.exports = { registro, peticionesTotales, duracionPeticiones, peticionesEnCurso, erroresTotales };

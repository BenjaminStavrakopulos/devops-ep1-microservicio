// Middleware de observabilidad: asigna un identificador a cada petición, mide su duración
// y registra una línea de log de acceso. El identificador viaja en la cabecera X-Request-Id,
// así una petición puede seguirse desde el cliente hasta los logs de la réplica que la atendió.
const { randomUUID } = require('node:crypto');
const { peticionesTotales, duracionPeticiones, peticionesEnCurso } = require('./metricas');
const { logger: loggerPorDefecto } = require('./logger');

const ID_VALIDO = /^[\w.-]{1,64}$/;
// Endpoints que consultan el orquestador y Prometheus cada pocos segundos: solo en nivel debug
const RUTAS_INTERNAS = new Set(['/health', '/ready', '/metrics']);

// Nombre de ruta de baja cardinalidad: "/api/productos/:id" en lugar de "/api/productos/42"
function nombreRuta(req) {
  if (req.route?.path) return `${req.baseUrl}${req.route.path === '/' ? '' : req.route.path}` || '/';
  return 'no_encontrada';
}

function observarPeticiones({ logger = loggerPorDefecto } = {}) {
  return (req, res, next) => {
    const recibido = req.get('x-request-id');
    req.id = recibido && ID_VALIDO.test(recibido) ? recibido : randomUUID();
    res.set('X-Request-Id', req.id);

    const inicio = process.hrtime.bigint();
    peticionesEnCurso.inc();

    res.on('finish', () => {
      peticionesEnCurso.dec();
      const segundos = Number(process.hrtime.bigint() - inicio) / 1e9;
      const etiquetas = { method: req.method, route: nombreRuta(req), status_code: String(res.statusCode) };
      peticionesTotales.inc(etiquetas);
      duracionPeticiones.observe(etiquetas, segundos);

      let nivel = 'info';
      if (res.statusCode >= 500) nivel = 'error';
      else if (RUTAS_INTERNAS.has(req.path)) nivel = 'debug';
      logger[nivel]('petición atendida', {
        requestId: req.id,
        method: req.method,
        path: req.originalUrl,
        route: etiquetas.route,
        status: res.statusCode,
        duracionMs: Math.round(segundos * 1000 * 100) / 100,
      });
    });
    next();
  };
}

module.exports = { observarPeticiones, nombreRuta };

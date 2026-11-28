const { crearApp } = require('./app');
const repo = require('./data');
const { conReintentos } = require('./reintentos');
const { logger } = require('./observabilidad/logger');

const PORT = Number(process.env.PORT) || 3000;
// Kubernetes espera 30 s por defecto (terminationGracePeriodSeconds) antes de forzar el cierre
const TIEMPO_MAXIMO_APAGADO_MS = Number(process.env.SHUTDOWN_TIMEOUT_MS) || 10000;

async function iniciar() {
  await conReintentos(() => repo.inicializar(), {
    alFallar: (error, intento) => logger.warn('base de datos no disponible', { intento, motivo: error.message }),
  });
  const app = crearApp();
  const server = app.listen(PORT, () => {
    logger.info('servicio iniciado', { puerto: PORT, almacenamiento: repo.tipo });
  });

  // Apagado ordenado: deja de aceptar tráfico, termina las peticiones en curso y cierra la base de datos.
  // Evita errores durante los rolling updates y el escalado hacia abajo.
  let apagando = false;
  const apagar = (senal) => {
    if (apagando) return;
    apagando = true;
    logger.info('iniciando apagado ordenado', { senal });
    app.locals.aceptandoTrafico = false;
    setTimeout(() => {
      logger.error('tiempo de apagado excedido, forzando salida');
      process.exit(1);
    }, TIEMPO_MAXIMO_APAGADO_MS).unref();
    server.close(async () => {
      await repo.cerrar();
      logger.info('apagado completo');
      process.exit(0);
    });
  };
  process.on('SIGTERM', apagar);
  process.on('SIGINT', apagar);
}

iniciar().catch((err) => {
  logger.error('no se pudo iniciar el servicio', { error: err });
  process.exit(1);
});

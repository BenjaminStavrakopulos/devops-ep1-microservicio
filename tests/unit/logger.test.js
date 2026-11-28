const { test, describe, beforeEach, afterEach } = require('node:test');
const assert = require('node:assert/strict');
const { crearLogger } = require('../../src/observabilidad/logger');

function capturar() {
  const lineas = [];
  return { lineas, write: (texto) => lineas.push(JSON.parse(texto)) };
}

describe('logger estructurado', () => {
  let nivelOriginal;
  beforeEach(() => { nivelOriginal = process.env.LOG_LEVEL; });
  afterEach(() => {
    if (nivelOriginal === undefined) delete process.env.LOG_LEVEL;
    else process.env.LOG_LEVEL = nivelOriginal;
  });

  test('escribe una línea JSON con los campos base y los del evento', () => {
    process.env.LOG_LEVEL = 'info';
    const salida = capturar();
    crearLogger({ salida }).info('servicio iniciado', { puerto: 3000 });
    assert.equal(salida.lineas.length, 1);
    const [registro] = salida.lineas;
    assert.equal(registro.level, 'info');
    assert.equal(registro.msg, 'servicio iniciado');
    assert.equal(registro.servicio, 'productos-service');
    assert.equal(registro.puerto, 3000);
    assert.match(registro.version, /^\d+\.\d+\.\d+$/);
    assert.ok(!Number.isNaN(Date.parse(registro.timestamp)));
  });

  test('envía warn y error a la salida de errores', () => {
    process.env.LOG_LEVEL = 'debug';
    const salida = capturar();
    const salidaError = capturar();
    const log = crearLogger({ salida, salidaError });
    log.debug('detalle');
    log.info('informativo');
    log.warn('advertencia');
    log.error('falla');
    assert.deepEqual(salida.lineas.map((l) => l.level), ['debug', 'info']);
    assert.deepEqual(salidaError.lineas.map((l) => l.level), ['warn', 'error']);
  });

  test('filtra los eventos bajo el nivel configurado', () => {
    process.env.LOG_LEVEL = 'warn';
    const salida = capturar();
    const salidaError = capturar();
    const log = crearLogger({ salida, salidaError });
    log.info('no debe aparecer');
    log.error('sí debe aparecer');
    assert.equal(salida.lineas.length, 0);
    assert.equal(salidaError.lineas.length, 1);
  });

  test('serializa los errores con tipo, mensaje y stack', () => {
    process.env.LOG_LEVEL = 'info';
    const salidaError = capturar();
    crearLogger({ salidaError }).error('falló', { error: new TypeError('dato inválido') });
    const { error } = salidaError.lineas[0];
    assert.equal(error.tipo, 'TypeError');
    assert.equal(error.mensaje, 'dato inválido');
    assert.match(error.stack, /TypeError: dato inválido/);
  });

  test('queda en silencio dentro de node --test si no se pide un nivel', () => {
    delete process.env.LOG_LEVEL;
    const salida = capturar();
    crearLogger({ salida }).info('no debe aparecer');
    assert.equal(salida.lineas.length, process.env.NODE_TEST_CONTEXT ? 0 : 1);
  });

  test('ignora un nivel desconocido y usa el nivel por defecto', () => {
    process.env.LOG_LEVEL = 'inexistente';
    const salida = capturar();
    crearLogger({ salida }).info('nivel por defecto');
    assert.equal(salida.lineas.length, process.env.NODE_TEST_CONTEXT ? 0 : 1);
  });

  test('agrega el contexto fijo a cada evento', () => {
    process.env.LOG_LEVEL = 'info';
    const salidaError = capturar();
    crearLogger({ salidaError, contexto: { componente: 'pruebas' } }).error('con contexto');
    assert.equal(salidaError.lineas[0].componente, 'pruebas');
  });
});

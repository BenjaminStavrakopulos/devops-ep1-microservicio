const { test, describe, before, after } = require('node:test');
const assert = require('node:assert/strict');
const express = require('express');
const { observarPeticiones, nombreRuta } = require('../../src/observabilidad/middleware');

describe('nombreRuta', () => {
  test('combina el prefijo del router con la ruta declarada', () => {
    assert.equal(nombreRuta({ baseUrl: '/api/productos', route: { path: '/:id' } }), '/api/productos/:id');
    assert.equal(nombreRuta({ baseUrl: '/api/productos', route: { path: '/' } }), '/api/productos');
    assert.equal(nombreRuta({ baseUrl: '', route: { path: '/' } }), '/');
  });

  test('agrupa las peticiones sin ruta en una sola etiqueta', () => {
    assert.equal(nombreRuta({ baseUrl: '' }), 'no_encontrada');
  });
});

describe('log de acceso', () => {
  const eventos = [];
  const logger = Object.fromEntries(['debug', 'info', 'warn', 'error']
    .map((nivel) => [nivel, (msg, campos) => eventos.push({ nivel, msg, ...campos })]));
  let server;
  let base;

  before(async () => {
    const app = express();
    app.use(observarPeticiones({ logger }));
    app.get('/health', (req, res) => res.json({ ok: true }));
    app.get('/ok', (req, res) => res.json({ ok: true }));
    app.get('/falla', (req, res) => res.status(503).end());
    await new Promise((r) => { server = app.listen(0, r); });
    base = `http://127.0.0.1:${server.address().port}`;
  });
  after(() => new Promise((r) => server.close(r)));

  async function pedir(ruta) {
    const res = await fetch(`${base}${ruta}`);
    await res.arrayBuffer();
    // el evento "finish" se emite justo después de enviar la respuesta
    await new Promise((r) => setImmediate(r));
    return eventos.at(-1);
  }

  test('las peticiones normales se registran en nivel info con su duración', async () => {
    const evento = await pedir('/ok');
    assert.equal(evento.nivel, 'info');
    assert.equal(evento.status, 200);
    assert.equal(evento.route, '/ok');
    assert.equal(typeof evento.duracionMs, 'number');
    assert.ok(evento.requestId);
  });

  test('las sondas del orquestador quedan en nivel debug', async () => {
    assert.equal((await pedir('/health')).nivel, 'debug');
  });

  test('las respuestas 5xx se registran como error', async () => {
    const evento = await pedir('/falla');
    assert.equal(evento.nivel, 'error');
    assert.equal(evento.status, 503);
  });
});

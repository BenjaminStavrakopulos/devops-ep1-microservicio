const { test, describe, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { iniciarServidor, enviarJson } = require('./helpers');

let srv;
before(async () => { srv = await iniciarServidor(); });
after(() => srv.cerrar());

async function metricas() {
  const res = await fetch(`${srv.baseUrl}/metrics`);
  assert.equal(res.status, 200);
  assert.match(res.headers.get('content-type'), /text\/plain/);
  return res.text();
}

// Valor de una serie Prometheus a partir del texto de /metrics (0 si todavía no existe)
function valor(texto, nombre, etiquetas) {
  const linea = texto.split('\n').find((l) => l.startsWith(`${nombre}{`)
    && Object.entries(etiquetas).every(([k, v]) => l.includes(`${k}="${v}"`)));
  return linea ? Number(linea.split(' ').pop()) : 0;
}

describe('GET /metrics', () => {
  test('expone métricas de proceso de Node.js y la versión desplegada', async () => {
    const texto = await metricas();
    assert.match(texto, /^process_cpu_seconds_total/m);
    assert.match(texto, /^process_resident_memory_bytes/m);
    assert.match(texto, /^nodejs_eventloop_lag_seconds/m);
    assert.match(texto, /productos_app_info\{version="\d+\.\d+\.\d+",commit="[^"]+",servicio="productos-service"\} 1/);
  });

  test('cuenta las peticiones por ruta de baja cardinalidad y código de estado', async () => {
    const etiquetas = { method: 'GET', route: '/api/productos/:id', status_code: '200' };
    const antes = valor(await metricas(), 'http_requests_total', etiquetas);
    await fetch(`${srv.baseUrl}/api/productos/1`);
    await fetch(`${srv.baseUrl}/api/productos/2`);
    const texto = await metricas();
    assert.equal(valor(texto, 'http_requests_total', etiquetas), antes + 2);
    assert.ok(valor(texto, 'http_request_duration_seconds_count', etiquetas) >= 2);
    assert.doesNotMatch(texto, /route="\/api\/productos\/1"/);
  });

  test('registra la ruta raíz del router y las rutas inexistentes sin crear series nuevas', async () => {
    await fetch(`${srv.baseUrl}/api/productos`);
    await fetch(`${srv.baseUrl}/no-existe-${Date.now()}`);
    const texto = await metricas();
    assert.ok(valor(texto, 'http_requests_total', { route: '/api/productos', status_code: '200' }) >= 1);
    assert.ok(valor(texto, 'http_requests_total', { route: 'no_encontrada', status_code: '404' }) >= 1);
  });

  test('cuenta los errores por tipo', async () => {
    const antes = valor(await metricas(), 'productos_errores_total', { tipo: 'json_invalido' });
    await enviarJson(`${srv.baseUrl}/api/productos`, 'POST', '{"nombre":');
    const texto = await metricas();
    assert.equal(valor(texto, 'productos_errores_total', { tipo: 'json_invalido' }), antes + 1);
    assert.match(texto, /productos_errores_total\{tipo="interno",servicio="productos-service"\} \d+/);
  });

  test('cuenta los cuerpos que superan el tamaño permitido', async () => {
    const antes = valor(await metricas(), 'productos_errores_total', { tipo: 'cuerpo_muy_grande' });
    const res = await enviarJson(`${srv.baseUrl}/api/productos`, 'POST', { nombre: 'x'.repeat(20000) });
    assert.equal(res.status, 413);
    assert.equal(valor(await metricas(), 'productos_errores_total', { tipo: 'cuerpo_muy_grande' }), antes + 1);
  });
});

describe('X-Request-Id', () => {
  test('genera un identificador si el cliente no envía uno', async () => {
    const res = await fetch(`${srv.baseUrl}/health`);
    assert.match(res.headers.get('x-request-id'), /^[0-9a-f-]{36}$/);
  });

  test('propaga el identificador recibido para seguir la petición entre servicios', async () => {
    const res = await fetch(`${srv.baseUrl}/health`, { headers: { 'X-Request-Id': 'prueba-123' } });
    assert.equal(res.headers.get('x-request-id'), 'prueba-123');
  });

  test('reemplaza un identificador con caracteres no permitidos', async () => {
    const res = await fetch(`${srv.baseUrl}/health`, { headers: { 'X-Request-Id': 'a b<script>' } });
    assert.notEqual(res.headers.get('x-request-id'), 'a b<script>');
    assert.match(res.headers.get('x-request-id'), /^[0-9a-f-]{36}$/);
  });
});

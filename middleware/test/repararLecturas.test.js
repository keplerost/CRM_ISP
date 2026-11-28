import test from 'node:test'
import assert from 'node:assert/strict'
import { asegurarSimpleQueue, asegurarLeaseFija, asegurarPppSecret } from '../src/drivers/mikrotik.js'
import { memoria } from '../src/services/repararRouter.js'

/**
 * "Reparar el router" lee las colas, leases y secrets UNA vez.
 *
 * Antes cada cola corregida pedía al router la lista entera de colas: con 200
 * por corregir eran 200 lecturas de todas. Lo que se protege acá es que con la
 * lista dada el driver no lea, y que sin ella siga leyendo como siempre —las
 * altas y los cambios de plan no la pasan—.
 */

const router = { ip_host: '10.0.0.1', usuario: 'u', password: 'p' }

function routerFalso() {
  const pedidos = []
  globalThis.fetch = async (url, { method }) => {
    pedidos.push(`${method} ${new URL(url).pathname.replace('/rest', '')}`)
    const cuerpo = method === 'GET' ? '[]' : '{}'
    return new Response(cuerpo, { status: 200, headers: { 'content-type': 'application/json' } })
  }
  return pedidos
}

test('con la lista dada, corregir una cola es una sola llamada', async () => {
  const pedidos = routerFalso()
  const existentes = [{ '.id': '*7', name: 'Ana', target: '10.1.1.5/32' }]
  const r = await asegurarSimpleQueue(router, { nombre: 'Ana', ip: '10.1.1.5', existentes })
  assert.deepEqual(pedidos, ['PATCH /queue/simple/*7'])
  assert.equal(r.actualizada, true)
})

test('sin la lista, lee del router como siempre', async () => {
  const pedidos = routerFalso()
  await asegurarSimpleQueue(router, { nombre: 'Ana', ip: '10.1.1.5' })
  assert.deepEqual(pedidos, ['GET /queue/simple', 'PUT /queue/simple'])
})

test('leases y secrets también usan la lista dada', async () => {
  const pedidos = routerFalso()
  await asegurarLeaseFija(router, {
    ip: '10.1.1.5',
    mac: 'aa:bb:cc:dd:ee:ff',
    existentes: [{ '.id': '*3', 'mac-address': 'AA:BB:CC:DD:EE:FF', dynamic: 'false' }],
  })
  await asegurarPppSecret(router, { usuario: 'ana', clave: 'x', existentes: [] })
  assert.deepEqual(pedidos, ['PATCH /ip/dhcp-server/lease/*3', 'PUT /ppp/secret'])
})

test('una lista que no se pudo leer no se usa: el driver lee', () => {
  const m = memoria(undefined)
  assert.equal(m.para('10.1.1.5'), undefined)
})

test('después de crear algo con esa clave, se vuelve a leer', () => {
  // Dos fichas con la misma IP: sin releer, la segunda crearía otra cola en
  // vez de corregir la que se acaba de hacer.
  const lista = []
  const m = memoria(lista)
  assert.equal(m.para('aa:bb'), lista)
  m.creado('AA:BB')
  assert.equal(m.para('aa:bb'), undefined)
  assert.equal(m.para('cc:dd'), lista)
})

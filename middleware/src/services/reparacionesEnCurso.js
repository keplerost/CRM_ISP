/**
 * "Reparar el router" corriendo en segundo plano.
 *
 * Reparar un router con muchos abonados es una llamada al MikroTik por cada
 * cola, secret, lease y bloqueo, en serie y con hasta 10 s de espera cada una.
 * Hecho dentro del pedido HTTP, pasaba de los 100 s que deja Cloudflare y la
 * pantalla mostraba un 524 mientras el trabajo seguía corriendo: nadie sabía
 * si se había hecho o no, y lo natural era volver a apretar.
 *
 * Ahora el pedido solo lo arranca y la pantalla pregunta cómo va. Hay una sola
 * reparación por router a la vez: apretar dos veces devuelve la que ya corre.
 *
 * Vive en memoria. Si el middleware se reinicia en el medio, se pierde el
 * seguimiento —no lo hecho en el router—; volver a revisar muestra lo que falta.
 */

const trabajos = new Map()

/** Cuánto se guarda el resultado de una reparación terminada. */
const RETENER_MS = 30 * 60 * 1000

const foto = (t) =>
  t
    ? {
        en_curso: t.en_curso,
        iniciada: t.iniciada,
        terminada: t.terminada ?? null,
        avance: { ...t.avance },
        resultado: t.resultado ?? null,
        error: t.error ?? null,
      }
    : { en_curso: false, avance: null, resultado: null, error: null }

export const estado = (routerId) => foto(trabajos.get(String(routerId)))

/**
 * Arranca `trabajo(alAvanzar)` si no hay otro para ese router.
 * Devuelve el estado inmediatamente, sin esperar a que termine.
 */
export function iniciar(routerId, trabajo) {
  const clave = String(routerId)
  const previo = trabajos.get(clave)
  if (previo?.en_curso) return foto(previo)

  const t = {
    en_curso: true,
    iniciada: new Date().toISOString(),
    avance: { hechos: 0, total: null, paso: 'revisando el router' },
  }
  trabajos.set(clave, t)

  const alAvanzar = (cambios) => Object.assign(t.avance, cambios)

  Promise.resolve()
    .then(() => trabajo(alAvanzar))
    .then((resultado) => {
      t.resultado = resultado
    })
    .catch((err) => {
      t.error = {
        message: err?.message ?? 'La reparación falló',
        hint: err?.hint ?? null,
        status: err?.status ?? 500,
      }
    })
    .finally(() => {
      t.en_curso = false
      t.terminada = new Date().toISOString()
      setTimeout(() => {
        if (trabajos.get(clave) === t) trabajos.delete(clave)
      }, RETENER_MS).unref?.()
    })

  return foto(t)
}

import { useCallback, useEffect, useState } from 'react'
import { Link } from 'react-router-dom'
import { ArrowRight, MapPin, Navigation, Search, Ticket, X } from 'lucide-react'
import { supabase } from '../../lib/supabaseClient'
import {
  ESTADOS,
  PRIORIDADES,
  coincideTicket,
  deQuien,
  enlaceMapa,
  etiquetaIncidencia,
  grupoDeCampo,
  hoyLocal,
} from '../../lib/soporte'
import { PlazoTrabajo } from '../../components/soporte/PlazoTrabajo'
import { mapaPreferido } from '../../lib/mapaPreferido'
import { conCache } from '../../lib/cacheLocal'
import { usePermisos } from '../../lib/AuthContext'

/**
 * Los tickets del técnico, en formato de campo.
 *
 * ── Por qué no se reutiliza `SoportePage` ──
 *
 * Se evaluó. `SoportePage` es una bandeja con filtros por estado, prioridad,
 * técnico y fecha, pensada para quien reparte el trabajo: necesita comparar y
 * decidir a quién le toca qué.
 *
 * El técnico no reparte nada. Ya sabe cuáles son suyos —RLS no le muestra
 * otros— y lo único que decide es a cuál va primero. Los filtros no le sirven y
 * le ocupan la mitad de una pantalla que ya es chica.
 *
 * La ficha del ticket sí se reutiliza: es la misma pantalla y ahí sí hace
 * exactamente lo mismo que cualquiera.
 */

/**
 * Los tres grupos, y por qué no son los tres nombres obvios.
 *
 * Lo natural sería "Asignados / Sin resolver / Resueltos". No funciona: "sin
 * resolver" INCLUYE a los asignados —también a los que van en camino y a los
 * que se están trabajando— así que un ticket recién asignado aparecería en dos
 * pestañas a la vez. Eso es la misma mezcla que se venía a arreglar, con más
 * pasos.
 *
 * Los tres grupos de acá no se pisan, y el corte es el que el técnico hace en
 * la cabeza: lo que todavía no arrancó, lo que tiene entre manos, y lo que ya
 * terminó.
 */
const GRUPOS = [
  {
    clave: 'curso',
    label: 'En curso',
    ayuda: 'Ya saliste o estás trabajando en el lugar.',
    tono: 'text-amber-300',
  },
  {
    clave: 'hoy',
    label: 'Para hoy',
    ayuda: 'Te tocan hoy: con visita para hoy, atrasados o sin fecha. Son los mismos de la ruta de hoy.',
    tono: 'text-sky-300',
  },
  {
    clave: 'proximos',
    label: 'Próximos días',
    ayuda: 'Ya asignados, con visita para otro día. No son para hoy: van a aparecer en la ruta el día que toquen.',
    tono: 'text-violet-300',
  },
  {
    clave: 'cerrados',
    label: 'Cerrados',
    ayuda: 'Resueltos y cancelados.',
    tono: 'text-emerald-300',
  },
]

export default function SoporteCampoPage() {
  const { perfil } = usePermisos()
  const [tickets, setTickets] = useState([])
  const [cargando, setCargando] = useState(true)
  const [error, setError] = useState(null)
  const [tab, setTab] = useState(null)
  const [busqueda, setBusqueda] = useState('')
  /**
   * Los suyos o los de la cuadrilla.
   *
   * Un ticket asignado a la cuadrilla es de todos; uno asignado a él es SUYO y
   * lo tiene que atender él. Mezclados, no se distinguían.
   */
  const [deQuienVer, setDeQuienVer] = useState('todos')
  const [deCache, setDeCache] = useState(null)

  const recargar = useCallback(async () => {
    // Sin filtro por técnico: RLS ya devuelve solo los suyos. Ver el comentario
    // de OrdenesPage — la seguridad no vive en la pantalla.
    try {
      const r = await conCache(`tickets:${perfil?.id ?? 'anonimo'}`, async () => {
        // Los pendientes, TODOS; el límite solo para los cerrados. Con un
        // `limit(60)` sobre todo junto, los cerrados nuevos empujaban fuera de
        // la lista a los pendientes más viejos —un atrasado de hace semanas, o
        // uno de cuadrilla con muchos trabajos— y el técnico dejaba de verlos.
        const [abiertos, cerrados] = await Promise.all([
          supabase
            .from('tickets')
            .select('*')
            .not('estado', 'in', '(resuelto,cancelado)')
            .order('created_at', { ascending: false }),
          supabase
            .from('tickets')
            .select('*')
            .in('estado', ['resuelto', 'cancelado'])
            .order('created_at', { ascending: false })
            .limit(60),
        ])
        // El error se propaga. La primera versión lo descartaba y ordenaba por
        // una columna inexistente: la consulta fallaba entera y la pantalla
        // decía "no tenés tickets asignados" con el ticket ahí, asignado. Un
        // error que se ve como un hecho es peor que un error.
        const err = abiertos.error ?? cerrados.error
        if (err) throw err
        return [...(abiertos.data ?? []), ...(cerrados.data ?? [])]
      })
      setTickets(r.datos)
      setDeCache(r.deCache ? r.minutos : null)
      setError(null)
    } catch (err) {
      setError(err)
    } finally {
      setCargando(false)
    }
  }, [perfil?.id])

  useEffect(() => {
    recargar()
  }, [recargar])

  const hoy = hoyLocal()
  const yo = perfil?.tecnico_id
  const mios = tickets.filter((t) => deQuien(t, yo) === 'mio').length
  const visibles = tickets.filter(
    (t) =>
      (deQuienVer === 'todos' || deQuien(t, yo) === deQuienVer) && coincideTicket(t, busqueda),
  )
  const porGrupo = Object.fromEntries(
    GRUPOS.map((g) => [g.clave, visibles.filter((t) => grupoDeCampo(t, hoy) === g.clave)]),
  )
  // Los próximos, por fecha: lo de mañana arriba.
  porGrupo.proximos?.sort((a, b) =>
    String(a.fecha_visita ?? '9999').localeCompare(String(b.fecha_visita ?? '9999')),
  )

  /**
   * Qué pestaña abre.
   *
   * La primera que tenga algo, en orden de urgencia: lo que está en curso
   * primero —si el técnico dejó un trabajo a medias, eso es lo que busca—,
   * después lo asignado, y recién al final los cerrados.
   *
   * Abrir siempre en "Asignados" sería más previsible, y le mostraría una lista
   * vacía justo al que está en medio de una reparación.
   *
   * Se calcula, no se guarda en estado, hasta que el técnico elige: así la
   * pestaña sigue al trabajo mientras él no opine, y deja de moverse en cuanto
   * opina.
   */
  const activa =
    tab ?? GRUPOS.find((g) => porGrupo[g.clave]?.length)?.clave ?? 'hoy'
  const grupo = GRUPOS.find((g) => g.clave === activa)
  const lista = porGrupo[activa] ?? []

  if (cargando) {
    return (
      <div className="space-y-2">
        {[0, 1, 2].map((i) => (
          <div key={i} className="h-20 animate-pulse rounded-xl bg-[#F6F8FB]" />
        ))}
      </div>
    )
  }

  if (error) {
    return (
      <div className="rounded-xl border border-rose-500/40 bg-rose-500/10 p-4 text-center">
        <p className="text-[14px] text-rose-200">No se pudieron cargar los tickets.</p>
        <p className="mt-1 font-mono text-[11px] text-rose-300/70">{error.message}</p>
      </div>
    )
  }

  if (!tickets.length) {
    return (
      <div className="py-16 text-center">
        <Ticket size={28} className="mx-auto mb-2 text-slate-700" />
        <p className="text-slate-400">No tenés tickets asignados.</p>
      </div>
    )
  }

  return (
    <div className="space-y-3">
      {/* Buscar: "¿tengo asignado a fulano?" sin recorrer las pestañas. */}
      <div className="relative">
        <Search size={15} className="pointer-events-none absolute left-3 top-1/2 -translate-y-1/2 text-slate-500" />
        <input
          value={busqueda}
          onChange={(e) => setBusqueda(e.target.value)}
          placeholder="Buscar nombre, cédula, teléfono o N°"
          className="w-full rounded-xl border border-slate-700 bg-transparent py-2.5 pl-9 pr-9 text-[14px] text-slate-100 placeholder:text-slate-500"
        />
        {busqueda && (
          <button
            type="button"
            onClick={() => setBusqueda('')}
            className="absolute right-2 top-1/2 -translate-y-1/2 p-1 text-slate-500"
            aria-label="Borrar búsqueda"
          >
            <X size={15} />
          </button>
        )}
      </div>

      {yo && (
        <div className="flex gap-1.5">
          {[
            ['todos', 'Todos', tickets.length],
            ['mio', 'Asignados a mí', mios],
            ['cuadrilla', 'Mi cuadrilla', tickets.length - mios],
          ].map(([v, label, n]) => (
            <button
              key={v}
              type="button"
              onClick={() => setDeQuienVer(v)}
              className={`flex-1 rounded-full border px-2 py-1.5 text-[12px] transition ${
                deQuienVer === v
                  ? 'border-violet-500/60 bg-violet-500/15 text-violet-300'
                  : 'border-slate-700 text-slate-400'
              }`}
            >
              {label} <span className="tabular-nums opacity-70">{n}</span>
            </button>
          ))}
        </div>
      )}

      {deCache != null && (
        <div className="rounded-xl border border-amber-500/40 bg-amber-500/10 p-3 text-[12px] text-amber-300">
          Sin conexión. Estás viendo lo guardado hace{' '}
          {deCache < 60 ? `${deCache} min` : `${Math.floor(deCache / 60)} h`}.
        </div>
      )}
      {/* Las pestañas, con el número al lado: sin él hay que entrar a cada
          una para saber si tiene algo, que en un celular son tres toques para
          responder una pregunta que se contesta mirando. */}
      <div className="flex gap-1.5">
        {GRUPOS.map((g) => {
          const n = porGrupo[g.clave]?.length ?? 0
          const sel = g.clave === activa
          return (
            <button
              key={g.clave}
              type="button"
              onClick={() => setTab(g.clave)}
              className={`flex-1 rounded-xl border px-2 py-2.5 text-center transition ${
                sel
                  ? 'border-slate-600 bg-slate-800'
                  : 'border-slate-800 bg-[#F6F8FB] active:bg-slate-800/60'
              }`}
            >
              <span
                className={`block text-lg font-semibold tabular-nums ${
                  n === 0 ? 'text-slate-600' : sel ? g.tono : 'text-slate-300'
                }`}
              >
                {n}
              </span>
              <span
                className={`block text-[11px] ${sel ? 'text-slate-200' : 'text-slate-500'}`}
              >
                {g.label}
              </span>
            </button>
          )
        })}
      </div>

      {/* Qué significa la pestaña abierta. Es una línea y evita la pregunta
          "¿asignado y en curso no son lo mismo?", que es exactamente la duda
          que trajo esta pantalla. */}
      <p className="px-1 text-[11px] text-slate-500">{grupo?.ayuda}</p>

      {lista.length === 0 ? (
        <div className="py-12 text-center">
          <Ticket size={24} className="mx-auto mb-2 text-slate-700" />
          <p className="text-[13px] text-slate-500">
            {busqueda.trim()
              ? 'Ninguno coincide en esta pestaña. Mirá el número de las otras.'
              : activa === 'hoy'
              ? 'No tenés trabajos para hoy.'
              : activa === 'proximos'
                ? 'No tenés trabajos programados para otros días.'
                : activa === 'curso'
                ? 'No tenés nada empezado.'
                : 'Todavía no cerraste ninguno.'}
          </p>
        </div>
      ) : (
        <div className="grid gap-2 md:grid-cols-2">
          {lista.map((t) => (
            <Tarjeta key={t.id} t={t} yo={yo} />
          ))}
        </div>
      )}
    </div>
  )
}

/** "mié 12 nov": el día de la semana es lo que el técnico mira para planear. */
const fechaCorta = (f) =>
  new Date(`${String(f).slice(0, 10)}T12:00:00`).toLocaleDateString('es-EC', {
    weekday: 'short',
    day: 'numeric',
    month: 'short',
  })

function Tarjeta({ t, yo }) {
  const cerrado = ['resuelto', 'cancelado'].includes(t.estado)
  const p = PRIORIDADES[t.prioridad] ?? PRIORIDADES.media
  const est = ESTADOS[t.estado]

  return (
    <div className="t-card p-3">
      <div className="flex items-start justify-between gap-2">
        <div className="min-w-0">
          {/* El abonado primero: es a quién va a ver. El tipo de incidencia
              abajo, que es qué le pasa. La tabla no tiene un "título" — se
              arma de esas dos cosas, igual que en la pantalla de escritorio. */}
          <p className={`truncate text-[14px] font-medium ${cerrado ? 'text-slate-500' : 'text-slate-100'}`}>
            {t.nombre ?? 'Sin nombre'}
          </p>
          <p className="mt-0.5 text-[12px] text-slate-400">{etiquetaIncidencia(t.tipo_incidencia, t.incidencia_otro)}</p>
          <p className="text-[11px] text-slate-600">
            #{t.numero}
            {est ? ` · ${est.label}` : ''}
            {/* De quién es: el técnico creía que todo lo de la lista era
                solo para él, y la mitad era de la cuadrilla. */}
            {yo && deQuien(t, yo) === 'mio' ? ' · asignado a vos' : t.cuadrilla_id ? ' · de tu cuadrilla' : ''}
          </p>
          {!cerrado && t.fecha_visita && String(t.fecha_visita).slice(0, 10) > hoyLocal() && (
            <p className="text-[11px] font-medium text-violet-400">
              Visita el {fechaCorta(t.fecha_visita)}
            </p>
          )}
          <PlazoTrabajo trabajo={t} clase="ticket" className="mt-1.5" />
        </div>
        {!cerrado && t.prioridad && (
          <span className={`shrink-0 rounded-full border px-2 py-0.5 text-[10px] ${p.clase}`}>
            {p.label}
          </span>
        )}
      </div>

      {t.direccion && (
        <p className="mt-1.5 flex items-start gap-1 text-[12px] text-slate-400">
          <MapPin size={12} className="mt-0.5 shrink-0 text-slate-600" />
          <span className="line-clamp-2">{t.direccion}</span>
        </p>
      )}

      <div className="mt-2.5 flex gap-2">
        <a
          href={enlaceMapa(t, mapaPreferido()) ?? undefined}
          target="_blank"
          rel="noreferrer"
          className={`flex flex-1 items-center justify-center gap-1.5 rounded-lg border border-slate-700 py-2 text-[12px] text-slate-300 active:bg-slate-800 ${
            enlaceMapa(t, mapaPreferido()) ? '' : 'pointer-events-none opacity-30'
          }`}
        >
          <Navigation size={13} /> Llegar
        </a>
        <Link
          to={`/campo/soporte/${t.id}`}
          className="flex flex-1 items-center justify-center gap-1.5 rounded-lg bg-sky-600 py-2 text-[12px] font-medium text-white active:bg-sky-700"
        >
          Abrir <ArrowRight size={13} />
        </Link>
      </div>
    </div>
  )
}

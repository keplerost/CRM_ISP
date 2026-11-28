import { useEffect, useMemo, useState } from 'react'
import { Link } from 'react-router-dom'
import { ClipboardCheck } from 'lucide-react'
import { supabase } from '../../lib/supabaseClient'
import { Card, SkeletonTabla } from '../ui'
import { MIN_MINUTOS_EN_SITIO, MIN_SOLUCION, RADIO_CIERRE_M } from '../../lib/soporte'

/**
 * Qué tan bien se cierran los tickets, por técnico (migración 242).
 *
 * Se cuenta por quién apretó "cerrar" y no por el técnico asignado: los
 * tickets de cuadrilla no tienen uno, y ahí se perdían justo los que importan.
 *
 * Un cierre observado no es un cierre mal hecho: la coordenada del abonado
 * puede estar mal y un cambio de clave dura tres minutos. Por eso al lado va
 * la justificación, y la lista para abrir cada ticket y mirarlo.
 */

const MOTIVOS = [
  ['rapido', `< ${MIN_MINUTOS_EN_SITIO} min`],
  ['lejos', `> ${RADIO_CIERRE_M} m`],
  ['otro_dia', 'otro día'],
  ['sin_foto', 'sin foto'],
  ['solucion_corta', `solución < ${MIN_SOLUCION} letras`],
  ['sin_gps', 'sin GPS'],
]

/**
 * El conteo de un motivo en la fila de un técnico.
 *
 * `v_cierres_tecnico` llama `rapidos` a la cuenta de `rapido` (los demás se
 * llaman igual que en el ticket). Leído como `f.rapido`, la columna "< 10 min"
 * salía vacía.
 */
const porTecnico = (f, k) => (k === 'rapido' ? f.rapidos : f[k])

export default function CalidadCierres({ mes }) {
  const [filas, setFilas] = useState([])
  const [tickets, setTickets] = useState([])
  const [cargando, setCargando] = useState(true)
  const [falta, setFalta] = useState(false)
  const [elegido, setElegido] = useState(null)

  useEffect(() => {
    if (!mes) {
      setCargando(false)
      return
    }
    let vivo = true
    setCargando(true)
    setElegido(null)
    Promise.all([
      supabase.from('v_cierres_tecnico').select('*').eq('mes', mes),
      supabase
        .from('v_cierres_ticket')
        .select('id, numero, nombre, cerrado_at, cerrado_por, cierre_justificacion, minutos_en_sitio, metros_del_domicilio, rapido, lejos, otro_dia, sin_foto, solucion_corta, sin_gps')
        .eq('mes', mes)
        .eq('observado', true)
        .order('cerrado_at', { ascending: false }),
    ]).then(([a, b]) => {
      if (!vivo) return
      // Sin la 242 las vistas no existen: la tarjeta lo dice y no rompe el tablero.
      setFalta(Boolean(a.error))
      setFilas((a.data ?? []).sort((x, y) => y.observados - x.observados))
      setTickets(b.data ?? [])
      setCargando(false)
    })
    return () => {
      vivo = false
    }
  }, [mes])

  const lista = useMemo(
    () => (elegido ? tickets.filter((t) => (t.cerrado_por ?? 'sin-nombre') === elegido) : tickets),
    [tickets, elegido],
  )

  return (
    <Card
      title="Calidad de los cierres"
      icon={ClipboardCheck}
      subtitle="Tickets cerrados a los pocos minutos, lejos del domicilio, otro día, sin foto o con una solución que no dice nada"
    >
      {cargando ? (
        <SkeletonTabla filas={3} columnas={6} />
      ) : falta ? (
        <p className="py-6 text-center text-sm text-slate-500">
          Falta correr la migración 242 en Supabase para ver esta tabla.
        </p>
      ) : filas.length === 0 ? (
        <p className="py-6 text-center text-sm text-slate-500">No hay tickets resueltos este mes.</p>
      ) : (
        <>
          <div className="overflow-x-auto">
            <table className="w-full text-left text-sm">
              <thead className="text-[11px] uppercase tracking-wide text-slate-500">
                <tr>
                  <th className="pb-2 pr-4 font-medium">Cerró</th>
                  <th className="pb-2 pr-4 font-medium">Cerrados</th>
                  <th className="pb-2 pr-4 font-medium">Observados</th>
                  {MOTIVOS.map(([k, t]) => (
                    <th key={k} className="pb-2 pr-4 font-medium">
                      {t}
                    </th>
                  ))}
                  <th className="pb-2 pr-4 font-medium" title="Mediana entre la llegada y el cierre">
                    En el lugar
                  </th>
                  <th className="pb-2 pr-4 font-medium">Justificados</th>
                </tr>
              </thead>
              <tbody>
                {filas.map((f) => (
                  <tr
                    key={f.clave}
                    onClick={() => setElegido((e) => (e === f.clave ? null : f.clave))}
                    className={`cursor-pointer border-t border-slate-800 ${elegido === f.clave ? 'bg-sky-500/10' : 'hover:bg-slate-800/30'}`}
                  >
                    <td className="py-3 pr-4 font-medium text-slate-100">{String(f.tecnico).trim()}</td>
                    <td className="py-3 pr-4 tabular-nums text-slate-100">{f.cerrados}</td>
                    <td className="py-3 pr-4 tabular-nums">
                      <span className={f.pct_observados >= 50 ? 'font-semibold text-rose-400' : f.pct_observados >= 25 ? 'text-amber-400' : 'text-slate-100'}>
                        {f.observados}
                      </span>
                      <span className="ml-1 text-[11px] text-slate-500">{f.pct_observados}%</span>
                    </td>
                    {MOTIVOS.map(([k]) => (
                      <td key={k} className={`py-3 pr-4 tabular-nums ${porTecnico(f, k) ? 'text-slate-200' : 'text-slate-600'}`}>
                        {porTecnico(f, k)}
                      </td>
                    ))}
                    <td className="py-3 pr-4 tabular-nums text-slate-200">
                      {f.minutos_mediana != null ? `${f.minutos_mediana} min` : '—'}
                    </td>
                    <td className="py-3 pr-4 tabular-nums text-slate-200">{f.justificados}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>

          {lista.length > 0 && (
            <div className="mt-4">
              <p className="mb-1 text-[11px] uppercase tracking-wider text-slate-500">
                Tickets observados{elegido ? ` de ${filas.find((f) => f.clave === elegido)?.tecnico ?? ''}` : ''} ({lista.length})
              </p>
              <ul className="max-h-72 divide-y divide-slate-800/60 overflow-y-auto rounded border border-slate-800 px-3 text-xs">
                {lista.map((t) => (
                  <li key={t.id} className="py-2">
                    <Link to={`/soporte/${t.id}`} className="font-mono text-sky-400">
                      #{t.numero}
                    </Link>
                    <span className="ml-2 text-slate-200">{t.nombre}</span>
                    <span className="ml-2 text-slate-500">
                      {new Date(t.cerrado_at).toLocaleString('es-EC', { dateStyle: 'short', timeStyle: 'short' })}
                    </span>
                    <span className="ml-2 text-amber-400">
                      {MOTIVOS.filter(([k]) => t[k])
                        .map(([k, txt]) =>
                          k === 'rapido' && t.minutos_en_sitio != null
                            ? `${Math.max(0, Math.round(t.minutos_en_sitio))} min`
                            : k === 'lejos' && t.metros_del_domicilio != null
                              ? `${(t.metros_del_domicilio / 1000).toFixed(1)} km`
                              : txt,
                        )
                        .join(' · ')}
                    </span>
                    {t.cierre_justificacion && (
                      <p className="mt-0.5 text-slate-400">“{t.cierre_justificacion}”</p>
                    )}
                  </li>
                ))}
              </ul>
              <p className="mt-2 text-[11px] text-slate-500">
                Tocá un técnico para ver solo los suyos. Un cierre observado no es necesariamente un
                cierre mal hecho: abrí el ticket y mirá las fotos y la justificación.
              </p>
            </div>
          )}
        </>
      )}
    </Card>
  )
}

import { Fragment, useEffect, useMemo, useState } from 'react'
import { Clock, Timer } from 'lucide-react'
import { supabase } from '../../lib/supabaseClient'
import { Card, SkeletonTabla } from '../ui'
import { duracion } from '../../lib/alertas'
import { etiquetaIncidencia } from '../../lib/soporte'

/**
 * Las horas que cada técnico pasa en tickets, y cuánto tarda cada tipo
 * (migración 244).
 *
 * Las horas son la UNIÓN de los tramos salida → cierre de cada día: dos
 * tickets que se pisan no cuentan doble. Por eso "ocupado" puede ser menos que
 * viaje + en el lugar.
 *
 * El tiempo típico por tipo usa solo los tickets confiables: los cerrados a los
 * pocos minutos de llegar o lejos del domicilio sin justificar, o al otro día,
 * dicen cuándo se apretó el botón, no cuánto duró el trabajo.
 */

const SIN_244 = 'Falta correr la migración 244 en Supabase para ver esta tabla.'

/** El lunes de la semana de un día 'YYYY-MM-DD'. */
function lunes(dia) {
  const d = new Date(`${dia}T12:00:00`)
  d.setDate(d.getDate() - ((d.getDay() + 6) % 7))
  return d.toISOString().slice(0, 10)
}

const corto = (dia) =>
  new Date(`${dia}T12:00:00`).toLocaleDateString('es-EC', { weekday: 'short', day: 'numeric', month: 'short' })

const hora = (ts) => new Date(ts).toLocaleTimeString('es-EC', { hour: '2-digit', minute: '2-digit' })

function sumar(filas) {
  return filas.reduce(
    (a, f) => ({
      ocupado: a.ocupado + (f.minutos_ocupado ?? 0),
      viaje: a.viaje + (f.minutos_viaje ?? 0),
      sitio: a.sitio + (f.minutos_sitio ?? 0),
      tickets: a.tickets + Number(f.tickets),
      noConfiables: a.noConfiables + Number(f.no_confiables),
    }),
    { ocupado: 0, viaje: 0, sitio: 0, tickets: 0, noConfiables: 0 },
  )
}

export function HorasTecnicos({ mes }) {
  const [dias, setDias] = useState([])
  const [cargando, setCargando] = useState(true)
  const [falta, setFalta] = useState(false)
  const [abierto, setAbierto] = useState(null)

  useEffect(() => {
    if (!mes) {
      setCargando(false)
      return
    }
    let vivo = true
    setCargando(true)
    setAbierto(null)
    supabase
      .from('v_horas_tecnico_dia')
      .select('*')
      .eq('mes', mes)
      .order('dia')
      .then(({ data, error }) => {
        if (!vivo) return
        setFalta(Boolean(error))
        setDias(data ?? [])
        setCargando(false)
      })
    return () => {
      vivo = false
    }
  }, [mes])

  const tecnicos = useMemo(() => {
    const porTec = new Map()
    for (const d of dias) {
      if (!porTec.has(d.tecnico_id)) porTec.set(d.tecnico_id, { id: d.tecnico_id, nombre: d.tecnico, dias: [] })
      porTec.get(d.tecnico_id).dias.push(d)
    }
    return [...porTec.values()]
      .map((t) => {
        const semanas = new Map()
        for (const d of t.dias) {
          const s = lunes(d.dia)
          if (!semanas.has(s)) semanas.set(s, [])
          semanas.get(s).push(d)
        }
        return {
          ...t,
          total: sumar(t.dias),
          semanas: [...semanas.entries()].map(([inicio, ds]) => ({ inicio, dias: ds, total: sumar(ds) })),
        }
      })
      .sort((a, b) => b.total.ocupado - a.total.ocupado)
  }, [dias])

  return (
    <Card
      title="Horas en tickets"
      icon={Clock}
      subtitle="Desde que el técnico sale hasta que cierra, sumado por día. Si dos tickets se pisan, esa hora cuenta una sola vez."
    >
      {cargando ? (
        <SkeletonTabla filas={3} columnas={6} />
      ) : falta ? (
        <p className="py-6 text-center text-sm text-slate-500">{SIN_244}</p>
      ) : tecnicos.length === 0 ? (
        <p className="py-6 text-center text-sm text-slate-500">No hay tickets con salida, llegada y cierre este mes.</p>
      ) : (
        <>
          <div className="overflow-x-auto">
            <table className="w-full text-left text-sm">
              <thead className="text-[11px] uppercase tracking-wide text-slate-500">
                <tr>
                  <th className="pb-2 pr-4 font-medium">Técnico</th>
                  <th className="pb-2 pr-4 font-medium">Horas ocupado</th>
                  <th className="pb-2 pr-4 font-medium">Días</th>
                  <th className="pb-2 pr-4 font-medium">Por día</th>
                  <th className="pb-2 pr-4 font-medium">Viaje</th>
                  <th className="pb-2 pr-4 font-medium">En el lugar</th>
                  <th className="pb-2 pr-4 font-medium">Tickets</th>
                  <th className="pb-2 pr-4 font-medium" title="Cerrados a los pocos minutos de llegar o lejos del domicilio, sin justificar">
                    Poco confiables
                  </th>
                </tr>
              </thead>
              <tbody>
                {tecnicos.map((t) => (
                  <Fragment key={t.id}>
                    <tr
                      onClick={() => setAbierto((a) => (a === t.id ? null : t.id))}
                      className={`cursor-pointer border-t border-slate-800 ${abierto === t.id ? 'bg-sky-500/10' : 'hover:bg-slate-800/30'}`}
                    >
                      <td className="py-3 pr-4 font-medium text-slate-100">{String(t.nombre).trim()}</td>
                      <td className="py-3 pr-4 text-lg font-semibold tabular-nums text-slate-100">{duracion(t.total.ocupado)}</td>
                      <td className="py-3 pr-4 tabular-nums text-slate-200">{t.dias.length}</td>
                      <td className="py-3 pr-4 tabular-nums text-slate-200">{duracion(t.total.ocupado / t.dias.length)}</td>
                      <td className="py-3 pr-4 tabular-nums text-slate-200">{duracion(t.total.viaje)}</td>
                      <td className="py-3 pr-4 tabular-nums text-slate-200">{duracion(t.total.sitio)}</td>
                      <td className="py-3 pr-4 tabular-nums text-slate-200">{t.total.tickets}</td>
                      <td className="py-3 pr-4 tabular-nums">
                        <span className={t.total.noConfiables * 2 >= t.total.tickets ? 'font-semibold text-amber-400' : 'text-slate-200'}>
                          {t.total.noConfiables}
                        </span>
                      </td>
                    </tr>
                    {abierto === t.id &&
                      t.semanas.map((s) => (
                        <Fragment key={s.inicio}>
                          <tr className="bg-slate-800/30 text-xs">
                            <td className="py-2 pl-4 pr-4 font-medium text-slate-300">Semana del {corto(s.inicio)}</td>
                            <td className="py-2 pr-4 font-semibold tabular-nums text-slate-200">{duracion(s.total.ocupado)}</td>
                            <td className="py-2 pr-4 tabular-nums text-slate-300">{s.dias.length}</td>
                            <td className="py-2 pr-4 tabular-nums text-slate-300">{duracion(s.total.ocupado / s.dias.length)}</td>
                            <td className="py-2 pr-4 tabular-nums text-slate-300">{duracion(s.total.viaje)}</td>
                            <td className="py-2 pr-4 tabular-nums text-slate-300">{duracion(s.total.sitio)}</td>
                            <td className="py-2 pr-4 tabular-nums text-slate-300">{s.total.tickets}</td>
                            <td className="py-2 pr-4 tabular-nums text-slate-300">{s.total.noConfiables}</td>
                          </tr>
                          {s.dias.map((d) => (
                            <tr key={d.dia} className="text-xs text-slate-400">
                              <td className="py-1 pl-8 pr-4">
                                {corto(d.dia)}
                                <span className="ml-2 text-slate-600">
                                  {hora(d.primera)}–{hora(d.ultima)}
                                </span>
                              </td>
                              <td className="py-1 pr-4 tabular-nums">{duracion(d.minutos_ocupado)}</td>
                              <td />
                              <td />
                              <td className="py-1 pr-4 tabular-nums">{duracion(d.minutos_viaje)}</td>
                              <td className="py-1 pr-4 tabular-nums">{duracion(d.minutos_sitio)}</td>
                              <td className="py-1 pr-4 tabular-nums">{d.tickets}</td>
                              <td className="py-1 pr-4 tabular-nums">{d.no_confiables || ''}</td>
                            </tr>
                          ))}
                        </Fragment>
                      ))}
                  </Fragment>
                ))}
              </tbody>
            </table>
          </div>
          <p className="mt-3 text-[11px] text-slate-500">
            Tocá un técnico para verlo por semana y por día. Los tickets de una cuadrilla sin técnico
            asignado cuentan para cada integrante: fueron todos. Un ticket cerrado al día siguiente
            no suma horas, porque no se sabe cuándo terminó. Si muchos son poco confiables, las
            horas reales fueron más que las que se ven acá.
          </p>
        </>
      )}
    </Card>
  )
}

export function TiempoPorTipo({ mes }) {
  const [filas, setFilas] = useState([])
  const [cargando, setCargando] = useState(true)
  const [falta, setFalta] = useState(false)
  const [historia, setHistoria] = useState(false)

  useEffect(() => {
    let vivo = true
    setCargando(true)
    let q = supabase.from('v_tiempo_por_tipo').select('*')
    q = historia || !mes ? q.is('mes', null) : q.eq('mes', mes)
    q.then(({ data, error }) => {
      if (!vivo) return
      setFalta(Boolean(error))
      setFilas((data ?? []).sort((a, b) => b.resueltos - a.resueltos))
      setCargando(false)
    })
    return () => {
      vivo = false
    }
  }, [mes, historia])

  const min = (v) => (v != null ? duracion(v) : <span className="text-slate-600">—</span>)

  return (
    <Card
      title="Tiempo por tipo de ticket"
      icon={Timer}
      subtitle="Lo que tarda de verdad cada tipo de soporte, solo con los tickets de tiempos confiables"
    >
      <div className="mb-3 flex gap-2 text-xs">
        {[
          [false, 'Este mes'],
          [true, 'Toda la historia'],
        ].map(([v, t]) => (
          <button
            key={t}
            type="button"
            onClick={() => setHistoria(v)}
            className={`rounded-full border px-3 py-1 ${historia === v ? 'border-sky-500 bg-sky-500/15 text-sky-300' : 'border-slate-700 text-slate-400 hover:text-slate-200'}`}
          >
            {t}
          </button>
        ))}
      </div>
      {cargando ? (
        <SkeletonTabla filas={4} columnas={6} />
      ) : falta ? (
        <p className="py-6 text-center text-sm text-slate-500">{SIN_244}</p>
      ) : filas.length === 0 ? (
        <p className="py-6 text-center text-sm text-slate-500">No hay tickets resueltos en este período.</p>
      ) : (
        <>
          <div className="overflow-x-auto">
            <table className="w-full text-left text-sm">
              <thead className="text-[11px] uppercase tracking-wide text-slate-500">
                <tr>
                  <th className="pb-2 pr-4 font-medium">Tipo</th>
                  <th className="pb-2 pr-4 font-medium" title="Confiables sobre el total de resueltos">
                    Medidos
                  </th>
                  <th className="pb-2 pr-4 font-medium">Viaje</th>
                  <th className="pb-2 pr-4 font-medium">En el lugar</th>
                  <th className="pb-2 pr-4 font-medium" title="3 de cada 4 tickets de este tipo se resolvieron en este tiempo o menos">
                    3 de cada 4
                  </th>
                  <th className="pb-2 pr-4 font-medium">Total típico</th>
                </tr>
              </thead>
              <tbody>
                {filas.map((f) => (
                  <tr key={f.tipo_incidencia} className="border-t border-slate-800">
                    <td className="py-3 pr-4 font-medium text-slate-100">{etiquetaIncidencia(f.tipo_incidencia)}</td>
                    <td className="py-3 pr-4 tabular-nums">
                      <span className={f.confiables < 5 ? 'text-amber-400' : 'text-slate-100'}>{f.confiables}</span>
                      <span className="ml-1 text-[11px] text-slate-500">de {f.resueltos}</span>
                    </td>
                    <td className="py-3 pr-4 tabular-nums text-slate-200">{min(f.viaje_mediana)}</td>
                    <td className="py-3 pr-4 tabular-nums text-slate-200">{min(f.sitio_mediana)}</td>
                    <td className="py-3 pr-4 tabular-nums text-slate-200">{min(f.sitio_p75)}</td>
                    <td className="py-3 pr-4 font-semibold tabular-nums text-sky-300">{min(f.total_mediana)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          <p className="mt-3 text-[11px] text-slate-500">
            Es el tiempo del ticket del medio (mediana): la mitad tardó menos y la mitad más. Con
            menos de 5 tickets medidos (en amarillo) todavía no alcanza para fijar un tiempo. No
            cuentan los cerrados a los pocos minutos de llegar o lejos del domicilio sin
            justificar, ni los cerrados al otro día.
          </p>
        </>
      )}
    </Card>
  )
}

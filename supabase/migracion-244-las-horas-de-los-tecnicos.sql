-- =============================================================================
-- Migración 244 — Las horas de los técnicos y el tiempo de cada tipo de ticket
-- =============================================================================
-- Ejecutar en: Supabase Dashboard → SQL Editor → New query → Run
-- Requiere la 242. Es idempotente: se puede volver a ejecutar sin romper nada.
--
-- ── Qué resuelve ──
--
-- Reconocerle tiempo al técnico por cada soporte (cambio de clave, lentitud,
-- sin internet...) pide dos números que el ticket ya trae y nadie sumaba:
--
--   · Cuántas horas pasa cada técnico atendiendo tickets, por día.
--   · Cuánto tarda de verdad cada tipo de ticket.
--
-- Cada ticket tiene tres marcas: salida, llegada y cierre. Salida → llegada es
-- el viaje; llegada → cierre, el trabajo en el lugar.
--
-- ── Las horas no se cuentan dos veces ──
--
-- Un técnico con dos tickets abiertos a la vez (sale a uno, pasa por otro) no
-- trabajó el doble. Por día se toma la UNIÓN de los tramos salida → cierre: si
-- se pisan, la hora cuenta una vez.
--
-- ── A quién se le cargan ──
--
-- Al técnico asignado. Si el ticket es de una cuadrilla sin técnico, a cada
-- integrante: fueron todos y todos estuvieron ocupados esas horas (al revés
-- que el plazo de la 222, que es del grupo). Si no tiene ni lo uno ni lo otro,
-- a quien lo cerró, cuando es un técnico. Los integrantes son los de HOY: si
-- alguien cambió de cuadrilla, su historia se mueve con él.
--
-- ── Qué tickets sirven para medir ──
--
-- Hasta la 241 los técnicos marcaban la llegada y cerraban todo junto al final,
-- a veces desde otro lado: un "sin internet" duraba 2 minutos. Esos tiempos
-- son falsos y arrastran el promedio hacia abajo. Un ticket es CONFIABLE si:
--
--   · llegada y cierre son del mismo día, en ese orden, y duran menos de 10 h;
--   · no se cerró a menos de 10 min de llegar ni lejos del domicilio, salvo
--     que esté justificado (un cambio de clave puede durar 5 minutos).
--
-- El tiempo típico por tipo se calcula solo con los confiables. Las horas del
-- día cuentan todos los que tienen marcas usables, y dicen cuántos de esos
-- estaban observados, para saber cuánto creerle a la cifra.
-- =============================================================================

CREATE OR REPLACE VIEW v_tiempos_ticket WITH (security_invoker = true) AS
WITH base AS (
    SELECT
        t.id,
        t.numero,
        t.nombre,
        t.tipo_incidencia,
        t.tecnico_id,
        t.cuadrilla_id,
        t.cerrado_por,
        t.salida_at,
        t.llegada_at,
        t.cerrado_at,
        (t.llegada_at AT TIME ZONE zona_horaria())::DATE                  AS dia,
        DATE_TRUNC('month', t.llegada_at AT TIME ZONE zona_horaria())::DATE AS mes,
        EXTRACT(EPOCH FROM (t.llegada_at - t.salida_at)) / 60             AS viaje_crudo,
        EXTRACT(EPOCH FROM (t.cerrado_at - t.llegada_at)) / 60            AS sitio_crudo,
        c.rapido,
        c.lejos,
        c.otro_dia,
        c.observado,
        c.cierre_justificacion
    FROM tickets t
    JOIN v_cierres_ticket c ON c.id = t.id
    WHERE t.llegada_at IS NOT NULL
),
medido AS (
    SELECT
        b.*,
        -- El viaje vale si la salida es anterior a la llegada y dura menos de
        -- 4 h. Salida y llegada marcadas juntas (0 min) es no haberlo marcado.
        CASE WHEN b.viaje_crudo >= 1 AND b.viaje_crudo <= 240 THEN ROUND(b.viaje_crudo)::INT END AS min_viaje,
        CASE WHEN b.sitio_crudo >= 0 AND NOT b.otro_dia AND b.sitio_crudo <= 600
             THEN ROUND(b.sitio_crudo)::INT END                                                AS min_sitio
    FROM base b
)
SELECT
    m.id,
    m.numero,
    m.nombre,
    m.tipo_incidencia,
    m.tecnico_id,
    m.cuadrilla_id,
    m.cerrado_por,
    m.dia,
    m.mes,
    m.salida_at,
    m.llegada_at,
    m.cerrado_at,
    m.min_viaje,
    m.min_sitio,
    CASE WHEN m.min_sitio IS NOT NULL THEN COALESCE(m.min_viaje, 0) + m.min_sitio END AS min_total,
    -- El tramo que ocupa al técnico ese día: desde que sale (o llega, si no
    -- marcó la salida) hasta que cierra.
    CASE WHEN m.min_viaje IS NOT NULL THEN m.salida_at ELSE m.llegada_at END        AS ocupado_desde,
    m.cerrado_at                                                                     AS ocupado_hasta,
    m.observado,
    (m.min_sitio IS NOT NULL
     AND ((NOT m.rapido AND NOT m.lejos) OR m.cierre_justificacion IS NOT NULL))   AS confiable
FROM medido m;

COMMENT ON VIEW v_tiempos_ticket IS
    'Viaje (salida → llegada) y trabajo en el lugar (llegada → cierre) de cada ticket resuelto, y si sus tiempos sirven para medir.';

GRANT SELECT ON v_tiempos_ticket TO authenticated;


CREATE OR REPLACE VIEW v_horas_tecnico_dia WITH (security_invoker = true) AS
WITH personas AS (
    SELECT t.id AS ticket_id, t.tecnico_id AS persona
      FROM v_tiempos_ticket t
     WHERE t.tecnico_id IS NOT NULL
    UNION
    SELECT t.id, cm.tecnico_id
      FROM v_tiempos_ticket t
      JOIN cuadrilla_miembros cm ON cm.cuadrilla_id = t.cuadrilla_id
     WHERE t.tecnico_id IS NULL
    UNION
    SELECT t.id, u.tecnico_id
      FROM v_tiempos_ticket t
      JOIN usuarios_sistema u ON u.auth_id = t.cerrado_por
     WHERE t.tecnico_id IS NULL AND t.cuadrilla_id IS NULL AND u.tecnico_id IS NOT NULL
),
tramos AS (
    SELECT p.persona, t.*
      FROM personas p
      JOIN v_tiempos_ticket t ON t.id = p.ticket_id
     WHERE t.min_sitio IS NOT NULL
),
-- La unión de tramos ("gaps and islands"): un tramo abre isla nueva si empieza
-- después de que terminaron todos los anteriores del mismo día.
marcados AS (
    SELECT tr.*,
           CASE WHEN tr.ocupado_desde <= MAX(tr.ocupado_hasta) OVER (
                    PARTITION BY tr.persona, tr.dia ORDER BY tr.ocupado_desde, tr.id
                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)
                THEN 0 ELSE 1 END AS abre
      FROM tramos tr
),
islas AS (
    SELECT m.*,
           SUM(m.abre) OVER (PARTITION BY m.persona, m.dia ORDER BY m.ocupado_desde, m.id) AS isla
      FROM marcados m
),
por_isla AS (
    SELECT persona, dia, isla,
           EXTRACT(EPOCH FROM (MAX(ocupado_hasta) - MIN(ocupado_desde))) / 60 AS minutos
      FROM islas
     GROUP BY persona, dia, isla
)
SELECT
    i.persona                                          AS tecnico_id,
    tec.nombre                                         AS tecnico,
    i.dia,
    DATE_TRUNC('month', i.dia)::DATE                   AS mes,
    COUNT(*)                                           AS tickets,
    COUNT(*) FILTER (WHERE NOT i.confiable)            AS no_confiables,
    (SELECT ROUND(SUM(pi.minutos))::INT FROM por_isla pi
      WHERE pi.persona = i.persona AND pi.dia = i.dia) AS minutos_ocupado,
    COALESCE(SUM(i.min_viaje), 0)::INT                 AS minutos_viaje,
    SUM(i.min_sitio)::INT                              AS minutos_sitio,
    MIN(i.ocupado_desde)                               AS primera,
    MAX(i.ocupado_hasta)                               AS ultima
FROM islas i
JOIN tecnicos tec ON tec.id = i.persona
GROUP BY i.persona, tec.nombre, i.dia;

COMMENT ON VIEW v_horas_tecnico_dia IS
    'Horas que cada técnico pasó atendiendo tickets, por día, sin contar dos veces los tickets que se pisan.';

GRANT SELECT ON v_horas_tecnico_dia TO authenticated;


-- Por tipo y mes, y por tipo en toda la historia (mes NULL).
CREATE OR REPLACE VIEW v_tiempo_por_tipo WITH (security_invoker = true) AS
SELECT
    t.tipo_incidencia,
    t.mes,
    COUNT(*)                                          AS resueltos,
    COUNT(*) FILTER (WHERE t.confiable)               AS confiables,
    (PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY t.min_viaje)
        FILTER (WHERE t.confiable AND t.min_viaje IS NOT NULL))::INT AS viaje_mediana,
    (PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY t.min_sitio)
        FILTER (WHERE t.confiable))::INT              AS sitio_mediana,
    (PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY t.min_sitio)
        FILTER (WHERE t.confiable))::INT              AS sitio_p75,
    (PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY t.min_total)
        FILTER (WHERE t.confiable))::INT              AS total_mediana
FROM v_tiempos_ticket t
GROUP BY GROUPING SETS ((t.tipo_incidencia, t.mes), (t.tipo_incidencia));

COMMENT ON VIEW v_tiempo_por_tipo IS
    'Tiempo típico de cada tipo de ticket (viaje, en el lugar, total), solo con los tickets de tiempos confiables. mes NULL = toda la historia.';

GRANT SELECT ON v_tiempo_por_tipo TO authenticated;

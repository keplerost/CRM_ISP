-- =============================================================================
-- Migración 245 — El viaje más largo que se cree
-- =============================================================================
-- Ejecutar en: Supabase Dashboard → SQL Editor → New query → Run
-- Requiere la 244. Es idempotente: se puede volver a ejecutar sin romper nada.
--
-- ── Qué resuelve ──
--
-- La 244 aceptaba como viaje hasta 4 horas entre la salida y la llegada. En
-- los datos reales hay viajes de 2 a 3 horas y media: el técnico marca la
-- salida y en el medio almuerza, pasa por bodega o espera. Esas horas no son
-- de viaje e inflaban las horas ocupado.
--
-- El máximo pasa a ser un ajuste, `config_soporte.viaje_maximo_min`, de
-- fábrica 90 minutos. Lo cambia desde Desempeño del equipo quien puede
-- editar los plazos de atención (la misma regla, `puede_editar_plazos()`).
--
-- Un viaje más largo que el máximo no se cuenta: el tramo del día arranca en
-- la llegada, igual que si no se hubiera marcado la salida.
-- =============================================================================

CREATE TABLE IF NOT EXISTS config_soporte (
    id                INT PRIMARY KEY DEFAULT 1 CHECK (id = 1),
    viaje_maximo_min  INT NOT NULL DEFAULT 90 CHECK (viaje_maximo_min BETWEEN 15 AND 480),
    actualizado_en    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE config_soporte IS
    'Ajustes de Soporte. Una sola fila.';
COMMENT ON COLUMN config_soporte.viaje_maximo_min IS
    'El viaje (salida → llegada) más largo que se cuenta en las horas de los técnicos. Uno más largo no suma.';

INSERT INTO config_soporte (id) VALUES (1) ON CONFLICT (id) DO NOTHING;

ALTER TABLE config_soporte ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS config_soporte_lectura ON config_soporte;
CREATE POLICY config_soporte_lectura ON config_soporte
    FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS config_soporte_edicion ON config_soporte;
CREATE POLICY config_soporte_edicion ON config_soporte
    FOR UPDATE TO authenticated
    USING (puede_editar_plazos()) WITH CHECK (puede_editar_plazos());

GRANT SELECT, UPDATE ON config_soporte TO authenticated;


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
        -- El viaje vale si la salida es anterior a la llegada y no pasa del
        -- máximo de `config_soporte`. Salida y llegada marcadas juntas (0 min)
        -- es no haberlo marcado.
        CASE WHEN b.viaje_crudo >= 1
              AND b.viaje_crudo <= COALESCE((SELECT viaje_maximo_min FROM config_soporte WHERE id = 1), 90)
             THEN ROUND(b.viaje_crudo)::INT END AS min_viaje,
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

-- =============================================================================
-- Migración 242 — La calidad de los cierres, por técnico
-- =============================================================================
-- Ejecutar en: Supabase Dashboard → SQL Editor → New query → Run
-- Requiere la 241. Es idempotente: se puede volver a ejecutar sin romper nada.
--
-- ── Qué resuelve ──
--
-- La 241 obliga a justificar un cierre raro, pero alguien tiene que mirar esas
-- justificaciones. Esto las pone en Soporte → Desempeño del equipo, por
-- técnico y por mes, junto con la lista de los tickets observados.
--
-- Se cuenta por QUIÉN CERRÓ (`cerrado_por`), no por `tecnico_id`: muchos
-- tickets se asignan a una cuadrilla entera y quedan sin técnico, y ahí la
-- única persona identificable es la que apretó "cerrar".
--
-- Las reglas se calculan sobre los datos crudos y no solo sobre
-- `cierre_alertas`, para que también se vean los cierres de antes de la 241.
-- "Sin GPS" sí sale de `cierre_alertas`: antes de la 241 el cierre no guardaba
-- ubicación y saldrían todos.
-- =============================================================================

CREATE OR REPLACE VIEW v_cierres_ticket WITH (security_invoker = true) AS
WITH base AS (
    SELECT
        t.id,
        t.numero,
        t.nombre,
        t.cerrado_at,
        t.cerrado_por,
        t.cierre_justificacion,
        t.cierre_alertas,
        DATE_TRUNC('month', t.cerrado_at AT TIME ZONE zona_horaria())::DATE AS mes,
        u.tecnico_id,
        COALESCE(tec.nombre, NULLIF(BTRIM(CONCAT_WS(' ', u.nombre, u.apellido)), '')) AS tecnico,
        EXTRACT(EPOCH FROM (t.cerrado_at - t.llegada_at)) / 60 AS minutos_en_sitio,
        GREATEST(
            metros_entre(t.latitud, t.longitud, t.llegada_lat, t.llegada_lng),
            t.cierre_distancia_m) AS metros_del_domicilio,
        (t.llegada_at IS NOT NULL
         AND (t.cerrado_at AT TIME ZONE zona_horaria())::date
             > (t.llegada_at AT TIME ZONE zona_horaria())::date) AS otro_dia,
        (SELECT COUNT(*) FROM ticket_adjuntos a
          WHERE a.ticket_id = t.id
            AND (t.llegada_at IS NULL OR a.created_at >= t.llegada_at - INTERVAL '5 minutes')) AS fotos,
        length(BTRIM(COALESCE(t.solucion, ''))) AS largo_solucion
    FROM tickets t
    LEFT JOIN usuarios_sistema u ON u.auth_id = t.cerrado_por
    LEFT JOIN tecnicos tec       ON tec.id = u.tecnico_id
    WHERE t.estado = 'resuelto' AND t.cerrado_at IS NOT NULL
)
SELECT
    b.*,
    (b.minutos_en_sitio < 10)                 AS rapido,
    (COALESCE(b.metros_del_domicilio, 0) > 300) AS lejos,
    (b.fotos = 0)                             AS sin_foto,
    (b.largo_solucion < 30)                   AS solucion_corta,
    ('sin_gps' = ANY (b.cierre_alertas))      AS sin_gps,
    (b.minutos_en_sitio < 10
     OR COALESCE(b.metros_del_domicilio, 0) > 300
     OR b.otro_dia
     OR b.fotos = 0
     OR b.largo_solucion < 30
     OR 'sin_gps' = ANY (b.cierre_alertas))   AS observado
FROM base b;

GRANT SELECT ON v_cierres_ticket TO authenticated;


CREATE OR REPLACE VIEW v_cierres_tecnico WITH (security_invoker = true) AS
SELECT
    COALESCE(c.cerrado_por::TEXT, 'sin-nombre') AS clave,
    c.cerrado_por,
    MAX(c.tecnico_id::TEXT)::UUID                AS tecnico_id,
    COALESCE(MAX(c.tecnico), 'Sin nombre')       AS tecnico,
    c.mes,
    COUNT(*)                                     AS cerrados,
    COUNT(*) FILTER (WHERE c.observado)          AS observados,
    ROUND(100.0 * COUNT(*) FILTER (WHERE c.observado) / COUNT(*)) AS pct_observados,
    COUNT(*) FILTER (WHERE c.rapido)             AS rapidos,
    COUNT(*) FILTER (WHERE c.lejos)              AS lejos,
    COUNT(*) FILTER (WHERE c.otro_dia)           AS otro_dia,
    COUNT(*) FILTER (WHERE c.sin_foto)           AS sin_foto,
    COUNT(*) FILTER (WHERE c.solucion_corta)     AS solucion_corta,
    COUNT(*) FILTER (WHERE c.sin_gps)            AS sin_gps,
    COUNT(*) FILTER (WHERE c.cierre_justificacion IS NOT NULL) AS justificados,
    PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY c.minutos_en_sitio)
        FILTER (WHERE c.minutos_en_sitio IS NOT NULL)::INT AS minutos_mediana
FROM v_cierres_ticket c
GROUP BY c.cerrado_por, c.mes;

GRANT SELECT ON v_cierres_tecnico TO authenticated;

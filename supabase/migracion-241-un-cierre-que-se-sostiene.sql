-- =============================================================================
-- Migración 241 — Un cierre de ticket que se sostiene
-- =============================================================================
-- Ejecutar en: Supabase Dashboard → SQL Editor → New query → Run
-- Es idempotente: se puede volver a ejecutar sin romper nada.
--
-- ── Qué resuelve ──
--
-- Para cerrar un ticket bastaba la firma. En los 80 resueltos de las últimas
-- seis semanas: la mitad se cerró a menos de 5 minutos de marcar la llegada,
-- 23 marcaron la llegada a más de 300 m del domicilio (varios a 7–13 km), 18 se
-- cerraron otro día que el de la visita, 27 sin una sola foto y casi la mitad
-- con una solución de dos o tres palabras ("Cambio de equipo").
--
-- Desde ahora, para pasar a "resuelto" desde la aplicación:
--
--   · la solución, con al menos 30 letras: qué se encontró y qué se hizo;
--   · al menos una foto subida después de marcar la llegada;
--   · la firma del abonado (ya se pedía en la pantalla, ahora también acá);
--   · y una JUSTIFICACIÓN escrita cuando el cierre tiene algo raro:
--       lejos     — la llegada o el cierre se marcó a más de 300 m del domicilio
--       sin_gps   — el cierre no trae ubicación
--       otro_dia  — se cierra otro día que el de la llegada
--       rapido    — menos de 10 minutos entre la llegada y el cierre
--
-- Lo raro no impide cerrar —la coordenada del abonado puede estar mal cargada,
-- y un cambio de clave dura tres minutos—, pero obliga a decir por qué, y queda
-- en `cierre_alertas` para que la oficina lo revise.
--
-- Rige solo con un usuario de la aplicación (`auth.uid()`): el SQL Editor y
-- el middleware siguen pudiendo corregir un ticket a mano.
--
-- El rechazo usa el código 23514: la cola de la app del técnico lo reconoce
-- como definitivo, así que un cierre enviado sin señal que no cumple queda
-- "trabado" a la vista y no se reintenta en silencio.
--
-- `v_tickets` se rehace porque es `SELECT t.*` y congela sus columnas.
-- =============================================================================

ALTER TABLE tickets
    ADD COLUMN IF NOT EXISTS cierre_lat           NUMERIC(10,7),
    ADD COLUMN IF NOT EXISTS cierre_lng           NUMERIC(10,7),
    ADD COLUMN IF NOT EXISTS cierre_precision_m   INT,
    ADD COLUMN IF NOT EXISTS cierre_distancia_m   INT,
    ADD COLUMN IF NOT EXISTS cierre_alertas       TEXT[] NOT NULL DEFAULT '{}',
    ADD COLUMN IF NOT EXISTS cierre_justificacion TEXT;

COMMENT ON COLUMN tickets.cierre_distancia_m IS
    'A cuántos metros del domicilio del abonado se cerró. Sin coordenada del abonado, del punto de llegada.';
COMMENT ON COLUMN tickets.cierre_alertas IS
    'Lo raro del cierre: lejos, sin_gps, otro_dia, rapido. Si hay alguna, cierre_justificacion es obligatoria.';


/** Metros entre dos puntos. NULL si falta alguno. */
CREATE OR REPLACE FUNCTION metros_entre(lat1 NUMERIC, lng1 NUMERIC, lat2 NUMERIC, lng2 NUMERIC)
RETURNS INT
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT CASE WHEN lat1 IS NULL OR lng1 IS NULL OR lat2 IS NULL OR lng2 IS NULL THEN NULL
    ELSE ROUND(6371000 * 2 * ASIN(SQRT(
            POWER(SIN(RADIANS(lat2 - lat1) / 2), 2) +
            COS(RADIANS(lat1)) * COS(RADIANS(lat2)) *
            POWER(SIN(RADIANS(lng2 - lng1) / 2), 2))))::INT
    END
$$;


CREATE OR REPLACE FUNCTION ticket_exige_cierre()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_fotos      INT;
    v_alertas    TEXT[] := '{}';
    v_llegada_m  INT;
    v_cierre     TIMESTAMPTZ := COALESCE(NEW.cerrado_at, NOW());
BEGIN
    IF NEW.estado <> 'resuelto' OR OLD.estado = 'resuelto' THEN
        RETURN NEW;
    END IF;
    -- Fuera de la aplicación (SQL Editor, middleware) no se exige.
    IF auth.uid() IS NULL THEN
        RETURN NEW;
    END IF;

    IF length(BTRIM(COALESCE(NEW.solucion, ''))) < 30 THEN
        RAISE EXCEPTION 'Contá qué se encontró y qué se hizo (al menos 30 letras): es lo que lee el próximo técnico.'
            USING ERRCODE = '23514';
    END IF;

    IF NEW.firma_b64 IS NULL THEN
        RAISE EXCEPTION 'Falta la firma de conformidad del abonado.' USING ERRCODE = '23514';
    END IF;

    SELECT COUNT(*) INTO v_fotos
      FROM ticket_adjuntos a
     WHERE a.ticket_id = NEW.id
       AND (NEW.llegada_at IS NULL OR a.created_at >= NEW.llegada_at - INTERVAL '5 minutes');
    IF v_fotos = 0 THEN
        RAISE EXCEPTION 'Falta al menos una foto del trabajo tomada en el lugar (después de marcar la llegada).'
            USING ERRCODE = '23514';
    END IF;

    -- Dónde se cerró: respecto del domicilio; sin él, respecto de la llegada.
    NEW.cierre_distancia_m := COALESCE(
        metros_entre(NEW.latitud, NEW.longitud, NEW.cierre_lat, NEW.cierre_lng),
        metros_entre(NEW.llegada_lat, NEW.llegada_lng, NEW.cierre_lat, NEW.cierre_lng));
    v_llegada_m := metros_entre(NEW.latitud, NEW.longitud, NEW.llegada_lat, NEW.llegada_lng);

    IF NEW.cierre_lat IS NULL THEN
        v_alertas := v_alertas || 'sin_gps'::TEXT;
    END IF;
    IF COALESCE(NEW.cierre_distancia_m, 0) > 300 OR COALESCE(v_llegada_m, 0) > 300 THEN
        v_alertas := v_alertas || 'lejos'::TEXT;
    END IF;
    IF NEW.llegada_at IS NOT NULL
       AND (v_cierre AT TIME ZONE zona_horaria())::date > (NEW.llegada_at AT TIME ZONE zona_horaria())::date THEN
        v_alertas := v_alertas || 'otro_dia'::TEXT;
    END IF;
    IF NEW.llegada_at IS NOT NULL AND v_cierre - NEW.llegada_at < INTERVAL '10 minutes' THEN
        v_alertas := v_alertas || 'rapido'::TEXT;
    END IF;

    NEW.cierre_alertas := v_alertas;

    IF cardinality(v_alertas) > 0 AND length(BTRIM(COALESCE(NEW.cierre_justificacion, ''))) < 20 THEN
        RAISE EXCEPTION 'Este cierre necesita una justificación (al menos 20 letras): %.',
            array_to_string(v_alertas, ', ')
            USING ERRCODE = '23514';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_ticket_exige_cierre ON tickets;
CREATE TRIGGER trg_ticket_exige_cierre
    BEFORE UPDATE ON tickets
    FOR EACH ROW EXECUTE FUNCTION ticket_exige_cierre();

-- Reabrir (240) borra también lo del cierre: la próxima vez se vuelve a medir.
CREATE OR REPLACE FUNCTION ticket_limpia_cierre()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.estado = 'resuelto' AND NEW.estado <> 'resuelto' THEN
        NEW.cierre_lat := NULL;
        NEW.cierre_lng := NULL;
        NEW.cierre_precision_m := NULL;
        NEW.cierre_distancia_m := NULL;
        NEW.cierre_alertas := '{}';
        NEW.cierre_justificacion := NULL;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_ticket_limpia_cierre ON tickets;
CREATE TRIGGER trg_ticket_limpia_cierre
    BEFORE UPDATE ON tickets
    FOR EACH ROW EXECUTE FUNCTION ticket_limpia_cierre();


-- La vista, con las columnas nuevas. Igual a la de la 221.
DROP VIEW IF EXISTS v_tickets;

CREATE VIEW v_tickets WITH (security_invoker = true) AS
SELECT
    t.*,
    LPAD(t.numero::TEXT, 6, '0')          AS codigo,
    nap.nombre                            AS nap,
    torre.nombre                          AS torre,
    tec.nombre                            AS tecnico,
    tec.telefono                          AS tecnico_telefono,
    cua.nombre                            AS cuadrilla,
    c.nombre                              AS cliente,
    c.plan_id,
    c.estado                              AS estado_cliente,
    EXTRACT(EPOCH FROM (COALESCE(t.cerrado_at, NOW()) - t.created_at)) / 3600 AS horas_abierto,
    (t.estado NOT IN ('resuelto', 'cancelado')
     AND t.fecha_visita IS NOT NULL
     AND t.fecha_visita < CURRENT_DATE)   AS visita_atrasada,
    (SELECT COUNT(*) FROM ticket_adjuntos a WHERE a.ticket_id = t.id) AS adjuntos,
    EXTRACT(EPOCH FROM (t.llegada_at - t.salida_at)) / 60 AS minutos_en_ruta,
    EXTRACT(EPOCH FROM (COALESCE(t.cerrado_at, NOW()) - t.llegada_at)) / 60 AS minutos_en_sitio,
    CASE
        WHEN t.llegada_lat IS NOT NULL AND t.latitud IS NOT NULL THEN
            ROUND((6371000 * 2 * ASIN(SQRT(
                POWER(SIN(RADIANS(t.llegada_lat - t.latitud) / 2), 2) +
                COS(RADIANS(t.latitud)) * COS(RADIANS(t.llegada_lat)) *
                POWER(SIN(RADIANS(t.llegada_lng - t.longitud) / 2), 2)
            )))::NUMERIC, 0)
    END AS llegada_distancia_m
FROM tickets t
LEFT JOIN puntos_red nap   ON nap.id   = t.nap_id
LEFT JOIN puntos_red torre ON torre.id = t.torre_id
LEFT JOIN tecnicos tec     ON tec.id   = t.tecnico_id
LEFT JOIN cuadrillas cua   ON cua.id   = t.cuadrilla_id
LEFT JOIN clientes c       ON c.id     = t.client_id;

GRANT SELECT ON v_tickets TO authenticated;

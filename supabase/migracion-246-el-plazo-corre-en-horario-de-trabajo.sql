-- =============================================================================
-- Migración 246 — El plazo corre solo en horario de trabajo
-- =============================================================================
-- Ejecutar en: Supabase Dashboard → SQL Editor → New query → Run
-- Requiere la 245. Es idempotente: se puede volver a ejecutar sin romper nada.
--
-- ── Qué resuelve ──
--
-- El plazo de la 219 corría las 24 horas. Un "sin internet" (4 h) registrado
-- a las 17:31 vencía a las 21:31, cuando nadie trabaja, y amanecía vencido:
-- del 25/11 al 09/12, 17 de 22 "sin internet" salieron fuera de plazo, muchos
-- atendidos a primera hora del día siguiente.
--
-- Ahora el plazo cuenta solo las horas dentro del horario de trabajo,
-- `config_soporte.jornada_inicio` a `jornada_fin` (de fábrica 08:00 a 17:00),
-- todos los días: el ISP trabaja de lunes a domingo. Lo registrado fuera de
-- horario empieza a correr a la apertura. Ningún tipo corre las 24 horas.
--
-- Ejemplos con 08:00–17:00:
--   · 4 h registrado a las 15:00 → vence a las 10:00 del día siguiente.
--   · 4 h registrado a las 20:00 → vence a las 12:00 del día siguiente.
--   · 48 h ("Otro") son 48 horas de trabajo: unos 5 días y un tercio.
--
-- La espera del cliente (`minutos_espera`) sigue siendo la de reloj: es lo
-- que el abonado vivió, de noche incluida.
-- =============================================================================

ALTER TABLE config_soporte ADD COLUMN IF NOT EXISTS jornada_inicio TIME NOT NULL DEFAULT '08:00';
ALTER TABLE config_soporte ADD COLUMN IF NOT EXISTS jornada_fin    TIME NOT NULL DEFAULT '17:00';
ALTER TABLE config_soporte DROP CONSTRAINT IF EXISTS config_soporte_jornada_check;
ALTER TABLE config_soporte ADD CONSTRAINT config_soporte_jornada_check
    CHECK (jornada_fin > jornada_inicio);

COMMENT ON COLUMN config_soporte.jornada_inicio IS
    'Desde qué hora corre el plazo de atención, todos los días.';
COMMENT ON COLUMN config_soporte.jornada_fin IS
    'Hasta qué hora corre el plazo de atención. Fuera de este horario el plazo se detiene.';


-- Cuándo vence un plazo de `horas` horas de trabajo contado desde `desde`.
CREATE OR REPLACE FUNCTION vence_en_jornada(desde TIMESTAMPTZ, horas NUMERIC)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_zona     TEXT := zona_horaria();
    v_ini      TIME;
    v_fin      TIME;
    v_local    TIMESTAMP;
    v_apertura TIMESTAMP;
    v_cierre   TIMESTAMP;
    v_resta    INTERVAL;
    v_hay      INTERVAL;
BEGIN
    IF desde IS NULL OR horas IS NULL THEN
        RETURN NULL;
    END IF;
    SELECT jornada_inicio, jornada_fin INTO v_ini, v_fin FROM config_soporte WHERE id = 1;
    v_ini := COALESCE(v_ini, '08:00');
    v_fin := COALESCE(v_fin, '17:00');
    v_local := desde AT TIME ZONE v_zona;
    v_resta := MAKE_INTERVAL(secs => horas * 3600);

    -- Un día por vuelta; el tope evita un bucle sin fin si algo viniera mal.
    FOR i IN 1..800 LOOP
        v_apertura := v_local::DATE + v_ini;
        v_cierre   := v_local::DATE + v_fin;
        IF v_local < v_apertura THEN
            v_local := v_apertura;
        END IF;
        IF v_local < v_cierre THEN
            v_hay := v_cierre - v_local;
            IF v_resta <= v_hay THEN
                RETURN (v_local + v_resta) AT TIME ZONE v_zona;
            END IF;
            v_resta := v_resta - v_hay;
        END IF;
        v_local := (v_local::DATE + 1) + v_ini;
    END LOOP;
    RETURN (v_local + v_resta) AT TIME ZONE v_zona;
END;
$$;

GRANT EXECUTE ON FUNCTION vence_en_jornada(TIMESTAMPTZ, NUMERIC) TO authenticated;


CREATE OR REPLACE VIEW v_plazos_trabajo WITH (security_invoker = true) AS
WITH trabajos AS (
    SELECT
        'ticket'::TEXT        AS clase,
        t.id,
        t.numero::TEXT        AS numero,
        t.client_id,
        t.nombre              AS cliente,
        COALESCE(t.tipo_incidencia, 'otro') AS tipo,
        t.tecnico_id,
        t.estado,
        t.created_at          AS registrado_at,
        t.llegada_at,
        t.cerrado_at          AS cierre_at,
        (t.estado IN ('abierto', 'asignado', 'en_ruta') AND t.llegada_at IS NULL) AS pendiente,
        t.direccion,
        t.sector              AS zona,
        COALESCE(t.telefono_whatsapp, t.telefono) AS telefono,
        t.demora_motivo,
        t.demora_nota,
        t.cuadrilla_id
    FROM tickets t

    UNION ALL

    SELECT
        'instalacion'::TEXT,
        i.id,
        i.numero::TEXT,
        i.client_id,
        c.nombre,
        CASE i.tipo
            WHEN 'nueva'    THEN 'instalacion'
            WHEN 'traslado' THEN 'traslado'
            WHEN 'retiro'   THEN 'retiro'
            ELSE 'otro'
        END,
        i.tecnico_id,
        i.estado,
        i.created_at,
        i.llegada_at,
        i.alta_at,
        (i.estado IN ('nueva', 'revisando', 'lista_asignar', 'agendada', 'en_ruta', 'reprogramada')
         AND i.llegada_at IS NULL),
        COALESCE(i.direccion, c.direccion),
        c.zona,
        c.telefono_movil,
        i.demora_motivo,
        i.demora_nota,
        i.cuadrilla_id
    FROM instalaciones i
    LEFT JOIN clientes c ON c.id = i.client_id
    WHERE i.estado <> 'prospecto'
)
SELECT
    -- Las columnas de la 219, en el mismo orden.
    tr.clase, tr.id, tr.numero, tr.client_id, tr.cliente, tr.tipo, tr.tecnico_id,
    tr.estado, tr.registrado_at, tr.llegada_at, tr.cierre_at, tr.pendiente,
    tr.direccion, tr.zona, tr.telefono, tr.demora_motivo, tr.demora_nota,
    COALESCE(pa.nombre, po.nombre, tr.tipo)  AS tipo_nombre,
    COALESCE(pa.horas, po.horas, 24)         AS plazo_horas,
    vc.vence_at,
    tc.nombre AS tecnico,
    CASE WHEN tr.llegada_at IS NOT NULL
         THEN (EXTRACT(EPOCH FROM (tr.llegada_at - tr.registrado_at)) / 60)::INT END AS minutos_espera,
    CASE
        WHEN tr.llegada_at IS NOT NULL
            THEN tr.llegada_at <= vc.vence_at
        WHEN tr.pendiente AND NOW() > vc.vence_at
            THEN FALSE
    END AS en_plazo,
    -- Nuevas (220): a qué cuadrilla se asignó y quiénes la forman, el líder
    -- primero.
    tr.cuadrilla_id,
    cu.nombre AS cuadrilla,
    (SELECT STRING_AGG(mt.nombre, ', ' ORDER BY (cm.rol = 'lider') DESC, mt.nombre)
       FROM cuadrilla_miembros cm
       JOIN tecnicos mt ON mt.id = cm.tecnico_id
      WHERE cm.cuadrilla_id = tr.cuadrilla_id) AS cuadrilla_integrantes
FROM trabajos tr
LEFT JOIN plazos_atencion pa ON pa.clave = tr.tipo
LEFT JOIN plazos_atencion po ON po.clave = 'otro'
LEFT JOIN tecnicos tc        ON tc.id = tr.tecnico_id
LEFT JOIN cuadrillas cu      ON cu.id = tr.cuadrilla_id
CROSS JOIN LATERAL (
    SELECT vence_en_jornada(tr.registrado_at, COALESCE(pa.horas, po.horas, 24)) AS vence_at
) vc;

GRANT SELECT ON v_plazos_trabajo TO authenticated;

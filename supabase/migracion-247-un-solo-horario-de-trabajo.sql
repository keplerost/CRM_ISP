-- =============================================================================
-- Migración 247 — Un solo horario de trabajo
-- =============================================================================
-- Ejecutar en: Supabase Dashboard → SQL Editor → New query → Run
-- Requiere la 215 y la 246. Es idempotente: se puede volver a ejecutar.
--
-- ── Qué resuelve ──
--
-- Había dos horarios laborales: el de la salida de emergencia (215, en
-- `config_tareas.horario_desde/hasta`, 07:00 a 18:00, sin pantalla) y el del
-- plazo de atención (246, en `config_soporte.jornada_inicio/fin`, 08:00 a
-- 17:00, editable desde Soporte → Desempeño del equipo).
--
-- Queda uno solo, el de `config_soporte`: la salida de emergencia ahora lo lee
-- de ahí. Dentro de ese horario un técnico solo la abre si ya cerró su
-- jornada; fuera de él, siempre.
--
-- Las columnas viejas de `config_tareas` quedan, sin uso, para no romper nada
-- que las lea; ya no deciden nada.
-- =============================================================================

COMMENT ON COLUMN config_tareas.horario_desde IS
    'Sin uso desde la 247: el horario de trabajo es config_soporte.jornada_inicio.';
COMMENT ON COLUMN config_tareas.horario_hasta IS
    'Sin uso desde la 247: el horario de trabajo es config_soporte.jornada_fin.';

CREATE OR REPLACE FUNCTION motivo_sin_emergencia()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_tec   UUID := mi_tecnico_id();
    v_hora  TIME := (NOW() AT TIME ZONE zona_horaria())::time;
    v_fecha DATE := (NOW() AT TIME ZONE zona_horaria())::date;
    v_desde TIME;
    v_hasta TIME;
BEGIN
    SELECT jornada_inicio, jornada_fin INTO v_desde, v_hasta FROM config_soporte WHERE id = 1;
    v_desde := COALESCE(v_desde, '08:00');
    v_hasta := COALESCE(v_hasta, '17:00');

    -- Fuera del horario laboral, siempre.
    IF v_hora < v_desde OR v_hora >= v_hasta THEN
        RETURN NULL;
    END IF;

    -- Dentro, solo con la jornada de hoy ya cerrada.
    IF EXISTS (SELECT 1 FROM jornadas
                WHERE tecnico_id = v_tec AND fecha = v_fecha AND fin_at IS NOT NULL) THEN
        RETURN NULL;
    END IF;

    RETURN format(
        'En horario laboral (%s a %s) no se usa la salida de emergencia: tu ingreso se marca al llegar a tu primer cliente. '
        || 'La emergencia es para después de cerrar tu jornada o fuera de ese horario.',
        TO_CHAR(v_desde, 'HH24:MI'), TO_CHAR(v_hasta, 'HH24:MI'));
END;
$$;

GRANT EXECUTE ON FUNCTION motivo_sin_emergencia() TO authenticated;

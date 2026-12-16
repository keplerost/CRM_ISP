-- =============================================================================
-- Migración 248 — El retiro se abre aunque el equipo no esté fichado
-- =============================================================================
-- Ejecutar en: Supabase Dashboard → SQL Editor → New query → Run
-- Requiere la 101. Es idempotente: se puede volver a ejecutar.
--
-- ── Qué resuelve ──
--
-- "Buscar nuevos" en Retiros de equipo no abría ninguna orden. Al 16/12/2026
-- había 16 abonados en la condición de retiro (15 con dos meses sin pagar y uno
-- de baja), pero ninguno tenía una ONU asociada ni un equipo instalado en el
-- inventario, y el generador exigía una de las dos cosas.
--
-- El comentario de la propia 101 decía lo contrario —"se abre igual, sin
-- equipo_id: no abrir la orden sería decidir que lo que no está cargado no
-- existe"— pero el WHERE no lo cumplía. Los abonados inalámbricos (antena y
-- router, sin ONU) y los migrados sin inventario quedaban siempre afuera.
--
-- Ahora la orden se abre igual; el técnico anota la serie cuando lo retira.
-- Sin equipo fichado el valor queda en 0: no hay costo que congelar, y la
-- columna no acepta vacío.
-- Todo lo demás del generador queda como en la 101.
-- =============================================================================

CREATE OR REPLACE FUNCTION generar_retiros_equipo()
RETURNS TABLE (creadas INT, canceladas INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_reglas comision_reglas%ROWTYPE;
    v_creadas INT := 0;
    v_canceladas INT := 0;
    r RECORD;
BEGIN
    SELECT * INTO v_reglas
      FROM comision_reglas
     WHERE esquema_id = esquema_comisiones_vigente(CURRENT_DATE);

    IF NOT FOUND THEN
        -- Sin esquema no hay umbral configurado, y no se inventa uno acá: el
        -- punto 2 pide que estos números no estén quemados en código.
        RETURN QUERY SELECT 0, 0;
        RETURN;
    END IF;

    -- ── Cancelar las que dejaron de tener sentido ──
    -- El abonado volvió a pagar y está activo: el equipo se queda donde está.
    -- Va primero, para no mandar a nadie a buscar algo que ya no hay que
    -- buscar.
    WITH cancelar AS (
        UPDATE retiros_equipo re
           SET estado = 'cancelado',
               motivo = 'cliente_volvio',
               observaciones = COALESCE(re.observaciones, '') ||
                   CASE WHEN re.observaciones IS NULL THEN '' ELSE E'\n' END ||
                   'Cancelada automáticamente: el abonado volvió a pagar.',
               cerrado_en = NOW()
          FROM clientes c
         WHERE c.id = re.cliente_id
           AND re.estado IN ('pendiente', 'asignado')
           AND c.estado <> 'baja'
           AND meses_sin_pago(c.id) < v_reglas.meses_sin_pago_retiro
        RETURNING 1
    )
    SELECT COUNT(*) INTO v_canceladas FROM cancelar;

    -- ── Abrir las nuevas ──
    FOR r IN
        SELECT
            c.id AS cliente_id,
            c.fecha_instalacion,
            c.onu_id,
            m.meses,
            p.ultimo_pago,
            cv.vendedor_id,
            e.equipo_id,
            e.serie,
            e.modelo,
            e.valor
        FROM clientes c
        -- Una sola llamada por abonado. Repetirla en el WHERE y en el SELECT la
        -- ejecutaría dos veces por cada cliente de la base.
        CROSS JOIN LATERAL (SELECT meses_sin_pago(c.id) AS meses) m
        -- El último pago se usa tres veces: para la orden, para la fecha de
        -- suspensión y para decidir si una orden vieja todavía bloquea.
        CROSS JOIN LATERAL (
            SELECT MAX(pg.fecha_pago)::DATE AS ultimo_pago
              FROM pagos pg
             WHERE pg.client_id = c.id AND NOT pg.anulado
        ) p
        LEFT JOIN v_cliente_vendedor cv ON cv.cliente_id = c.id
        -- El equipo instalado, si el inventario lo tiene. Con LIMIT porque un
        -- abonado puede tener dos aparatos fichados —una ONT y un router— y sin
        -- esto se abrirían dos órdenes para la misma casa.
        LEFT JOIN LATERAL (
            SELECT eq.id AS equipo_id, eq.serie, ar.nombre AS modelo,
                   COALESCE(ar.costo_ultimo, 0) AS valor
              FROM equipos eq
              LEFT JOIN articulos ar ON ar.id = eq.articulo_id
             WHERE eq.cliente_id = c.id AND eq.estado = 'instalado'
             ORDER BY (ar.categoria = 'ont') DESC NULLS LAST, eq.creado_en
             LIMIT 1
        ) e ON TRUE
        -- Sin exigir equipo fichado ni ONU (248): en la casa hay un aparato
        -- aunque el inventario no lo sepa.
        WHERE (c.estado = 'baja' OR m.meses >= v_reglas.meses_sin_pago_retiro)
          AND NOT EXISTS (
              SELECT 1 FROM retiros_equipo x
               WHERE x.cliente_id = c.id
                 AND x.estado IN ('pendiente', 'asignado')
          )
          /**
           * Y que no haya una cerrada que todavía valga.
           *
           * Sin esta condición la tarea abriría una orden nueva cada noche: el
           * abonado sigue en baja, los meses sin pagar siguen creciendo y el
           * índice único solo impide dos ABIERTAS a la vez.
           *
           * Pero "cerrada" no puede bloquear para siempre. Un abonado al que se
           * le retiró el equipo, que reactivó meses después con una instalación
           * nueva y que volvió a caer, es otra caída y merece su propia orden —
           * si no, el segundo equipo se queda en esa casa sin que nadie lo
           * anote.
           *
           * El corte es el pago: una orden cerrada bloquea mientras el abonado
           * no haya pagado nada después de cerrarse. Las canceladas no bloquean,
           * porque cancelar significa justamente que volvió.
           */
          AND NOT EXISTS (
              SELECT 1 FROM retiros_equipo x
               WHERE x.cliente_id = c.id
                 AND x.estado IN ('recuperado', 'no_recuperado')
                 AND (p.ultimo_pago IS NULL OR p.ultimo_pago <= x.cerrado_en::DATE)
          )
    LOOP
        INSERT INTO retiros_equipo (
            cliente_id, vendedor_id, equipo_id, onu_id, serie, modelo, valor,
            fecha_instalacion, ultimo_pago, suspendido_en, meses_sin_pago, estado
        ) VALUES (
            r.cliente_id, r.vendedor_id, r.equipo_id, r.onu_id,
            COALESCE(r.serie, (SELECT o.sn FROM onus o WHERE o.id = r.onu_id)),
            -- Sin equipo fichado no hay costo que congelar: 0, que la columna
            -- no acepta vacío (248).
            r.modelo, COALESCE(r.valor, 0),
            r.fecha_instalacion, r.ultimo_pago,
            -- Cuándo quedó suspendido: el último pago más los meses que aguanta
            -- la configuración antes de considerarlo caído.
            CASE WHEN r.ultimo_pago IS NOT NULL
                 THEN (r.ultimo_pago + (v_reglas.meses_sin_pago_suspension || ' months')::INTERVAL)::DATE
            END,
            r.meses, 'pendiente'
        );

        v_creadas := v_creadas + 1;
    END LOOP;

    RETURN QUERY SELECT v_creadas, v_canceladas;
END $$;

COMMENT ON FUNCTION generar_retiros_equipo IS
    'Abre la orden de retiro de quien llegó a la condición de retiro y cancela las de quienes volvieron a pagar. Idempotente.';

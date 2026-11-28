-- =============================================================================
-- Migración 243 — Activar a mano también reconecta en el router
-- =============================================================================
-- Ejecutar en: Supabase Dashboard → SQL Editor → New query → Run
-- Es idempotente: se puede volver a ejecutar sin romper nada.
--
-- ── Qué resuelve ──
--
-- Cambiar el estado de la ficha de "cortado" a "activo" cambiaba solo la
-- etiqueta: la IP seguía en la lista de morosos del router. Pasó el 27/11/2026
-- con un abonado que pagó con el router caído: se le cambió el estado a mano,
-- la ficha decía "activo", y el router lo siguió cortando hasta la noche sin
-- que nadie lo viera.
--
-- Ahora ese cambio, hecho por una persona desde la aplicación, deja un pedido
-- en `reconexiones_pendientes` con motivo 'manual'. El middleware lo atiende
-- en segundos sacando la IP de la lista de morosos; si el router no responde,
-- lo reintenta.
--
-- ── Lo que NO cambia ──
--
-- Un pedido 'manual' no pregunta por la deuda: activar a mano es una decisión
-- de la oficina. Pero el corte por mora sí sigue preguntando: si el abonado
-- sigue debiendo, la corrida diaria lo vuelve a cortar. Para dejar conectado a
-- un moroso, lo que corresponde es una promesa de pago.
--
-- Los cambios que hace el propio sistema (`auth.uid()` vacío: el middleware al
-- reconectar, el SQL Editor) no piden nada: si no, reconectar pediría otra
-- reconexión.
-- =============================================================================

CREATE OR REPLACE FUNCTION reconectar_al_activar_a_mano()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
    IF auth.uid() IS NULL OR NEW.router_id IS NULL OR NEW.ip IS NULL THEN
        RETURN NEW;
    END IF;

    -- Si ya había un pedido abierto (el del pago, por ejemplo) pasa a ser
    -- manual: el del pago se descarta si el abonado todavía debe algo, y la
    -- persona que lo activó espera que se reconecte igual.
    INSERT INTO reconexiones_pendientes (cliente_id, motivo)
    VALUES (NEW.id, 'manual')
    ON CONFLICT (cliente_id) WHERE procesado_en IS NULL
    DO UPDATE SET motivo = 'manual', error = NULL, intentos = 0;

    RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS trg_reconectar_al_activar_a_mano ON clientes;
CREATE TRIGGER trg_reconectar_al_activar_a_mano
    AFTER UPDATE OF estado ON clientes
    FOR EACH ROW
    WHEN (OLD.estado IN ('cortado', 'suspendido') AND NEW.estado = 'activo')
    EXECUTE FUNCTION reconectar_al_activar_a_mano();


/**
 * La limpieza de la 134, sin tocar los pedidos manuales.
 *
 * Cierra los pedidos de quien "ya no está en condiciones de reconexión" —sigue
 * debiendo—. Un pedido manual no depende de eso: lo cierra el middleware cuando
 * lo atiende.
 */
CREATE OR REPLACE FUNCTION limpiar_reconexiones_vencidas()
RETURNS INT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_cerradas INT;
BEGIN
    WITH cerrar AS (
        UPDATE reconexiones_pendientes p
           SET procesado_en = NOW(),
               error = 'Ya no correspondía: el abonado no está en condiciones de reconexión'
         WHERE p.procesado_en IS NULL
           AND p.motivo <> 'manual'
           AND NOT EXISTS (
               SELECT 1 FROM v_clientes_a_reconectar r WHERE r.cliente_id = p.cliente_id
           )
           -- Un minuto de gracia: el pago y su imputación pueden no ser
           -- simultáneos, y cerrar el pedido antes de tiempo lo perdería.
           AND p.creado_en < NOW() - INTERVAL '1 minute'
        RETURNING 1
    )
    SELECT COUNT(*) INTO v_cerradas FROM cerrar;

    RETURN v_cerradas;
END $$;

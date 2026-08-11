-- ============================================================================
-- maneja_variantes — el producto decide, de forma EXPLÍCITA, si su inventario
-- vive en las variantes o en el propio producto.
--
-- MOTIVO (bug real, ago-2026): hasta hoy el front derivaba `tiene_variantes`
-- como "¿existe al menos 1 variante activa?" (supabaseClient.js:526-537). Eso
-- rompe con la VARIANTE FANTASMA: un producto con stock real en
-- `productos.stock` que además arrastra una variante activa vacía queda en
-- estado híbrido — el sistema cree que maneja variantes, exige elegir una, la
-- variante tiene 0 piezas y la venta se bloquea aunque haya stock físico.
--
-- Peor aún: el pre-chequeo de `convertirCotizacionEnVenta` NO aplicaba ese
-- guard y el de `registrarVentaMultiple` SÍ, así que la cotización pasaba la
-- validación, se creaba la venta y adentro se caían las líneas sin variante
-- → conversiones PARCIALES con ventas sueltas colgando (caso Sra. Remedios).
--
-- REGLA NUEVA (una sola, sin heurística):
--   maneja_variantes = false → el stock vive en `productos.stock`.
--                              Se produce y se vende a nivel producto.
--                              Las variantes, si existen, son solo catálogo.
--   maneja_variantes = true  → el stock vive en `variantes_producto.stock`.
--                              Producir y vender EXIGE elegir variante.
--
-- Producción y venta leen el MISMO flag, así que el estado híbrido deja de
-- ser representable.
--
-- Aplicar en Supabase (SQL Editor). Idempotente.
-- ============================================================================

-- 1) La columna. Default false = "producto simple", el caso más común y el
--    que menos fricción genera al vender.
ALTER TABLE productos
  ADD COLUMN IF NOT EXISTS maneja_variantes BOOLEAN NOT NULL DEFAULT false;

COMMENT ON COLUMN productos.maneja_variantes IS
  'true = el inventario vive en variantes_producto (exige elegir variante al producir/vender). '
  'false = el inventario vive en productos.stock (venta a nivel producto). '
  'Es la fuente de verdad: NO derivar de "existen variantes activas".';

-- 2) Backfill por EVIDENCIA. Marcamos true solo donde hay señal real de que el
--    producto opera por variante. Cuatro señales, cualquiera basta:
--      a) alguna variante activa tiene piezas (taller o consignación)
--      b) hay 2+ variantes activas (varios colores/tallas de verdad)
--      c) existe patrón de corte por variante (costeo diferenciado por variante)
--      d) hay histórico de movimientos con variante_id
--
--    Un producto con UNA sola variante activa, vacía, sin costeo propio y sin
--    histórico = variante fantasma → queda en false, que es justo el arreglo.
WITH senales AS (
  SELECT
    p.id,
    (SELECT count(*) FROM variantes_producto v
       WHERE v.producto_id = p.id AND v.activo) AS var_activas,
    (SELECT count(*) FROM variantes_producto v
       WHERE v.producto_id = p.id AND v.activo
         AND (coalesce(v.stock, 0) > 0 OR coalesce(v.stock_consignacion, 0) > 0)) AS var_con_piezas,
    (SELECT count(*) FROM configuraciones_corte c
       WHERE c.producto_id = p.id AND c.variante_id IS NOT NULL AND c.activo) AS configs_por_variante,
    (SELECT count(*) FROM movimientos_stock m
       WHERE m.producto_id = p.id AND m.variante_id IS NOT NULL) AS movs_con_variante
  FROM productos p
)
UPDATE productos p
   SET maneja_variantes = true
  FROM senales s
 WHERE s.id = p.id
   AND (s.var_con_piezas > 0
     OR s.var_activas >= 2
     OR s.configs_por_variante > 0
     OR s.movs_con_variante > 0);

-- 3) REVISIÓN — corre esto y valida contra la realidad física antes de confiar.
--    Fíjate sobre todo en los renglones marcados '⚠ REVISAR': producto con
--    stock propio Y variantes activas al mismo tiempo (el estado híbrido).
SELECT
  p.id,
  p.linea_nombre,
  p.maneja_variantes,
  p.stock                                   AS stock_producto,
  (SELECT count(*) FROM variantes_producto v
     WHERE v.producto_id = p.id AND v.activo) AS var_activas,
  (SELECT coalesce(sum(v.stock), 0) FROM variantes_producto v
     WHERE v.producto_id = p.id AND v.activo) AS stock_en_variantes,
  CASE
    WHEN coalesce(p.stock, 0) > 0
     AND (SELECT count(*) FROM variantes_producto v
            WHERE v.producto_id = p.id AND v.activo) > 0
    THEN '⚠ REVISAR — stock partido entre producto y variantes'
    ELSE 'ok'
  END AS diagnostico
FROM productos p
WHERE p.activo
ORDER BY diagnostico DESC, p.linea_nombre;

-- 4) Para corregir a mano lo que el backfill haya adivinado mal:
--    UPDATE productos SET maneja_variantes = false WHERE id = <id>;  -- vender general
--    UPDATE productos SET maneja_variantes = true  WHERE id = <id>;  -- exigir variante
--
--    Si pasas un producto a false y tenía piezas atrapadas en variantes, mueve
--    ese stock al producto para no perderlo de vista (revisa el resultado antes):
--    UPDATE productos p SET stock = coalesce(p.stock,0) + (
--      SELECT coalesce(sum(v.stock),0) FROM variantes_producto v
--       WHERE v.producto_id = p.id AND v.activo)
--     WHERE p.id = <id>;
--    UPDATE variantes_producto SET stock = 0 WHERE producto_id = <id> AND activo;

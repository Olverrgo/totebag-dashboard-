BEGIN;

CREATE OR REPLACE FUNCTION public.convertir_cotizacion_en_venta(
  p_cotizacion_id uuid, p_tipo_operacion text DEFAULT NULL,
  p_estado_pago text DEFAULT 'pagado', p_metodo_pago text DEFAULT 'efectivo'
) RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog, public AS $$
DECLARE
  cot public.cotizaciones%ROWTYPE;
  pedido record;
  linea record;
  disponible integer;
  faltantes jsonb := '[]';
  cliente integer;
  nombre_cliente text;
  tipo text;
  pago text;
  notas_venta text;
  v_folio text;
  movimiento integer;
  venta integer;
  num_lineas integer := 0;
BEGIN
  SELECT * INTO STRICT cot FROM public.cotizaciones WHERE id = p_cotizacion_id FOR UPDATE;
  IF cot.venta_folio IS NOT NULL THEN
    RETURN jsonb_build_object('folio', cot.venta_folio, 'existente', true);
  END IF;
  IF cot.estado <> 'aceptada' THEN
    RAISE EXCEPTION 'Solo se pueden vender cotizaciones aceptadas';
  END IF;
  notas_venta := 'Generada de cotización ' || cot.folio;
  -- La conversión antigua podía dejar movimientos y ventas sin sellar la cotización.
  IF EXISTS (SELECT 1 FROM public.movimientos_stock WHERE notas = notas_venta)
     OR EXISTS (SELECT 1 FROM public.ventas WHERE notas = notas_venta) THEN
    RAISE EXCEPTION 'La cotización % ya tiene movimientos registrados. Revisa el folio antes de convertirla.', cot.folio;
  END IF;

  tipo := coalesce(p_tipo_operacion, (SELECT CASE WHEN slug = 'consignacion' THEN slug END
                                       FROM public.tiers_precio WHERE id = cot.tier_id), 'directa');
  pago := CASE WHEN tipo = 'consignacion' THEN 'pendiente' ELSE p_estado_pago END;
  IF tipo NOT IN ('directa','consignacion') OR pago IS NULL OR pago NOT IN ('pagado','pendiente','parcial') THEN
    RAISE EXCEPTION 'Tipo de venta o estado de pago inválido';
  END IF;

  -- La cabecera bloqueada impide nuevas referencias por FK. Estabilizar también
  -- las líneas existentes y el modo de inventario antes de agrupar la demanda.
  PERFORM id FROM public.detalle_cotizacion WHERE cotizacion_id = cot.id ORDER BY id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'La cotización no tiene productos'; END IF;
  PERFORM id FROM public.productos WHERE id IN (
    SELECT producto_id FROM public.detalle_cotizacion WHERE cotizacion_id = cot.id
  ) ORDER BY id FOR UPDATE;

  FOR pedido IN
    SELECT d.producto_id, CASE WHEN p.maneja_variantes THEN d.variante_id END AS variante_id,
           p.maneja_variantes, min(coalesce(nullif(d.descripcion,''), p.linea_nombre)) AS nombre,
           sum(d.cantidad) AS cantidad, bool_and(d.cantidad > 0 AND trunc(d.cantidad) = d.cantidad) AS enteras
    FROM public.detalle_cotizacion d LEFT JOIN public.productos p ON p.id = d.producto_id
    WHERE d.cotizacion_id = cot.id
    GROUP BY d.producto_id, p.maneja_variantes, CASE WHEN p.maneja_variantes THEN d.variante_id END
    ORDER BY 1, 2
  LOOP
    IF pedido.maneja_variantes IS NULL OR NOT pedido.enteras THEN
      RAISE EXCEPTION 'Revisa la línea "%": requiere producto y cantidad entera positiva', pedido.nombre;
    END IF;
    IF pedido.maneja_variantes THEN
      SELECT coalesce(stock,0) INTO disponible FROM public.variantes_producto
        WHERE id = pedido.variante_id AND producto_id = pedido.producto_id AND activo FOR UPDATE;
      IF NOT FOUND THEN RAISE EXCEPTION 'Selecciona una variante activa de "%"', pedido.nombre; END IF;
    ELSE
      SELECT coalesce(stock,0) INTO STRICT disponible FROM public.productos WHERE id = pedido.producto_id;
    END IF;
    IF pedido.cantidad > disponible THEN
      faltantes := faltantes || jsonb_build_object('producto_id', pedido.producto_id,
        'variante_id', pedido.variante_id, 'nombre', pedido.nombre, 'cantidad', pedido.cantidad,
        'disponible', disponible, 'faltan', pedido.cantidad - disponible);
    END IF;
  END LOOP;
  IF jsonb_array_length(faltantes) > 0 THEN RETURN jsonb_build_object('faltantes', faltantes); END IF;

  cliente := cot.cliente_id;
  IF cliente IS NULL THEN
    nombre_cliente := coalesce(nullif(trim(cot.cliente_nombre),''), 'Cliente');
    INSERT INTO public.clientes(nombre, activo) VALUES (nombre_cliente, true) RETURNING id INTO STRICT cliente;
  ELSE
    SELECT nombre INTO STRICT nombre_cliente FROM public.clientes WHERE id = cliente;
  END IF;
  v_folio := public.siguiente_folio_venta();
  IF nullif(v_folio,'') IS NULL THEN RAISE EXCEPTION 'No se pudo generar el folio de venta'; END IF;

  FOR linea IN
    SELECT d.producto_id, CASE WHEN p.maneja_variantes THEN d.variante_id END AS variante_id,
           coalesce(nullif(d.descripcion,''), p.linea_nombre) AS nombre, d.cantidad::integer AS cantidad,
           d.precio_unitario, d.costo_snapshot, d.subtotal
    FROM public.detalle_cotizacion d JOIN public.productos p ON p.id = d.producto_id
    WHERE d.cotizacion_id = cot.id ORDER BY d.id
  LOOP
    IF linea.variante_id IS NULL THEN
      UPDATE public.productos SET stock = stock - linea.cantidad,
        stock_consignacion = CASE WHEN tipo = 'consignacion' THEN coalesce(stock_consignacion,0) + linea.cantidad ELSE stock_consignacion END
      WHERE id = linea.producto_id AND stock >= linea.cantidad;
    ELSE
      UPDATE public.variantes_producto SET stock = stock - linea.cantidad,
        stock_consignacion = CASE WHEN tipo = 'consignacion' THEN coalesce(stock_consignacion,0) + linea.cantidad ELSE stock_consignacion END
      WHERE id = linea.variante_id AND stock >= linea.cantidad;
    END IF;
    IF NOT FOUND THEN RAISE EXCEPTION 'No se pudo descontar el stock de "%"', linea.nombre; END IF;

    INSERT INTO public.movimientos_stock(producto_id, variante_id, cliente_id, tipo_movimiento, cantidad, notas)
    VALUES (linea.producto_id, linea.variante_id, cliente, CASE WHEN tipo = 'directa' THEN 'venta_directa' ELSE tipo END,
            linea.cantidad, notas_venta) RETURNING id INTO STRICT movimiento;
    INSERT INTO public.ventas(producto_id, variante_id, cliente_id, movimiento_id, producto_nombre, cliente_nombre,
      cantidad, precio_unitario, total, costo_unitario, metodo_pago, estado_pago, monto_pagado, tipo_venta, notas, folio_operacion)
    VALUES (linea.producto_id, linea.variante_id, cliente, movimiento, linea.nombre, nombre_cliente, linea.cantidad,
      linea.precio_unitario, linea.subtotal, linea.costo_snapshot, p_metodo_pago, pago,
      CASE WHEN pago = 'pagado' THEN linea.subtotal ELSE 0 END, tipo, notas_venta, v_folio) RETURNING id INTO STRICT venta;
    IF pago = 'pagado' AND linea.subtotal > 0 THEN
      INSERT INTO public.movimientos_caja(tipo, monto, venta_id, categoria, metodo_pago, descripcion)
      VALUES ('ingreso', linea.subtotal, venta, 'venta', p_metodo_pago, format('Venta - %s - %s pzas', linea.nombre, linea.cantidad));
      IF NOT FOUND THEN RAISE EXCEPTION 'No se pudo registrar el ingreso en caja'; END IF;
    END IF;
    num_lineas := num_lineas + 1;
  END LOOP;
  UPDATE public.cotizaciones SET venta_folio = v_folio, convertida_at = now(), cliente_id = cliente WHERE id = cot.id;
  IF NOT FOUND THEN RAISE EXCEPTION 'No se pudo marcar la cotización como vendida'; END IF;
  RETURN jsonb_build_object('folio', v_folio, 'total', num_lineas, 'existente', false);
END;
$$;
REVOKE ALL ON FUNCTION public.convertir_cotizacion_en_venta(uuid,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.convertir_cotizacion_en_venta(uuid,text,text,text) TO authenticated;
COMMIT;

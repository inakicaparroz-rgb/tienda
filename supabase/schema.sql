-- Cop or Drop — Sistema interno
-- Esquema inicial: módulo STOCK (productos + unidades físicas con código de barra único)
--
-- Cómo aplicar esto: Supabase → SQL Editor → pegar todo este archivo → Run.
-- Se puede correr de nuevo sin problema (usa IF NOT EXISTS / OR REPLACE donde aplica).

-- ─── PRODUCTOS (modelo, sin diferenciar por talle) ──────────────────────────

create table if not exists productos (
  id uuid primary key default gen_random_uuid(),
  slug text unique not null,
  nombre text not null,
  marca text,
  categoria text,
  imagen_url text,
  precio_venta_usd numeric(10,2) not null default 0,
  precio_promocional_usd numeric(10,2),
  tiene_talles boolean not null default true,
  activo boolean not null default true,
  created_at timestamptz not null default now()
);

-- El costo vive en la unidad, no en el producto: cada prenda física puede
-- haber costado distinto según cuándo/cómo se compró.
alter table productos drop column if exists costo_usd;

alter table productos add column if not exists fit text
  check (fit in ('Regular', 'Oversize', 'Small', 'Boxy'));
alter table productos add column if not exists estado text
  check (estado in ('New', 'VNDS', 'Used'));

-- Para poder distinguir con seguridad qué se cargó por importación masiva
-- vs. a mano, y poder deshacer una importación sin arriesgar datos reales.
alter table productos add column if not exists origen text not null default 'manual'
  check (origen in ('manual', 'importado'));

-- La descripción libre quedó obsoleta (reemplazada por fit/estado/imagen).
-- cascade porque productos_publicos depende de esta columna; se recrea más abajo.
alter table productos drop column if exists descripcion cascade;

-- ─── UNIDADES (cada prenda física, con su propio código de barra y costo) ──

create table if not exists unidades (
  id uuid primary key default gen_random_uuid(),
  producto_id uuid not null references productos(id) on delete cascade,
  talle text,
  codigo_barra text unique not null,
  costo_compra_usd numeric(10,2) not null default 0,
  costo_envio_usd numeric(10,2) not null default 0,
  estado text not null default 'disponible'
    check (estado in ('disponible', 'reservado', 'vendido')),
  created_at timestamptz not null default now(),
  vendido_at timestamptz
);

alter table unidades add column if not exists costo_compra_usd numeric(10,2) not null default 0;
alter table unidades add column if not exists costo_envio_usd numeric(10,2) not null default 0;
alter table unidades drop column if exists costo_usd;
alter table unidades add column costo_usd numeric(10,2)
  generated always as (costo_compra_usd + costo_envio_usd) stored;

-- Fecha real en que la prenda entró a stock (editable — no siempre coincide
-- con el día que se carga en el sistema).
alter table unidades add column if not exists fecha_ingreso date not null default current_date;

alter table unidades add column if not exists origen text not null default 'manual'
  check (origen in ('manual', 'importado'));

create index if not exists idx_unidades_producto on unidades(producto_id);
create index if not exists idx_unidades_codigo on unidades(codigo_barra);
create index if not exists idx_unidades_estado on unidades(estado);

-- ─── Generador de código de barra interno ──────────────────────────────────
-- Formato: COD-000001, COD-000002, ... (secuencial, sin ambigüedad).

create sequence if not exists unidades_codigo_seq;

create or replace function generar_codigo_barra()
returns text
language sql
as $$
  select 'COD-' || lpad(nextval('unidades_codigo_seq')::text, 6, '0');
$$;

-- ─── Seguridad: las tablas base solo son accesibles autenticado (panel) ────

alter table productos enable row level security;
alter table unidades enable row level security;

drop policy if exists "productos_authenticated_all" on productos;
create policy "productos_authenticated_all" on productos
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');

drop policy if exists "unidades_authenticated_all" on unidades;
create policy "unidades_authenticated_all" on unidades
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');

-- Las políticas de RLS no alcanzan solas: además hace falta el permiso de
-- base sobre la tabla, si no Postgres rechaza todo con "permission denied".
grant select, insert, update, delete on productos to authenticated;
grant select, insert, update, delete on unidades to authenticated;
grant usage, select on sequence unidades_codigo_seq to authenticated;

-- ─── Vistas públicas (lo único que la web puede leer) ──────────────────────
-- Nunca exponen costo_usd ni el código de barra individual.

create or replace view productos_publicos as
select
  id,
  slug,
  nombre,
  marca,
  categoria,
  imagen_url,
  precio_venta_usd,
  precio_promocional_usd,
  tiene_talles,
  fit
from productos
where activo = true;

create or replace view stock_publico as
select
  producto_id,
  talle,
  count(*) filter (where estado = 'disponible') as cantidad_disponible
from unidades
group by producto_id, talle;

grant select on productos_publicos to anon;
grant select on stock_publico to anon;

-- ─── Storage: fotos de producto ─────────────────────────────────────────────
-- Bucket público de lectura (para que se vean en la web/panel), solo el
-- panel logueado puede subir/editar/borrar fotos.

insert into storage.buckets (id, name, public)
values ('productos', 'productos', true)
on conflict (id) do nothing;

drop policy if exists "productos_bucket_lectura_publica" on storage.objects;
create policy "productos_bucket_lectura_publica" on storage.objects
  for select using (bucket_id = 'productos');

drop policy if exists "productos_bucket_escritura_autenticada" on storage.objects;
create policy "productos_bucket_escritura_autenticada" on storage.objects
  for insert with check (bucket_id = 'productos' and auth.role() = 'authenticated');

drop policy if exists "productos_bucket_actualizacion_autenticada" on storage.objects;
create policy "productos_bucket_actualizacion_autenticada" on storage.objects
  for update using (bucket_id = 'productos' and auth.role() = 'authenticated');

drop policy if exists "productos_bucket_borrado_autenticado" on storage.objects;
create policy "productos_bucket_borrado_autenticado" on storage.objects
  for delete using (bucket_id = 'productos' and auth.role() = 'authenticated');

-- ─── Historial de modificaciones (automático, no editable a mano) ──────────
-- Cada UPDATE en productos/unidades queda registrado solo, sin que el panel
-- tenga que acordarse de llamarlo. No visible salvo que se pida (botón
-- "Historial de modificaciones" en el menú de cada fila).

create table if not exists historial (
  id uuid primary key default gen_random_uuid(),
  tabla text not null,
  registro_id uuid not null,
  datos_anteriores jsonb,
  datos_nuevos jsonb,
  modificado_at timestamptz not null default now()
);

create index if not exists idx_historial_registro on historial(tabla, registro_id);

alter table historial enable row level security;

drop policy if exists "historial_authenticated_select" on historial;
create policy "historial_authenticated_select" on historial
  for select using (auth.role() = 'authenticated');

grant select on historial to authenticated;
-- Sin insert/update/delete para authenticated a propósito: solo el trigger
-- (que corre con privilegios de su dueño) puede escribir acá.

create or replace function registrar_historial()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into historial (tabla, registro_id, datos_anteriores, datos_nuevos)
  values (TG_TABLE_NAME, OLD.id, to_jsonb(OLD), to_jsonb(NEW));
  return NEW;
end;
$$;

drop trigger if exists trg_historial_productos on productos;
create trigger trg_historial_productos
  after update on productos
  for each row execute function registrar_historial();

drop trigger if exists trg_historial_unidades on unidades;
create trigger trg_historial_unidades
  after update on unidades
  for each row execute function registrar_historial();

-- ═══ MÓDULO VENTAS ══════════════════════════════════════════════════════

-- ─── Configuración general (fila única) — cotización del dólar ────────────
-- Se autoactualiza desde una API pública, pero es editable a mano si hace
-- falta forzar un valor.

create table if not exists configuracion (
  id boolean primary key default true check (id = true), -- fuerza una sola fila
  cotizacion_usd_ars numeric(10,2) not null default 0,
  cotizacion_actualizada_at timestamptz
);

insert into configuracion (id) values (true) on conflict (id) do nothing;

alter table configuracion enable row level security;
drop policy if exists "configuracion_authenticated_all" on configuracion;
create policy "configuracion_authenticated_all" on configuracion
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, update on configuracion to authenticated;

-- ─── Clientes ───────────────────────────────────────────────────────────

create table if not exists clientes (
  id uuid primary key default gen_random_uuid(),
  nombre text not null,
  telefono text,
  email text,
  created_at timestamptz not null default now()
);

create index if not exists idx_clientes_nombre on clientes(lower(nombre));

alter table clientes enable row level security;
drop policy if exists "clientes_authenticated_all" on clientes;
create policy "clientes_authenticated_all" on clientes
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on clientes to authenticated;

drop trigger if exists trg_historial_clientes on clientes;
create trigger trg_historial_clientes
  after update on clientes
  for each row execute function registrar_historial();

-- ─── Caja: movimientos ──────────────────────────────────────────────────
-- Tabla base para Flujo de Caja. La pestaña Caja todavía no existe, pero
-- Ventas ya necesita poder generar sus ingresos acá.

create table if not exists caja_movimientos (
  id uuid primary key default gen_random_uuid(),
  tipo text not null check (tipo in ('ingreso', 'gasto')),
  fecha date not null default current_date,
  motivo text not null,
  categoria text not null
    check (categoria in ('venta', 'inversion', 'retiro', 'gasto_operativo', 'gasto_comercial', 'pago_inversor')),
  monto numeric(12,2) not null,
  moneda text not null check (moneda in ('USD', 'ARS')),
  venta_id uuid, -- referencia informativa, sin FK dura (una venta puede generar varios movimientos)
  created_at timestamptz not null default now()
);

create index if not exists idx_caja_venta on caja_movimientos(venta_id);

alter table caja_movimientos enable row level security;
drop policy if exists "caja_movimientos_authenticated_all" on caja_movimientos;
create policy "caja_movimientos_authenticated_all" on caja_movimientos
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on caja_movimientos to authenticated;

drop trigger if exists trg_historial_caja_movimientos on caja_movimientos;
create trigger trg_historial_caja_movimientos
  after update on caja_movimientos
  for each row execute function registrar_historial();

-- ─── Ventas (el "ticket") y sus ítems (una prenda cada uno) ────────────────

create table if not exists ventas (
  id uuid primary key default gen_random_uuid(),
  cliente_id uuid not null references clientes(id),
  canal text not null default 'local' check (canal in ('local', 'web')),
  fecha date not null default current_date,
  created_at timestamptz not null default now()
);

alter table ventas enable row level security;
drop policy if exists "ventas_authenticated_all" on ventas;
create policy "ventas_authenticated_all" on ventas
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on ventas to authenticated;

create table if not exists venta_items (
  id uuid primary key default gen_random_uuid(),
  venta_id uuid not null references ventas(id) on delete cascade,
  unidad_id uuid not null references unidades(id),
  precio_venta numeric(10,2) not null,
  moneda text not null check (moneda in ('USD', 'ARS')),
  cotizacion_usada numeric(10,2),
  costo_usd_snapshot numeric(10,2) not null default 0,
  precio_lista_usd_snapshot numeric(10,2) not null default 0,
  precio_venta_usd numeric(10,2) generated always as (
    case when moneda = 'USD' then precio_venta
         else round(precio_venta / nullif(cotizacion_usada, 0), 2)
    end
  ) stored,
  created_at timestamptz not null default now()
);

create index if not exists idx_venta_items_venta on venta_items(venta_id);

alter table venta_items enable row level security;
drop policy if exists "venta_items_authenticated_all" on venta_items;
create policy "venta_items_authenticated_all" on venta_items
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on venta_items to authenticated;

-- Al cargar un ítem de venta, la unidad correspondiente pasa a vendida sola
-- (no depende de que el panel se acuerde de actualizarla aparte).

create or replace function marcar_unidad_vendida()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update unidades set estado = 'vendido', vendido_at = now() where id = NEW.unidad_id;
  return NEW;
end;
$$;

drop trigger if exists trg_marcar_unidad_vendida on venta_items;
create trigger trg_marcar_unidad_vendida
  after insert on venta_items
  for each row execute function marcar_unidad_vendida();

drop trigger if exists trg_historial_ventas on ventas;
create trigger trg_historial_ventas
  after update on ventas
  for each row execute function registrar_historial();

-- ═══ MÓDULO DEUDAS Y DEUDORES ═══════════════════════════════════════════

-- ─── Caja: nueva categoría "pago_deuda" + vínculos informativos ───────────
-- cliente_id se completa solo cuando categoria = 'pago_deuda'; inversor_id
-- solo cuando categoria es 'inversion' o 'pago_inversor'. Sin FK dura,
-- mismo criterio que venta_id (referencia informativa).

alter table caja_movimientos drop constraint if exists caja_movimientos_categoria_check;
alter table caja_movimientos add constraint caja_movimientos_categoria_check
  check (categoria in ('venta', 'inversion', 'retiro', 'gasto_operativo', 'gasto_comercial', 'pago_inversor', 'pago_deuda'));

alter table caja_movimientos add column if not exists cliente_id uuid;
alter table caja_movimientos add column if not exists inversor_id uuid;

-- ─── Ventas: cuenta corriente (venta con pago parcial) ─────────────────────
-- Si cuenta_corriente = true, monto_abonado (en la moneda de abonado_moneda,
-- USD o ARS — se guarda tal cual se cobró, sin convertir, para que coincida
-- con el ingreso real en Flujo de Caja) es lo que se cobró en el momento; la
-- diferencia contra el total de la venta (convertida a USD) queda como deuda
-- del cliente (se registra en deudas_movimientos al guardar la venta).

alter table ventas add column if not exists cuenta_corriente boolean not null default false;

do $$
begin
  if exists (select 1 from information_schema.columns where table_name = 'ventas' and column_name = 'monto_abonado_usd') then
    alter table ventas rename column monto_abonado_usd to monto_abonado;
  end if;
end $$;
alter table ventas add column if not exists monto_abonado numeric(12,2);
alter table ventas add column if not exists abonado_moneda text check (abonado_moneda in ('USD', 'ARS'));

-- ─── Inversores ─────────────────────────────────────────────────────────

create table if not exists inversores (
  id uuid primary key default gen_random_uuid(),
  nombre text not null,
  created_at timestamptz not null default now()
);

insert into inversores (nombre)
  select 'Damián' where not exists (select 1 from inversores where nombre = 'Damián');
insert into inversores (nombre)
  select 'Eugenia' where not exists (select 1 from inversores where nombre = 'Eugenia');

alter table inversores enable row level security;
drop policy if exists "inversores_authenticated_all" on inversores;
create policy "inversores_authenticated_all" on inversores
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on inversores to authenticated;

-- ─── Deudas: ledger único para clientes e inversores ───────────────────────
-- tipo 'debe' aumenta el saldo pendiente, tipo 'pago' lo reduce. Para
-- clientes, "debe" es lo que nos deben; para inversores, "debe" es lo que
-- nosotros les debemos (pusieron plata), y "pago" es cuando se la devolvemos.
-- monto siempre en USD (moneda de referencia para el saldo, sin importar en
-- qué moneda se haya cobrado/pagado el movimiento de caja de origen).

create table if not exists deudas_movimientos (
  id uuid primary key default gen_random_uuid(),
  entidad_tipo text not null check (entidad_tipo in ('cliente', 'inversor')),
  entidad_id uuid not null,
  tipo text not null check (tipo in ('debe', 'pago')),
  motivo text not null,
  monto numeric(12,2) not null,
  fecha date not null default current_date,
  venta_id uuid,
  caja_movimiento_id uuid,
  created_at timestamptz not null default now()
);

create index if not exists idx_deudas_entidad on deudas_movimientos(entidad_tipo, entidad_id);

alter table deudas_movimientos enable row level security;
drop policy if exists "deudas_movimientos_authenticated_all" on deudas_movimientos;
create policy "deudas_movimientos_authenticated_all" on deudas_movimientos
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on deudas_movimientos to authenticated;

drop trigger if exists trg_historial_deudas_movimientos on deudas_movimientos;
create trigger trg_historial_deudas_movimientos
  after update on deudas_movimientos
  for each row execute function registrar_historial();

-- ═══ MÓDULO REPORTES ═══════════════════════════════════════════════════

-- ─── Caja: cotización histórica ─────────────────────────────────────────
-- Antes, cualquier movimiento en ARS se convertía a USD con la cotización
-- ACTUAL (la de hoy), sin importar de qué mes fuera — se perdía precisión
-- histórica. Ahora cada movimiento en ARS guarda la cotización del momento
-- en que se cargó, y Reportes usa esa en vez de la de hoy.

alter table caja_movimientos add column if not exists cotizacion_usada numeric(10,2);

-- Backfill: para movimientos ya cargados que vienen de una venta, se puede
-- recuperar la cotización real que se usó en esa venta (venta_items ya la
-- guarda). Para movimientos manuales o importados del Excel viejo no hay
-- forma de saber la cotización histórica real, quedan sin este dato (los
-- reportes de esos meses van a usar la cotización actual como aproximación).
update caja_movimientos cm
set cotizacion_usada = sub.cotizacion
from (
  select distinct on (vi.venta_id) vi.venta_id, vi.cotizacion_usada as cotizacion
  from venta_items vi
  where vi.moneda = 'ARS' and vi.cotizacion_usada is not null
) sub
where cm.venta_id = sub.venta_id and cm.moneda = 'ARS' and cm.cotizacion_usada is null;

-- ─── Caja: a qué socio corresponde un retiro ────────────────────────────
-- Estructurado (en vez de adivinar el nombre dentro del texto del motivo):
-- 'emi' o 'ina' si es de uno solo, 'ambos' si se retiran los dos juntos.

alter table caja_movimientos add column if not exists retiro_socio text
  check (retiro_socio in ('emi', 'ina', 'ambos'));

-- Backfill de retiros ya cargados, a partir del motivo (mismo criterio que
-- ya venía usando Reportes antes de tener este campo estructurado).
update caja_movimientos set retiro_socio = 'ambos'
  where categoria = 'retiro' and retiro_socio is null and motivo ~* 'ambos';
update caja_movimientos set retiro_socio = 'emi'
  where categoria = 'retiro' and retiro_socio is null and motivo ~* 'emi';
update caja_movimientos set retiro_socio = 'ina'
  where categoria = 'retiro' and retiro_socio is null and motivo ~* 'i[ñn]a';

-- ═══ MÓDULO WEB (conexión con copordropstore.com) ═══════════════════════

-- nombre_web: nombre a mostrar al cliente (si está vacío, la web usa el
-- nombre interno como respaldo). slug_web: el slug que tenía el producto
-- en el catálogo viejo (Google Sheets) — solo sirve para que la
-- herramienta de vinculación sepa cuáles ya están vinculados y no los
-- vuelva a preguntar.

alter table productos add column if not exists nombre_web text;
alter table productos add column if not exists slug_web text;

create unique index if not exists idx_productos_slug_web on productos(slug_web) where slug_web is not null;

-- producto_fotos: fotos adicionales de un producto (además de la principal
-- en productos.imagen_url), para el carrusel de la web. Se cargan desde el
-- panel al crear/editar un producto.

create table if not exists producto_fotos (
  id uuid primary key default gen_random_uuid(),
  producto_id uuid not null references productos(id) on delete cascade,
  url text not null,
  orden int not null default 0,
  created_at timestamptz not null default now()
);

create index if not exists idx_producto_fotos_producto on producto_fotos(producto_id);

alter table producto_fotos enable row level security;

drop policy if exists "producto_fotos_authenticated_all" on producto_fotos;
create policy "producto_fotos_authenticated_all" on producto_fotos
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');

drop policy if exists "producto_fotos_anon_select" on producto_fotos;
create policy "producto_fotos_anon_select" on producto_fotos
  for select using (true);

grant select, insert, update, delete on producto_fotos to authenticated;
grant select on producto_fotos to anon;

-- alguna_vez_en_stock: se pone en true la primera vez que un producto recibe
-- una unidad, y nunca se vuelve a apagar. Así, un producto recién creado (sin
-- unidades todavía) no aparece en la web hasta que se le carga stock, pero
-- una vez que apareció, si con el tiempo se vende todo, queda visible como
-- "sin stock" en vez de desaparecer.

alter table productos add column if not exists alguna_vez_en_stock boolean not null default false;

update productos set alguna_vez_en_stock = true
where id in (select distinct producto_id from unidades);

create or replace function marcar_producto_en_stock()
returns trigger
language plpgsql
as $$
begin
  update productos set alguna_vez_en_stock = true
  where id = new.producto_id and alguna_vez_en_stock = false;
  return new;
end;
$$;

drop trigger if exists trg_marcar_producto_en_stock on unidades;
create trigger trg_marcar_producto_en_stock
after insert on unidades
for each row execute function marcar_producto_en_stock();

-- productos_publicos (la vista que lee la web) necesita nombre_web y stock
-- total además de lo que ya exponía. El filtro clave es nombre_web: es
-- obligatorio para cualquier producto real pensado para la web, y ningún
-- producto importado del historial viejo lo tiene cargado (origen='manual'
-- no alcanza para distinguirlos: al agregarse esa columna, todo lo que ya
-- existía en ese momento —incluido lo viejo importado— quedó marcado
-- 'manual' por el valor por defecto de la columna).
create or replace view productos_publicos as
select
  id,
  slug,
  coalesce(nullif(nombre_web, ''), nombre) as nombre,
  marca,
  categoria,
  imagen_url,
  precio_venta_usd,
  precio_promocional_usd,
  tiene_talles,
  fit,
  estado
from productos
where activo = true and alguna_vez_en_stock = true
  and nombre_web is not null and nombre_web <> '';

-- ═══ MÓDULO VENTAS WEB (Mercado Pago) ═══════════════════════════════════

-- reservado_hasta: cuando un cliente arranca un pago en la web, la unidad
-- elegida pasa a "reservado" con un vencimiento (por defecto 20 minutos).
-- Mientras no venza, esa unidad no se le ofrece a otro comprador. Si el
-- cliente no termina de pagar, al vencer vuelve a contar como disponible
-- sola — no hace falta ningún proceso corriendo aparte para liberarla.
alter table unidades add column if not exists reservado_hasta timestamptz;

-- mp_payment_id: id del pago de Mercado Pago que generó esta venta. Sirve
-- para que si Mercado Pago reintenta el aviso del mismo pago (pasa seguido),
-- no se cargue la venta dos veces.
alter table ventas add column if not exists mp_payment_id text;
create unique index if not exists idx_ventas_mp_payment_id on ventas(mp_payment_id) where mp_payment_id is not null;

-- stock_publico: una unidad reservada cuyo vencimiento ya pasó vuelve a
-- contar como disponible (para que el catálogo de la web no muestre "sin
-- stock" por una reserva abandonada).
create or replace view stock_publico as
select
  producto_id,
  talle,
  count(*) filter (where estado = 'disponible' or (estado = 'reservado' and reservado_hasta < now())) as cantidad_disponible
from unidades
group by producto_id, talle;

-- reservar_unidad: elige la unidad disponible más vieja (mismo criterio que
-- el resto del sistema: primero la que entró antes) para un producto/talle
-- y la reserva de forma atómica (protegida contra dos compradores pidiendo
-- la misma unidad al mismo tiempo). Devuelve la unidad reservada, o ninguna
-- fila si no hay stock real.
create or replace function reservar_unidad(p_producto_id uuid, p_talle text, p_minutos int default 20)
returns setof unidades
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  select id into v_id
  from unidades
  where producto_id = p_producto_id
    and talle is not distinct from p_talle
    and (estado = 'disponible' or (estado = 'reservado' and reservado_hasta < now()))
  order by fecha_ingreso asc
  for update skip locked
  limit 1;

  if v_id is null then
    return;
  end if;

  return query
    update unidades
    set estado = 'reservado', reservado_hasta = now() + (p_minutos || ' minutes')::interval
    where id = v_id
    returning *;
end;
$$;

-- liberar_unidad: cancela una reserva a mano (pago rechazado/cancelado en
-- Mercado Pago) para que la unidad vuelva a estar disponible al instante,
-- en vez de esperar a que venza la reserva sola.
create or replace function liberar_unidad(p_unidad_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update unidades
  set estado = 'disponible', reservado_hasta = null
  where id = p_unidad_id and estado = 'reservado';
end;
$$;

-- ═══ MÓDULO ENCARGOS ═══════════════════════════════════════════════════════
-- Pedidos especiales: el cliente encarga algo que todavía no tenemos, deja una
-- seña, y salda el resto antes de retirarlo. No se vinculan a una unidad de
-- stock (justamente porque todavía no existe cuando se toma el pedido).
--
-- Cada monto se guarda en su moneda original + la cotización del día, igual
-- que en ventas, y la columna *_usd deja el equivalente fijado para siempre.

create table if not exists encargos (
  id uuid primary key default gen_random_uuid(),
  cliente_id uuid references clientes(id),
  fecha date not null default current_date,
  item text not null,
  talle text,

  -- Seña: lo que paga el cliente al encargar.
  senia numeric(12,2) not null default 0,
  senia_moneda text not null default 'USD' check (senia_moneda in ('USD', 'ARS')),
  senia_cotizacion numeric(10,2),
  senia_usd numeric(12,2) generated always as (
    case when senia_moneda = 'USD' then senia
         else round(senia / nullif(senia_cotizacion, 0), 2) end
  ) stored,

  -- Costo: lo que nos cuesta conseguirlo. Si se paga con tarjeta no impacta
  -- Caja al instante — queda en el saldo Tarjeta hasta que se paga el resumen.
  costo numeric(12,2) not null default 0,
  costo_moneda text not null default 'USD' check (costo_moneda in ('USD', 'ARS')),
  costo_cotizacion numeric(10,2),
  costo_medio_pago text not null default 'cash' check (costo_medio_pago in ('cash', 'tarjeta')),
  costo_usd numeric(12,2) generated always as (
    case when costo_moneda = 'USD' then costo
         else round(costo / nullif(costo_cotizacion, 0), 2) end
  ) stored,

  -- Precio de venta: lo que le cobramos al cliente.
  precio_venta numeric(12,2) not null default 0,
  precio_venta_moneda text not null default 'USD' check (precio_venta_moneda in ('USD', 'ARS')),
  precio_venta_cotizacion numeric(10,2),
  precio_venta_usd numeric(12,2) generated always as (
    case when precio_venta_moneda = 'USD' then precio_venta
         else round(precio_venta / nullif(precio_venta_cotizacion, 0), 2) end
  ) stored,

  created_at timestamptz not null default now()
);

-- Pagos posteriores a la seña: el cliente puede ir saldando de a poco hasta
-- llegar a deber 0 (ahí el encargo pasa a "completado").
create table if not exists encargo_pagos (
  id uuid primary key default gen_random_uuid(),
  encargo_id uuid not null references encargos(id) on delete cascade,
  fecha date not null default current_date,
  monto numeric(12,2) not null,
  moneda text not null check (moneda in ('USD', 'ARS')),
  cotizacion_usada numeric(10,2),
  monto_usd numeric(12,2) generated always as (
    case when moneda = 'USD' then monto
         else round(monto / nullif(cotizacion_usada, 0), 2) end
  ) stored,
  created_at timestamptz not null default now()
);

create index if not exists idx_encargos_fecha on encargos(fecha);
create index if not exists idx_encargo_pagos_encargo on encargo_pagos(encargo_id);

alter table encargos enable row level security;
drop policy if exists "encargos_authenticated_all" on encargos;
create policy "encargos_authenticated_all" on encargos
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on encargos to authenticated;

alter table encargo_pagos enable row level security;
drop policy if exists "encargo_pagos_authenticated_all" on encargo_pagos;
create policy "encargo_pagos_authenticated_all" on encargo_pagos
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on encargo_pagos to authenticated;

-- ─── Caja: categorías y vínculos que agrega el módulo de Encargos ─────────
-- costo_encargo: lo que nos costó conseguir un encargo pagado en efectivo. Va
--   aparte de gasto_operativo para no inflar ese indicador ni contar dos veces
--   el costo (que ya se descuenta en la línea "Ganancia encargos" de Reportes).
-- pago_tarjeta: el pago del resumen de la tarjeta. Descuenta del saldo Tarjeta
--   que se muestra arriba de la pestaña Encargos.

alter table caja_movimientos drop constraint if exists caja_movimientos_categoria_check;
alter table caja_movimientos add constraint caja_movimientos_categoria_check
  check (categoria in ('venta', 'inversion', 'retiro', 'gasto_operativo', 'gasto_comercial',
                       'pago_inversor', 'pago_deuda', 'cambio_moneda', 'costo_encargo', 'pago_tarjeta'));

alter table caja_movimientos add column if not exists encargo_id uuid;
alter table caja_movimientos add column if not exists encargo_pago_id uuid;
create index if not exists idx_caja_encargo on caja_movimientos(encargo_id);

-- ═══ MÓDULO COMPRAS ════════════════════════════════════════════════════════
-- Una compra es una tanda de prendas que se compra junta: normalmente todas de
-- la misma marca, o a un reseller (ahí cada prenda lleva su propia marca).
-- Al completarla, cada ítem entra como producto + unidades, pero marcado como
-- pendiente de ingreso: no se ve en la web hasta que se le carga la foto.

create table if not exists compras (
  id uuid primary key default gen_random_uuid(),
  fecha date not null default current_date,
  marca text,                    -- marca común (compra normal)
  es_reseller boolean not null default false,
  reseller_nombre text,          -- nombre del reseller (compra a reseller)
  medio_pago text not null default 'cash' check (medio_pago in ('cash', 'tarjeta')),
  moneda text not null default 'USD' check (moneda in ('USD', 'ARS')),
  cotizacion_usada numeric(10,2),
  created_at timestamptz not null default now()
);

create index if not exists idx_compras_fecha on compras(fecha);

alter table compras enable row level security;
drop policy if exists "compras_authenticated_all" on compras;
create policy "compras_authenticated_all" on compras
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on compras to authenticated;

-- De qué compra vino cada producto, y si todavía está esperando la foto para
-- poder publicarse. Mientras pendiente_ingreso sea true no aparece ni en el
-- listado normal de Stock ni en la web.
alter table productos add column if not exists compra_id uuid;
alter table productos add column if not exists pendiente_ingreso boolean not null default false;

-- La FK no es solo integridad: sin ella PostgREST no puede traer los productos
-- anidados dentro de una compra (compras -> productos -> unidades).
alter table productos drop constraint if exists productos_compra_id_fkey;
alter table productos add constraint productos_compra_id_fkey
  foreign key (compra_id) references compras(id) on delete set null;
create index if not exists idx_productos_compra on productos(compra_id);
create index if not exists idx_productos_pendiente on productos(pendiente_ingreso);

-- El peso es lo que define el costo de envío (USD 35 por kg); se guarda para
-- poder rehacer la cuenta después.
alter table unidades add column if not exists peso_kg numeric(10,3);

-- Compra pagada en efectivo: sale de Caja al instante. Como es costo de
-- mercadería, va en su propia categoría para no mezclarse con los gastos
-- operativos ni contarse dos veces contra la ganancia.
alter table caja_movimientos drop constraint if exists caja_movimientos_categoria_check;
alter table caja_movimientos add constraint caja_movimientos_categoria_check
  check (categoria in ('venta', 'inversion', 'retiro', 'gasto_operativo', 'gasto_comercial',
                       'pago_inversor', 'pago_deuda', 'cambio_moneda', 'costo_encargo',
                       'pago_tarjeta', 'compra_stock'));

alter table caja_movimientos add column if not exists compra_id uuid;
create index if not exists idx_caja_compra on caja_movimientos(compra_id);

-- La web solo muestra productos ya ingresados del todo.
create or replace view productos_publicos as
select
  id, slug,
  coalesce(nullif(nombre_web, ''), nombre) as nombre,
  marca, categoria, imagen_url,
  precio_venta_usd, precio_promocional_usd,
  tiene_talles, fit, estado
from productos
where activo = true and alguna_vez_en_stock = true
  and pendiente_ingreso = false
  and nombre_web is not null and nombre_web <> '';

-- ─── Encargos: peso (kg) y cuenta "Adriana kg" ─────────────────────────────
-- Traer un encargo por peso se le paga a Adriana, no al proveedor. Es costo
-- del encargo (baja la ganancia) pero es un pago aparte: no sale de Caja al
-- guardarlo, se acumula en el saldo "Adriana kg" que se ve en Deudas y
-- deudores, y baja cuando se carga un movimiento con categoría "Pago kg".
alter table encargos add column if not exists peso_kg numeric(10,3) not null default 0;

-- El costo por kilo se congela en el encargo: si mañana cambia la tarifa, el
-- saldo acumulado no se mueve.
alter table encargos add column if not exists costo_kg_usd numeric(12,2) not null default 0;

alter table encargos add column if not exists costo_envio_usd numeric(12,2)
  generated always as (round(peso_kg * costo_kg_usd, 2)) stored;

alter table caja_movimientos drop constraint if exists caja_movimientos_categoria_check;
alter table caja_movimientos add constraint caja_movimientos_categoria_check
  check (categoria in ('venta', 'inversion', 'retiro', 'gasto_operativo', 'gasto_comercial',
                       'pago_inversor', 'pago_deuda', 'cambio_moneda', 'costo_encargo',
                       'pago_tarjeta', 'compra_stock', 'pago_kg'));

-- ─── Fondos pendientes (ventas de la web) ──────────────────────────────────
-- La plata de una venta por la web entra a Mercado Pago, pero recién se puede
-- usar a los 18 días. Hasta ese momento no es caja: se acumula aparte, en
-- "Fondos pendientes", y pasa a caja sola al cumplirse el plazo o antes si se
-- adelanta a mano desde el panel.
alter table caja_movimientos add column if not exists fondo_pendiente boolean not null default false;

-- Null = todavía sigue el plazo de 18 días desde la fecha del movimiento.
-- Con fecha = se acreditó ese día (automático al vencer, o adelantado a mano).
alter table caja_movimientos add column if not exists acreditado_at date;

create index if not exists idx_caja_fondo_pendiente
  on caja_movimientos(fondo_pendiente) where fondo_pendiente;

-- ─── Inversiones anteriores al sistema ─────────────────────────────────────
-- Plata que un inversor puso antes de que existiera el panel. Cuenta en su
-- saldo, pero nunca fue un ingreso de caja: se ve solo en Deudas y deudores.
alter table deudas_movimientos add column if not exists es_inversion_previa boolean not null default false;

-- ─── Crédito en tarjeta puesto por un inversor ─────────────────────────────
-- El inversor no nos da efectivo: carga plata en la tarjeta. Se le debe igual
-- (va como "debe" en deudas_movimientos, en USD como todo lo de ahí), pero no
-- entra a Caja porque no hubo movimiento de efectivo.
-- En el saldo Tarjeta ese crédito RESTA: si teníamos gastos por pagar, ahora
-- debemos menos. A medida que se gasta con la tarjeta el saldo vuelve a subir.
alter table deudas_movimientos add column if not exists es_credito_tarjeta boolean not null default false;

-- El saldo Tarjeta se lleva por moneda y sin convertir, así que el crédito
-- guarda su monto y su moneda tal como se cargaron en la tarjeta. El campo
-- monto de la fila sigue siendo la deuda con el inversor, en USD.
alter table deudas_movimientos add column if not exists tarjeta_monto numeric(12,2);
alter table deudas_movimientos add column if not exists tarjeta_moneda text
  check (tarjeta_moneda is null or tarjeta_moneda in ('USD', 'ARS'));

-- ─── Compras pagadas en dos monedas ────────────────────────────────────────
-- Una compra cash se puede pagar parte en USD y parte en ARS. Genera dos
-- movimientos de caja, uno por moneda, con lo que salió de verdad en cada una.
-- El campo moneda queda en 'USD' por convención; los montos reales de cada
-- moneda viven acá.
alter table compras add column if not exists pago_mixto boolean not null default false;
alter table compras add column if not exists monto_usd numeric(12,2);
alter table compras add column if not exists monto_ars numeric(12,2);

-- ─── Vuelto en otra moneda ─────────────────────────────────────────────────
-- Cuando el vuelto se devuelve en una moneda distinta de la que se cobró, a
-- Caja entran dos movimientos reales: el ingreso por lo que entregó el cliente
-- y este egreso por lo que se le devolvió. Va en su propia categoría para
-- distinguirlo de un gasto y para poder restarlo de la facturación.
alter table caja_movimientos drop constraint if exists caja_movimientos_categoria_check;
alter table caja_movimientos add constraint caja_movimientos_categoria_check
  check (categoria in ('venta', 'inversion', 'retiro', 'gasto_operativo', 'gasto_comercial',
                       'pago_inversor', 'pago_deuda', 'cambio_moneda', 'costo_encargo',
                       'pago_tarjeta', 'compra_stock', 'pago_kg', 'vuelto'));

alter table ventas add column if not exists con_vuelto boolean not null default false;
alter table ventas add column if not exists vuelto_pago_monto numeric(12,2);
alter table ventas add column if not exists vuelto_pago_moneda text
  check (vuelto_pago_moneda is null or vuelto_pago_moneda in ('USD', 'ARS'));
alter table ventas add column if not exists vuelto_monto numeric(12,2);
alter table ventas add column if not exists vuelto_moneda text
  check (vuelto_moneda is null or vuelto_moneda in ('USD', 'ARS'));

-- ═══ TRADES ════════════════════════════════════════════════════════════════
-- Un trade es un canje de mercadería: entra una prenda, sale otra del stock y
-- a veces hay plata de por medio. NO es una venta: no genera facturación ni
-- ganancia. La ganancia aparece después, al vender la prenda que entró.

-- La prenda que sale no se marca vendida —se colaría en la facturación y en
-- los rankings de más vendida— sino con estado propio.
alter table unidades drop constraint if exists unidades_estado_check;
alter table unidades add constraint unidades_estado_check
  check (estado in ('disponible', 'reservado', 'vendido', 'permutado'));

alter table unidades add column if not exists permutado_at timestamptz;

create table if not exists trades (
  id uuid primary key default gen_random_uuid(),
  fecha date not null default current_date,
  cliente_id uuid references clientes(id),

  unidad_sale_id uuid references unidades(id),
  producto_entra_id uuid references productos(id),
  unidad_entra_id uuid references unidades(id),

  -- Precios y costos congelados al momento del trade: si después se repreciara
  -- la prenda, el reporte de este mes no tiene que moverse.
  precio_sale_usd numeric(12,2) not null default 0,
  precio_entra_usd numeric(12,2) not null default 0,
  costo_sale_usd numeric(12,2) not null default 0,
  costo_entra_usd numeric(12,2) not null default 0,

  -- Plata que se movió, si hubo.
  diferencia_monto numeric(12,2) not null default 0,
  diferencia_moneda text check (diferencia_moneda is null or diferencia_moneda in ('USD', 'ARS')),
  diferencia_direccion text check (diferencia_direccion is null or diferencia_direccion in ('recibimos', 'pagamos')),
  cotizacion_usada numeric(10,2),

  -- (precio entra − precio sale) + nos pagaron − pagamos. Positivo = salimos
  -- ganando en el canje. Es el número que va al reporte del mes.
  diferencia_mercaderia_usd numeric(12,2) not null default 0,

  notas text,
  created_at timestamptz not null default now()
);

create index if not exists idx_trades_fecha on trades(fecha);
create index if not exists idx_trades_cliente on trades(cliente_id);

alter table trades enable row level security;
drop policy if exists "trades_authenticated_all" on trades;
create policy "trades_authenticated_all" on trades
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on trades to authenticated;

-- La plata de un trade no es ingreso ni gasto: es reasignación de capital,
-- como un cambio de moneda. Va con categoría propia para no contarse en
-- facturación ni en gastos operativos.
alter table caja_movimientos drop constraint if exists caja_movimientos_categoria_check;
alter table caja_movimientos add constraint caja_movimientos_categoria_check
  check (categoria in ('venta', 'inversion', 'retiro', 'gasto_operativo', 'gasto_comercial',
                       'pago_inversor', 'pago_deuda', 'cambio_moneda', 'costo_encargo',
                       'pago_tarjeta', 'compra_stock', 'pago_kg', 'vuelto', 'trade'));

alter table caja_movimientos add column if not exists trade_id uuid;
create index if not exists idx_caja_trade on caja_movimientos(trade_id);

-- ─── Kg real de una compra ─────────────────────────────────────────────────
-- Al armar la compra el peso de cada prenda es un supuesto. Cuando la
-- mercadería llega se sabe el kg que cobraron de verdad, y ese total se
-- reparte entre las unidades en la misma proporción que tenían en el estimado.
alter table compras add column if not exists kg_real numeric(10,3);
alter table compras add column if not exists kg_real_veces integer not null default 0;

-- El peso con el que se cargó la compra. Se guarda la primera vez que se
-- ajusta, para que un segundo ajuste se calcule siempre contra el estimado
-- original y no se vaya acumulando sobre el ya corregido.
alter table unidades add column if not exists peso_kg_original numeric(10,3);

-- ═══ CALENDARIO DE CONTENIDO ═══════════════════════════════════════════════
-- Planificación de redes. No tiene ninguna relación con la parte contable:
-- ninguna consulta de stock, ventas, caja o reportes toca estas tablas.

-- Ideas de video, con su guion y su parte visual. El nombre es lo único
-- obligatorio: una idea puede anotarse al vuelo y completarse después.
create table if not exists video_ideas (
  id uuid primary key default gen_random_uuid(),
  nombre text not null,
  guion_gancho text,
  guion_desarrollo text,
  guion_final text,
  visual_gancho text,
  visual_desarrollo text,
  visual_final text,
  -- pendiente: sin usar · asignado: puesta en un día del calendario
  -- hecho: ya publicada (se marca a mano)
  estado text not null default 'pendiente'
    check (estado in ('pendiente', 'asignado', 'hecho')),
  created_at timestamptz not null default now()
);

create index if not exists idx_video_ideas_estado on video_ideas(estado);

alter table video_ideas enable row level security;
drop policy if exists "video_ideas_authenticated_all" on video_ideas;
create policy "video_ideas_authenticated_all" on video_ideas
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on video_ideas to authenticated;

-- Lo planificado para un día y un tipo de contenido. El patrón semanal y los
-- formatos viven en el código: acá solo queda lo que se eligió cada día.
create table if not exists contenido_dias (
  id uuid primary key default gen_random_uuid(),
  fecha date not null,
  tipo text not null check (tipo in ('historias', 'publicaciones', 'videos', 'comunidad')),

  formato_id text,   -- historias y comunidad
  texto text,        -- publicaciones y comunidad
  idea_id uuid references video_ideas(id) on delete set null,  -- videos

  created_at timestamptz not null default now(),
  -- Un solo contenido por día y por tipo.
  unique (fecha, tipo)
);

create index if not exists idx_contenido_fecha on contenido_dias(fecha);

alter table contenido_dias enable row level security;
drop policy if exists "contenido_dias_authenticated_all" on contenido_dias;
create policy "contenido_dias_authenticated_all" on contenido_dias
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on contenido_dias to authenticated;

-- ═══ COMISIÓN DE MERCADO PAGO ══════════════════════════════════════════════
-- Lo que paga el cliente no es lo que se deposita: Mercado Pago se queda con
-- su comisión y, si fue en cuotas, con el costo de financiarlas. Se carga
-- como un gasto atado a la misma venta (y pendiente igual que el cobro, porque
-- se descuenta el mismo día), así el porcentaje sale de la diferencia entre
-- lo cobrado y lo que llega, sin calcularlo a mano.
alter table caja_movimientos drop constraint if exists caja_movimientos_categoria_check;
alter table caja_movimientos add constraint caja_movimientos_categoria_check
  check (categoria in ('venta', 'inversion', 'retiro', 'gasto_operativo', 'gasto_comercial',
                       'pago_inversor', 'pago_deuda', 'cambio_moneda', 'costo_encargo',
                       'pago_tarjeta', 'compra_stock', 'pago_kg', 'vuelto', 'trade',
                       'comision_mp'));

-- La comisión deja de ser un movimiento aparte: el cobro guarda la plata que
-- de verdad entra (monto) y, al lado, lo que pagó el cliente y lo que se
-- descontó. Una sola fila en el flujo, con el desglose adentro.
alter table caja_movimientos add column if not exists monto_bruto numeric(12,2);
alter table caja_movimientos add column if not exists comision_mp numeric(12,2);

-- ═══ VIAJES ════════════════════════════════════════════════════════════════
-- Un viaje agrupa encargos que vienen juntos. Al armarlo tiene el kg estimado
-- de cada encargo; cuando llega se carga el kg real una sola vez para todo el
-- viaje y se reparte entre sus encargos en la misma proporción, igual que en
-- compras. Mientras no se confirme, ese kg es un supuesto y no se le debe a
-- nadie todavía.
create table if not exists viajes (
  id uuid primary key default gen_random_uuid(),
  nombre text not null,
  fecha date not null default current_date,
  kg_real numeric(10,3),
  kg_real_veces integer not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists idx_viajes_fecha on viajes(fecha);

alter table viajes enable row level security;
drop policy if exists "viajes_authenticated_all" on viajes;
create policy "viajes_authenticated_all" on viajes
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on viajes to authenticated;

-- Un encargo viaja en un solo viaje, o en ninguno.
alter table encargos add column if not exists viaje_id uuid;
alter table encargos drop constraint if exists encargos_viaje_id_fkey;
alter table encargos add constraint encargos_viaje_id_fkey
  foreign key (viaje_id) references viajes(id) on delete set null;
create index if not exists idx_encargos_viaje on encargos(viaje_id);

-- El peso con el que se cargó el encargo. Se guarda la primera vez que se
-- ajusta, para que un segundo ajuste se calcule contra el estimado original
-- y no se vaya acumulando sobre el ya corregido.
alter table encargos add column if not exists peso_kg_original numeric(10,3);

-- ═══ DEUDA DEL KG: ADRIAN Y ABUELA ═════════════════════════════════════════
-- El kg deja de ser una sola cuenta. Mientras es estimado no se le debe a
-- nadie; cuando se confirma el real se parte mitad y mitad. Lo anterior a esta
-- división le corresponde entero a Adrian: va marcado como legado.
alter table compras add column if not exists kg_legado boolean not null default false;
alter table encargos add column if not exists kg_legado boolean not null default false;

alter table caja_movimientos drop constraint if exists caja_movimientos_categoria_check;
alter table caja_movimientos add constraint caja_movimientos_categoria_check
  check (categoria in ('venta', 'inversion', 'retiro', 'gasto_operativo', 'gasto_comercial',
                       'pago_inversor', 'pago_deuda', 'cambio_moneda', 'costo_encargo',
                       'pago_tarjeta', 'compra_stock', 'pago_kg', 'vuelto', 'trade',
                       'comision_mp', 'pago_kg_adrian', 'pago_abuela'));

-- Un viaje es un envío: lleva encargos de clientes y compras para stock
-- mezclados, que es como vienen de verdad.
alter table compras add column if not exists viaje_id uuid;
alter table compras drop constraint if exists compras_viaje_id_fkey;
alter table compras add constraint compras_viaje_id_fkey
  foreign key (viaje_id) references viajes(id) on delete set null;
create index if not exists idx_compras_viaje on compras(viaje_id);

-- El kg deja de tener legado: todo lo confirmado se parte mitad y mitad, y lo
-- de antes queda repartido igual porque cada pago fue justo la mitad del viaje.
alter table compras  drop column if exists kg_legado;
alter table encargos drop column if exists kg_legado;

-- ═══ TARJETA: RESÚMENES MENSUALES ══════════════════════════════════════════
-- La tarjeta deja de ser un saldo acumulado y pasa a leerse como se lee en la
-- vida real: un resumen por mes, que se audita contra el papel cuando llega y
-- se paga entero o en partes. USD y ARS son cuentas independientes; un pago
-- cargado en pesos dentro de un resumen en dólares significa que esa tarjeta
-- en dólares se pagó con pesos, no que haya una tarjeta en pesos.
create table if not exists tarjeta_resumenes (
  id uuid primary key default gen_random_uuid(),
  nombre text not null,
  periodo date not null,                 -- primer día del mes, para ordenar
  moneda text not null default 'USD' check (moneda in ('USD', 'ARS')),
  auditado boolean not null default false,
  -- Los resúmenes viejos se marcan saldados a mano, sin tocar Caja: su plata
  -- ya salió en su momento y volver a registrarla sería contarla dos veces.
  saldado_a_mano boolean not null default false,
  created_at timestamptz not null default now(),
  unique (periodo, moneda)
);
create index if not exists idx_tarjeta_resumenes_periodo on tarjeta_resumenes(periodo);

-- Un gasto del resumen. Puede venir de un encargo o una compra (mercadería) o
-- ser un gasto suelto de la tarjeta (herramientas, publicidad).
-- El tipo decide si pesa en Reportes: los operativos sí, los comerciales no,
-- porque el costo de la mercadería ya se cuenta en la ganancia del encargo.
create table if not exists tarjeta_gastos (
  id uuid primary key default gen_random_uuid(),
  resumen_id uuid not null references tarjeta_resumenes(id) on delete cascade,
  fecha date not null default current_date,
  detalle text not null,
  monto numeric(12,2) not null default 0,
  monto_original numeric(12,2),          -- lo que decía antes de auditarlo
  tipo text not null default 'operativo' check (tipo in ('operativo', 'comercial')),
  fijo boolean not null default false,   -- se copia solo al mes siguiente
  encargo_id uuid references encargos(id) on delete set null,
  compra_id uuid references compras(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists idx_tarjeta_gastos_resumen on tarjeta_gastos(resumen_id);
create index if not exists idx_tarjeta_gastos_encargo on tarjeta_gastos(encargo_id);
create index if not exists idx_tarjeta_gastos_compra on tarjeta_gastos(compra_id);

create table if not exists tarjeta_pagos (
  id uuid primary key default gen_random_uuid(),
  resumen_id uuid not null references tarjeta_resumenes(id) on delete cascade,
  fecha date not null default current_date,
  monto numeric(12,2) not null,
  moneda text not null check (moneda in ('USD', 'ARS')),
  cotizacion_usada numeric(10,2),
  -- Lo que entra en USD del resumen, ya convertido si se pagó en pesos.
  monto_resumen numeric(12,2) not null,
  created_at timestamptz not null default now()
);
create index if not exists idx_tarjeta_pagos_resumen on tarjeta_pagos(resumen_id);

alter table tarjeta_resumenes enable row level security;
alter table tarjeta_gastos    enable row level security;
alter table tarjeta_pagos     enable row level security;
drop policy if exists "tarjeta_resumenes_authenticated_all" on tarjeta_resumenes;
drop policy if exists "tarjeta_gastos_authenticated_all"    on tarjeta_gastos;
drop policy if exists "tarjeta_pagos_authenticated_all"     on tarjeta_pagos;
create policy "tarjeta_resumenes_authenticated_all" on tarjeta_resumenes
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
create policy "tarjeta_gastos_authenticated_all" on tarjeta_gastos
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
create policy "tarjeta_pagos_authenticated_all" on tarjeta_pagos
  for all using (auth.role() = 'authenticated') with check (auth.role() = 'authenticated');
grant select, insert, update, delete on tarjeta_resumenes to authenticated;
grant select, insert, update, delete on tarjeta_gastos to authenticated;
grant select, insert, update, delete on tarjeta_pagos to authenticated;

-- El pago de un resumen deja su movimiento en Caja; borrarlo tiene que
-- llevarse el movimiento con él.
alter table caja_movimientos add column if not exists tarjeta_pago_id uuid;
create index if not exists idx_caja_tarjeta_pago on caja_movimientos(tarjeta_pago_id);

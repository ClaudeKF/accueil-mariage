-- =====================================================================
--  BILLET GESTION — base de données (à coller dans Supabase > SQL Editor)
--  Mariage Fortune & Guy
--
--  Ce script crée les tables et les fonctions de l'application.
--  Il peut être relancé sans risque : il ne supprime aucune donnée.
--  À la fin, il affiche le CODE RESPONSABLE à noter précieusement.
-- =====================================================================

create sequence if not exists bg_rev;

-- Équipe d'accueil (un code PIN par personne)
create table if not exists bg_staff (
  pin   text primary key,
  name  text not null,
  role  text not null default 'accueil' check (role in ('accueil','responsable')),
  rev   bigint
);

-- Réglages de l'événement (une seule ligne)
create table if not exists bg_settings (
  id          int primary key default 1 check (id = 1),
  event_name  text not null default 'Mariage Fortune & Guy',
  cutoff      text not null default '21:00',   -- heure limite : après, les chaises des absents sont libérées
  extras_need_responsable boolean not null default true,
  rev         bigint
);

-- Tables de la salle
create table if not exists bg_tables (
  no        int primary key,
  name      text,
  capacity  int not null default 10 check (capacity >= 0),
  deleted   boolean not null default false,
  rev       bigint
);

-- Invités (liste Excel, billets papier, ajouts sur place)
create table if not exists bg_guests (
  id          uuid primary key,
  import_key  text unique,
  side        text,                      -- Fortune / Guy / Parents…
  name        text not null,
  planned     int  not null default 1 check (planned >= 0),
  table_no    int,
  source      text not null default 'liste' check (source in ('liste','papier','sur_place','manuel')),
  family      text,                      -- famille qui a donné le billet papier
  note        text,
  deleted     boolean not null default false,
  created_by  text,
  rev         bigint
);

-- Passages à l'entrée (on n'efface jamais : on annule)
create table if not exists bg_checkins (
  id           uuid primary key,
  guest_id     uuid not null references bg_guests(id),
  table_no     int,
  count        int  not null check (count > 0),
  kind         text not null check (kind in ('prevu','extra')),
  staff        text,
  approved_by  text,
  at           timestamptz not null default now(),
  received_at  timestamptz not null default now(),
  voided       boolean not null default false,
  rev          bigint
);

-- Quotas de billets papier par famille
create table if not exists bg_quotas (
  family   text primary key,
  total    int  not null default 0 check (total >= 0),
  tables   text,                         -- tables réservées à cette famille, ex. "15,16"
  deleted  boolean not null default false,
  rev      bigint
);

-- Numéro de version sur chaque ligne modifiée (synchronisation des téléphones)
create or replace function bg_touch() returns trigger
language plpgsql as $$
begin
  new.rev := nextval('bg_rev');
  return new;
end $$;

do $$
declare t text;
begin
  foreach t in array array['bg_staff','bg_settings','bg_tables','bg_guests','bg_checkins','bg_quotas'] loop
    execute format('drop trigger if exists %I_touch on %I', t, t);
    execute format('create trigger %I_touch before insert or update on %I for each row execute function bg_touch()', t, t);
  end loop;
end $$;

create index if not exists bg_guests_rev   on bg_guests(rev);
create index if not exists bg_checkins_rev on bg_checkins(rev);
create index if not exists bg_checkins_guest on bg_checkins(guest_id);

-- ---------------------------------------------------------------------
-- Import du fichier Excel (appelé par bg_sync, réservé au responsable)
-- Met à jour les invités existants sans toucher aux passages déjà enregistrés.
-- ---------------------------------------------------------------------
create or replace function bg_import(p_guests jsonb, p_tables jsonb, p_sides jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare r jsonb; keys text[];
begin
  for r in select * from jsonb_array_elements(coalesce(p_tables, '[]')) loop
    insert into bg_tables(no, name, capacity, deleted)
    values ((r->>'no')::int, nullif(r->>'name',''), coalesce((r->>'capacity')::int, 10), false)
    on conflict (no) do update
      set name = excluded.name, capacity = excluded.capacity, deleted = false;
  end loop;

  select coalesce(array_agg(x->>'key'), '{}') into keys from jsonb_array_elements(coalesce(p_guests,'[]')) x;

  for r in select * from jsonb_array_elements(coalesce(p_guests, '[]')) loop
    insert into bg_guests(id, import_key, side, name, planned, table_no, source, deleted)
    values (gen_random_uuid(), r->>'key', r->>'side', r->>'name',
            coalesce((r->>'planned')::int, 1), nullif(r->>'table_no','')::int, 'liste', false)
    on conflict (import_key) do update
      set side = excluded.side, name = excluded.name, planned = excluded.planned,
          table_no = excluded.table_no, deleted = false;
  end loop;

  -- Invités retirés du fichier : supprimés seulement s'ils ne sont pas déjà entrés
  update bg_guests g set deleted = true
   where g.source = 'liste' and not g.deleted
     and g.side in (select jsonb_array_elements_text(coalesce(p_sides,'[]')))
     and not (g.import_key = any(keys))
     and not exists (select 1 from bg_checkins c where c.guest_id = g.id and not c.voided);
end $$;

-- ---------------------------------------------------------------------
-- Connexion par code PIN
-- ---------------------------------------------------------------------
create or replace function bg_login(p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s bg_staff;
begin
  select * into s from bg_staff where pin = p_pin;
  if not found then
    perform pg_sleep(1);          -- ralentit les essais au hasard
    raise exception 'PIN_INVALIDE';
  end if;
  return jsonb_build_object('name', s.name, 'role', s.role);
end $$;

-- ---------------------------------------------------------------------
-- Synchronisation : envoie les actions du téléphone, renvoie les nouveautés
-- ---------------------------------------------------------------------
create or replace function bg_sync(p_pin text, p_since bigint default 0, p_ops jsonb default '[]')
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s bg_staff; op jsonb; t text; errs jsonb := '[]'; is_resp boolean;
  appr text; need_appr boolean; nresp int;
begin
  select * into s from bg_staff where pin = p_pin;
  if not found then
    perform pg_sleep(1);
    raise exception 'PIN_INVALIDE';
  end if;
  is_resp := s.role = 'responsable';
  select extras_need_responsable into need_appr from bg_settings where id = 1;
  need_appr := coalesce(need_appr, true);

  for op in select * from jsonb_array_elements(coalesce(p_ops, '[]')) loop
    t := op->>'type';
    begin
      -- Qui a autorisé l'exception ? (responsable connecté, ou code responsable saisi sur place)
      appr := null;
      if is_resp then
        appr := s.name;
      elsif op ? 'approver_pin' then
        select name into appr from bg_staff where pin = op->>'approver_pin' and role = 'responsable';
      end if;

      if t = 'checkin' then
        if op->>'kind' = 'extra' and need_appr and appr is null then
          raise exception 'AUTORISATION_RESPONSABLE_REQUISE';
        end if;
        insert into bg_checkins(id, guest_id, table_no, count, kind, staff, approved_by, at)
        values ((op->>'id')::uuid, (op->>'guest_id')::uuid, nullif(op->>'table_no','')::int,
                (op->>'count')::int, op->>'kind', s.name,
                case when op->>'kind' = 'extra' then appr end,
                coalesce((op->>'at')::timestamptz, now()))
        on conflict (id) do nothing;

      elsif t = 'add_guest' then
        if op->>'source' = 'sur_place' and need_appr and appr is null then
          raise exception 'AUTORISATION_RESPONSABLE_REQUISE';
        end if;
        insert into bg_guests(id, side, name, planned, table_no, source, family, note, created_by)
        values ((op->>'id')::uuid, op->>'side', op->>'name', coalesce((op->>'planned')::int, 1),
                nullif(op->>'table_no','')::int, coalesce(op->>'source','sur_place'),
                op->>'family', op->>'note', s.name)
        on conflict (id) do nothing;

      elsif not is_resp then
        raise exception 'RESERVE_AU_RESPONSABLE';

      elsif t = 'void_checkin' then
        update bg_checkins set voided = coalesce((op->>'voided')::boolean, true) where id = (op->>'id')::uuid;

      elsif t = 'upsert_guest' then
        insert into bg_guests(id, side, name, planned, table_no, source, family, note, deleted, created_by)
        values ((op->>'id')::uuid, op->>'side', op->>'name', coalesce((op->>'planned')::int, 1),
                nullif(op->>'table_no','')::int, coalesce(op->>'source','sur_place'),
                op->>'family', op->>'note', coalesce((op->>'deleted')::boolean, false), s.name)
        on conflict (id) do update set
          side = excluded.side, name = excluded.name, planned = excluded.planned,
          table_no = excluded.table_no, family = excluded.family, note = excluded.note,
          deleted = excluded.deleted;

      elsif t = 'upsert_table' then
        insert into bg_tables(no, name, capacity, deleted)
        values ((op->>'no')::int, nullif(op->>'name',''), coalesce((op->>'capacity')::int, 10),
                coalesce((op->>'deleted')::boolean, false))
        on conflict (no) do update set
          name = excluded.name, capacity = excluded.capacity, deleted = excluded.deleted;

      elsif t = 'set_quota' then
        insert into bg_quotas(family, total, tables, deleted)
        values (op->>'family', coalesce((op->>'total')::int, 0), nullif(op->>'tables',''),
                coalesce((op->>'deleted')::boolean, false))
        on conflict (family) do update set
          total = excluded.total, tables = excluded.tables, deleted = excluded.deleted;

      elsif t = 'settings' then
        update bg_settings set
          event_name = coalesce(op->>'event_name', event_name),
          cutoff     = coalesce(op->>'cutoff', cutoff),
          extras_need_responsable = coalesce((op->>'extras_need_responsable')::boolean, extras_need_responsable)
        where id = 1;

      elsif t = 'staff_upsert' then
        if length(coalesce(op->>'pin','')) < 4 then raise exception 'PIN_TROP_COURT'; end if;
        if op ? 'old_pin' and op->>'old_pin' <> op->>'pin' then
          if exists (select 1 from bg_staff where pin = op->>'pin') then raise exception 'PIN_DEJA_UTILISE'; end if;
          update bg_staff set pin = op->>'pin' where pin = op->>'old_pin';
        end if;
        insert into bg_staff(pin, name, role) values (op->>'pin', op->>'name', coalesce(op->>'role','accueil'))
        on conflict (pin) do update set name = excluded.name, role = excluded.role;
        select count(*) into nresp from bg_staff where role = 'responsable';
        if nresp = 0 then raise exception 'IL_FAUT_AU_MOINS_UN_RESPONSABLE'; end if;

      elsif t = 'staff_delete' then
        delete from bg_staff where pin = op->>'pin';
        select count(*) into nresp from bg_staff where role = 'responsable';
        if nresp = 0 then raise exception 'IL_FAUT_AU_MOINS_UN_RESPONSABLE'; end if;

      elsif t = 'import' then
        perform bg_import(op->'guests', op->'tables', op->'sides');

      elsif t = 'reset_checkins' then
        -- Efface les passages de test (à faire avant l'événement)
        delete from bg_checkins;
        delete from bg_guests where source in ('papier','sur_place');

      else
        raise exception 'ACTION_INCONNUE';
      end if;
    exception when others then
      errs := errs || jsonb_build_object('id', op->>'id', 'op', op->>'op_id', 'type', t, 'error', sqlerrm);
    end;
  end loop;

  return jsonb_build_object(
    'me',       jsonb_build_object('name', s.name, 'role', s.role),
    'errors',   errs,
    'server_time', now(),
    'rev',      greatest(
                  (select coalesce(max(rev),0) from bg_guests),
                  (select coalesce(max(rev),0) from bg_checkins),
                  (select coalesce(max(rev),0) from bg_tables),
                  (select coalesce(max(rev),0) from bg_quotas),
                  (select coalesce(max(rev),0) from bg_settings),
                  (select coalesce(max(rev),0) from bg_staff)),
    'settings', (select to_jsonb(x) - 'rev' from bg_settings x where id = 1),
    'guests',   coalesce((select jsonb_agg(to_jsonb(g) - 'import_key') from bg_guests g where g.rev > p_since), '[]'),
    'checkins', coalesce((select jsonb_agg(to_jsonb(c)) from bg_checkins c where c.rev > p_since), '[]'),
    'tables',   coalesce((select jsonb_agg(to_jsonb(x)) from bg_tables x where x.rev > p_since), '[]'),
    'quotas',   coalesce((select jsonb_agg(to_jsonb(q)) from bg_quotas q where q.rev > p_since), '[]'),
    'staff',    case when is_resp
                  then coalesce((select jsonb_agg(jsonb_build_object('pin', pin, 'name', name, 'role', role) order by name) from bg_staff), '[]')
                  else null end
  );
end $$;

-- ---------------------------------------------------------------------
-- Sécurité : personne ne lit les tables directement, tout passe par les PIN
-- ---------------------------------------------------------------------
alter table bg_staff    enable row level security;
alter table bg_settings enable row level security;
alter table bg_tables   enable row level security;
alter table bg_guests   enable row level security;
alter table bg_checkins enable row level security;
alter table bg_quotas   enable row level security;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on bg_staff, bg_settings, bg_tables, bg_guests, bg_checkins, bg_quotas from anon, authenticated';
    execute 'revoke all on sequence bg_rev from anon, authenticated';
    execute 'revoke execute on function bg_import(jsonb, jsonb, jsonb), bg_touch() from public, anon, authenticated';
    execute 'grant execute on function bg_login(text), bg_sync(text, bigint, jsonb) to anon, authenticated';
  end if;
end $$;
revoke execute on function bg_import(jsonb, jsonb, jsonb) from public;

-- ---------------------------------------------------------------------
-- Données de départ
-- ---------------------------------------------------------------------
insert into bg_settings(id) values (1) on conflict (id) do nothing;

insert into bg_staff(pin, name, role)
select lpad((floor(random() * 1000000))::int::text, 6, '0'), 'Responsable', 'responsable'
where not exists (select 1 from bg_staff where role = 'responsable');

-- >>> NOTEZ CE CODE : c'est lui qui ouvre l'administration de l'application <<<
select 'CODE RESPONSABLE : ' || pin as a_noter from bg_staff where role = 'responsable' order by pin limit 1;

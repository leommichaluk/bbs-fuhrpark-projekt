-- Fahrtenbuch: Reiseziel und Änderungsprotokoll. Läuft nach 20261112100000_align_schema_with_design.sql.
-- Idempotent: kann mehrfach ausgeführt werden.
-- Hintergrund: Nachträgliche Änderungen am Fahrtenbuch müssen erkennbar sein (wer, wann, was vorher/nachher).

-- Reiseziel und Markierung der letzten Korrektur ----------------------------------
alter table fahrten add column if not exists ziel text not null default '';
alter table fahrten add column if not exists geaendert_am timestamptz;
alter table fahrten add column if not exists geaendert_von uuid references profiles on delete set null;

-- Protokoll: bleibt auch erhalten, wenn die Fahrt gelöscht wird (daher kein Fremdschlüssel) --
create table if not exists fahrten_aenderungen (
  id uuid primary key default gen_random_uuid(),
  fahrt_id uuid not null,
  aktion text not null check (aktion in ('geaendert', 'geloescht')),
  geaendert_von uuid default auth.uid(),
  geaendert_am timestamptz not null default now(),
  alt jsonb not null,
  neu jsonb
);
create index if not exists fahrten_aenderungen_fahrt_idx on fahrten_aenderungen (fahrt_id);

-- Korrektur = Änderung an bereits erfassten Werten. Die reguläre Rückgabe (erstes Setzen von
-- rueckgabe_zeit/-km, tank, hinweis über fahrzeug_zurueckgeben) zählt nicht als Korrektur.
create or replace function fahrten_protokollieren() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    insert into fahrten_aenderungen (fahrt_id, aktion, alt) values (old.id, 'geloescht', to_jsonb(old));
    return old;
  end if;
  if (old.uebernahme_zeit, old.uebernahme_km, old.zweck, old.ziel, old.fahrzeug_id, old.user_id)
       is distinct from (new.uebernahme_zeit, new.uebernahme_km, new.zweck, new.ziel, new.fahrzeug_id, new.user_id)
     or (old.rueckgabe_km is not null and (old.rueckgabe_zeit, old.rueckgabe_km, old.tank, old.hinweis)
       is distinct from (new.rueckgabe_zeit, new.rueckgabe_km, new.tank, new.hinweis)) then
    new.geaendert_am := now();
    new.geaendert_von := auth.uid();
    insert into fahrten_aenderungen (fahrt_id, aktion, alt, neu) values (old.id, 'geaendert', to_jsonb(old), to_jsonb(new));
  end if;
  return new;
end $$;

drop trigger if exists fahrten_protokoll_update on fahrten;
create trigger fahrten_protokoll_update before update on fahrten
  for each row execute function fahrten_protokollieren();
drop trigger if exists fahrten_protokoll_delete on fahrten;
create trigger fahrten_protokoll_delete before delete on fahrten
  for each row execute function fahrten_protokollieren();

-- Protokoll lesen: Admin alles, Mitarbeiter nur zu eigenen Fahrten. Schreiben nur über den Trigger,
-- ändern/löschen niemand (keine Policies dafür).
alter table fahrten_aenderungen enable row level security;
drop policy if exists fahrten_aenderungen_select on fahrten_aenderungen;
create policy fahrten_aenderungen_select on fahrten_aenderungen for select using (
  is_admin() or (alt->>'user_id')::uuid = auth.uid()
);

-- Übernahme speichert jetzt auch das Reiseziel --------------------------------------
drop function if exists fahrzeug_uebernehmen(uuid, int, text);
create or replace function fahrzeug_uebernehmen(p_buchung uuid, p_km int, p_zweck text, p_ziel text default '') returns void
language plpgsql security definer set search_path = public as $$
declare b buchungen; f fahrzeuge;
begin
  select * into b from buchungen where id = p_buchung and user_id = auth.uid() and status = 'gebucht';
  if not found then raise exception 'Buchung nicht gefunden oder nicht übernehmbar.'; end if;
  if now() < b.von or now() > b.bis then raise exception 'Außerhalb des Buchungszeitraums.'; end if;
  select * into f from fahrzeuge where id = b.fahrzeug_id;
  if f.status <> 'verfuegbar' then raise exception 'Fahrzeug ist nicht verfügbar.'; end if;
  if p_km < f.kilometerstand then raise exception 'Kilometerstand darf nicht unter % liegen.', f.kilometerstand; end if;
  insert into fahrten (buchung_id, fahrzeug_id, user_id, uebernahme_km, zweck, ziel)
  values (b.id, b.fahrzeug_id, b.user_id, p_km, p_zweck, coalesce(trim(p_ziel), ''));
  update fahrzeuge set kilometerstand = p_km where id = b.fahrzeug_id;
  update buchungen set status = 'uebernommen' where id = b.id;
end $$;
revoke execute on function fahrzeug_uebernehmen from public, anon;
grant execute on function fahrzeug_uebernehmen to authenticated;

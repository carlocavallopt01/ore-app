-- Schema per l'app ORE (timbratura ore dipendenti + calcolo stipendi).
-- Incollare per intero in Supabase -> SQL Editor -> Run.
--
-- Modello di sicurezza: niente account personali, solo un PIN a 4 cifre
-- per dipendente + un codice a 6 cifre per il Titolare. A differenza delle
-- versioni precedenti di questo file, qui il PIN/codice NON è solo un
-- controllo mostrato una volta dall'interfaccia: ogni singola funzione
-- riservata del database lo ripretende e lo riverifica da sé, a ogni
-- chiamata. Questo perché chiunque conosca l'indirizzo pubblico del
-- progetto Supabase (visibile nel codice dell'app: non è un segreto)
-- potrebbe altrimenti chiamare le stesse funzioni RPC direttamente,
-- scavalcando completamente l'interfaccia.
--   - le tabelle (employees, shifts, edit_requests, absence_requests,
--     payments, settings) non hanno MAI una policy di lettura o scrittura
--     per anon: nessun dato è raggiungibile con una query diretta;
--   - ogni lettura o scrittura passa da una funzione RPC "security
--     definer" che prima di fare qualunque cosa chiama assert_owner_code()
--     (per le funzioni riservate al Titolare) o assert_employee_pin() (per
--     quelle del singolo dipendente): se il codice/PIN passato non è
--     quello giusto, la funzione si ferma con un errore e non succede
--     nulla;
--   - l'app tiene il codice/PIN già verificato in sessionStorage del
--     browser (si perde chiudendo la scheda) e lo ripresenta da sola a
--     ogni chiamata successiva: per chi usa l'app cambia nulla, il PIN si
--     inserisce una volta sola come prima;
--   - l'invio email (send_email/notify_owner) non è più richiamabile
--     dall'esterno: lo usano solo i trigger interni (nuova richiesta,
--     richiesta risolta), mai l'app direttamente.
-- Resta un modello "a codice condiviso" (chi conosce il PIN di un collega
-- può usarlo), non equivalente ad account personali con permessi
-- differenziati: per quello servirebbe Supabase Auth, un'estensione
-- possibile in futuro ma non necessaria per l'uso interno attuale. Non c'è
-- nemmeno un limite ai tentativi di PIN/codice (nessun blocco dopo N
-- tentativi sbagliati): un PIN a 4 cifre resta in teoria indovinabile da
-- uno script che ne provi tanti di seguito, molto lentamente nel tempo.

create extension if not exists "pgcrypto";

-- ---------------------------------------------------------------------
-- Riallinea il proprietario delle tabelle (se già esistono da
-- un'esecuzione precedente) a chi sta eseguendo questo file, PRIMA di
-- qualunque ALTER TABLE qui sotto. Perché: un proprietario di tabella è
-- normalmente esente dalle sue stesse policy RLS, e le funzioni "security
-- definer" più avanti in questo file girano con i permessi di chi le ha
-- create (di norma la stessa sessione che esegue questo script). Se le
-- tabelle risalgono a un'esecuzione precedente fatta da una sessione/ruolo
-- diverso, proprietario delle tabelle e proprietario delle funzioni
-- possono non coincidere più: le funzioni security definer si ritrovano
-- allora soggette alle policy RLS come un utente qualunque, e un insert
-- tramite una funzione come employee_add_shift fallisce con "new row
-- violates row-level security policy" anche se il PIN/codice passato è
-- corretto. Ogni tentativo è isolato (un fallimento su una tabella non
-- blocca le altre): se il ruolo attuale non ha già i permessi per
-- riassegnare una tabella che non possiede, quel singolo tentativo viene
-- saltato in silenzio invece di interrompere l'intero script.
do $$
declare
  t text;
begin
  foreach t in array array['employees','shifts','payments','edit_requests','absence_requests','settings','shift_proposals','login_attempts']
  loop
    if to_regclass('public.' || t) is not null then
      begin
        execute format('alter table %I owner to current_user', t);
      exception when others then
        null;
      end;
      begin
        execute format('alter table %I no force row level security', t);
      exception when others then
        null;
      end;
    end if;
  end loop;
end $$;

-- Ulteriore rete di sicurezza: se il ruolo con cui giri questo file può
-- diventare BYPASSRLS, l'esenzione dalle policy per le funzioni di questo
-- file non dipende più nemmeno dalla proprietà delle tabelle. Se il ruolo
-- non ha i permessi per farlo (serve essere superuser), questo blocco
-- fallisce silenziosamente e resta valida solo la riassegnazione del
-- proprietario qui sopra.
do $$
begin
  execute format('alter role %I bypassrls', current_user);
exception when others then
  null;
end $$;

-- ---------------------------------------------------------------------
-- Tabella dipendenti
-- ---------------------------------------------------------------------
-- payday: giorno del mese previsto per il pagamento (1-31), oppure 0 per
-- "fine mese" (l'app calcola l'ultimo giorno del mese, con clamp se il
-- numero scelto supera i giorni del mese, es. 31 in un mese da 30). Solo
-- informativo/promemoria: non influenza il calcolo delle ore da pagare.
-- email: facoltativa, serve solo per mandare al dipendente l'esito delle
-- sue richieste (accettata/rifiutata). Se lasciata vuota, quel dipendente
-- continua a vedere l'esito solo in-app al prossimo accesso col PIN.
create table if not exists employees (
  id uuid primary key default gen_random_uuid(),
  nome text not null,
  pin text not null check (pin ~ '^[0-9]{4}$'),
  hourly_rate numeric not null default 0 check (hourly_rate >= 0),
  payday int check (payday is null or (payday >= 0 and payday <= 31)),
  email text,
  attivo boolean not null default true,
  created_at timestamptz not null default now()
);

alter table employees add column if not exists payday int;
alter table employees drop constraint if exists employees_payday_check;
alter table employees add constraint employees_payday_check check (payday is null or (payday >= 0 and payday <= 31));
alter table employees add column if not exists email text;

-- PIN univoco solo tra i dipendenti attivi: un dipendente disattivato
-- libera il proprio PIN per il riutilizzo.
create unique index if not exists employees_active_pin_idx
  on employees (pin) where attivo;

alter table employees enable row level security;
-- Nessuna policy per anon sulla tabella base: pin e hourly_rate non sono
-- mai leggibili/scrivibili con una query diretta, solo tramite le
-- funzioni RPC qui sotto.

create or replace view employees_public as
  select id, nome from employees where attivo = true order by nome;

grant select on employees_public to anon;

-- ---------------------------------------------------------------------
-- Tabella turni
-- ---------------------------------------------------------------------
create table if not exists shifts (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references employees(id) on delete cascade,
  date date not null,
  start_time time not null,
  end_time time not null,
  locked boolean not null default true,
  created_at timestamptz not null default now(),
  check (end_time > start_time)
);

create index if not exists shifts_employee_date_idx on shifts (employee_id, date);
create index if not exists shifts_date_idx on shifts (date);

alter table shifts enable row level security;

-- Nessuna policy di lettura/scrittura per anon: prima la tabella aveva
-- policy aperte a chiunque (SELECT e INSERT), qui rimosse. Lettura e
-- scrittura passano solo dalle funzioni RPC (employee_shifts_for_date,
-- employee_add_shift, admin_get_shifts, admin_update_shift,
-- admin_delete_shift), che verificano PIN/codice prima di eseguire.
drop policy if exists "shifts anon select" on shifts;
drop policy if exists "shifts anon insert" on shifts;

-- ---------------------------------------------------------------------
-- Tabella pagamenti ("pagato fino al ...", non un elenco per turno)
-- ---------------------------------------------------------------------
create table if not exists payments (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references employees(id) on delete cascade,
  date_to date not null,
  paid_at timestamptz not null default now()
);

create index if not exists payments_employee_idx on payments (employee_id, date_to desc);

alter table payments enable row level security;

-- Nessuna policy per anon: lettura solo tramite admin_get_payments,
-- scrittura solo tramite mark_paid / admin_update_payment /
-- admin_delete_payment, tutte riservate al Titolare.
drop policy if exists "payments anon select" on payments;

-- ---------------------------------------------------------------------
-- Bonus accreditati dal Titolare: ore aggiunte al monte ore da pagare
-- di un dipendente (oltre a quelle lavorate), mostrate scomposte sia al
-- Titolare che al dipendente stesso (es. "100 ore lavorate + 3 bonus").
-- Entrano nel calcolo di get_pending_hours / get_pending_hours_for_employee
-- esattamente come i turni, in base alla data indicata rispetto
-- all'ultimo pagamento registrato.
-- ---------------------------------------------------------------------
create table if not exists bonus_credits (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references employees(id) on delete cascade,
  hours numeric not null check (hours > 0),
  note text,
  date date not null,
  created_at timestamptz not null default now()
);

create index if not exists bonus_credits_employee_date_idx on bonus_credits (employee_id, date);

alter table bonus_credits enable row level security;

-- Nessuna policy per anon: lettura e scrittura solo tramite le funzioni
-- RPC riservate al Titolare (accredit_bonus, admin_get_bonus_credits,
-- admin_delete_bonus_credit), più il trigger di notifica email sotto.

-- ---------------------------------------------------------------------
-- Richieste di modifica turno
-- ---------------------------------------------------------------------
-- shift_id è nullable: una richiesta può riferirsi a un turno già
-- esistente (correzione, shift_id valorizzato) oppure a un giorno passato
-- senza ancora nessun turno registrato (proposed_date/start/end
-- valorizzati, shift_id nullo) — usata dal dipendente per dichiarare ore
-- già lavorate prima di iniziare a usare l'app. All'accettazione di una
-- richiesta del secondo tipo, il turno viene creato automaticamente.
create table if not exists edit_requests (
  id uuid primary key default gen_random_uuid(),
  shift_id uuid references shifts(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  motivo text,
  proposed_date date,
  proposed_start_time time,
  proposed_end_time time,
  stato text not null default 'in_attesa' check (stato in ('in_attesa', 'accettata', 'rifiutata')),
  created_at timestamptz not null default now(),
  risolta_at timestamptz,
  risposta text,
  vista boolean not null default false
);

-- Eseguendo di nuovo questo file su un database già creato in precedenza,
-- queste ALTER aggiungono le colonne mancanti senza toccare i dati
-- esistenti (tutte le richieste già presenti restano valide: hanno
-- shift_id valorizzato, quindi soddisfano comunque il vincolo sotto).
alter table edit_requests add column if not exists risposta text;
alter table edit_requests add column if not exists vista boolean not null default false;
alter table edit_requests add column if not exists proposed_date date;
alter table edit_requests add column if not exists proposed_start_time time;
alter table edit_requests add column if not exists proposed_end_time time;
alter table edit_requests alter column shift_id drop not null;
alter table edit_requests alter column motivo drop not null;

alter table edit_requests drop constraint if exists edit_requests_shift_or_proposal;
alter table edit_requests add constraint edit_requests_shift_or_proposal check (
  shift_id is not null
  or (proposed_date is not null and proposed_start_time is not null and proposed_end_time is not null)
);

create index if not exists edit_requests_stato_idx on edit_requests (stato);

alter table edit_requests enable row level security;

-- Nessuna policy per anon: lettura solo tramite admin_get_edit_requests /
-- employee_get_unseen_edit_requests, scrittura solo tramite
-- employee_create_edit_request / resolve_edit_request /
-- mark_edit_request_seen.
drop policy if exists "edit_requests anon select" on edit_requests;
drop policy if exists "edit_requests anon insert" on edit_requests;

-- ---------------------------------------------------------------------
-- Richieste di assenza
-- ---------------------------------------------------------------------
create table if not exists absence_requests (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references employees(id) on delete cascade,
  date_from date not null,
  date_to date not null,
  intera_giornata boolean not null default true,
  time_from time,
  time_to time,
  motivo text,
  stato text not null default 'in_attesa' check (stato in ('in_attesa', 'accettata', 'rifiutata')),
  created_at timestamptz not null default now(),
  risolta_at timestamptz,
  risposta text,
  vista boolean not null default false,
  check (date_to >= date_from),
  check (
    (intera_giornata and time_from is null and time_to is null)
    or (not intera_giornata and time_from is not null and time_to is not null and time_to > time_from)
  )
);

alter table absence_requests add column if not exists risposta text;
alter table absence_requests add column if not exists vista boolean not null default false;

create index if not exists absence_requests_stato_idx on absence_requests (stato);

alter table absence_requests enable row level security;

-- Nessuna policy per anon: lettura solo tramite admin_get_absence_requests
-- / employee_get_unseen_absence_requests, scrittura solo tramite
-- employee_create_absence_request / resolve_absence_request /
-- mark_absence_request_seen.
drop policy if exists "absence_requests anon select" on absence_requests;
drop policy if exists "absence_requests anon insert" on absence_requests;

-- ---------------------------------------------------------------------
-- Messaggi broadcast dal Titolare a tutto lo staff (testo libero, es.
-- un avviso o un promemoria). broadcast_message_seen tiene traccia, per
-- ogni dipendente, di quali messaggi ha già visto in app: un messaggio
-- resta "da leggere" per un dipendente finché non lo conferma, anche se
-- intanto altri lo hanno già fatto.
-- ---------------------------------------------------------------------
create table if not exists broadcast_messages (
  id uuid primary key default gen_random_uuid(),
  message text not null,
  created_at timestamptz not null default now()
);

alter table broadcast_messages enable row level security;

create table if not exists broadcast_message_seen (
  message_id uuid not null references broadcast_messages(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  seen_at timestamptz not null default now(),
  primary key (message_id, employee_id)
);

alter table broadcast_message_seen enable row level security;

-- Nessuna policy per anon su nessuna delle due tabelle: lettura e
-- scrittura solo tramite le funzioni RPC sotto.

-- ---------------------------------------------------------------------
-- Tabella impostazioni (codice Titolare)
-- ---------------------------------------------------------------------
create table if not exists settings (
  key text primary key,
  value jsonb not null
);

alter table settings enable row level security;
-- Nessuna policy per anon: il codice Titolare si verifica/imposta solo
-- tramite le funzioni verify_owner_code / set_owner_code.

-- ---------------------------------------------------------------------
-- Blocco temporaneo dopo troppi tentativi falliti di PIN/codice, con
-- email di avviso al Titolare. Una riga per "soggetto" (il codice
-- Titolare, oppure il PIN di un singolo dipendente): dopo 5 tentativi
-- falliti consecutivi quel soggetto resta bloccato per 15 minuti, anche
-- se nel frattempo arriva il codice/PIN corretto, e viene inviata
-- un'unica email di avviso (non una per ogni tentativo). Tabella e
-- funzione interne, mai raggiungibili direttamente dall'app.
-- ---------------------------------------------------------------------
create table if not exists login_attempts (
  subject text primary key,
  failed_count int not null default 0,
  blocked_until timestamptz,
  last_attempt_at timestamptz not null default now(),
  alert_sent_at timestamptz
);

alter table login_attempts enable row level security;

-- Sola lettura, nessuna scrittura: può essere richiamata anche appena
-- prima di un errore (es. codice sbagliato) senza rischiare di perdere
-- nulla, a differenza dell'incremento del contatore (vedi sotto).
create or replace function assert_not_login_blocked(p_subject text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_blocked_until timestamptz;
begin
  select blocked_until into v_blocked_until from login_attempts where subject = p_subject;
  if v_blocked_until is not null and v_blocked_until > now() then
    raise exception 'Troppi tentativi falliti. Riprova tra qualche minuto.';
  end if;
end;
$$;
revoke execute on function assert_not_login_blocked(text) from public, anon;

-- Incrementa davvero il contatore (usata solo da verify_owner_code /
-- verify_employee_pin, le funzioni dietro la schermata di login): non
-- solleva mai un'eccezione per un semplice codice/PIN sbagliato, solo
-- se il soggetto è già bloccato. Importante perché, se una funzione
-- Postgres solleva un errore, annulla anche le scritture fatte poco
-- prima nella stessa chiamata: se incrementassimo il contatore e poi
-- segnalassimo "codice sbagliato" con un errore nella stessa funzione,
-- l'incremento verrebbe annullato insieme all'errore e non conterebbe
-- mai nulla. Restituendo invece true/false senza errore, ogni chiamata
-- fallita si salva per conto suo.
create or replace function register_login_attempt(p_subject text, p_success boolean, p_label text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_failed_count int;
  v_alert_sent_at timestamptz;
begin
  perform assert_not_login_blocked(p_subject);

  insert into login_attempts (subject) values (p_subject)
    on conflict (subject) do nothing;

  if p_success then
    update login_attempts set failed_count = 0, blocked_until = null, last_attempt_at = now()
      where subject = p_subject;
    return;
  end if;

  update login_attempts
    set failed_count = failed_count + 1, last_attempt_at = now()
    where subject = p_subject
    returning failed_count, alert_sent_at into v_failed_count, v_alert_sent_at;

  if v_failed_count >= 5 then
    update login_attempts set blocked_until = now() + interval '15 minutes' where subject = p_subject;
    if v_alert_sent_at is null or v_alert_sent_at < now() - interval '15 minutes' then
      update login_attempts set alert_sent_at = now() where subject = p_subject;
      perform notify_owner(
        'ORE - Tentativi di accesso falliti',
        format(
          '<p>Sono stati rilevati <b>5 tentativi falliti consecutivi</b> per: <b>%s</b>.</p><p>L''accesso &egrave; stato bloccato per 15 minuti.</p><p>Se non sei stato tu, qualcuno potrebbe star provando a indovinare il PIN/codice.</p>',
          p_label
        )
      );
    end if;
  end if;
end;
$$;
revoke execute on function register_login_attempt(text, boolean, text) from public, anon;

-- ---------------------------------------------------------------------
-- Funzioni interne di verifica (MAI concesse ad anon/public: le richiama
-- solo il codice delle altre funzioni qui sotto, che gira con i permessi
-- del proprietario della funzione indipendentemente dai permessi di chi
-- ha chiamato la funzione pubblica). Sollevano un'eccezione se il
-- codice/PIN passato non è quello giusto, fermando l'esecuzione della
-- funzione chiamante prima che faccia qualunque cosa.
-- ---------------------------------------------------------------------
create or replace function assert_owner_code(p_code text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  -- Controllo di sola lettura: se il soggetto è già bloccato per troppi
  -- tentativi falliti (contati tramite verify_owner_code, la funzione
  -- dietro la schermata di login), si ferma qui, senza nemmeno provare
  -- a leggere il codice vero. Non conta QUESTO tentativo (non potrebbe
  -- farlo in modo affidabile: vedi commento su register_login_attempt),
  -- ma rispetta comunque un blocco già scattato, su qualunque funzione.
  perform assert_not_login_blocked('owner');
  if not exists (select 1 from settings where key = 'owner_code' and value->>'code' = p_code) then
    raise exception 'Codice Titolare non valido';
  end if;
end;
$$;
revoke execute on function assert_owner_code(text) from public, anon;

create or replace function assert_employee_pin(p_employee_id uuid, p_pin text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_employee_id is not null then
    perform assert_not_login_blocked('employee:' || p_employee_id::text);
  end if;
  if p_employee_id is null or not exists (
    select 1 from employees where id = p_employee_id and pin = p_pin and attivo = true
  ) then
    raise exception 'PIN non valido';
  end if;
end;
$$;
revoke execute on function assert_employee_pin(uuid, text) from public, anon;

-- ---------------------------------------------------------------------
-- Funzioni RPC: PIN dipendente e codice Titolare
-- ---------------------------------------------------------------------
create or replace function verify_employee_pin(p_employee_id uuid, p_pin text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ok boolean;
  v_nome text;
begin
  select nome into v_nome from employees where id = p_employee_id;
  v_ok := p_employee_id is not null and exists (
    select 1 from employees where id = p_employee_id and pin = p_pin and attivo = true
  );
  perform register_login_attempt('employee:' || coalesce(p_employee_id::text, 'null'), v_ok, coalesce('PIN di ' || v_nome, 'PIN dipendente'));
  return v_ok;
end;
$$;
grant execute on function verify_employee_pin(uuid, text) to anon;

create or replace function verify_owner_code(p_code text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ok boolean;
begin
  v_ok := exists (select 1 from settings where key = 'owner_code' and value->>'code' = p_code);
  perform register_login_attempt('owner', v_ok, 'codice Titolare');
  return v_ok;
end;
$$;
grant execute on function verify_owner_code(text) to anon;

-- Per cambiare il codice serve conoscere quello attuale (p_current_code),
-- verificato da assert_owner_code: prima non era così, chiunque poteva
-- impostarne uno nuovo senza sapere quello vecchio.
drop function if exists set_owner_code(text);

create or replace function set_owner_code(p_new_code text, p_current_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_current_code);
  if p_new_code !~ '^[0-9]{6}$' then
    raise exception 'Il codice Titolare deve avere esattamente 6 cifre';
  end if;
  insert into settings (key, value) values ('owner_code', jsonb_build_object('code', p_new_code))
  on conflict (key) do update set value = excluded.value;
end;
$$;
grant execute on function set_owner_code(text, text) to anon;

-- ---------------------------------------------------------------------
-- Funzioni RPC: gestione dipendenti (riservate al Titolare: ognuna
-- verifica p_owner_code prima di fare qualunque cosa)
-- ---------------------------------------------------------------------
drop function if exists get_employees_admin();

create or replace function get_employees_admin(p_owner_code text default '')
returns setof employees
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return query select * from employees order by attivo desc, nome;
end;
$$;
grant execute on function get_employees_admin(text) to anon;

-- Firme precedenti (senza giorno di paga, o senza codice Titolare):
-- rimosse per evitare ambiguità con quella nuova a 8 argomenti.
drop function if exists admin_save_employee(uuid, text, text, numeric, boolean);
drop function if exists admin_save_employee(uuid, text, text, numeric, boolean, int);
drop function if exists admin_save_employee(uuid, text, text, numeric, boolean, int, text);

create or replace function admin_save_employee(
  p_id uuid,
  p_nome text,
  p_pin text,
  p_hourly_rate numeric,
  p_attivo boolean,
  p_payday int default null,
  p_email text default null,
  p_owner_code text default ''
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  perform assert_owner_code(p_owner_code);
  if p_id is null then
    insert into employees (nome, pin, hourly_rate, attivo, payday, email)
    values (trim(p_nome), p_pin, p_hourly_rate, p_attivo, p_payday, nullif(trim(coalesce(p_email, '')), ''))
    returning id into v_id;
  else
    update employees
      set nome = trim(p_nome), pin = p_pin, hourly_rate = p_hourly_rate, attivo = p_attivo, payday = p_payday,
          email = nullif(trim(coalesce(p_email, '')), '')
      where id = p_id
      returning id into v_id;
  end if;
  return v_id;
end;
$$;
grant execute on function admin_save_employee(uuid, text, text, numeric, boolean, int, text, text) to anon;

-- ---------------------------------------------------------------------
-- Funzioni RPC: turni
-- ---------------------------------------------------------------------
-- Lato dipendente: legge/crea solo i propri turni, verificando il PIN a
-- ogni chiamata (prima bastava una query diretta sulla tabella, senza
-- alcun controllo).
create or replace function employee_shifts_for_date(p_employee_id uuid, p_pin text, p_date date)
returns setof shifts
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  return query select * from shifts where employee_id = p_employee_id and date = p_date order by start_time;
end;
$$;
grant execute on function employee_shifts_for_date(uuid, text, date) to anon;

create or replace function employee_add_shift(p_employee_id uuid, p_pin text, p_date date, p_start_time time, p_end_time time)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  if p_end_time <= p_start_time then
    raise exception 'L''orario di uscita deve essere dopo quello di entrata';
  end if;
  insert into shifts (employee_id, date, start_time, end_time, locked)
  values (p_employee_id, p_date, p_start_time, p_end_time, true)
  returning id into v_id;
  return v_id;
end;
$$;
grant execute on function employee_add_shift(uuid, text, date, time, time) to anon;

-- Lato Titolare: legge qualsiasi turno (con filtri facoltativi), modifica
-- o elimina qualsiasi turno.
create or replace function admin_get_shifts(
  p_owner_code text default '',
  p_employee_id uuid default null,
  p_date_from date default null,
  p_date_to date default null
)
returns setof shifts
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return query
    select * from shifts
    where (p_employee_id is null or employee_id = p_employee_id)
      and (p_date_from is null or date >= p_date_from)
      and (p_date_to is null or date <= p_date_to)
    order by date desc, start_time;
end;
$$;
grant execute on function admin_get_shifts(text, uuid, date, date) to anon;

drop function if exists admin_update_shift(uuid, date, time, time);

create or replace function admin_update_shift(
  p_shift_id uuid,
  p_date date,
  p_start_time time,
  p_end_time time,
  p_owner_code text default ''
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  if p_end_time <= p_start_time then
    raise exception 'L''orario di uscita deve essere dopo quello di entrata';
  end if;
  update shifts set date = p_date, start_time = p_start_time, end_time = p_end_time
    where id = p_shift_id;
end;
$$;
grant execute on function admin_update_shift(uuid, date, time, time, text) to anon;

drop function if exists admin_delete_shift(uuid);

create or replace function admin_delete_shift(p_shift_id uuid, p_owner_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  delete from shifts where id = p_shift_id;
end;
$$;
grant execute on function admin_delete_shift(uuid, text) to anon;

-- ---------------------------------------------------------------------
-- Funzioni RPC: richieste di modifica turno
-- ---------------------------------------------------------------------
-- Creazione lato dipendente: verifica il PIN, e se è la correzione di un
-- turno esistente controlla che quel turno appartenga davvero a lui.
create or replace function employee_create_edit_request(
  p_employee_id uuid,
  p_pin text,
  p_shift_id uuid default null,
  p_motivo text default null,
  p_proposed_date date default null,
  p_proposed_start_time time default null,
  p_proposed_end_time time default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  if p_shift_id is not null and not exists (
    select 1 from shifts where id = p_shift_id and employee_id = p_employee_id
  ) then
    raise exception 'Turno non trovato';
  end if;
  insert into edit_requests (shift_id, employee_id, motivo, proposed_date, proposed_start_time, proposed_end_time)
  values (p_shift_id, p_employee_id, nullif(trim(coalesce(p_motivo, '')), ''), p_proposed_date, p_proposed_start_time, p_proposed_end_time)
  returning id into v_id;
  return v_id;
end;
$$;
grant execute on function employee_create_edit_request(uuid, text, uuid, text, date, time, time) to anon;

-- Lettura lato Titolare: tutte le richieste, con i dati del turno
-- collegato "appiattiti" in shift_date/shift_start_time/shift_end_time
-- (null se la richiesta propone un turno nuovo, non ne corregge uno
-- esistente).
create or replace function admin_get_edit_requests(p_owner_code text default '')
returns table (
  id uuid, shift_id uuid, employee_id uuid, motivo text,
  proposed_date date, proposed_start_time time, proposed_end_time time,
  stato text, created_at timestamptz, risolta_at timestamptz, risposta text, vista boolean,
  shift_date date, shift_start_time time, shift_end_time time
)
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return query
    select e.id, e.shift_id, e.employee_id, e.motivo, e.proposed_date, e.proposed_start_time, e.proposed_end_time,
           e.stato, e.created_at, e.risolta_at, e.risposta, e.vista,
           s.date, s.start_time, s.end_time
    from edit_requests e
    left join shifts s on s.id = e.shift_id
    order by e.created_at desc;
end;
$$;
grant execute on function admin_get_edit_requests(text) to anon;

-- Rimuove le vecchie firme (senza codice Titolare, poi con codice ma
-- senza i parametri usati qui sotto) per evitare ambiguità.
drop function if exists resolve_edit_request(uuid, boolean);
drop function if exists resolve_edit_request(uuid, boolean, text);

-- Se la richiesta accettata è una proposta di nuovo turno (shift_id nullo,
-- giorno passato senza turno esistente), accettarla crea automaticamente
-- il turno con i dati proposti dal dipendente.
create or replace function resolve_edit_request(p_id uuid, p_accetta boolean, p_risposta text default null, p_owner_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_shift_id uuid;
  v_employee_id uuid;
  v_proposed_date date;
  v_proposed_start time;
  v_proposed_end time;
begin
  perform assert_owner_code(p_owner_code);

  select shift_id, employee_id, proposed_date, proposed_start_time, proposed_end_time
    into v_shift_id, v_employee_id, v_proposed_date, v_proposed_start, v_proposed_end
    from edit_requests
    where id = p_id and stato = 'in_attesa'
    for update;

  if not found then
    return;
  end if;

  if p_accetta and v_shift_id is null then
    insert into shifts (employee_id, date, start_time, end_time, locked)
    values (v_employee_id, v_proposed_date, v_proposed_start, v_proposed_end, true);
  end if;

  update edit_requests
    set stato = case when p_accetta then 'accettata' else 'rifiutata' end,
        risolta_at = now(),
        risposta = p_risposta,
        vista = false
    where id = p_id;
end;
$$;
grant execute on function resolve_edit_request(uuid, boolean, text, text) to anon;

drop function if exists mark_edit_request_seen(uuid);

create or replace function mark_edit_request_seen(p_id uuid, p_employee_id uuid default null, p_pin text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  update edit_requests set vista = true where id = p_id and employee_id = p_employee_id;
end;
$$;
grant execute on function mark_edit_request_seen(uuid, uuid, text) to anon;

-- ---------------------------------------------------------------------
-- Funzioni RPC: richieste di assenza
-- ---------------------------------------------------------------------
create or replace function employee_create_absence_request(
  p_employee_id uuid,
  p_pin text,
  p_date_from date,
  p_date_to date,
  p_intera_giornata boolean,
  p_time_from time default null,
  p_time_to time default null,
  p_motivo text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  insert into absence_requests (employee_id, date_from, date_to, intera_giornata, time_from, time_to, motivo)
  values (
    p_employee_id, p_date_from, p_date_to, p_intera_giornata,
    case when p_intera_giornata then null else p_time_from end,
    case when p_intera_giornata then null else p_time_to end,
    nullif(trim(coalesce(p_motivo, '')), '')
  )
  returning id into v_id;
  return v_id;
end;
$$;
grant execute on function employee_create_absence_request(uuid, text, date, date, boolean, time, time, text) to anon;

create or replace function admin_get_absence_requests(p_owner_code text default '')
returns setof absence_requests
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return query select * from absence_requests order by created_at desc;
end;
$$;
grant execute on function admin_get_absence_requests(text) to anon;

drop function if exists resolve_absence_request(uuid, boolean);
drop function if exists resolve_absence_request(uuid, boolean, text);

create or replace function resolve_absence_request(p_id uuid, p_accetta boolean, p_risposta text default null, p_owner_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  update absence_requests
    set stato = case when p_accetta then 'accettata' else 'rifiutata' end,
        risolta_at = now(),
        risposta = p_risposta,
        vista = false
    where id = p_id and stato = 'in_attesa';
end;
$$;
grant execute on function resolve_absence_request(uuid, boolean, text, text) to anon;

drop function if exists mark_absence_request_seen(uuid);

create or replace function mark_absence_request_seen(p_id uuid, p_employee_id uuid default null, p_pin text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  update absence_requests set vista = true where id = p_id and employee_id = p_employee_id;
end;
$$;
grant execute on function mark_absence_request_seen(uuid, uuid, text) to anon;

-- ---------------------------------------------------------------------
-- Funzioni RPC: esito richieste per il dipendente (mostrato al prossimo
-- accesso col PIN) — sostituiscono le due query dirette di prima.
-- ---------------------------------------------------------------------
create or replace function employee_get_unseen_edit_requests(p_employee_id uuid, p_pin text default '')
returns table (
  id uuid, shift_id uuid, employee_id uuid, motivo text,
  proposed_date date, proposed_start_time time, proposed_end_time time,
  stato text, created_at timestamptz, risolta_at timestamptz, risposta text, vista boolean,
  shift_date date, shift_start_time time, shift_end_time time
)
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  return query
    select e.id, e.shift_id, e.employee_id, e.motivo, e.proposed_date, e.proposed_start_time, e.proposed_end_time,
           e.stato, e.created_at, e.risolta_at, e.risposta, e.vista,
           s.date, s.start_time, s.end_time
    from edit_requests e
    left join shifts s on s.id = e.shift_id
    where e.employee_id = p_employee_id and e.vista = false and e.stato != 'in_attesa'
    order by e.risolta_at desc;
end;
$$;
grant execute on function employee_get_unseen_edit_requests(uuid, text) to anon;

create or replace function employee_get_unseen_absence_requests(p_employee_id uuid, p_pin text default '')
returns setof absence_requests
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  return query
    select * from absence_requests
    where employee_id = p_employee_id and vista = false and stato != 'in_attesa'
    order by risolta_at desc;
end;
$$;
grant execute on function employee_get_unseen_absence_requests(uuid, text) to anon;

-- ---------------------------------------------------------------------
-- Funzioni RPC: messaggio comune del Titolare a tutto lo staff
-- ---------------------------------------------------------------------
-- Invia un messaggio di testo libero a tutti i dipendenti attivi
-- (riservato al Titolare): lo inserisce una sola volta, e chi ha
-- un'email impostata riceve anche un'email con lo stesso testo. Il
-- messaggio in sé è lo stesso per tutti: chi l'ha già visto in app non
-- lo vede più (vedi employee_get_unseen_broadcasts), ma resta
-- consultabile nello storico lato Titolare.
create or replace function send_broadcast_message(p_message text, p_owner_code text default '')
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_message text;
  v_html text;
  v_emp record;
begin
  perform assert_owner_code(p_owner_code);
  v_message := trim(coalesce(p_message, ''));
  if v_message = '' then
    raise exception 'Scrivi un messaggio prima di inviarlo.';
  end if;
  insert into broadcast_messages (message) values (v_message) returning id into v_id;
  v_html := '<p>' || replace(
    replace(replace(replace(v_message, '&', '&amp;'), '<', '&lt;'), '>', '&gt;'),
    chr(10), '<br>'
  ) || '</p>';
  for v_emp in select email from employees where attivo = true and coalesce(email, '') != '' loop
    perform send_email(v_emp.email, 'ORE: messaggio dal Titolare', v_html);
  end loop;
  return v_id;
end;
$$;
grant execute on function send_broadcast_message(text, text) to anon;

-- Storico dei messaggi inviati (riservato al Titolare).
create or replace function admin_get_broadcast_messages(p_owner_code text default '')
returns setof broadcast_messages
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return query select * from broadcast_messages order by created_at desc;
end;
$$;
grant execute on function admin_get_broadcast_messages(text) to anon;

-- Annulla un messaggio inviato per errore: chi non l'ha ancora letto in
-- app non lo vedrà più (le email già inviate restano comunque
-- consegnate, come per qualunque email già partita).
create or replace function admin_delete_broadcast_message(p_id uuid, p_owner_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  delete from broadcast_messages where id = p_id;
end;
$$;
grant execute on function admin_delete_broadcast_message(uuid, text) to anon;

-- Lato dipendente: messaggi broadcast non ancora visti (mostrati al
-- prossimo accesso col PIN, come l'esito delle richieste).
create or replace function employee_get_unseen_broadcasts(p_employee_id uuid, p_pin text default '')
returns setof broadcast_messages
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  return query
    select bm.* from broadcast_messages bm
    where not exists (
      select 1 from broadcast_message_seen s
      where s.message_id = bm.id and s.employee_id = p_employee_id
    )
    order by bm.created_at desc;
end;
$$;
grant execute on function employee_get_unseen_broadcasts(uuid, text) to anon;

create or replace function mark_broadcast_seen(p_id uuid, p_employee_id uuid default null, p_pin text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  insert into broadcast_message_seen (message_id, employee_id) values (p_id, p_employee_id)
  on conflict (message_id, employee_id) do nothing;
end;
$$;
grant execute on function mark_broadcast_seen(uuid, uuid, text) to anon;

-- ---------------------------------------------------------------------
-- Funzioni RPC: pagamenti e riepiloghi (calcolo al minuto esatto)
-- ---------------------------------------------------------------------
drop function if exists mark_paid(uuid, date);

create or replace function mark_paid(p_employee_id uuid, p_date_to date, p_owner_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  insert into payments (employee_id, date_to) values (p_employee_id, p_date_to);
end;
$$;
grant execute on function mark_paid(uuid, date, text) to anon;

create or replace function admin_get_payments(p_owner_code text default '', p_employee_id uuid default null)
returns setof payments
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return query
    select * from payments
    where p_employee_id is null or employee_id = p_employee_id
    order by date_to desc;
end;
$$;
grant execute on function admin_get_payments(text, uuid) to anon;

-- Annulla un pagamento registrato per errore: le ore fino a quella data
-- tornano subito a comparire in "Da pagare" (il calcolo si basa sempre
-- sull'ultimo pagamento rimasto).
drop function if exists admin_delete_payment(uuid);

create or replace function admin_delete_payment(p_id uuid, p_owner_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  delete from payments where id = p_id;
end;
$$;
grant execute on function admin_delete_payment(uuid, text) to anon;

-- Corregge la data di un pagamento già registrato, senza doverlo prima
-- annullare e poi rifare da capo.
drop function if exists admin_update_payment(uuid, date);

create or replace function admin_update_payment(p_id uuid, p_date_to date, p_owner_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  update payments set date_to = p_date_to where id = p_id;
end;
$$;
grant execute on function admin_update_payment(uuid, date, text) to anon;

-- Accredita un bonus di ore a un dipendente (riservato al Titolare).
-- L'inserimento fa scattare il trigger sotto, che manda l'email al
-- dipendente se ha un'email impostata.
drop function if exists accredit_bonus(uuid, numeric, text, date, text);

create or replace function accredit_bonus(
  p_employee_id uuid,
  p_hours numeric,
  p_note text default null,
  p_date date default null,
  p_owner_code text default ''
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  perform assert_owner_code(p_owner_code);
  if p_hours is null or p_hours <= 0 then
    raise exception 'Le ore bonus devono essere maggiori di zero.';
  end if;
  insert into bonus_credits (employee_id, hours, note, date)
  values (p_employee_id, p_hours, nullif(trim(coalesce(p_note, '')), ''), coalesce(p_date, current_date))
  returning id into v_id;
  return v_id;
end;
$$;
grant execute on function accredit_bonus(uuid, numeric, text, date, text) to anon;

-- Storico dei bonus accreditati (riservato al Titolare), con filtri
-- facoltativi per dipendente e per data (usato anche per lo spacco
-- scaduto/in corso in "Da pagare").
create or replace function admin_get_bonus_credits(
  p_owner_code text default '',
  p_employee_id uuid default null,
  p_date_from date default null
)
returns setof bonus_credits
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return query
    select * from bonus_credits
    where (p_employee_id is null or employee_id = p_employee_id)
      and (p_date_from is null or date > p_date_from)
    order by date desc, created_at desc;
end;
$$;
grant execute on function admin_get_bonus_credits(text, uuid, date) to anon;

-- Annulla un bonus accreditato per errore: nessuna email viene
-- rimandata, e le ore tornano subito a scomparire dal monte ore da
-- pagare (come annullare un pagamento o eliminare un turno).
drop function if exists admin_delete_bonus_credit(uuid);

create or replace function admin_delete_bonus_credit(p_id uuid, p_owner_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  delete from bonus_credits where id = p_id;
end;
$$;
grant execute on function admin_delete_bonus_credit(uuid, text) to anon;

-- Notifica email al dipendente quando il Titolare gli accredita un
-- bonus (solo se ha un'email impostata; altrimenti il bonus resta
-- comunque visibile in app, semplicemente senza email).
create or replace function notify_employee_bonus_credited()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text;
  v_subject text;
  v_html text;
begin
  select email into v_email from employees where id = new.employee_id;
  if coalesce(v_email, '') = '' then
    return new;
  end if;
  v_subject := 'ORE: ti è stato accreditato un bonus';
  v_html := '<p>Ti è stato accreditato un bonus di <b>' || trim(to_char(new.hours, '999999990.99')) || ' ore</b>.</p>';
  if coalesce(new.note, '') != '' then
    v_html := v_html || '<p>Nota del Titolare: ' || new.note || '</p>';
  end if;
  perform send_email(v_email, v_subject, v_html);
  return new;
end;
$$;

drop trigger if exists trg_notify_employee_bonus_credited on bonus_credits;
create trigger trg_notify_employee_bonus_credited
  after insert on bonus_credits
  for each row execute function notify_employee_bonus_credited();

-- Ore/costo non ancora pagati per ogni dipendente attivo, calcolati dal
-- giorno successivo all'ultimo pagamento registrato (o da sempre, se il
-- dipendente non è mai stato pagato). total_* includono anche i bonus
-- accreditati non ancora pagati (bonus_hours/bonus_cost li riportano
-- anche separati, per mostrarli scomposti nell'interfaccia).
drop function if exists get_pending_hours();
drop function if exists get_pending_hours(text);

create or replace function get_pending_hours(p_owner_code text default '')
returns table (
  employee_id uuid,
  nome text,
  hourly_rate numeric,
  payday int,
  from_date date,
  total_minutes bigint,
  total_hours numeric,
  total_cost numeric,
  bonus_hours numeric,
  bonus_cost numeric
)
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return query
    select
      e.id,
      e.nome,
      e.hourly_rate,
      e.payday,
      p.last_paid,
      (coalesce(sh.minutes, 0) + coalesce(b.hours, 0) * 60)::bigint,
      round((coalesce(sh.minutes, 0) + coalesce(b.hours, 0) * 60) / 60.0, 2),
      round((coalesce(sh.minutes, 0) + coalesce(b.hours, 0) * 60) / 60.0 * e.hourly_rate, 2),
      round(coalesce(b.hours, 0), 2),
      round(coalesce(b.hours, 0) * e.hourly_rate, 2)
    from employees e
    left join lateral (
      select max(date_to) as last_paid from payments where payments.employee_id = e.id
    ) p on true
    left join lateral (
      select sum(extract(epoch from (s.end_time - s.start_time)) / 60) as minutes
      from shifts s
      where s.employee_id = e.id and (p.last_paid is null or s.date > p.last_paid)
    ) sh on true
    left join lateral (
      select sum(bc.hours) as hours
      from bonus_credits bc
      where bc.employee_id = e.id and (p.last_paid is null or bc.date > p.last_paid)
    ) b on true
    where e.attivo = true
    order by e.nome;
end;
$$;
grant execute on function get_pending_hours(text) to anon;

-- Riepilogo mensile per ogni dipendente con almeno un turno nel mese
-- indicato (resta consultabile anche dopo che le ore sono state pagate,
-- e include anche i dipendenti nel frattempo disattivati).
drop function if exists get_monthly_summary(int, int);

create or replace function get_monthly_summary(p_year int, p_month int, p_owner_code text default '')
returns table (
  employee_id uuid,
  nome text,
  attivo boolean,
  hourly_rate numeric,
  total_minutes bigint,
  total_hours numeric,
  total_cost numeric,
  shift_count bigint
)
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return query
    select
      e.id,
      e.nome,
      e.attivo,
      e.hourly_rate,
      sum(extract(epoch from (s.end_time - s.start_time)) / 60)::bigint,
      round(sum(extract(epoch from (s.end_time - s.start_time)) / 60) / 60.0, 2),
      round(sum(extract(epoch from (s.end_time - s.start_time)) / 60) / 60.0 * e.hourly_rate, 2),
      count(s.id)
    from employees e
    join shifts s on s.employee_id = e.id
    where s.date >= make_date(p_year, p_month, 1)
      and s.date < (make_date(p_year, p_month, 1) + interval '1 month')::date
    group by e.id, e.nome, e.attivo, e.hourly_rate
    order by e.nome;
end;
$$;
grant execute on function get_monthly_summary(int, int, text) to anon;

-- Ore da pagare per il singolo dipendente (mostrate sulla sua home dopo
-- il PIN). A differenza di get_pending_hours() (riservata al Titolare),
-- non restituisce mai il costo orario né i dati di altri dipendenti: solo
-- le ore proprie, dallo stesso ultimo pagamento registrato in poi.
-- total_minutes/total_hours includono anche i bonus non ancora pagati
-- (bonus_hours li riporta anche separati, per mostrarli scomposti, es.
-- "100 ore lavorate + 3 ore bonus").
drop function if exists get_pending_hours_for_employee(uuid);
drop function if exists get_pending_hours_for_employee(uuid, text);

create or replace function get_pending_hours_for_employee(p_employee_id uuid, p_pin text default '')
returns table (
  from_date date,
  total_minutes bigint,
  total_hours numeric,
  bonus_hours numeric
)
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  return query
    select
      p.last_paid,
      (coalesce(sh.minutes, 0) + coalesce(b.hours, 0) * 60)::bigint,
      round((coalesce(sh.minutes, 0) + coalesce(b.hours, 0) * 60) / 60.0, 2),
      round(coalesce(b.hours, 0), 2)
    from employees e
    left join lateral (
      select max(date_to) as last_paid from payments where payments.employee_id = e.id
    ) p on true
    left join lateral (
      select sum(extract(epoch from (s.end_time - s.start_time)) / 60) as minutes
      from shifts s
      where s.employee_id = e.id and (p.last_paid is null or s.date > p.last_paid)
    ) sh on true
    left join lateral (
      select sum(bc.hours) as hours
      from bonus_credits bc
      where bc.employee_id = e.id and (p.last_paid is null or bc.date > p.last_paid)
    ) b on true
    where e.id = p_employee_id;
end;
$$;
grant execute on function get_pending_hours_for_employee(uuid, text) to anon;

-- ---------------------------------------------------------------------
-- Notifiche email al Titolare per le nuove richieste (facoltativo:
-- funziona solo se email e chiave Resend sono impostate dalle
-- Impostazioni; altrimenti le funzioni sotto non fanno nulla).
-- Invio tramite Resend (resend.com) via l'estensione pg_net, già
-- disponibile su Supabase: una singola chiamata HTTP asincrona, che non
-- blocca né fa fallire la richiesta del dipendente se non è configurata
-- o se l'invio fallisce.
-- ---------------------------------------------------------------------
create extension if not exists pg_net;

drop function if exists set_notification_email(text);

create or replace function set_notification_email(p_email text, p_owner_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  insert into settings (key, value) values ('notification_email', jsonb_build_object('email', p_email))
  on conflict (key) do update set value = excluded.value;
end;
$$;
grant execute on function set_notification_email(text, text) to anon;

drop function if exists get_notification_email();

create or replace function get_notification_email(p_owner_code text default '')
returns text
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return (select value->>'email' from settings where key = 'notification_email');
end;
$$;
grant execute on function get_notification_email(text) to anon;

-- La chiave Resend è scrivibile ma mai restituita in chiaro: solo
-- has_resend_api_key() dice se risulta impostata (stesso principio dei
-- PIN e del codice Titolare).
drop function if exists set_resend_api_key(text);

create or replace function set_resend_api_key(p_key text, p_owner_code text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  insert into settings (key, value) values ('resend_api_key', jsonb_build_object('key', p_key))
  on conflict (key) do update set value = excluded.value;
end;
$$;
grant execute on function set_resend_api_key(text, text) to anon;

drop function if exists has_resend_api_key();

create or replace function has_resend_api_key(p_owner_code text default '')
returns boolean
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return exists (
    select 1 from settings where key = 'resend_api_key' and coalesce(value->>'key', '') != ''
  );
end;
$$;
grant execute on function has_resend_api_key(text) to anon;

-- Mittente sul dominio verificato su Resend. Se in futuro cambi dominio,
-- basta rieseguire questo file dopo aver modificato la riga qui sotto.
-- Invio generico: usato sia per notificare il Titolare sia per
-- notificare un dipendente. Fire-and-forget, non fa mai fallire chi lo
-- chiama (richiesta del dipendente o risoluzione del Titolare).
-- Non più concessa ad anon: la chiama solo il codice dei trigger qui
-- sotto (che gira con i permessi del proprietario della funzione, non
-- quelli di chi ha generato l'evento), mai l'app direttamente. Prima
-- era pubblica e chiunque avrebbe potuto mandare email arbitrarie dal
-- dominio verificato.
create or replace function send_email(p_to text, p_subject text, p_html text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_key text;
begin
  select value->>'key' into v_key from settings where key = 'resend_api_key';
  if coalesce(v_key, '') = '' or coalesce(p_to, '') = '' then
    return;
  end if;
  begin
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      headers := jsonb_build_object('Content-Type', 'application/json', 'Authorization', 'Bearer ' || v_key),
      body := jsonb_build_object(
        'from', 'ORE <notifiche@notifiche.fitpointactive.com>',
        'to', jsonb_build_array(p_to),
        'subject', p_subject,
        'html', p_html
      )
    );
  exception when others then
    null;
  end;
end;
$$;
revoke execute on function send_email(text, text, text) from public, anon;

create or replace function notify_owner(p_subject text, p_html text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text;
begin
  select value->>'email' into v_email from settings where key = 'notification_email';
  perform send_email(v_email, p_subject, p_html);
end;
$$;
revoke execute on function notify_owner(text, text) from public, anon;

create or replace function notify_edit_request()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_nome text;
  v_subject text;
  v_html text;
begin
  select nome into v_nome from employees where id = new.employee_id;
  if new.shift_id is not null then
    v_subject := 'ORE: richiesta di modifica turno da ' || coalesce(v_nome, 'un dipendente');
    v_html := '<p><b>' || coalesce(v_nome, 'Un dipendente') || '</b> ha richiesto la modifica di un turno.</p>'
      || '<p>Motivo: ' || coalesce(new.motivo, '') || '</p>';
  else
    v_subject := 'ORE: nuovo turno proposto da ' || coalesce(v_nome, 'un dipendente');
    v_html := '<p><b>' || coalesce(v_nome, 'Un dipendente') || '</b> ha proposto un turno per il '
      || to_char(new.proposed_date, 'DD/MM/YYYY') || ' (' || new.proposed_start_time || '–' || new.proposed_end_time || ').</p>'
      || '<p>Nota: ' || coalesce(new.motivo, '(nessuna)') || '</p>';
  end if;
  perform notify_owner(v_subject, v_html);
  return new;
end;
$$;

drop trigger if exists trg_notify_edit_request on edit_requests;
create trigger trg_notify_edit_request
  after insert on edit_requests
  for each row execute function notify_edit_request();

create or replace function notify_absence_request()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_nome text;
  v_subject text;
  v_html text;
begin
  select nome into v_nome from employees where id = new.employee_id;
  v_subject := 'ORE: richiesta di assenza da ' || coalesce(v_nome, 'un dipendente');
  v_html := '<p><b>' || coalesce(v_nome, 'Un dipendente') || '</b> ha richiesto un''assenza dal '
    || to_char(new.date_from, 'DD/MM/YYYY') || ' al ' || to_char(new.date_to, 'DD/MM/YYYY') || '.</p>'
    || '<p>' || (case when new.intera_giornata then 'Giornata intera' else 'Dalle ' || new.time_from || ' alle ' || new.time_to end) || '</p>'
    || '<p>Motivo: ' || coalesce(new.motivo, '(nessuno)') || '</p>';
  perform notify_owner(v_subject, v_html);
  return new;
end;
$$;

drop trigger if exists trg_notify_absence_request on absence_requests;
create trigger trg_notify_absence_request
  after insert on absence_requests
  for each row execute function notify_absence_request();

-- ---------------------------------------------------------------------
-- Notifica email al dipendente quando il Titolare accetta/rifiuta una
-- sua richiesta (solo se quel dipendente ha un'email impostata; se non
-- ce l'ha, l'esito resta comunque visibile in-app al prossimo PIN).
-- Scatta solo sulla transizione "in_attesa" -> risolta, non ad ogni
-- update (es. mark_*_seen non la fa scattare di nuovo).
-- ---------------------------------------------------------------------
create or replace function notify_employee_edit_request_resolved()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text;
  v_esito text;
  v_subject text;
  v_html text;
begin
  select email into v_email from employees where id = new.employee_id;
  if coalesce(v_email, '') = '' then
    return new;
  end if;
  v_esito := case when new.stato = 'accettata' then 'accettata' else 'rifiutata' end;
  if new.shift_id is not null then
    v_subject := 'ORE: la tua richiesta di modifica turno è stata ' || v_esito;
    v_html := '<p>La tua richiesta di modifica turno è stata <b>' || v_esito || '</b>.</p>';
  else
    v_subject := 'ORE: il turno che hai proposto è stato ' || v_esito;
    v_html := '<p>Il turno che hai proposto per il ' || to_char(new.proposed_date, 'DD/MM/YYYY')
      || ' è stato <b>' || v_esito || '</b>.</p>';
  end if;
  if coalesce(new.risposta, '') != '' then
    v_html := v_html || '<p>Nota del Titolare: ' || new.risposta || '</p>';
  end if;
  perform send_email(v_email, v_subject, v_html);
  return new;
end;
$$;

drop trigger if exists trg_notify_employee_edit_request on edit_requests;
create trigger trg_notify_employee_edit_request
  after update on edit_requests
  for each row
  when (old.stato = 'in_attesa' and new.stato != 'in_attesa')
  execute function notify_employee_edit_request_resolved();

create or replace function notify_employee_absence_request_resolved()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text;
  v_esito text;
  v_subject text;
  v_html text;
begin
  select email into v_email from employees where id = new.employee_id;
  if coalesce(v_email, '') = '' then
    return new;
  end if;
  v_esito := case when new.stato = 'accettata' then 'accettata' else 'rifiutata' end;
  v_subject := 'ORE: la tua richiesta di assenza è stata ' || v_esito;
  v_html := '<p>La tua richiesta di assenza dal ' || to_char(new.date_from, 'DD/MM/YYYY')
    || ' al ' || to_char(new.date_to, 'DD/MM/YYYY') || ' è stata <b>' || v_esito || '</b>.</p>';
  if coalesce(new.risposta, '') != '' then
    v_html := v_html || '<p>Nota del Titolare: ' || new.risposta || '</p>';
  end if;
  perform send_email(v_email, v_subject, v_html);
  return new;
end;
$$;

drop trigger if exists trg_notify_employee_absence_request on absence_requests;
create trigger trg_notify_employee_absence_request
  after update on absence_requests
  for each row
  when (old.stato = 'in_attesa' and new.stato != 'in_attesa')
  execute function notify_employee_absence_request_resolved();

-- ---------------------------------------------------------------------
-- Turni proposti dal Titolare (es. sostituzione): il Titolare propone un
-- turno (data, orario, nota facoltativa) a un dipendente specifico, che
-- deve accettarlo o rifiutarlo (con motivazione) al prossimo accesso col
-- PIN. Accettando, il turno viene creato automaticamente. In entrambi i
-- casi il Titolare riceve un'email con l'esito (se configurata).
-- ---------------------------------------------------------------------
create table if not exists shift_proposals (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references employees(id) on delete cascade,
  date date not null,
  start_time time not null,
  end_time time not null,
  motivo text,
  stato text not null default 'in_attesa' check (stato in ('in_attesa', 'accettata', 'rifiutata')),
  created_at timestamptz not null default now(),
  risolta_at timestamptz,
  risposta text,
  check (end_time > start_time)
);

create index if not exists shift_proposals_employee_idx on shift_proposals (employee_id, stato);

alter table shift_proposals enable row level security;
-- Nessuna policy per anon sulla tabella base: creazione, lettura admin e
-- risposta del dipendente passano solo dalle funzioni RPC qui sotto.

drop function if exists create_shift_proposal(uuid, date, time, time, text);

create or replace function create_shift_proposal(
  p_employee_id uuid,
  p_date date,
  p_start_time time,
  p_end_time time,
  p_motivo text default null,
  p_owner_code text default ''
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  perform assert_owner_code(p_owner_code);
  if p_end_time <= p_start_time then
    raise exception 'L''orario di uscita deve essere dopo quello di entrata';
  end if;
  insert into shift_proposals (employee_id, date, start_time, end_time, motivo)
  values (p_employee_id, p_date, p_start_time, p_end_time, nullif(trim(coalesce(p_motivo, '')), ''))
  returning id into v_id;
  return v_id;
end;
$$;
grant execute on function create_shift_proposal(uuid, date, time, time, text, text) to anon;

drop function if exists get_shift_proposals_admin();

create or replace function get_shift_proposals_admin(p_owner_code text default '')
returns setof shift_proposals
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_owner_code(p_owner_code);
  return query select * from shift_proposals order by created_at desc;
end;
$$;
grant execute on function get_shift_proposals_admin(text) to anon;

drop function if exists get_pending_shift_proposals(uuid);

create or replace function get_pending_shift_proposals(p_employee_id uuid, p_pin text default '')
returns setof shift_proposals
language plpgsql
security definer
set search_path = public
as $$
begin
  perform assert_employee_pin(p_employee_id, p_pin);
  return query
    select * from shift_proposals
      where employee_id = p_employee_id and stato = 'in_attesa'
      order by created_at;
end;
$$;
grant execute on function get_pending_shift_proposals(uuid, text) to anon;

-- Se il dipendente accetta, il turno proposto viene creato subito nella
-- tabella shifts (bloccato come ogni altro turno). Verifica anche che la
-- proposta appartenga davvero al dipendente che risponde (p_employee_id).
drop function if exists respond_shift_proposal(uuid, boolean, text);

create or replace function respond_shift_proposal(
  p_id uuid,
  p_accetta boolean,
  p_risposta text default null,
  p_employee_id uuid default null,
  p_pin text default ''
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee_id uuid;
  v_date date;
  v_start time;
  v_end time;
begin
  perform assert_employee_pin(p_employee_id, p_pin);

  select employee_id, date, start_time, end_time
    into v_employee_id, v_date, v_start, v_end
    from shift_proposals
    where id = p_id and stato = 'in_attesa' and employee_id = p_employee_id
    for update;

  if not found then
    return;
  end if;

  if p_accetta then
    insert into shifts (employee_id, date, start_time, end_time, locked)
    values (v_employee_id, v_date, v_start, v_end, true);
  end if;

  update shift_proposals
    set stato = case when p_accetta then 'accettata' else 'rifiutata' end,
        risolta_at = now(),
        risposta = p_risposta
    where id = p_id;
end;
$$;
grant execute on function respond_shift_proposal(uuid, boolean, text, uuid, text) to anon;

-- Notifica email al dipendente quando il Titolare gli propone un nuovo
-- turno (solo se ha un'email impostata).
create or replace function notify_employee_shift_proposal()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text;
  v_subject text;
  v_html text;
begin
  select email into v_email from employees where id = new.employee_id;
  if coalesce(v_email, '') = '' then
    return new;
  end if;
  v_subject := 'ORE: ti è stato proposto un turno per il ' || to_char(new.date, 'DD/MM/YYYY');
  v_html := '<p>Ti è stato proposto un turno per il ' || to_char(new.date, 'DD/MM/YYYY')
    || ', dalle ' || new.start_time || ' alle ' || new.end_time || '.</p>';
  if coalesce(new.motivo, '') != '' then
    v_html := v_html || '<p>Nota del Titolare: ' || new.motivo || '</p>';
  end if;
  v_html := v_html || '<p>Accedi con il tuo PIN per accettarlo o rifiutarlo.</p>';
  perform send_email(v_email, v_subject, v_html);
  return new;
end;
$$;

drop trigger if exists trg_notify_employee_shift_proposal on shift_proposals;
create trigger trg_notify_employee_shift_proposal
  after insert on shift_proposals
  for each row execute function notify_employee_shift_proposal();

-- Notifica email al Titolare quando il dipendente accetta o rifiuta un
-- turno proposto (con la motivazione, se il dipendente l'ha scritta).
create or replace function notify_owner_shift_proposal_resolved()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_nome text;
  v_esito text;
  v_subject text;
  v_html text;
begin
  select nome into v_nome from employees where id = new.employee_id;
  v_esito := case when new.stato = 'accettata' then 'accettato' else 'rifiutato' end;
  v_subject := 'ORE: ' || coalesce(v_nome, 'un dipendente') || ' ha ' || v_esito || ' il turno proposto';
  v_html := '<p><b>' || coalesce(v_nome, 'Un dipendente') || '</b> ha <b>' || v_esito || '</b> il turno proposto per il '
    || to_char(new.date, 'DD/MM/YYYY') || ' (' || new.start_time || '–' || new.end_time || ').</p>';
  if coalesce(new.risposta, '') != '' then
    v_html := v_html || '<p>Motivazione: ' || new.risposta || '</p>';
  end if;
  perform notify_owner(v_subject, v_html);
  return new;
end;
$$;

drop trigger if exists trg_notify_owner_shift_proposal on shift_proposals;
create trigger trg_notify_owner_shift_proposal
  after update on shift_proposals
  for each row
  when (old.stato = 'in_attesa' and new.stato != 'in_attesa')
  execute function notify_owner_shift_proposal_resolved();

-- ---------------------------------------------------------------------
-- Dati iniziali (eseguire una sola volta; ON CONFLICT evita duplicati)
-- ---------------------------------------------------------------------
insert into settings (key, value) values
  ('owner_code', '{"code": "123456"}')
on conflict (key) do nothing;

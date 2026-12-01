-- ============================================================================
-- Under Wraps · Secret Santa
-- Database setup for Supabase.
--
-- How to use: open your Supabase project, go to SQL Editor, paste this whole
-- file and press Run. It is safe to run again later; existing data is kept.
--
-- How it is locked down: every table lives in a private "santa" schema that
-- the public API cannot reach. The website can only call the santa_* functions
-- at the bottom, and each one checks who is signed in. Nobody can read another
-- person's match through the site, the host included.
--
-- The flow: everyone votes on the budget when they join, the host draws names
-- (which makes the winning budget final), then the group picks a meetup date
-- and each person marks their gift as bought and notes what they spent.
-- ============================================================================

create schema if not exists santa;

-- Remove earlier versions of this app's functions so updates apply cleanly.
-- Tables and everything saved in them are left alone.
do $$
declare
  f record;
begin
  for f in
    select p.oid::regprocedure as sig
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where (n.nspname = 'public' and p.proname like 'santa\_%') or n.nspname = 'santa'
  loop
    execute format('drop function if exists %s', f.sig);
  end loop;
end $$;

-- Used to check a password when someone signs in with their username.
create extension if not exists pgcrypto with schema extensions;

-- ── Tables ──────────────────────────────────────────────────────────────────

create table if not exists santa.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  name        text not null check (char_length(name) between 1 and 40),
  created_at  timestamptz not null default now()
);

-- Each account's unique username: lower-case letters, numbers and underscores.
alter table santa.profiles add column if not exists username text
  check (username is null or username ~ '^[a-z0-9_]{3,20}$');
create unique index if not exists profiles_username on santa.profiles (username);

-- Wrong-password tries by username, kept for 15 minutes to slow down guessing.
create table if not exists santa.login_attempts (
  username  text not null,
  at        timestamptz not null default now()
);
create index if not exists login_attempts_user on santa.login_attempts (username, at);

create table if not exists santa.rooms (
  id               uuid primary key default gen_random_uuid(),
  code             text not null unique,
  name             text not null check (char_length(name) between 1 and 60),
  host_id          uuid not null references auth.users(id) on delete cascade,
  budget_amount    numeric(10,2) check (budget_amount is null or (budget_amount >= 0 and budget_amount <= 100000)),
  budget_currency  text not null default 'USD' check (budget_currency ~ '^[A-Z]{3}$'),
  exchange_date    date,
  note             text not null default '' check (char_length(note) <= 500),
  design           jsonb not null default '{}'::jsonb,
  status           text not null default 'open' check (status in ('open', 'drawn')),
  locked           boolean not null default false,
  drawn_at         timestamptz,
  created_at       timestamptz not null default now()
);

create table if not exists santa.members (
  room_id       uuid not null references santa.rooms(id) on delete cascade,
  user_id       uuid not null references auth.users(id) on delete cascade,
  display_name  text not null check (char_length(display_name) between 1 and 40),
  sticker       text not null default '' check (char_length(sticker) <= 16),
  wishlist      jsonb not null default '[]'::jsonb,
  wish_note     text not null default '' check (char_length(wish_note) <= 500),
  bought        boolean not null default false,
  joined_at     timestamptz not null default now(),
  primary key (room_id, user_id)
);
-- Each person's vote for the room's budget.
alter table santa.members add column if not exists budget_vote numeric(10,2)
  check (budget_vote is null or (budget_vote >= 1 and budget_vote <= 100000));
create unique index if not exists members_room_name on santa.members (room_id, lower(display_name));
create index if not exists members_user on santa.members (user_id);

-- Pairs who should not draw each other (stored once, smaller id first).
create table if not exists santa.exclusions (
  room_id  uuid not null,
  a        uuid not null,
  b        uuid not null,
  primary key (room_id, a, b),
  check (a < b),
  foreign key (room_id, a) references santa.members(room_id, user_id) on delete cascade,
  foreign key (room_id, b) references santa.members(room_id, user_id) on delete cascade
);

-- The draw: who gives to whom.
create table if not exists santa.assignments (
  room_id      uuid not null,
  giver_id     uuid not null,
  receiver_id  uuid not null,
  primary key (room_id, giver_id),
  foreign key (room_id, giver_id)    references santa.members(room_id, user_id) on delete cascade,
  foreign key (room_id, receiver_id) references santa.members(room_id, user_id) on delete cascade
);

-- Each person's private gift plan (ideas and what they have spent).
create table if not exists santa.gift_notes (
  room_id  uuid not null,
  user_id  uuid not null,
  ideas    text not null default '' check (char_length(ideas) <= 1000),
  spent    numeric(10,2) check (spent is null or (spent >= 0 and spent <= 1000000)),
  primary key (room_id, user_id),
  foreign key (room_id, user_id) references santa.members(room_id, user_id) on delete cascade
);

-- Meetup dates people suggest after the draw, and who can make each one.
create table if not exists santa.date_options (
  id           uuid primary key default gen_random_uuid(),
  room_id      uuid not null references santa.rooms(id) on delete cascade,
  day          date not null,
  proposed_by  uuid,
  created_at   timestamptz not null default now(),
  unique (room_id, day)
);

create table if not exists santa.date_votes (
  option_id  uuid not null references santa.date_options(id) on delete cascade,
  room_id    uuid not null,
  user_id    uuid not null,
  primary key (option_id, user_id),
  foreign key (room_id, user_id) references santa.members(room_id, user_id) on delete cascade
);

alter table santa.login_attempts enable row level security;
alter table santa.date_options enable row level security;
alter table santa.date_votes   enable row level security;
alter table santa.profiles    enable row level security;
alter table santa.rooms       enable row level security;
alter table santa.members     enable row level security;
alter table santa.exclusions  enable row level security;
alter table santa.assignments enable row level security;
alter table santa.gift_notes  enable row level security;

revoke all on schema santa from public, anon, authenticated;
revoke all on all tables in schema santa from public, anon, authenticated;

-- ── Internal helpers (not callable from the website) ────────────────────────

create or replace function santa.uid() returns uuid
language plpgsql stable set search_path = '' as $$
declare
  v uuid := auth.uid();
begin
  if v is null then
    raise exception 'Sign in to continue.';
  end if;
  return v;
end $$;

-- One line of text: trimmed, inner whitespace collapsed, cut to a max length.
create or replace function santa.line(p text, p_max int) returns text
language sql immutable set search_path = '' as $$
  select left(btrim(regexp_replace(coalesce(p, ''), '\s+', ' ', 'g')), p_max)
$$;

-- A longer note: trimmed and cut, line breaks kept.
create or replace function santa.para(p text, p_max int) returns text
language sql immutable set search_path = '' as $$
  select left(btrim(coalesce(p, '')), p_max)
$$;

create or replace function santa.norm_username(p text) returns text
language sql immutable set search_path = '' as $$
  select lower(btrim(coalesce(p, '')))
$$;

-- Invite codes: 8 characters, no look-alikes (no 0/O, 1/I/L).
create or replace function santa.new_code() returns text
language plpgsql volatile set search_path = '' as $$
declare
  alphabet constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  raw bytea := decode(replace(gen_random_uuid()::text, '-', ''), 'hex');
  result text := '';
  i int;
begin
  for i in 0..7 loop
    -- skip bytes 6 to 9, which hold the uuid's fixed version bits
    result := result || substr(alphabet, 1 + (get_byte(raw, case when i < 6 then i else i + 4 end) % 31), 1);
  end loop;
  return result;
end $$;

create or replace function santa.norm_code(p text) returns text
language sql immutable set search_path = '' as $$
  select upper(regexp_replace(coalesce(p, ''), '[^A-Za-z0-9]', '', 'g'))
$$;

create or replace function santa.clean_design(p jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select case
    when p is null or jsonb_typeof(p) <> 'object' or length(p::text) > 400 then '{}'::jsonb
    else p
  end
$$;

-- A budget vote must be a sensible amount.
create or replace function santa.clean_vote(p numeric) returns numeric
language plpgsql immutable set search_path = '' as $$
begin
  if p is null then
    raise exception 'Pick a budget to vote for.';
  end if;
  if p < 1 or p > 100000 then
    raise exception 'Enter a budget between 1 and 100,000.';
  end if;
  return round(p, 2);
end $$;

-- The amount with the most votes. A tie goes to the lower amount.
create or replace function santa.budget_leader(p_room uuid) returns numeric
language sql stable set search_path = '' as $$
  select budget_vote
  from santa.members
  where room_id = p_room and budget_vote is not null
  group by budget_vote
  order by count(*) desc, budget_vote asc
  limit 1
$$;

-- Raises unless the signed-in person is in the room. Returns the room row.
create or replace function santa.my_room(p_room uuid, p_host_only boolean default false) returns santa.rooms
language plpgsql stable set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms;
begin
  select r.* into v_room
  from santa.rooms r
  join santa.members m on m.room_id = r.id and m.user_id = v_uid
  where r.id = p_room;
  if not found then
    raise exception 'You are not in this room.';
  end if;
  if p_host_only and v_room.host_id <> v_uid then
    raise exception 'Only the host can do that.';
  end if;
  return v_room;
end $$;

-- ── Functions the website calls ─────────────────────────────────────────────

-- Who am I? Creates the profile from the name given at sign-up if needed.
create or replace function public.santa_me() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_name text;
  v_username text;
  v_want text;
begin
  select name, username into v_name, v_username from santa.profiles where id = v_uid;
  if v_name is null then
    v_name := santa.line(auth.jwt() -> 'user_metadata' ->> 'name', 40);
    if v_name = '' then
      v_name := null;
    else
      insert into santa.profiles (id, name) values (v_uid, v_name)
      on conflict (id) do nothing;
    end if;
  end if;
  -- take the username picked at sign-up, if nobody claimed it in the meantime
  if v_name is not null and v_username is null then
    v_want := santa.norm_username(auth.jwt() -> 'user_metadata' ->> 'username');
    if v_want ~ '^[a-z0-9_]{3,20}$' then
      begin
        update santa.profiles set username = v_want where id = v_uid and username is null;
        v_username := v_want;
      exception when unique_violation then
        v_username := null;
      end;
    end if;
  end if;
  return jsonb_build_object('id', v_uid, 'name', v_name, 'username', v_username);
end $$;

create or replace function public.santa_set_name(p_name text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_name text := santa.line(p_name, 40);
begin
  if v_name = '' then
    raise exception 'Enter your name.';
  end if;
  insert into santa.profiles (id, name) values (v_uid, v_name)
  on conflict (id) do update set name = excluded.name;
  return jsonb_build_object('id', v_uid, 'name', v_name,
                            'username', (select username from santa.profiles where id = v_uid));
end $$;

create or replace function public.santa_set_username(p_username text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_user text := santa.norm_username(p_username);
  v_name text;
begin
  if v_user !~ '^[a-z0-9_]{3,20}$' then
    raise exception 'Usernames are 3 to 20 letters, numbers or underscores.';
  end if;
  begin
    update santa.profiles set username = v_user where id = v_uid returning name into v_name;
  exception when unique_violation then
    raise exception 'That username is taken. Try another.';
  end;
  if v_name is null then
    raise exception 'Add your name first.';
  end if;
  return jsonb_build_object('id', v_uid, 'name', v_name, 'username', v_user);
end $$;

-- Sign-up form: is this username valid and still free? (Callable before signing in.)
create or replace function public.santa_username_free(p_username text) returns boolean
language sql stable security definer set search_path = '' as $$
  select santa.norm_username(p_username) ~ '^[a-z0-9_]{3,20}$'
     and not exists (select 1 from santa.profiles where username = santa.norm_username(p_username))
$$;

-- Sign-in with a username: hands back the account's email only when the
-- password is right, so the site can finish the normal sign-in. A username
-- with 8 wrong tries in 15 minutes is paused. (Callable before signing in.)
create or replace function public.santa_login_email(p_username text, p_password text) returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_user text := santa.norm_username(p_username);
  v_email text;
  v_hash text;
  v_ok boolean := false;
begin
  if v_user !~ '^[a-z0-9_]{3,20}$' or p_password is null or length(p_password) > 200 then
    return null;
  end if;
  select u.email, u.encrypted_password into v_email, v_hash
  from santa.profiles p
  join auth.users u on u.id = p.id
  where p.username = v_user;
  if v_email is null then
    return null;
  end if;
  delete from santa.login_attempts where at < now() - interval '15 minutes';
  if (select count(*) from santa.login_attempts where username = v_user) >= 8 then
    raise exception 'Too many tries for that username. Wait 15 minutes, or sign in with your email.';
  end if;
  begin
    v_ok := coalesce(v_hash, '') <> '' and extensions.crypt(p_password, v_hash) = v_hash;
  exception when others then
    v_ok := false;
  end;
  if not v_ok then
    insert into santa.login_attempts (username) values (v_user);
    return null;
  end if;
  return v_email;
end $$;

create or replace function public.santa_my_rooms() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
begin
  return (
    select coalesce(jsonb_agg(x.j order by x.joined_at desc), '[]'::jsonb)
    from (
      select m.joined_at,
             jsonb_build_object(
               'id', r.id,
               'name', r.name,
               'exchange_date', r.exchange_date,
               'status', r.status,
               'design', r.design,
               'budget_amount', case when r.status = 'drawn' then r.budget_amount else santa.budget_leader(r.id) end,
               'budget_currency', r.budget_currency,
               'is_host', r.host_id = v_uid,
               'member_count', (select count(*) from santa.members mm where mm.room_id = r.id)
             ) as j
      from santa.members m
      join santa.rooms r on r.id = m.room_id
      where m.user_id = v_uid
    ) x
  );
end $$;

create or replace function public.santa_create_room(
  p_name text,
  p_budget_vote numeric default null,
  p_budget_currency text default 'USD',
  p_note text default '',
  p_design jsonb default '{}'::jsonb
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_me text;
  v_name text := santa.line(p_name, 60);
  v_vote numeric;
  v_code text;
  v_id uuid;
begin
  select name into v_me from santa.profiles where id = v_uid;
  if v_me is null then
    raise exception 'Add your name before starting a room.';
  end if;
  if v_name = '' then
    raise exception 'Give the room a name.';
  end if;
  v_vote := santa.clean_vote(p_budget_vote);
  if (select count(*) from santa.rooms where host_id = v_uid) >= 25 then
    raise exception 'You are hosting 25 rooms already. Delete one to start another.';
  end if;
  loop
    v_code := santa.new_code();
    exit when not exists (select 1 from santa.rooms where code = v_code);
  end loop;
  insert into santa.rooms (code, name, host_id, budget_currency, note, design)
  values (v_code, v_name, v_uid,
          coalesce(nullif(upper(btrim(coalesce(p_budget_currency, ''))), ''), 'USD'),
          santa.para(p_note, 500), santa.clean_design(p_design))
  returning id into v_id;
  insert into santa.members (room_id, user_id, display_name, budget_vote) values (v_id, v_uid, v_me, v_vote);
  return jsonb_build_object('id', v_id, 'code', v_code);
end $$;

-- Look up a room by invite code before joining.
create or replace function public.santa_peek_room(p_code text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms;
begin
  select * into v_room from santa.rooms where code = santa.norm_code(p_code);
  if not found then
    raise exception 'No room matches that code. Check it and try again.';
  end if;
  return jsonb_build_object(
    'id', v_room.id,
    'name', v_room.name,
    'host_name', (select display_name from santa.members where room_id = v_room.id and user_id = v_room.host_id),
    'member_count', (select count(*) from santa.members where room_id = v_room.id),
    'budget_currency', v_room.budget_currency,
    'design', v_room.design,
    'status', v_room.status,
    'locked', v_room.locked,
    'is_member', exists (select 1 from santa.members where room_id = v_room.id and user_id = v_uid)
  );
end $$;

create or replace function public.santa_join_room(p_code text, p_display_name text default null, p_budget_vote numeric default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms;
  v_name text := santa.line(p_display_name, 40);
  v_vote numeric;
begin
  select * into v_room from santa.rooms where code = santa.norm_code(p_code) for update;
  if not found then
    raise exception 'No room matches that code. Check it and try again.';
  end if;
  if exists (select 1 from santa.members where room_id = v_room.id and user_id = v_uid) then
    return jsonb_build_object('id', v_room.id);
  end if;
  if v_room.status = 'drawn' then
    raise exception 'Names are already drawn in this room. Ask the host to redo the draw so you can join.';
  end if;
  if v_room.locked then
    raise exception 'This room is locked. Ask the host to unlock it.';
  end if;
  if (select count(*) from santa.members where room_id = v_room.id) >= 60 then
    raise exception 'This room is full.';
  end if;
  if v_name = '' then
    select name into v_name from santa.profiles where id = v_uid;
  end if;
  if v_name is null or v_name = '' then
    raise exception 'Enter the name your friends will see.';
  end if;
  v_vote := santa.clean_vote(p_budget_vote);
  begin
    insert into santa.members (room_id, user_id, display_name, budget_vote) values (v_room.id, v_uid, v_name, v_vote);
  exception when unique_violation then
    raise exception 'Someone in this room is already called %. Pick a different name.', v_name;
  end;
  return jsonb_build_object('id', v_room.id);
end $$;

-- Everything one person is allowed to see about a room.
create or replace function public.santa_room_state(p_room uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms := santa.my_room(p_room);
  v_is_host boolean := v_room.host_id = v_uid;
begin
  return jsonb_build_object(
    'room', jsonb_build_object(
      'id', v_room.id, 'code', v_room.code, 'name', v_room.name, 'host_id', v_room.host_id,
      -- before the draw this is the amount in the lead; the draw makes it final
      'budget_amount', case when v_room.status = 'drawn' then v_room.budget_amount else santa.budget_leader(p_room) end,
      'budget_final', v_room.status = 'drawn',
      'budget_currency', v_room.budget_currency,
      'exchange_date', v_room.exchange_date, 'note', v_room.note, 'design', v_room.design,
      'status', v_room.status, 'locked', v_room.locked, 'drawn_at', v_room.drawn_at
    ),
    'me', (
      select jsonb_build_object(
        'user_id', m.user_id, 'is_host', v_is_host, 'display_name', m.display_name,
        'sticker', m.sticker, 'wishlist', m.wishlist, 'wish_note', m.wish_note, 'bought', m.bought,
        'budget_vote', m.budget_vote
      )
      from santa.members m where m.room_id = p_room and m.user_id = v_uid
    ),
    'members', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'user_id', m.user_id,
        'display_name', m.display_name,
        'username', (select p.username from santa.profiles p where p.id = m.user_id),
        'sticker', m.sticker,
        'is_host', m.user_id = v_room.host_id,
        'is_me', m.user_id = v_uid,
        'has_wishlist', (jsonb_array_length(m.wishlist) > 0 or m.wish_note <> ''),
        'bought', m.bought
      ) order by m.joined_at, m.user_id), '[]'::jsonb)
      from santa.members m where m.room_id = p_room
    ),
    -- vote counts only: who voted for what stays out of it
    'budget_votes', (
      select coalesce(jsonb_agg(jsonb_build_object('amount', t.budget_vote, 'votes', t.n) order by t.budget_vote), '[]'::jsonb)
      from (
        select budget_vote, count(*) as n
        from santa.members
        where room_id = p_room and budget_vote is not null
        group by budget_vote
      ) t
    ),
    'dates', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', d.id,
        'day', d.day,
        'votes', (select count(*) from santa.date_votes v where v.option_id = d.id),
        'mine', exists (select 1 from santa.date_votes v where v.option_id = d.id and v.user_id = v_uid),
        'can_remove', (v_is_host or d.proposed_by = v_uid)
      ) order by d.day), '[]'::jsonb)
      from santa.date_options d where d.room_id = p_room
    ),
    'exclusions', case when v_is_host then (
      select coalesce(jsonb_agg(jsonb_build_array(x.a, x.b)), '[]'::jsonb)
      from santa.exclusions x where x.room_id = p_room
    ) else '[]'::jsonb end,
    'assignment', (
      select jsonb_build_object(
        'user_id', r.user_id, 'display_name', r.display_name, 'sticker', r.sticker,
        'wishlist', r.wishlist, 'wish_note', r.wish_note
      )
      from santa.assignments a
      join santa.members r on r.room_id = a.room_id and r.user_id = a.receiver_id
      where a.room_id = p_room and a.giver_id = v_uid
    ),
    'gift', coalesce((
      select jsonb_build_object('ideas', g.ideas, 'spent', g.spent)
      from santa.gift_notes g where g.room_id = p_room and g.user_id = v_uid
    ), jsonb_build_object('ideas', '', 'spent', null))
  );
end $$;

-- Change my budget vote. Open until names are drawn.
create or replace function public.santa_set_budget_vote(p_room uuid, p_amount numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms := santa.my_room(p_room);
begin
  if v_room.status = 'drawn' then
    raise exception 'Names are drawn, so the budget is final.';
  end if;
  update santa.members set budget_vote = santa.clean_vote(p_amount)
  where room_id = p_room and user_id = v_uid;
  return jsonb_build_object('ok', true);
end $$;

-- After the draw: suggest a meetup date (the person suggesting it is counted in).
create or replace function public.santa_suggest_date(p_room uuid, p_day date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms := santa.my_room(p_room);
  v_id uuid;
begin
  if v_room.status <> 'drawn' then
    raise exception 'You can pick a meetup date once names are drawn.';
  end if;
  if p_day is null then
    raise exception 'Pick a date.';
  end if;
  if p_day < current_date - 1 then
    raise exception 'Pick a date that has not passed.';
  end if;
  if p_day > current_date + 730 then
    raise exception 'Pick a date within the next two years.';
  end if;
  select id into v_id from santa.date_options where room_id = p_room and day = p_day;
  if v_id is null then
    if (select count(*) from santa.date_options where room_id = p_room) >= 10 then
      raise exception 'There are 10 dates on the list already. Remove one to suggest another.';
    end if;
    insert into santa.date_options (room_id, day, proposed_by) values (p_room, p_day, v_uid)
    returning id into v_id;
  end if;
  insert into santa.date_votes (option_id, room_id, user_id) values (v_id, p_room, v_uid)
  on conflict do nothing;
  return jsonb_build_object('id', v_id);
end $$;

-- Say whether I can make a suggested date.
create or replace function public.santa_vote_date(p_room uuid, p_option uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms := santa.my_room(p_room);
begin
  if not exists (select 1 from santa.date_options where id = p_option and room_id = p_room) then
    raise exception 'That date is no longer on the list.';
  end if;
  if coalesce(p_on, false) then
    insert into santa.date_votes (option_id, room_id, user_id) values (p_option, p_room, v_uid)
    on conflict do nothing;
  else
    delete from santa.date_votes where option_id = p_option and user_id = v_uid;
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Take a suggested date off the list (the host, or whoever suggested it).
create or replace function public.santa_remove_date(p_room uuid, p_option uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms := santa.my_room(p_room);
begin
  delete from santa.date_options
  where id = p_option and room_id = p_room and (v_room.host_id = v_uid or proposed_by = v_uid);
  if not found then
    raise exception 'Only the host or the person who suggested a date can remove it.';
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- The host locks in the meetup date (or clears it to reopen the vote).
create or replace function public.santa_set_meetup(p_room uuid, p_day date default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_room santa.rooms := santa.my_room(p_room, true);
begin
  if v_room.status <> 'drawn' then
    raise exception 'You can pick a meetup date once names are drawn.';
  end if;
  update santa.rooms set exchange_date = p_day where id = p_room;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.santa_save_wishlist(p_room uuid, p_items jsonb, p_note text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms := santa.my_room(p_room);
  v_items jsonb;
begin
  select coalesce(jsonb_agg(to_jsonb(t.v) order by t.ord), '[]'::jsonb) into v_items
  from (
    select santa.line(e.value #>> '{}', 140) as v, e.ord
    from jsonb_array_elements(case when jsonb_typeof(p_items) = 'array' then p_items else '[]'::jsonb end)
         with ordinality as e(value, ord)
    where jsonb_typeof(e.value) = 'string'
    order by e.ord
    limit 12
  ) t
  where t.v <> '';
  update santa.members set wishlist = v_items, wish_note = santa.para(p_note, 500)
  where room_id = p_room and user_id = v_uid;
  return jsonb_build_object('ok', true);
end $$;

-- Wishlists are open to the whole room: anyone in it can look at anyone's list.
create or replace function public.santa_wishlist(p_room uuid, p_user uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_room santa.rooms := santa.my_room(p_room);
  v_out jsonb;
begin
  select jsonb_build_object(
    'user_id', m.user_id, 'display_name', m.display_name, 'sticker', m.sticker,
    'wishlist', m.wishlist, 'wish_note', m.wish_note
  ) into v_out
  from santa.members m where m.room_id = p_room and m.user_id = p_user;
  if v_out is null then
    raise exception 'That person is no longer in this room.';
  end if;
  return v_out;
end $$;

-- Change how I appear in one room.
create or replace function public.santa_update_my_tag(p_room uuid, p_display_name text, p_sticker text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms := santa.my_room(p_room);
  v_name text := santa.line(p_display_name, 40);
begin
  if v_name = '' then
    raise exception 'Enter the name your friends will see.';
  end if;
  begin
    update santa.members set display_name = v_name, sticker = left(coalesce(p_sticker, ''), 16)
    where room_id = p_room and user_id = v_uid;
  exception when unique_violation then
    raise exception 'Someone in this room is already called %. Pick a different name.', v_name;
  end;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.santa_set_bought(p_room uuid, p_bought boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms := santa.my_room(p_room);
begin
  if v_room.status <> 'drawn' then
    raise exception 'Names have not been drawn yet.';
  end if;
  update santa.members set bought = coalesce(p_bought, false) where room_id = p_room and user_id = v_uid;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.santa_save_gift_note(p_room uuid, p_ideas text default '', p_spent numeric default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms := santa.my_room(p_room);
begin
  if p_spent is not null and (p_spent < 0 or p_spent > 1000000) then
    raise exception 'Enter what you have spent as a number.';
  end if;
  insert into santa.gift_notes (room_id, user_id, ideas, spent)
  values (p_room, v_uid, santa.para(p_ideas, 1000), p_spent)
  on conflict (room_id, user_id) do update set ideas = excluded.ideas, spent = excluded.spent;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.santa_update_room(
  p_room uuid,
  p_name text,
  p_budget_currency text default null,
  p_note text default '',
  p_design jsonb default '{}'::jsonb
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_room santa.rooms := santa.my_room(p_room, true);
  v_name text := santa.line(p_name, 60);
  v_cur text := nullif(upper(btrim(coalesce(p_budget_currency, ''))), '');
begin
  if v_name = '' then
    raise exception 'Give the room a name.';
  end if;
  update santa.rooms set
    name = v_name,
    -- the currency is part of the vote, so it is fixed once names are drawn
    budget_currency = case when status = 'open' and v_cur is not null then v_cur else budget_currency end,
    note = santa.para(p_note, 500),
    design = santa.clean_design(p_design)
  where id = p_room;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.santa_set_locked(p_room uuid, p_locked boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_room santa.rooms := santa.my_room(p_room, true);
begin
  update santa.rooms set locked = coalesce(p_locked, false) where id = p_room;
  return jsonb_build_object('ok', true);
end $$;

-- Add or remove a "these two should not draw each other" rule.
create or replace function public.santa_set_exclusion(p_room uuid, p_a uuid, p_b uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_room santa.rooms := santa.my_room(p_room, true);
  v_a uuid := least(p_a, p_b);
  v_b uuid := greatest(p_a, p_b);
begin
  if v_room.status = 'drawn' then
    raise exception 'Names are already drawn. Redo the draw to change the rules.';
  end if;
  if p_a is null or p_b is null or p_a = p_b then
    raise exception 'Pick two different people.';
  end if;
  if coalesce(p_on, false) then
    if (select count(*) from santa.members where room_id = p_room and user_id in (v_a, v_b)) <> 2 then
      raise exception 'Both people need to be in the room.';
    end if;
    insert into santa.exclusions (room_id, a, b) values (p_room, v_a, v_b)
    on conflict do nothing;
  else
    delete from santa.exclusions where room_id = p_room and a = v_a and b = v_b;
  end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.santa_remove_member(p_room uuid, p_user uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_room santa.rooms := santa.my_room(p_room, true);
begin
  if p_user = v_room.host_id then
    raise exception 'The host cannot be removed. Delete the room instead.';
  end if;
  if v_room.status = 'drawn' then
    raise exception 'Names are already drawn. Redo the draw before removing someone.';
  end if;
  delete from santa.members where room_id = p_room and user_id = p_user;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.santa_leave_room(p_room uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms := santa.my_room(p_room);
begin
  if v_room.host_id = v_uid then
    raise exception 'You are the host. Delete the room instead of leaving it.';
  end if;
  if v_room.status = 'drawn' then
    raise exception 'Names are already drawn. Ask the host to redo the draw before you leave.';
  end if;
  delete from santa.members where room_id = p_room and user_id = v_uid;
  return jsonb_build_object('ok', true);
end $$;

-- The randomizer. Runs on the server, so no phone or browser ever holds the
-- full list. It first tries for one big loop (nobody draws themselves and no
-- two people draw each other), then falls back to any valid match-up.
create or replace function public.santa_draw_names(p_room uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := santa.uid();
  v_room santa.rooms;
  ids uuid[];
  perm uuid[];
  n int;
  attempt int := 0;
  ok boolean;
begin
  select * into v_room from santa.rooms where id = p_room for update;
  if not found or v_room.host_id <> v_uid then
    raise exception 'Only the host can draw names.';
  end if;
  if v_room.status = 'drawn' then
    raise exception 'Names are already drawn.';
  end if;
  select array_agg(user_id order by user_id) into ids from santa.members where room_id = p_room;
  n := coalesce(array_length(ids, 1), 0);
  if n < 3 then
    raise exception 'You need at least 3 people to draw names.';
  end if;

  delete from santa.assignments where room_id = p_room;

  loop
    attempt := attempt + 1;
    -- gen_random_uuid() draws from the database's secure random source
    select array_agg(u order by gen_random_uuid()) into perm from unnest(ids) as u;

    if attempt <= 3000 then
      -- one big loop: perm[1] gives to perm[2], ... perm[n] gives to perm[1]
      select not exists (
        select 1
        from generate_series(1, n) g
        join santa.exclusions x on x.room_id = p_room
         and x.a = least(perm[g], perm[g % n + 1])
         and x.b = greatest(perm[g], perm[g % n + 1])
      ) into ok;
      if ok then
        insert into santa.assignments (room_id, giver_id, receiver_id)
        select p_room, perm[g], perm[g % n + 1] from generate_series(1, n) g;
        exit;
      end if;
    elsif attempt <= 9000 then
      -- any valid match-up: ids[g] gives to perm[g]
      select not exists (select 1 from generate_series(1, n) g where ids[g] = perm[g])
         and not exists (
           select 1
           from generate_series(1, n) g
           join santa.exclusions x on x.room_id = p_room
            and x.a = least(ids[g], perm[g])
            and x.b = greatest(ids[g], perm[g])
         ) into ok;
      if ok then
        insert into santa.assignments (room_id, giver_id, receiver_id)
        select p_room, ids[g], perm[g] from generate_series(1, n) g;
        exit;
      end if;
    else
      raise exception 'Those rules leave no way to match everyone. Remove one of the "should not draw" pairs and try again.';
    end if;
  end loop;

  -- the vote closes here: the amount in the lead becomes the room's budget
  update santa.rooms
  set status = 'drawn', drawn_at = now(), budget_amount = santa.budget_leader(p_room)
  where id = p_room;
  return jsonb_build_object('ok', true, 'people', n);
end $$;

create or replace function public.santa_redo_draw(p_room uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_room santa.rooms := santa.my_room(p_room, true);
begin
  delete from santa.assignments where room_id = p_room;
  delete from santa.gift_notes where room_id = p_room;
  update santa.members set bought = false where room_id = p_room;
  update santa.rooms set status = 'open', drawn_at = null, budget_amount = null where id = p_room;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.santa_delete_room(p_room uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_room santa.rooms := santa.my_room(p_room, true);
begin
  delete from santa.rooms where id = p_room;
  return jsonb_build_object('ok', true);
end $$;

-- ── Who may call what: signed-in people only ────────────────────────────────

do $$
declare
  f record;
begin
  for f in
    select p.oid::regprocedure as sig
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname like 'santa\_%'
  loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
  for f in
    select p.oid::regprocedure as sig
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'santa'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end $$;

-- The two functions the sign-up and sign-in forms need before anyone is signed in.
grant execute on function public.santa_username_free(text) to anon;
grant execute on function public.santa_login_email(text, text) to anon;

-- Tell the API to pick up the new functions right away.
notify pgrst, 'reload schema';

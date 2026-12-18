-- Who's Who: guess the colleague from their questionnaire answers.
-- Private schema; the page only talks to the public SECURITY DEFINER functions below.
-- Admin functions reuse the Pointless master key (pointless.check_master).

create schema if not exists whoswho;
revoke all on schema whoswho from public, anon, authenticated;

create table whoswho.games (
  id          uuid primary key default gen_random_uuid(),
  code        text not null unique,
  title       text not null,
  status      text not null default 'collecting' check (status in ('collecting','playing','finished')),
  start_date  date,
  created_at  timestamptz not null default now()
);

create table whoswho.questions (
  id          uuid primary key default gen_random_uuid(),
  game_id     uuid not null references whoswho.games(id) on delete cascade,
  ord         int  not null,
  prompt      text not null,               -- what the questionnaire asks
  label       text not null,               -- the short title on the clue card
  cost        int  not null default 5 check (cost between 0 and 100),
  is_starter  boolean not null default false -- the free opening clue
);
create index on whoswho.questions (game_id, ord);

create table whoswho.colleagues (
  id           uuid primary key default gen_random_uuid(),
  game_id      uuid not null references whoswho.games(id) on delete cascade,
  device_token text,
  name         text not null,
  answers      jsonb not null default '{}'::jsonb,  -- { question_id: text }
  puzzle_no    int,
  release_on   date,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  unique (game_id, device_token)
);
create unique index on whoswho.colleagues (game_id, lower(name));
create unique index on whoswho.colleagues (game_id, puzzle_no);

create table whoswho.plays (
  id            uuid primary key default gen_random_uuid(),
  colleague_id  uuid not null references whoswho.colleagues(id) on delete cascade,
  device_token  text not null,
  player_name   text,
  revealed      uuid[] not null default '{}',
  wrong         uuid[] not null default '{}',
  result        text check (result in ('solved','gave_up','out_of_guesses')),
  score         int,
  started_at    timestamptz not null default now(),
  finished_at   timestamptz,
  unique (colleague_id, device_token)
);

alter table whoswho.games      enable row level security;
alter table whoswho.questions  enable row level security;
alter table whoswho.colleagues enable row level security;
alter table whoswho.plays      enable row level security;

-- ------------------------------------------------------------------ helpers

create or replace function whoswho.today() returns date
language sql stable set search_path = '' as
$$ select (now() at time zone 'Europe/Dublin')::date $$;

create or replace function whoswho.game_by_code(p_code text) returns whoswho.games
language sql stable set search_path = '' as
$$ select g from whoswho.games g where g.code = upper(trim(coalesce(p_code,''))) $$;

-- Score as it stands: 100 less revealed clue costs, 2 per wrong guess; 0 if not solved once finished.
create or replace function whoswho.live_score(p whoswho.plays) returns int
language sql stable set search_path = '' as
$$
  select greatest(0, 100
    - coalesce((select sum(q.cost) from whoswho.questions q where q.id = any(p.revealed)), 0)
    - 2 * coalesce(array_length(p.wrong, 1), 0))::int
$$;

create or replace function whoswho.questions_json(p_game uuid) returns jsonb
language sql stable set search_path = '' as
$$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', q.id, 'prompt', q.prompt, 'label', q.label, 'cost', q.cost, 'is_starter', q.is_starter)
         order by q.is_starter desc, q.ord), '[]'::jsonb)
    from whoswho.questions q where q.game_id = p_game
$$;

create or replace function whoswho.new_code() returns text
language plpgsql volatile set search_path = '' as
$$
declare v text; alphabet text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
begin
  loop
    v := '';
    for i in 1..5 loop
      v := v || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1);
    end loop;
    exit when not exists (select 1 from whoswho.games where code = v);
  end loop;
  return v;
end $$;

-- ------------------------------------------------------------------ player functions

create or replace function public.whoswho_get_game(p_code text, p_device_token text default null, p_player_name text default null)
returns jsonb language plpgsql stable security definer set search_path = '' as
$$
declare g whoswho.games; v_me jsonb; v_names jsonb; v_puzzles jsonb;
begin
  g := whoswho.game_by_code(p_code);
  if g.id is null then return jsonb_build_object('ok', false, 'error', 'no_such_game'); end if;

  select jsonb_build_object('id', c.id, 'name', c.name, 'answers', c.answers, 'puzzle_no', c.puzzle_no)
    into v_me
    from whoswho.colleagues c
   where c.game_id = g.id and c.device_token = p_device_token and p_device_token is not null;

  if g.status <> 'collecting' then
    select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name) order by lower(c.name)), '[]'::jsonb)
      into v_names from whoswho.colleagues c where c.game_id = g.id;

    select coalesce(jsonb_agg(jsonb_build_object(
             'no', c.puzzle_no,
             'release_on', c.release_on,
             'open', c.release_on <= whoswho.today() or g.status = 'finished',
             'mine', (c.device_token = p_device_token and p_device_token is not null)
                     or lower(c.name) = lower(trim(coalesce(p_player_name, ''))),
             'result', p.result,
             'score', p.score,
             'started', p.id is not null)
           order by c.puzzle_no), '[]'::jsonb)
      into v_puzzles
      from whoswho.colleagues c
      left join whoswho.plays p on p.colleague_id = c.id and p.device_token = p_device_token
     where c.game_id = g.id and c.puzzle_no is not null;
  end if;

  return jsonb_build_object(
    'ok', true, 'code', g.code, 'title', g.title, 'status', g.status, 'today', whoswho.today(),
    'questions', whoswho.questions_json(g.id),
    'responses', (select count(*) from whoswho.colleagues c where c.game_id = g.id),
    'me', v_me, 'names', coalesce(v_names, '[]'::jsonb), 'puzzles', coalesce(v_puzzles, '[]'::jsonb));
end $$;

create or replace function public.whoswho_submit_profile(p_code text, p_device_token text, p_name text, p_answers jsonb)
returns jsonb language plpgsql security definer set search_path = '' as
$$
declare g whoswho.games; v_name text := trim(coalesce(p_name, '')); v_clean jsonb := '{}'::jsonb; q record; v_a text;
begin
  g := whoswho.game_by_code(p_code);
  if g.id is null then return jsonb_build_object('ok', false, 'error', 'no_such_game'); end if;
  if g.status <> 'collecting' then return jsonb_build_object('ok', false, 'error', 'closed'); end if;
  if p_device_token is null or length(p_device_token) < 8 then return jsonb_build_object('ok', false, 'error', 'bad_token'); end if;
  if length(v_name) < 2 or length(v_name) > 60 then return jsonb_build_object('ok', false, 'error', 'bad_name'); end if;

  for q in select id from whoswho.questions where game_id = g.id loop
    v_a := left(trim(coalesce(p_answers ->> q.id::text, '')), 200);
    if v_a = '' then return jsonb_build_object('ok', false, 'error', 'missing_answer'); end if;
    v_clean := v_clean || jsonb_build_object(q.id::text, v_a);
  end loop;

  if exists (select 1 from whoswho.colleagues c
              where c.game_id = g.id and lower(c.name) = lower(v_name)
                and c.device_token is distinct from p_device_token) then
    return jsonb_build_object('ok', false, 'error', 'name_taken');
  end if;

  insert into whoswho.colleagues (game_id, device_token, name, answers)
  values (g.id, p_device_token, v_name, v_clean)
  on conflict (game_id, device_token)
  do update set name = excluded.name, answers = excluded.answers, updated_at = now();

  return jsonb_build_object('ok', true);
end $$;

-- Internal: fetch a playable puzzle or explain why not.
create or replace function whoswho.puzzle(p_code text, p_no int, out g whoswho.games, out c whoswho.colleagues, out err text)
language plpgsql stable set search_path = '' as
$$
begin
  g := whoswho.game_by_code(p_code);
  if g.id is null then err := 'no_such_game'; return; end if;
  if g.status = 'collecting' then err := 'not_started'; return; end if;
  select * into c from whoswho.colleagues x where x.game_id = g.id and x.puzzle_no = p_no;
  if c.id is null then err := 'no_such_puzzle'; return; end if;
  if c.release_on > whoswho.today() and g.status <> 'finished' then err := 'not_released'; end if;
end $$;

create or replace function whoswho.state_json(g whoswho.games, c whoswho.colleagues, p whoswho.plays)
returns jsonb language plpgsql stable set search_path = '' as
$$
declare v_done boolean := p.result is not null; v_cards jsonb; v_starter jsonb; v_wrong jsonb;
begin
  select jsonb_build_object('label', q.label, 'answer', c.answers ->> q.id::text)
    into v_starter from whoswho.questions q where q.game_id = g.id and q.is_starter limit 1;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', q.id, 'label', q.label, 'cost', q.cost,
           'revealed', q.id = any(coalesce(p.revealed, '{}')),
           'answer', case when v_done or q.id = any(coalesce(p.revealed, '{}')) then c.answers ->> q.id::text end)
         order by q.ord), '[]'::jsonb)
    into v_cards from whoswho.questions q where q.game_id = g.id and not q.is_starter;

  select coalesce(jsonb_agg(x.name order by array_position(p.wrong, x.id)), '[]'::jsonb)
    into v_wrong from whoswho.colleagues x where x.id = any(coalesce(p.wrong, '{}'));

  return jsonb_build_object(
    'ok', true, 'no', c.puzzle_no, 'title', g.title,
    'starter', v_starter, 'cards', v_cards, 'wrong', v_wrong,
    'points', case when p.id is null then 100 when v_done then p.score else whoswho.live_score(p) end,
    'guesses_left', 5 - coalesce(array_length(p.wrong, 1), 0) - case when p.result = 'solved' then 1 else 0 end,
    'result', p.result,
    'answer', case when v_done then c.name end,
    'played', (select count(*) from whoswho.plays y where y.colleague_id = c.id and y.result is not null),
    'solved', (select count(*) from whoswho.plays y where y.colleague_id = c.id and y.result = 'solved'));
end $$;

create or replace function public.whoswho_puzzle_state(p_code text, p_no int, p_device_token text, p_player_name text default null)
returns jsonb language plpgsql stable security definer set search_path = '' as
$$
declare r record; p whoswho.plays;
begin
  select * into r from whoswho.puzzle(p_code, p_no);
  if r.err is not null then return jsonb_build_object('ok', false, 'error', r.err); end if;
  if (r.c).device_token = p_device_token or lower((r.c).name) = lower(trim(coalesce(p_player_name, ''))) then
    return jsonb_build_object('ok', false, 'error', 'its_you');
  end if;
  select * into p from whoswho.plays where colleague_id = (r.c).id and device_token = p_device_token;
  return whoswho.state_json(r.g, r.c, p);
end $$;

-- p_action: 'reveal' (p_target = question id), 'guess' (p_target = colleague id), 'give_up'
create or replace function public.whoswho_act(p_code text, p_no int, p_device_token text, p_player_name text,
                                              p_action text, p_target uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as
$$
declare r record; p whoswho.plays; v_correct boolean;
begin
  if p_device_token is null or length(p_device_token) < 8 then return jsonb_build_object('ok', false, 'error', 'bad_token'); end if;
  select * into r from whoswho.puzzle(p_code, p_no);
  if r.err is not null then return jsonb_build_object('ok', false, 'error', r.err); end if;
  if (r.c).device_token = p_device_token
     or lower(trim(coalesce(p_player_name, ''))) = lower((r.c).name) then
    return jsonb_build_object('ok', false, 'error', 'its_you');
  end if;

  insert into whoswho.plays (colleague_id, device_token, player_name)
  values ((r.c).id, p_device_token, nullif(left(trim(coalesce(p_player_name, '')), 60), ''))
  on conflict (colleague_id, device_token) do update
     set player_name = coalesce(excluded.player_name, whoswho.plays.player_name)
  returning * into p;

  if p.result is not null then return whoswho.state_json(r.g, r.c, p); end if;

  if p_action = 'reveal' then
    if not exists (select 1 from whoswho.questions q where q.id = p_target and q.game_id = (r.g).id and not q.is_starter) then
      return jsonb_build_object('ok', false, 'error', 'bad_card');
    end if;
    if not p_target = any(p.revealed) then
      update whoswho.plays set revealed = revealed || p_target where id = p.id returning * into p;
    end if;

  elsif p_action = 'guess' then
    if not exists (select 1 from whoswho.colleagues x where x.id = p_target and x.game_id = (r.g).id) then
      return jsonb_build_object('ok', false, 'error', 'bad_guess');
    end if;
    v_correct := p_target = (r.c).id;
    if v_correct then
      update whoswho.plays set result = 'solved', score = whoswho.live_score(p), finished_at = now()
       where id = p.id returning * into p;
    elsif not p_target = any(p.wrong) then
      update whoswho.plays set wrong = wrong || p_target where id = p.id returning * into p;
      if array_length(p.wrong, 1) >= 5 then
        update whoswho.plays set result = 'out_of_guesses', score = 0, finished_at = now()
         where id = p.id returning * into p;
      end if;
    end if;

  elsif p_action = 'give_up' then
    update whoswho.plays set result = 'gave_up', score = 0, finished_at = now() where id = p.id returning * into p;

  elsif p_action <> 'start' then
    return jsonb_build_object('ok', false, 'error', 'bad_action');
  end if;

  return whoswho.state_json(r.g, r.c, p) || jsonb_build_object('correct', v_correct);
end $$;

create or replace function public.whoswho_leaderboard(p_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as
$$
declare g whoswho.games; v_rows jsonb;
begin
  g := whoswho.game_by_code(p_code);
  if g.id is null then return jsonb_build_object('ok', false, 'error', 'no_such_game'); end if;
  select coalesce(jsonb_agg(to_jsonb(x) order by x.total desc, x.played desc, x.name), '[]'::jsonb) into v_rows
    from (
      select coalesce((array_agg(p.player_name order by p.finished_at desc)
                         filter (where p.player_name is not null))[1], 'Anonymous') as name,
             sum(p.score)::int as total,
             count(*)::int as played,
             count(*) filter (where p.result = 'solved')::int as solved
        from whoswho.plays p
        join whoswho.colleagues c on c.id = p.colleague_id
       where c.game_id = g.id and p.result is not null
       group by p.device_token
    ) x;
  return jsonb_build_object('ok', true, 'title', g.title, 'rows', v_rows);
end $$;

-- ------------------------------------------------------------------ admin functions

create or replace function public.whoswho_admin_dashboard(p_master_key text)
returns jsonb language plpgsql stable security definer set search_path = '' as
$$
begin
  perform pointless.check_master(p_master_key);
  return jsonb_build_object('ok', true, 'games', coalesce((
    select jsonb_agg(jsonb_build_object('code', g.code, 'title', g.title, 'status', g.status, 'start_date', g.start_date,
             'responses', (select count(*) from whoswho.colleagues c where c.game_id = g.id))
           order by g.created_at desc)
      from whoswho.games g), '[]'::jsonb));
end $$;

create or replace function public.whoswho_admin_create_game(p_master_key text, p_title text)
returns jsonb language plpgsql security definer set search_path = '' as
$$
declare v_id uuid; v_code text;
begin
  perform pointless.check_master(p_master_key);
  v_code := whoswho.new_code();
  insert into whoswho.games (code, title) values (v_code, coalesce(nullif(trim(p_title), ''), 'Who''s Who'))
  returning id into v_id;

  insert into whoswho.questions (game_id, ord, prompt, label, cost, is_starter) values
    (v_id, 0,  'Tea, coffee or something else? How do you take it?', 'Drink order',          0, true),
    (v_id, 1,  'Where did you grow up?',                              'Grew up in',          20, false),
    (v_id, 2,  'What was your first ever job?',                       'First job',           15, false),
    (v_id, 3,  'What is a hidden talent or unusual hobby of yours?',  'Hidden talent',       10, false),
    (v_id, 4,  'What is your favourite film?',                        'Favourite film',      15, false),
    (v_id, 5,  'Where would your dream holiday be?',                  'Dream holiday',       10, false),
    (v_id, 6,  'Which famous person would you most like to have dinner with?', 'Dinner guest', 5, false),
    (v_id, 7,  'What is your go-to karaoke song?',                    'Karaoke song',         5, false),
    (v_id, 8,  'What is your favourite meal?',                        'Favourite meal',       5, false),
    (v_id, 9,  'What is one New Year''s resolution for 2027?',        'Resolution',           5, false);

  return jsonb_build_object('ok', true, 'code', v_code);
end $$;

create or replace function public.whoswho_admin_game(p_master_key text, p_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as
$$
declare g whoswho.games;
begin
  perform pointless.check_master(p_master_key);
  g := whoswho.game_by_code(p_code);
  if g.id is null then return jsonb_build_object('ok', false, 'error', 'no_such_game'); end if;
  return jsonb_build_object('ok', true, 'code', g.code, 'title', g.title, 'status', g.status,
    'start_date', g.start_date, 'today', whoswho.today(),
    'questions', whoswho.questions_json(g.id),
    'colleagues', coalesce((select jsonb_agg(jsonb_build_object(
        'id', c.id, 'name', c.name, 'answers', c.answers, 'puzzle_no', c.puzzle_no, 'release_on', c.release_on,
        'updated_at', c.updated_at,
        'played', (select count(*) from whoswho.plays p where p.colleague_id = c.id and p.result is not null),
        'solved', (select count(*) from whoswho.plays p where p.colleague_id = c.id and p.result = 'solved'),
        'avg', (select round(avg(p.score)) from whoswho.plays p where p.colleague_id = c.id and p.result is not null))
      order by c.puzzle_no nulls last, lower(c.name))
      from whoswho.colleagues c where c.game_id = g.id), '[]'::jsonb));
end $$;

-- p_questions: [{id?, prompt, label, cost, is_starter}] in display order. Missing ids are deleted.
create or replace function public.whoswho_admin_save_questions(p_master_key text, p_code text, p_questions jsonb)
returns jsonb language plpgsql security definer set search_path = '' as
$$
declare g whoswho.games; q jsonb; i int := 0; v_keep uuid[] := '{}'; v_id uuid; v_starters int;
begin
  perform pointless.check_master(p_master_key);
  g := whoswho.game_by_code(p_code);
  if g.id is null then return jsonb_build_object('ok', false, 'error', 'no_such_game'); end if;
  if g.status <> 'collecting' then return jsonb_build_object('ok', false, 'error', 'locked'); end if;

  select count(*) into v_starters from jsonb_array_elements(p_questions) e where (e ->> 'is_starter')::boolean;
  if v_starters <> 1 then return jsonb_build_object('ok', false, 'error', 'need_one_starter'); end if;

  for q in select * from jsonb_array_elements(p_questions) loop
    if trim(coalesce(q ->> 'prompt', '')) = '' or trim(coalesce(q ->> 'label', '')) = '' then
      return jsonb_build_object('ok', false, 'error', 'blank_question');
    end if;
    v_id := nullif(q ->> 'id', '')::uuid;
    if v_id is not null and exists (select 1 from whoswho.questions where id = v_id and game_id = g.id) then
      update whoswho.questions set ord = i, prompt = trim(q ->> 'prompt'), label = trim(q ->> 'label'),
             cost = coalesce((q ->> 'cost')::int, 5), is_starter = coalesce((q ->> 'is_starter')::boolean, false)
       where id = v_id;
    else
      insert into whoswho.questions (game_id, ord, prompt, label, cost, is_starter)
      values (g.id, i, trim(q ->> 'prompt'), trim(q ->> 'label'), coalesce((q ->> 'cost')::int, 5),
              coalesce((q ->> 'is_starter')::boolean, false))
      returning id into v_id;
    end if;
    v_keep := v_keep || v_id;
    i := i + 1;
  end loop;

  delete from whoswho.questions where game_id = g.id and not id = any(v_keep);
  return jsonb_build_object('ok', true);
end $$;

-- Shuffle the colleagues into puzzles, one per weekday from p_start.
create or replace function public.whoswho_admin_start(p_master_key text, p_code text, p_start date, p_weekdays_only boolean default true)
returns jsonb language plpgsql security definer set search_path = '' as
$$
declare g whoswho.games; c record; n int := 0; d date := p_start; v_missing int;
begin
  perform pointless.check_master(p_master_key);
  g := whoswho.game_by_code(p_code);
  if g.id is null then return jsonb_build_object('ok', false, 'error', 'no_such_game'); end if;
  if g.status <> 'collecting' then return jsonb_build_object('ok', false, 'error', 'already_started'); end if;
  if (select count(*) from whoswho.colleagues where game_id = g.id) < 2 then
    return jsonb_build_object('ok', false, 'error', 'too_few');
  end if;

  update whoswho.colleagues set puzzle_no = null, release_on = null where game_id = g.id;
  for c in select id from whoswho.colleagues where game_id = g.id order by random() loop
    while p_weekdays_only and extract(isodow from d) > 5 loop d := d + 1; end loop;
    n := n + 1;
    update whoswho.colleagues set puzzle_no = n, release_on = d where id = c.id;
    d := d + 1;
  end loop;

  update whoswho.games set status = 'playing', start_date = p_start where id = g.id;
  return jsonb_build_object('ok', true, 'puzzles', n);
end $$;

-- Back to collecting (clears schedule and plays), or finish (opens every puzzle).
create or replace function public.whoswho_admin_set_status(p_master_key text, p_code text, p_status text)
returns jsonb language plpgsql security definer set search_path = '' as
$$
declare g whoswho.games;
begin
  perform pointless.check_master(p_master_key);
  g := whoswho.game_by_code(p_code);
  if g.id is null then return jsonb_build_object('ok', false, 'error', 'no_such_game'); end if;
  if p_status not in ('collecting','playing','finished') then return jsonb_build_object('ok', false, 'error', 'bad_status'); end if;
  if p_status = 'collecting' then
    delete from whoswho.plays where colleague_id in (select id from whoswho.colleagues where game_id = g.id);
    update whoswho.colleagues set puzzle_no = null, release_on = null where game_id = g.id;
    update whoswho.games set start_date = null where id = g.id;
  elsif p_status = 'playing' and g.status = 'collecting' then
    return jsonb_build_object('ok', false, 'error', 'use_start');
  end if;
  update whoswho.games set status = p_status where id = g.id;
  return jsonb_build_object('ok', true);
end $$;

-- Make the next unreleased puzzle available today and pull the rest of the schedule forward one slot.
create or replace function public.whoswho_admin_release_next(p_master_key text, p_code text)
returns jsonb language plpgsql security definer set search_path = '' as
$$
declare g whoswho.games; v_dates date[]; v_ids uuid[]; i int;
begin
  perform pointless.check_master(p_master_key);
  g := whoswho.game_by_code(p_code);
  if g.id is null or g.status <> 'playing' then return jsonb_build_object('ok', false, 'error', 'not_playing'); end if;
  select array_agg(id order by puzzle_no), array_agg(release_on order by puzzle_no) into v_ids, v_dates
    from whoswho.colleagues where game_id = g.id and release_on > whoswho.today();
  if v_ids is null then return jsonb_build_object('ok', false, 'error', 'none_left'); end if;
  update whoswho.colleagues set release_on = whoswho.today() where id = v_ids[1];
  for i in 2..coalesce(array_length(v_ids, 1), 0) loop
    update whoswho.colleagues set release_on = v_dates[i - 1] where id = v_ids[i];
  end loop;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.whoswho_admin_delete_colleague(p_master_key text, p_code text, p_colleague uuid)
returns jsonb language plpgsql security definer set search_path = '' as
$$
declare g whoswho.games;
begin
  perform pointless.check_master(p_master_key);
  g := whoswho.game_by_code(p_code);
  if g.id is null then return jsonb_build_object('ok', false, 'error', 'no_such_game'); end if;
  if g.status <> 'collecting' then return jsonb_build_object('ok', false, 'error', 'locked'); end if;
  delete from whoswho.colleagues where id = p_colleague and game_id = g.id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.whoswho_admin_delete_game(p_master_key text, p_code text)
returns jsonb language plpgsql security definer set search_path = '' as
$$
begin
  perform pointless.check_master(p_master_key);
  delete from whoswho.games where code = upper(trim(p_code));
  return jsonb_build_object('ok', true);
end $$;

-- Only the public RPCs are callable from the page.
revoke all on all functions in schema whoswho from public, anon, authenticated;
do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname like 'whoswho\_%' loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop;
end $$;

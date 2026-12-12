-- Ski trip 2027 voting. Already applied to the Supabase project "ski-trip-project".
-- Tables have RLS on and no policies: the page can only reach them through the three functions.
-- Flow: a voter first answers whether 11-15 March fits (yes / maybe / no), saved on its own.
-- Only yes and maybe can rate resorts (1-5 each); switching to no removes their ratings.

create table public.allowed_voters (
  email text primary key check (email = lower(btrim(email))),
  name text,
  added_at timestamptz not null default now(),
  dates_answer text check (dates_answer in ('yes','maybe','no')),  -- null = not answered yet
  alt_answer text check (alt_answer in ('first','second','no'))      -- Málaga 16-23 March; null = not answered
);

create table public.votes (
  email text not null references public.allowed_voters(email) on delete cascade on update cascade,
  resort_id text not null check (resort_id in ('jasna','kronplatz','trysil','cervinia')),
  score smallint not null check (score between 1 and 5),
  updated_at timestamptz not null default now(),
  primary key (email, resort_id)
);

alter table public.allowed_voters enable row level security;
alter table public.votes enable row level security;

-- Public tally: dates only.
create function public.vote_results() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'eligible', (select count(*) from public.allowed_voters),
    'yes',      (select count(*) from public.allowed_voters where dates_answer = 'yes'),
    'maybe',    (select count(*) from public.allowed_voters where dates_answer = 'maybe'),
    'no',       (select count(*) from public.allowed_voters where dates_answer = 'no')
  );
$$;

-- Resort tally: internal helper, not callable from the page.
create function public.resort_tally() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'voted',   (select count(distinct v.email) from public.votes v join public.allowed_voters a using (email)
                where a.dates_answer in ('yes','maybe')),
    'resorts', coalesce((
      select jsonb_object_agg(resort_id, jsonb_build_object('avg', avg_score, 'sum', sum_score, 'n', n))
      from (select v.resort_id, round(avg(v.score), 2) as avg_score, sum(v.score) as sum_score, count(*) as n
            from public.votes v join public.allowed_voters a using (email)
            where a.dates_answer in ('yes','maybe') group by v.resort_id) t), '{}'::jsonb)
  );
$$;
revoke execute on function public.resort_tally() from public, anon, authenticated;

-- Málaga alternative tally: internal helper, shown to a voter after they have answered it.
create function public.alt_tally() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'first',  (select count(*) from public.allowed_voters where alt_answer = 'first'),
    'second', (select count(*) from public.allowed_voters where alt_answer = 'second'),
    'no',     (select count(*) from public.allowed_voters where alt_answer = 'no')
  );
$$;
revoke execute on function public.alt_tally() from public, anon, authenticated;

-- A voter sees the resort tally only after saving all four of their own votes,
-- and the Málaga tally only after answering it.
create function public.voter_status(p_email text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v text := lower(btrim(p_email)); d text; a text; found_row boolean; n int;
begin
  select true, dates_answer, alt_answer into found_row, d, a from public.allowed_voters where email = v;
  if found_row is not true then
    return jsonb_build_object('allowed', false);
  end if;
  select count(*) into n from public.votes where email = v;
  return jsonb_build_object(
    'allowed', true,
    'dates', d,
    'alt', a,
    'votes', coalesce((select jsonb_object_agg(resort_id, score)
                       from public.votes where email = v), '{}'::jsonb),
    'resort_results', case when d in ('yes','maybe') and n = 4 then public.resort_tally() else null end,
    'alt_results', case when a is not null then public.alt_tally() else null end);
end $$;

create function public.set_alt(p_email text, p_answer text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare v text := lower(btrim(p_email));
begin
  if not exists (select 1 from public.allowed_voters where email = v) then
    raise exception 'not_allowed' using errcode = 'P0001';
  end if;
  if p_answer is null or p_answer not in ('first','second','no') then
    raise exception 'bad_answer' using errcode = 'P0001';
  end if;
  update public.allowed_voters set alt_answer = p_answer where email = v;
  return public.alt_tally();
end $$;

create function public.set_dates(p_email text, p_answer text) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare v text := lower(btrim(p_email));
begin
  if not exists (select 1 from public.allowed_voters where email = v) then
    raise exception 'not_allowed' using errcode = 'P0001';
  end if;
  if p_answer is null or p_answer not in ('yes','maybe','no') then
    raise exception 'bad_answer' using errcode = 'P0001';
  end if;
  update public.allowed_voters set dates_answer = p_answer where email = v;
  if p_answer = 'no' then
    delete from public.votes where email = v;   -- can't come: no resort vote
  end if;
  return public.vote_results();
end $$;

create function public.cast_votes(p_email text, p_votes jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare v text := lower(btrim(p_email)); k text; val jsonb; n int;
begin
  if not exists (select 1 from public.allowed_voters where email = v) then
    raise exception 'not_allowed' using errcode = 'P0001';
  end if;
  if not exists (select 1 from public.allowed_voters where email = v and dates_answer in ('yes','maybe')) then
    raise exception 'dates_first' using errcode = 'P0001';
  end if;
  if jsonb_typeof(p_votes) is distinct from 'object' then
    raise exception 'bad_votes' using errcode = 'P0001';
  end if;
  for k, val in select * from jsonb_each(p_votes) loop
    if jsonb_typeof(val) <> 'number' or val::text !~ '^[1-5]$' then
      raise exception 'bad_votes' using errcode = 'P0001';
    end if;
    insert into public.votes (email, resort_id, score)
    values (v, k, (val::text)::smallint)
    on conflict (email, resort_id)
    do update set score = excluded.score, updated_at = now();
  end loop;
  select count(*) into n from public.votes where email = v;
  return jsonb_build_object(
    'dates', public.vote_results(),
    'resort_results', case when n = 4 then public.resort_tally() else null end);
end $$;

revoke execute on function public.vote_results(), public.voter_status(text), public.set_dates(text, text), public.set_alt(text, text), public.cast_votes(text, jsonb) from public;
grant execute on function public.vote_results(), public.voter_status(text), public.set_dates(text, text), public.set_alt(text, text), public.cast_votes(text, jsonb) to anon, authenticated;

-- Add voters (lower-case emails):
-- insert into public.allowed_voters (email, name) values ('someone@example.com', 'Someone');

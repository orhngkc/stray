-- SÜRÜDIŞI · Supabase şeması
-- Tablolara doğrudan erişim yok (RLS açık, politika yok, anon'a tablo yetkisi yok).
-- İstemci yalnızca aşağıdaki SECURITY DEFINER fonksiyonlarını çağırabilir.

create table if not exists public.answer_counts (
  day     date     not null,
  q       smallint not null,           -- soru havuzundaki sabit soru id'si
  answer  text     not null,           -- kanonik cevap adı
  n       integer  not null default 0,
  primary key (day, q, answer)
);

create table if not exists public.runs (
  id         bigint generated always as identity primary key,
  day        date        not null,
  device     uuid        not null,
  name       text        not null check (char_length(name) between 1 and 16),
  score      smallint    not null check (score between 0 and 700),
  squares    text        not null default '',
  created_at timestamptz not null default now(),
  unique (day, device)
);
create index if not exists runs_day_score_idx on public.runs (day, score desc, created_at);

alter table public.answer_counts enable row level security;
alter table public.runs          enable row level security;
revoke all on public.answer_counts from anon, authenticated;
revoke all on public.runs          from anon, authenticated;

-- Günün gerçek cevap sayıları: [[q, answer, n], ...]
create or replace function public.sd_get_day(p_day date)
returns json
language sql stable security definer
set search_path = public
as $$
  select coalesce(json_agg(json_build_array(q, answer, n)), '[]'::json)
  from answer_counts
  where day = p_day;
$$;

-- Turu kaydet. Aynı cihaz aynı gün yalnızca bir kez sayılır.
-- p_qs: soru id'leri, p_answers: verilen kanonik cevaplar ('' = sessiz)
create or replace function public.sd_finish_run(
  p_day date, p_device uuid, p_name text, p_score int, p_squares text,
  p_qs int[], p_answers text[]
) returns json
language plpgsql security definer
set search_path = public
as $$
declare
  v_today date := (now() at time zone 'Europe/Istanbul')::date;
  v_name  text := left(nullif(btrim(p_name), ''), 16);
  v_new   boolean := false;
  v_score int;
  v_rank  int;
  v_total int;
  i int;
begin
  if p_day is null or p_day < v_today - 1 or p_day > v_today + 1 then
    raise exception 'invalid day';
  end if;
  if coalesce(array_length(p_qs,1),0) > 7 or coalesce(array_length(p_answers,1),0) > 7 then
    raise exception 'too many answers';
  end if;

  insert into runs (day, device, name, score, squares)
  values (p_day, p_device, coalesce(v_name, 'Vatandaş'),
          least(greatest(coalesce(p_score,0),0),700), left(coalesce(p_squares,''),7))
  on conflict (day, device) do nothing
  returning true into v_new;

  if v_new then
    for i in 1 .. coalesce(array_length(p_answers,1),0) loop
      if p_answers[i] is not null and p_answers[i] <> '' and p_qs[i] is not null then
        insert into answer_counts (day, q, answer, n)
        values (p_day, p_qs[i], left(p_answers[i], 40), 1)
        on conflict (day, q, answer) do update set n = answer_counts.n + 1;
      end if;
    end loop;
  end if;

  select score into v_score from runs where day = p_day and device = p_device;
  select count(*) + 1 into v_rank  from runs where day = p_day and score > v_score;
  select count(*)     into v_total from runs where day = p_day;
  return json_build_object('rank', v_rank, 'total', v_total, 'new', coalesce(v_new,false));
end;
$$;

-- İsim değiştir (yalnızca kendi cihazının bugünkü kaydı)
create or replace function public.sd_rename(p_day date, p_device uuid, p_name text)
returns void
language sql security definer
set search_path = public
as $$
  update runs set name = left(btrim(p_name), 16)
  where day = p_day and device = p_device and char_length(btrim(p_name)) between 1 and 16;
$$;

-- Liderlik tablosu: [{name, score, squares}], en fazla 50
create or replace function public.sd_leaderboard(p_day date, p_limit int default 20)
returns json
language sql stable security definer
set search_path = public
as $$
  select coalesce(json_agg(r), '[]'::json) from (
    select name, score, squares
    from runs
    where day = p_day
    order by score desc, created_at asc
    limit least(greatest(coalesce(p_limit,20),1), 50)
  ) r;
$$;

revoke all on function public.sd_get_day(date)                                       from public;
revoke all on function public.sd_finish_run(date, uuid, text, int, text, int[], text[]) from public;
revoke all on function public.sd_rename(date, uuid, text)                             from public;
revoke all on function public.sd_leaderboard(date, int)                               from public;
grant execute on function public.sd_get_day(date)                                       to anon, authenticated;
grant execute on function public.sd_finish_run(date, uuid, text, int, text, int[], text[]) to anon, authenticated;
grant execute on function public.sd_rename(date, uuid, text)                             to anon, authenticated;
grant execute on function public.sd_leaderboard(date, int)                               to anon, authenticated;

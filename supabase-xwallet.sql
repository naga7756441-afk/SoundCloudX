-- X Wallet for SoundCloudX: wallet key, my things, who is online, trades
-- Supabase → SQL Editor → New query → paste everything → Run
-- (needs supabase-v1.7 … v2.9 of SCX first). Safe to run again.
--
-- How it works: X Wallet has its own anonymous login. In SCX you make a wallet key,
-- paste it into X Wallet once, and the wallet is linked to your SCX profile.
-- Everything the wallet does goes through the functions below — nothing is written directly.

-- ================================================================ wallet keys + linked wallets
create table if not exists public.scx_wallet_keys (
  user_id uuid primary key references public.profiles(id) on delete cascade on update cascade,
  key_hash bytea not null unique,
  created_at timestamptz not null default now()
);
create table if not exists public.scx_wallets (
  wallet_uid uuid primary key,                       -- the wallet's own (anonymous) login
  user_id uuid not null references public.profiles(id) on delete cascade on update cascade,
  device text check (device is null or length(device) <= 40),
  version text check (version is null or length(version) <= 20),
  created_at timestamptz not null default now(),
  seen_at timestamptz not null default now()
);
create index if not exists scx_wallets_user on public.scx_wallets (user_id);
create index if not exists scx_wallets_seen on public.scx_wallets (seen_at desc);
alter table public.scx_wallet_keys enable row level security;   -- no policies: only the functions below
alter table public.scx_wallets enable row level security;
revoke all on public.scx_wallet_keys, public.scx_wallets from anon, authenticated;

-- who am I? (the SCX profile of this wallet — or the SCX app itself)
create or replace function public.scx_w_uid() returns uuid
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select user_id from public.scx_wallets where wallet_uid = auth.uid()),
    (select id from public.profiles where id = auth.uid()))
$$;
create or replace function public.scx_w_need() returns uuid
language plpgsql stable security definer set search_path = public as $$
declare me uuid := public.scx_w_uid();
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  if me is null then raise exception 'Link X Wallet to your SCX first'; end if;
  return me;
end $$;

-- in SCX: make a new wallet key (shown once). A new key logs out all wallets of this profile.
create or replace function public.scx_wallet_new_key() returns text
language plpgsql security definer set search_path = public as $$
declare raw text; k text;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  if not exists (select 1 from public.profiles where id = auth.uid()) then raise exception 'Join SCX Online first'; end if;
  raw := upper(translate(replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), '01', 'XY'));
  k := 'XW-' || substr(raw, 1, 5) || '-' || substr(raw, 6, 5) || '-' || substr(raw, 11, 5) || '-' || substr(raw, 16, 5);
  insert into public.scx_wallet_keys (user_id, key_hash) values (auth.uid(), sha256(convert_to(k, 'UTF8')))
    on conflict (user_id) do update set key_hash = excluded.key_hash, created_at = now();
  delete from public.scx_wallets where user_id = auth.uid();
  return k;
end $$;

-- in SCX: how many wallets are linked
create or replace function public.scx_wallet_info() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'has_key', exists (select 1 from public.scx_wallet_keys where user_id = auth.uid()),
    'wallets', (select count(*) from public.scx_wallets where user_id = auth.uid()),
    'seen', (select max(seen_at) from public.scx_wallets where user_id = auth.uid()))
$$;

-- in X Wallet: paste the key → this wallet belongs to that SCX profile (max 5 wallets per profile)
create or replace function public.scx_wallet_link(key text, device text default null, version text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid; p public.profiles;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  perform pg_sleep(0.3); -- makes guessing keys slow
  select user_id into uid from public.scx_wallet_keys where key_hash = sha256(convert_to(upper(trim(coalesce(key, ''))), 'UTF8'));
  if uid is null then raise exception 'Wrong wallet key'; end if;
  if exists (select 1 from public.profiles where id = auth.uid()) and auth.uid() <> uid then
    raise exception 'This login already is another SCX profile';
  end if;
  if (select count(*) from public.scx_wallets where user_id = uid and wallet_uid <> auth.uid()) >= 5 then
    raise exception 'Max 5 X Wallets per profile — make a new key in SCX to log the old ones out';
  end if;
  insert into public.scx_wallets (wallet_uid, user_id, device, version) values (auth.uid(), uid, left(device, 40), left(version, 20))
    on conflict (wallet_uid) do update set user_id = excluded.user_id, device = excluded.device, version = excluded.version, seen_at = now();
  select * into p from public.profiles where id = uid;
  return jsonb_build_object('id', p.id, 'nick', p.nick);
end $$;

create or replace function public.scx_wallet_unlink() returns void
language sql security definer set search_path = public as $$
  delete from public.scx_wallets where wallet_uid = auth.uid()
$$;

-- ================================================================ helpers: how a thing looks (for lists and trade history)
create or replace function public.scx_w_gift_json(g public.gifts) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', g.id, 'kind', g.kind, 'name', g.name, 'num', g.num, 'data', g.data, 'item_id', g.item_id,
    'supply', (select supply from public.shop_items where id = g.item_id),
    'variant', g.variant,
    'vdef', (select jsonb_build_object('id', v.id, 'name', v.name) || coalesce(v.data, '{}'::jsonb) from public.shop_items v where v.id = g.variant),
    'pinned', g.pinned, 'note', g.note, 'created_at', g.created_at,
    'from', (select nick from public.profiles where id = g.from_user),
    'listed', exists (select 1 from public.market m where m.gift_id = g.id))
$$;
create or replace function public.scx_w_item_json(s public.shop_items) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', s.id, 'kind', s.kind, 'name', s.name, 'data', s.data, 'price', s.price, 'active', s.active)
$$;
create or replace function public.scx_w_user_json(p public.profiles) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', p.id, 'nick', p.nick, 'avatar', p.avatar, 'frame', p.frame, 'profile_bg', p.profile_bg,
    'premium', p.premium, 'tag_text', p.tag_text, 'tag_color', p.tag_color, 'balance', p.balance, 'sc_url', p.sc_url,
    'scx_version', p.scx_version,
    'has_wallet', exists (select 1 from public.scx_wallets w where w.user_id = p.id),
    'scx_online', exists (select 1 from public.presence r where r.user_id = p.id and r.updated_at > now() - interval '150 seconds'),
    'wallet_online', exists (select 1 from public.scx_wallets w where w.user_id = p.id and w.seen_at > now() - interval '150 seconds'))
$$;

-- ================================================================ ME
create or replace function public.scx_w_me() returns jsonb
language plpgsql security definer set search_path = public as $$
declare me uuid := public.scx_w_need(); p public.profiles; w public.scx_wallets;
begin
  update public.scx_wallets set seen_at = now() where wallet_uid = auth.uid() returning * into w;
  select * into p from public.profiles where id = me;
  return jsonb_build_object(
    'profile', public.scx_w_user_json(p) || jsonb_build_object('stats', p.stats, 'created_at', p.created_at,
      'gift_room', public.scx_gift_room(me), 'ticket_room', public.scx_ticket_room(me)),
    'gifts', coalesce((select jsonb_agg(public.scx_w_gift_json(g) order by g.created_at desc)
                         from public.gifts g where g.to_user = me and g.kind in ('gift', 'pack', 'ticket')), '[]'::jsonb),
    'items', coalesce((select jsonb_agg(public.scx_w_item_json(s) order by b.created_at desc)
                         from public.purchases b join public.shop_items s on s.id = b.item_id where b.user_id = me), '[]'::jsonb),
    'scores', coalesce((select jsonb_object_agg(diff, best) from public.scores where user_id = me), '{}'::jsonb),
    'variants', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'name', v.name) || coalesce(v.data, '{}'::jsonb)) from public.shop_items v where v.kind = 'variant'), '[]'::jsonb),
    'counts', jsonb_build_object(
      'followers', (select count(*) from public.follows where following = me),
      'following', (select count(*) from public.follows where follower = me),
      'trades', (select count(*) from public.scx_trades t where t.status = 'done' and (t.from_user = me or t.to_user = me))),
    'wallet', jsonb_build_object('wallet_id', auth.uid(), 'linked_at', w.created_at, 'device', w.device,
      'wallets', (select count(*) from public.scx_wallets where user_id = me)));
end $$;

-- ================================================================ ONLINE (SCX app or X Wallet open in the last 2.5 min)
create or replace function public.scx_w_online() returns jsonb
language plpgsql security definer set search_path = public as $$
declare me uuid := public.scx_w_need();
begin
  update public.scx_wallets set seen_at = now() where wallet_uid = auth.uid();
  return coalesce((
    select jsonb_agg(public.scx_w_user_json(p) || jsonb_build_object(
             'track', (select jsonb_build_object('title', r.title, 'artist', r.artist, 'url', r.url, 'art', r.art, 'playing', r.playing)
                        from public.presence r where r.user_id = p.id and r.updated_at > now() - interval '150 seconds'),
             'me', p.id = me)
           order by (p.id = me) desc, p.balance desc)
    from public.profiles p
    where p.id in (select user_id from public.presence where updated_at > now() - interval '150 seconds'
                   union select user_id from public.scx_wallets where seen_at > now() - interval '150 seconds')
    limit 100), '[]'::jsonb);
end $$;

-- search a nick (to trade with someone who is not online)
create or replace function public.scx_w_find(q text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me uuid := public.scx_w_need(); s text := regexp_replace(coalesce(q, ''), '[^A-Za-z0-9_.-]', '', 'g');
begin
  if length(s) < 1 then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(public.scx_w_user_json(p) order by lower(p.nick) = lower(s) desc, p.balance desc)
    from (select * from public.profiles where nick ilike '%' || left(s, 20) || '%' order by balance desc limit 20) p), '[]'::jsonb);
end $$;

-- someone's profile + what they can trade (gifts / packs / tickets not on the market, tags, frames)
create or replace function public.scx_w_user(target uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me uuid := public.scx_w_need(); p public.profiles;
begin
  select * into p from public.profiles where id = target;
  if not found then raise exception 'User not found'; end if;
  return jsonb_build_object(
    'profile', public.scx_w_user_json(p) || jsonb_build_object('stats', p.stats),
    'gifts', coalesce((select jsonb_agg(public.scx_w_gift_json(g) order by g.kind, g.created_at desc) from public.gifts g
                        where g.to_user = target and g.kind in ('gift', 'pack', 'ticket')
                          and not exists (select 1 from public.market m where m.gift_id = g.id)), '[]'::jsonb),
    'items', coalesce((select jsonb_agg(public.scx_w_item_json(s) order by s.kind, s.name) from public.purchases b
                        join public.shop_items s on s.id = b.item_id where b.user_id = target and s.kind in ('tag', 'frame')), '[]'::jsonb));
end $$;

-- ================================================================ TRADES
create table if not exists public.scx_trades (
  id bigint generated always as identity primary key,
  from_user uuid not null references public.profiles(id) on delete cascade on update cascade,
  to_user uuid not null references public.profiles(id) on delete cascade on update cascade,
  give jsonb not null default '{}'::jsonb,   -- what from_user gives: {"gifts":[ids], "items":[shop item ids], "coins": n}
  want jsonb not null default '{}'::jsonb,   -- what from_user wants from to_user (same shape)
  snap jsonb not null default '{}'::jsonb,   -- how everything looked when the offer was made (for history)
  note text check (note is null or length(note) <= 200),
  status text not null default 'pending' check (status in ('pending', 'done', 'declined', 'cancelled', 'failed', 'expired')),
  reason text,
  created_at timestamptz not null default now(),
  done_at timestamptz
);
create index if not exists scx_trades_from on public.scx_trades (from_user, created_at desc);
create index if not exists scx_trades_to on public.scx_trades (to_user, created_at desc);
alter table public.scx_trades enable row level security;
revoke all on public.scx_trades from anon, authenticated;

-- check + clean one side of a trade: {"gifts":[…], "items":[…], "coins": n}
create or replace function public.scx_w_side(x jsonb) returns jsonb
language plpgsql immutable set search_path = public as $$
declare g bigint[]; i bigint[]; c bigint;
begin
  if x is null or jsonb_typeof(x) <> 'object' then x := '{}'::jsonb; end if;
  select coalesce(array_agg(distinct v::bigint), '{}') into g from jsonb_array_elements_text(case when jsonb_typeof(x->'gifts') = 'array' then x->'gifts' else '[]' end) v where v ~ '^[0-9]{1,18}$';
  select coalesce(array_agg(distinct v::bigint), '{}') into i from jsonb_array_elements_text(case when jsonb_typeof(x->'items') = 'array' then x->'items' else '[]' end) v where v ~ '^[0-9]{1,18}$';
  c := case when (x->>'coins') ~ '^[0-9]{1,9}$' then (x->>'coins')::bigint else 0 end;
  if cardinality(g) > 20 or cardinality(i) > 20 then raise exception 'Max 20 gifts and 20 tags / frames on each side'; end if;
  if c > 100000000 then raise exception 'Max 100 000 000 coins'; end if;
  return jsonb_build_object('gifts', to_jsonb(g), 'items', to_jsonb(i), 'coins', c);
end $$;

-- is everything on this side really owned by "owner" and free to trade? (raises an error if not)
create or replace function public.scx_w_check(owner uuid, side jsonb, lock boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare ids bigint[]; n int; nm text;
begin
  select coalesce(array_agg(v::bigint), '{}') into ids from jsonb_array_elements_text(side->'gifts') v;
  if cardinality(ids) > 0 then
    if lock then perform 1 from public.gifts where id = any(ids) for update; end if;
    select count(*) into n from public.gifts where id = any(ids) and to_user = owner and kind in ('gift', 'pack', 'ticket');
    if n <> cardinality(ids) then raise exception 'Some gifts in this trade are not there anymore'; end if;
    select g.name into nm from public.gifts g join public.market m on m.gift_id = g.id where g.id = any(ids) limit 1;
    if nm is not null then raise exception '% is on the Market — take it off first', nm; end if;
  end if;
  select coalesce(array_agg(v::bigint), '{}') into ids from jsonb_array_elements_text(side->'items') v;
  if cardinality(ids) > 0 then
    select count(*) into n from public.purchases b join public.shop_items s on s.id = b.item_id
      where b.user_id = owner and b.item_id = any(ids) and s.kind in ('tag', 'frame');
    if n <> cardinality(ids) then raise exception 'Some tags / frames in this trade are not there anymore'; end if;
  end if;
  if (side->>'coins')::bigint > 0 and (select balance from public.profiles where id = owner) < (side->>'coins')::bigint then
    raise exception 'Not enough coins for this trade';
  end if;
end $$;

-- a copy of how the things look (names, emoji, numbers, variants)
create or replace function public.scx_w_snap(side jsonb) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'gifts', coalesce((select jsonb_agg(public.scx_w_gift_json(g) - 'note' - 'pinned' - 'listed') from public.gifts g
                        where g.id in (select v::bigint from jsonb_array_elements_text(side->'gifts') v)), '[]'::jsonb),
    'items', coalesce((select jsonb_agg(public.scx_w_item_json(s)) from public.shop_items s
                        where s.id in (select v::bigint from jsonb_array_elements_text(side->'items') v)), '[]'::jsonb),
    'coins', (side->>'coins')::bigint)
$$;

create or replace function public.scx_w_trade_offer(target uuid, give jsonb, want jsonb, note text default null) returns bigint
language plpgsql security definer set search_path = public as $$
declare me uuid := public.scx_w_need(); g jsonb := public.scx_w_side(give); w jsonb := public.scx_w_side(want); id_ bigint;
        clean text := nullif(left(trim(coalesce(note, '')), 200), ''); nick text;
begin
  if target is null or target = me then raise exception 'Pick someone else to trade with'; end if;
  if not exists (select 1 from public.profiles where id = target) then raise exception 'User not found'; end if;
  if jsonb_array_length(g->'gifts') + jsonb_array_length(g->'items') + (g->>'coins')::bigint
     + jsonb_array_length(w->'gifts') + jsonb_array_length(w->'items') + (w->>'coins')::bigint = 0 then
    raise exception 'The trade is empty';
  end if;
  if (select count(*) from public.scx_trades where from_user = me and status = 'pending' and created_at > now() - interval '3 days') >= 5 then
    raise exception 'Max 5 open trades — wait for answers or cancel one';
  end if;
  perform public.scx_w_check(me, g);
  perform public.scx_w_check(target, w);
  insert into public.scx_trades (from_user, to_user, give, want, note, snap)
    values (me, target, g, w, clean, jsonb_build_object('give', public.scx_w_snap(g), 'want', public.scx_w_snap(w)))
    returning id into id_;
  select p.nick into nick from public.profiles p where p.id = me;
  insert into public.messages (to_user, text, kind)
    values (target, left('🔁 ' || nick || ' sent you a trade offer — open X Wallet to see it', 500), 'gift');
  return id_;
end $$;

-- move one side: gifts / tags / frames / coins from "a" to "b"
create or replace function public.scx_w_move(a uuid, b uuid, side jsonb, tid bigint) returns void
language plpgsql security definer set search_path = public as $$
declare it public.shop_items; c bigint := (side->>'coins')::bigint;
begin
  update public.gifts set to_user = b, from_user = a, pinned = null, note = 'Trade #' || tid, created_at = now()
    where id in (select v::bigint from jsonb_array_elements_text(side->'gifts') v);
  for it in select s.* from public.shop_items s where s.id in (select v::bigint from jsonb_array_elements_text(side->'items') v) loop
    if exists (select 1 from public.purchases where user_id = b and item_id = it.id) then
      raise exception 'They already have %', it.name;
    end if;
    delete from public.purchases where user_id = a and item_id = it.id;
    insert into public.purchases (user_id, item_id) values (b, it.id);
    -- take it off if "a" was wearing it
    if it.kind = 'frame' then
      update public.profiles set frame = null where id = a and frame->>'name' = it.name;
    elsif it.kind = 'tag' then
      update public.profiles set tag_text = null, tag_color = null where id = a and tag_text = left(coalesce(it.data->>'text', it.name), 24);
    end if;
  end loop;
  if c > 0 then
    update public.profiles set spent = spent + c where id = a;
    update public.profiles set bonus = bonus + c where id = b;
  end if;
end $$;

create or replace function public.scx_w_trade_accept(trade bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me uuid := public.scx_w_need(); t public.scx_trades; why text; nick text;
        gin int; gout int; tin int; tout int;
begin
  select * into t from public.scx_trades where id = trade and to_user = me for update;
  if not found then raise exception 'Trade not found'; end if;
  if t.status <> 'pending' then raise exception 'This trade is already %', t.status; end if;
  if t.created_at < now() - interval '3 days' then
    update public.scx_trades set status = 'expired', done_at = now() where id = t.id;
    return jsonb_build_object('ok', false, 'reason', 'This trade is too old (3 days)');
  end if;
  begin
    -- lock both profiles (always in the same order, so two trades can't block each other)
    perform 1 from public.profiles where id in (t.from_user, t.to_user) order by id for update;
    perform public.scx_w_check(t.from_user, t.give, true);
    perform public.scx_w_check(t.to_user, t.want, true);
    -- room in the gift box (gifts + packs) and for tickets, on both sides
    select count(*) filter (where kind in ('gift', 'pack')), count(*) filter (where kind = 'ticket') into gin, tin
      from public.gifts where id in (select v::bigint from jsonb_array_elements_text(t.give->'gifts') v);
    select count(*) filter (where kind in ('gift', 'pack')), count(*) filter (where kind = 'ticket') into gout, tout
      from public.gifts where id in (select v::bigint from jsonb_array_elements_text(t.want->'gifts') v);
    if gin - gout > public.scx_gift_room(t.to_user) then raise exception 'Your gift box is too full for this trade'; end if;
    if gout - gin > public.scx_gift_room(t.from_user) then raise exception 'Their gift box is too full for this trade'; end if;
    if tin - tout > public.scx_ticket_room(t.to_user) then raise exception 'You have too many tickets for this trade'; end if;
    if tout - tin > public.scx_ticket_room(t.from_user) then raise exception 'They have too many tickets for this trade'; end if;
    perform public.scx_w_move(t.from_user, t.to_user, t.give, t.id);
    perform public.scx_w_move(t.to_user, t.from_user, t.want, t.id);
  exception when others then
    why := sqlerrm;
  end;
  if why is not null then
    update public.scx_trades set status = 'failed', reason = left(why, 200), done_at = now() where id = t.id;
    return jsonb_build_object('ok', false, 'reason', why);
  end if;
  update public.scx_trades set status = 'done', done_at = now() where id = t.id;
  select p.nick into nick from public.profiles p where p.id = me;
  insert into public.messages (to_user, text, kind) values (t.from_user, left('✅ ' || nick || ' accepted your trade', 500), 'gift');
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.scx_w_trade_close(trade bigint) returns text
language plpgsql security definer set search_path = public as $$
declare me uuid := public.scx_w_need(); t public.scx_trades; st text;
begin
  select * into t from public.scx_trades where id = trade and (from_user = me or to_user = me) for update;
  if not found then raise exception 'Trade not found'; end if;
  if t.status <> 'pending' then return t.status; end if;
  st := case when t.from_user = me then 'cancelled' else 'declined' end;
  update public.scx_trades set status = st, done_at = now() where id = t.id;
  return st;
end $$;

-- my open trades + the ones that finished in the last 7 days (the wallet keeps its own history on the PC)
create or replace function public.scx_w_trades() returns jsonb
language plpgsql security definer set search_path = public as $$
declare me uuid := public.scx_w_need();
begin
  -- keep the server small: old trades are deleted, open ones run out after 3 days
  delete from public.scx_trades where created_at < now() - interval '14 days';
  update public.scx_trades set status = 'expired', done_at = now()
    where status = 'pending' and created_at < now() - interval '3 days' and (from_user = me or to_user = me);
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', t.id, 'status', t.status, 'reason', t.reason, 'note', t.note, 'created_at', t.created_at, 'done_at', t.done_at,
      'mine', t.from_user = me,
      'from', (select public.scx_w_user_json(p) from public.profiles p where p.id = t.from_user),
      'to', (select public.scx_w_user_json(p) from public.profiles p where p.id = t.to_user),
      'give', t.snap->'give', 'want', t.snap->'want') order by t.created_at desc)
    from public.scx_trades t
    where (t.from_user = me or t.to_user = me) and (t.status = 'pending' or t.done_at > now() - interval '7 days')), '[]'::jsonb);
end $$;

-- ================================================================ rights
do $$
declare f text;
begin
  foreach f in array array[
    'scx_wallet_new_key()', 'scx_wallet_info()', 'scx_wallet_link(text,text,text)', 'scx_wallet_unlink()',
    'scx_w_me()', 'scx_w_online()', 'scx_w_find(text)', 'scx_w_user(uuid)',
    'scx_w_trade_offer(uuid,jsonb,jsonb,text)', 'scx_w_trade_accept(bigint)', 'scx_w_trade_close(bigint)', 'scx_w_trades()'] loop
    execute format('revoke execute on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  foreach f in array array[
    'scx_w_uid()', 'scx_w_need()', 'scx_w_gift_json(public.gifts)', 'scx_w_item_json(public.shop_items)', 'scx_w_user_json(public.profiles)',
    'scx_w_side(jsonb)', 'scx_w_check(uuid,jsonb,boolean)', 'scx_w_snap(jsonb)', 'scx_w_move(uuid,uuid,jsonb,bigint)'] loop
    execute format('revoke execute on function public.%s from public, anon, authenticated', f);
  end loop;
end $$;

notify pgrst, 'reload schema';

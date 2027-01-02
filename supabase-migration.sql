-- Area Court / Court Game migration
-- Run in order on a Supabase branch first. NOT tested against live schema.
-- You must also patch join_case and case_state as described at the end.

-- 1. Suing, hiring and friend rooms
alter table cases add column if not exists story text;
alter table cases add column if not exists code text unique;

create table if not exists invites(
  id bigint generated always as identity primary key,
  case_id bigint not null references cases(id) on delete cascade,
  from_token uuid not null, to_token uuid not null,
  from_name text not null, role text not null,
  status text not null default 'pending',
  created_at timestamptz not null default now());
alter table invites enable row level security;

create or replace function seat(p_case bigint, p_token uuid, p_name text, p_role text) returns void
language plpgsql security definer set search_path=public as $$
begin
  perform pg_advisory_xact_lock(1);
  if p_role is null or p_role <> all(array['accused','accuser','accused lawyer','accuser lawyer','judge 1','judge 2','judge 3'])
    then raise exception 'Bad role'; end if;
  if length(trim(coalesce(p_name,''))) not between 2 and 20 then raise exception 'Name must be 2 to 20 letters'; end if;
  if exists(select 1 from players where case_id=p_case and token=p_token) then raise exception 'You dey this case already'; end if;
  if exists(select 1 from players where case_id=p_case and role=p_role) then raise exception 'Person don take that seat'; end if;
  insert into players(token,case_id,name,role) values(p_token,p_case,trim(p_name),p_role);
end $$;
revoke execute on function seat(bigint,uuid,text,text) from public, anon, authenticated;

create or replace function invite(p_case bigint, p_from uuid, p_to uuid, p_from_name text, p_role text) returns void
language plpgsql security definer set search_path=public as $$
begin
  if p_to is null or p_to=p_from then raise exception 'Pick another person'; end if;
  if exists(select 1 from blocks where token=p_to and blocked=p_from) then raise exception 'You no fit invite this person'; end if;
  if (select count(*) from invites where from_token=p_from and status='pending' and created_at>now()-interval '10 minutes')>=5
    then raise exception 'Too many invites. Wait small'; end if;
  insert into invites(case_id,from_token,to_token,from_name,role) values(p_case,p_from,p_to,p_from_name,p_role);
end $$;
revoke execute on function invite(bigint,uuid,uuid,text,text) from public, anon, authenticated;

create or replace function sue_player(p_token uuid, p_case bigint, p_role text, p_complaint text) returns bigint
language plpgsql security definer set search_path=public as $$
declare me text; target uuid; n bigint;
begin
  select name into me from players where case_id=p_case and token=p_token;
  if me is null then raise exception 'You no dey that case'; end if;
  select token into target from players where case_id=p_case and role=p_role;
  if length(trim(coalesce(p_complaint,''))) not between 5 and 200 then raise exception 'Complaint must be 5 to 200 letters'; end if;
  insert into cases(type_id,guilty,story) select id,random()<0.5,trim(p_complaint)
    from case_types where active order by random() limit 1 returning id into n;
  perform seat(n,p_token,me,'accuser');
  perform invite(n,p_token,target,me,'accused');
  return n;
end $$;

create or replace function hire_lawyer(p_token uuid, p_case bigint, p_friend text) returns void
language plpgsql security definer set search_path=public as $$
declare me players;
begin
  select * into me from players where case_id=p_case and token=p_token;
  if me.role is null or me.role not in ('accused','accuser') then raise exception 'Only accused or accuser fit hire lawyer'; end if;
  if exists(select 1 from players where case_id=p_case and role=me.role||' lawyer') then raise exception 'You get lawyer already'; end if;
  perform invite(p_case,p_token,(select token from accounts where username=lower(p_friend)),me.name,me.role||' lawyer');
end $$;

create or replace function my_invites(p_token uuid) returns json
language sql security definer set search_path=public as $$
  select coalesce(json_agg(json_build_object('id',id,'from',from_name,'role',role,'case',case_id) order by id),'[]')
  from invites where to_token=p_token and status='pending' and created_at>now()-interval '10 minutes'
$$;

create or replace function answer_invite(p_token uuid, p_id bigint, p_name text, p_accept boolean) returns bigint
language plpgsql security definer set search_path=public as $$
declare i invites;
begin
  select * into i from invites where id=p_id and to_token=p_token and status='pending'
    and created_at>now()-interval '10 minutes' for update;
  if i.id is null then raise exception 'Invite don expire'; end if;
  if p_accept then perform seat(i.case_id,p_token,p_name,i.role); end if;
  update invites set status=case when p_accept then 'accepted' else 'declined' end where id=p_id;
  return case when p_accept then i.case_id end;
end $$;

create or replace function create_room(p_token uuid, p_name text, p_role text) returns json
language plpgsql security definer set search_path=public as $$
declare n bigint; c text := upper(substr(md5(gen_random_uuid()::text),1,6));
begin
  insert into cases(type_id,guilty,code) select id,random()<0.5,c
    from case_types where active order by random() limit 1 returning id into n;
  perform seat(n,p_token,p_name,p_role);
  return json_build_object('case',n,'code',c);
end $$;

create or replace function join_room(p_token uuid, p_name text, p_code text, p_role text) returns bigint
language plpgsql security definer set search_path=public as $$
declare n bigint;
begin
  select id into n from cases where code=upper(trim(p_code)) and result is null;
  if n is null then raise exception 'No room with that code'; end if;
  perform seat(n,p_token,p_name,p_role);
  return n;
end $$;

-- 2. Online people and lawyers
create table if not exists presence(
  id bigint generated always as identity unique,
  token uuid primary key, name text not null,
  place text not null default 'Nigeria',
  seen timestamptz not null default now());
alter table presence enable row level security;

create or replace function is_busy(p_token uuid) returns boolean
language sql security definer set search_path=public as $$
  select exists(select 1 from players p join cases c on c.id=p.case_id
    where p.token=p_token and c.result is null and c.created_at>now()-interval '10 minutes')
$$;
revoke execute on function is_busy(uuid) from public, anon, authenticated;

create or replace function online_people(p_token uuid) returns json
language sql security definer set search_path=public as $$
  select coalesce(json_agg(x),'[]') from (
    select id, name, place, is_busy(token) as busy from presence
    where token<>p_token and seen>now()-interval '90 seconds'
      and not exists(select 1 from blocks b where b.token=presence.token and b.blocked=p_token)
    order by 4, random() limit 20) x
$$;

create or replace function hire_online(p_token uuid, p_case bigint, p_id bigint) returns void
language plpgsql security definer set search_path=public as $$
declare me players; them uuid;
begin
  select * into me from players where case_id=p_case and token=p_token;
  if me.role is null or me.role not in ('accused','accuser') then raise exception 'Only accused or accuser fit hire lawyer'; end if;
  if exists(select 1 from players where case_id=p_case and role=me.role||' lawyer') then raise exception 'You get lawyer already'; end if;
  select token into them from presence where id=p_id and seen>now()-interval '90 seconds';
  if them is null then raise exception 'That person don go offline'; end if;
  if is_busy(them) then raise exception 'That person dey inside another case'; end if;
  perform invite(p_case,p_token,them,me.name,me.role||' lawyer');
end $$;

-- 3. Places, chat and parties
create table if not exists chat(
  id bigint generated always as identity primary key,
  room text not null, name text not null, body text not null,
  at timestamptz not null default now());
create table if not exists parties(
  id bigint generated always as identity primary key,
  place text not null, title text not null,
  at timestamptz not null default now());
alter table chat enable row level security;
alter table parties enable row level security;

create or replace function ping(p_token uuid, p_name text) returns void
language sql security definer set search_path=public as $$
  insert into presence(token,name) values(p_token,left(trim(p_name),20))
  on conflict(token) do update set name=excluded.name, seen=now()
$$;

create or replace function travel(p_token uuid, p_place text) returns void
language sql security definer set search_path=public as $$
  update presence set place=left(trim(p_place),30) where token=p_token
$$;

create or replace function open_party(p_token uuid, p_title text) returns bigint
language sql security definer set search_path=public as $$
  insert into parties(place,title) select place,left(trim(p_title),40) from presence where token=p_token returning id
$$;

create or replace function parties_here(p_token uuid) returns json
language sql security definer set search_path=public as $$
  select coalesce(json_agg(p),'[]') from parties p
  join presence me on me.token=p_token and me.place=p.place
  where p.at>now()-interval '1 hour'
$$;

create or replace function say(p_token uuid, p_room text, p_body text) returns void
language sql security definer set search_path=public as $$
  insert into chat(room,name,body) select p_room,name,left(trim(p_body),300)
  from presence where token=p_token and length(trim(p_body))>0
$$;

create or replace function read_room(p_room text) returns json
language sql security definer set search_path=public as $$
  select coalesce(json_agg(x order by id),'[]') from
  (select id,name,body from chat where room=p_room order by id desc limit 50) x
$$;

-- 4. Break a law, get caught
alter table cases add column if not exists amount integer not null default 0;
alter table players add column if not exists bot boolean not null default false;

create table if not exists laws(code text primary key, story text not null, amount integer not null);
insert into laws values
 ('noise','You disturb the whole area with noise.',2000),
 ('food','You carry food wey no be your own.',3000),
 ('insult','You insult person for public.',5000)
on conflict (code) do nothing;

create table if not exists claims(
  id bigint generated always as identity primary key,
  offender uuid not null, victim uuid not null,
  law text not null references laws,
  status text not null default 'pending',
  at timestamptz not null default now());
alter table laws enable row level security;
alter table claims enable row level security;

create or replace function start_case(p_accuser uuid, p_accused uuid, p_story text, p_amount int) returns bigint
language plpgsql security definer set search_path=public as $$
declare n bigint;
begin
  insert into cases(type_id,guilty,story,amount) select id,random()<0.5,p_story,p_amount
    from case_types where active order by random() limit 1 returning id into n;
  perform seat(n,p_accused,(select name from presence where token=p_accused),'accused');
  if p_accuser is null then
    insert into players(token,case_id,name,role,bot) values(gen_random_uuid(),n,'Area Police','accuser',true);
  else
    perform seat(n,p_accuser,(select name from presence where token=p_accuser),'accuser');
  end if;
  return n;
end $$;
revoke execute on function start_case(uuid,uuid,text,int) from public, anon, authenticated;

create or replace function break_law(p_token uuid, p_law text, p_victim bigint default null) returns bigint
language plpgsql security definer set search_path=public as $$
declare l laws; v uuid;
begin
  select * into l from laws where code=p_law;
  if l.code is null then raise exception 'Unknown law'; end if;
  if is_busy(p_token) then raise exception 'Finish your case first'; end if;
  select p.token into v from presence p join presence me on me.token=p_token and me.place=p.place
    where p.id=p_victim and p.token<>p_token and p.seen>now()-interval '90 seconds';
  if v is null then return start_case(null,p_token,l.story,l.amount); end if;
  if not exists(select 1 from claims where offender=p_token and victim=v and status='pending'
      and at>now()-interval '10 minutes') then
    insert into claims(offender,victim,law) values(p_token,v,p_law);
  end if;
  return null;
end $$;

create or replace function my_claims(p_token uuid) returns json
language sql security definer set search_path=public as $$
  select coalesce(json_agg(json_build_object('id',c.id,'who',p.name,'what',l.story,'amount',l.amount)),'[]')
  from claims c join presence p on p.token=c.offender join laws l on l.code=c.law
  where c.victim=p_token and c.status='pending' and c.at>now()-interval '10 minutes'
$$;

create or replace function decide_claim(p_token uuid, p_id bigint, p_sue boolean) returns bigint
language plpgsql security definer set search_path=public as $$
declare c claims; l laws;
begin
  select * into c from claims where id=p_id and victim=p_token and status='pending'
    and at>now()-interval '10 minutes' for update;
  if c.id is null then raise exception 'This matter don expire'; end if;
  update claims set status=case when p_sue then 'sued' else 'dropped' end where id=p_id;
  if not p_sue then return null; end if;
  select * into l from laws where code=c.law;
  return start_case(p_token,c.offender,l.story,l.amount);
end $$;

create or replace function pay_damages() returns trigger
language plpgsql security definer set search_path=public as $$
declare a uuid; b uuid; x int;
begin
  select token into a from players where case_id=new.id and role='accused';
  select token into b from players where case_id=new.id and role='accuser' and not bot;
  select least(balance,new.amount) into x from wallets where token=a for update;
  if x>0 then
    update wallets set balance=balance-x where token=a;
    update wallets set balance=balance+x where token=b;
  end if;
  return new;
end $$;

drop trigger if exists damages on cases;
create trigger damages after update of result on cases for each row
  when (old.result is null and new.result='guilty' and new.amount>0) execute function pay_damages();

create or replace function my_cases(p_token uuid) returns json
language sql security definer set search_path=public as $$
  select coalesce(json_agg(json_build_object('case',c.id,'role',p.role)),'[]')
  from players p join cases c on c.id=p.case_id
  where p.token=p_token and c.result is null and c.created_at>now()-interval '10 minutes'
$$;

-- 5. Bots (depends on my_role, turn_role, send_message, cast_vote existing in your DB)
-- Skip bot_tick if those helpers are named differently; adjust before running.

-- 6. Dating
create table if not exists dates(
  id bigint generated always as identity primary key,
  a uuid not null, b uuid not null,
  status text not null default 'asked',
  kids int not null default 0,
  kid_asked_by uuid,
  alimony_filed boolean not null default false,
  support_filed boolean not null default false);
alter table dates enable row level security;

create or replace function ask_out(p_token uuid, p_id bigint) returns void
language plpgsql security definer set search_path=public as $$
declare v uuid;
begin
  select token into v from presence where id=p_id and seen>now()-interval '90 seconds';
  if v is null or v=p_token then raise exception 'Person no dey online'; end if;
  if exists(select 1 from blocks where token=v and blocked=p_token) then raise exception 'You no fit ask this person'; end if;
  if exists(select 1 from dates where status<>'ended' and (p_token in (a,b) or v in (a,b)))
    then raise exception 'One of una don already dey with person'; end if;
  insert into dates(a,b) values(p_token,v);
end $$;

create or replace function my_dates(p_token uuid) returns json
language sql security definer set search_path=public as $$
  select coalesce(json_agg(json_build_object(
    'id',d.id,'with',p.name,'status',d.status,'kids',d.kids,
    'asked_me',d.status='asked' and d.b=p_token,
    'kid_request',d.kid_asked_by is not null and d.kid_asked_by<>p_token
  )),'[]')
  from dates d join presence p on p.token=case when d.a=p_token then d.b else d.a end
  where p_token in (d.a,d.b)
$$;

create or replace function date_action(p_token uuid, p_id bigint, p_action text) returns bigint
language plpgsql security definer set search_path=public as $$
declare d dates; other uuid;
begin
  select * into d from dates where id=p_id and p_token in (a,b) for update;
  if d.id is null then raise exception 'Not your relationship'; end if;
  other := case when d.a=p_token then d.b else d.a end;
  if p_action in ('yes','no') and d.status='asked' and d.b=p_token then
    update dates set status=case p_action when 'yes' then 'dating' else 'ended' end where id=p_id;
  elsif p_action='kid' and d.status='dating' then
    if d.kid_asked_by=other then update dates set kids=kids+1, kid_asked_by=null where id=p_id;
    else update dates set kid_asked_by=p_token where id=p_id; end if;
  elsif p_action='breakup' and d.status='dating' then
    update dates set status='ended', kid_asked_by=null where id=p_id;
  elsif p_action in ('alimony','child') and d.status='ended' then
    if not exists(select 1 from presence where token=other and seen>now()-interval '90 seconds') or is_busy(other)
      then raise exception 'Wait till the person free and online'; end if;
    if p_action='alimony' and not d.alimony_filed then
      update dates set alimony_filed=true where id=p_id;
      return start_case(p_token,other,'Your ex want alimony.',10000);
    elsif p_action='child' and d.kids>0 and not d.support_filed then
      update dates set support_filed=true where id=p_id;
      return start_case(p_token,other,'Your ex want child support.',8000);
    else raise exception 'You no fit file this one'; end if;
  else raise exception 'Not allowed now';
  end if;
  return null;
end $$;

grant execute on function sue_player(uuid,bigint,text,text) to anon, authenticated;
grant execute on function hire_lawyer(uuid,bigint,text) to anon, authenticated;
grant execute on function my_invites(uuid) to anon, authenticated;
grant execute on function answer_invite(uuid,bigint,text,boolean) to anon, authenticated;
grant execute on function create_room(uuid,text,text) to anon, authenticated;
grant execute on function join_room(uuid,text,text,text) to anon, authenticated;
grant execute on function online_people(uuid) to anon, authenticated;
grant execute on function hire_online(uuid,bigint,bigint) to anon, authenticated;
grant execute on function ping(uuid,text) to anon, authenticated;
grant execute on function travel(uuid,text) to anon, authenticated;
grant execute on function open_party(uuid,text) to anon, authenticated;
grant execute on function parties_here(uuid) to anon, authenticated;
grant execute on function say(uuid,text,text) to anon, authenticated;
grant execute on function read_room(text) to anon, authenticated;
grant execute on function break_law(uuid,text,bigint) to anon, authenticated;
grant execute on function my_claims(uuid) to anon, authenticated;
grant execute on function decide_claim(uuid,bigint,boolean) to anon, authenticated;
grant execute on function my_cases(uuid) to anon, authenticated;
grant execute on function ask_out(uuid,bigint) to anon, authenticated;
grant execute on function my_dates(uuid) to anon, authenticated;
grant execute on function date_action(uuid,bigint,text) to anon, authenticated;

-- MANUAL PATCHES (do in SQL editor after reading your current function bodies):
-- join_case: add "and k.code is null" when selecting open cases;
--   skip seats held by pending invites; if no free seat left, open a new case.
-- case_state: use coalesce(k.story, t.story) for the story field.

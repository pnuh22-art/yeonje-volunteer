-- 연제 봉사 도우미: Supabase 데이터베이스
-- 사용법: Supabase > SQL Editor 에 이 파일 전체를 붙여 넣고 Run 을 한 번 누릅니다.
--
-- 담당자가 봉사 자리를 확인하는 방법
--   Supabase > Table Editor > posts 에서 status 를 '확인중' -> '공개' 로 바꾸면 홈페이지에 나옵니다.
--   올리지 않을 글은 '반려' 로 바꿉니다.
--
-- 개인정보 보호
--   이름과 전화번호가 든 표는 홈페이지에서 직접 읽을 수 없습니다.
--   홈페이지는 아래의 정해진 함수만 부를 수 있습니다.

begin;

-- 1. 봉사 자리 (시설이 올림) -------------------------------------------------
create table public.posts (
  id            uuid primary key default gen_random_uuid(),
  facility      text not null check (char_length(facility) between 2 and 50),
  contact_name  text not null check (char_length(contact_name) between 2 and 30),
  contact_phone text not null check (contact_phone ~ '^0[0-9]{8,10}$'),
  title         text not null check (char_length(title) between 2 and 60),
  details       text not null check (char_length(details) between 5 and 1000),
  field         text not null check (field in ('돌봄·말벗','급식·나눔','환경·청소','교육·재능','행사·안내','기타')),
  dong          text not null check (dong in ('거제1동','거제2동','거제3동','거제4동','연산1동','연산2동',
                                              '연산3동','연산4동','연산5동','연산6동','연산8동','연산9동')),
  place         text not null check (char_length(place) between 2 and 100),
  work_date     date not null,
  start_time    time not null,
  end_time      time not null,
  capacity      int  not null check (capacity between 1 and 500),
  status        text not null default '확인중' check (status in ('확인중','공개','반려')),
  manage_code   text not null unique
                default upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)),
  created_at    timestamptz not null default now(),
  check (end_time > start_time)
);
create index posts_open_idx on public.posts (work_date) where status = '공개';

-- 2. 봉사 신청 (주민이 신청) --------------------------------------------------
create table public.applications (
  id         uuid primary key default gen_random_uuid(),
  post_id    uuid not null references public.posts (id) on delete cascade,
  name       text not null check (char_length(name) between 2 and 30),
  phone      text not null check (phone ~ '^0[0-9]{8,10}$'),
  status     text not null default '대기' check (status in ('대기','승인','거절')),
  apply_code text not null unique
             default upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)),
  agreed_at  timestamptz not null default now(),
  created_at timestamptz not null default now(),
  unique (post_id, phone)
);

-- 표를 잠급니다. 허용 규칙을 만들지 않았으므로 홈페이지에서는 직접 읽거나 쓸 수 없습니다.
alter table public.posts        enable row level security;
alter table public.applications enable row level security;
revoke all on public.posts, public.applications from anon, authenticated;

-- 3. 홈페이지가 부르는 함수 ---------------------------------------------------

-- 모집 중인 봉사 목록. 시설 담당자의 이름과 전화번호는 내보내지 않습니다.
create function public.list_posts()
returns table (id uuid, facility text, title text, details text, field text, dong text, place text,
               work_date date, start_time time, end_time time, capacity int, approved int)
language sql stable security definer set search_path = '' as $$
  select p.id, p.facility, p.title, p.details, p.field, p.dong, p.place,
         p.work_date, p.start_time, p.end_time, p.capacity,
         (select count(*)::int from public.applications a where a.post_id = p.id and a.status = '승인')
  from public.posts p
  where p.status = '공개'
    and (p.work_date + p.start_time) > (now() at time zone 'Asia/Seoul')
  order by p.work_date, p.start_time;
$$;

-- 시설이 봉사 자리를 올립니다. 늘 '확인중' 으로 저장되고, 관리번호를 돌려줍니다.
create function public.submit_post(
  p_facility text, p_contact_name text, p_contact_phone text, p_title text, p_details text,
  p_field text, p_dong text, p_place text, p_work_date date, p_start_time time, p_end_time time,
  p_capacity int)
returns text
language plpgsql security definer set search_path = '' as $$
declare v_code text;
begin
  if p_work_date <= (now() at time zone 'Asia/Seoul')::date then
    raise exception '봉사 날짜는 내일부터 고를 수 있습니다.';
  end if;
  if p_end_time <= p_start_time then
    raise exception '끝나는 시간은 시작 시간보다 늦어야 합니다.';
  end if;
  insert into public.posts (facility, contact_name, contact_phone, title, details, field, dong,
                            place, work_date, start_time, end_time, capacity)
  values (trim(p_facility), trim(p_contact_name), regexp_replace(p_contact_phone, '[^0-9]', '', 'g'),
          trim(p_title), trim(p_details), p_field, p_dong, trim(p_place),
          p_work_date, p_start_time, p_end_time, p_capacity)
  returning manage_code into v_code;
  return v_code;
end $$;

-- 주민이 신청합니다. 신청번호를 돌려줍니다.
create function public.apply_post(p_post_id uuid, p_name text, p_phone text, p_agree boolean)
returns text
language plpgsql security definer set search_path = '' as $$
declare v_post public.posts; v_count int; v_code text;
begin
  if p_agree is not true then
    raise exception '개인정보 수집에 동의해야 신청할 수 있습니다.';
  end if;
  select * into v_post from public.posts where id = p_post_id and status = '공개';
  if not found or (v_post.work_date + v_post.start_time) <= (now() at time zone 'Asia/Seoul') then
    raise exception '모집이 끝난 봉사입니다.';
  end if;
  select count(*) into v_count from public.applications where post_id = p_post_id and status = '승인';
  if v_count >= v_post.capacity then
    raise exception '모집 인원이 모두 찼습니다.';
  end if;
  insert into public.applications (post_id, name, phone)
  values (p_post_id, trim(p_name), regexp_replace(p_phone, '[^0-9]', '', 'g'))
  returning apply_code into v_code;
  return v_code;
exception when unique_violation then
  raise exception '이 전화번호로 이미 신청했습니다.';
end $$;

-- 주민이 신청 결과를 봅니다. 신청번호와 전화번호가 모두 맞아야 합니다.
-- 시설 전화번호는 승인된 뒤에만 보입니다.
create function public.check_application(p_code text, p_phone text)
returns table (status text, title text, facility text, place text, details text,
               work_date date, start_time time, end_time time, facility_phone text)
language sql stable security definer set search_path = '' as $$
  select a.status, p.title, p.facility, p.place, p.details, p.work_date, p.start_time, p.end_time,
         case when a.status = '승인' then p.contact_phone end
  from public.applications a join public.posts p on p.id = a.post_id
  where a.apply_code = upper(trim(p_code))
    and a.phone = regexp_replace(p_phone, '[^0-9]', '', 'g');
$$;

-- 시설이 신청자를 봅니다. 관리번호와 담당자 전화번호가 모두 맞아야 합니다.
create function public.facility_view(p_code text, p_phone text)
returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'title', p.title, 'status', p.status, 'work_date', p.work_date, 'capacity', p.capacity,
    'applicants', coalesce((
      select jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'phone', a.phone, 'status', a.status)
                       order by a.created_at)
      from public.applications a where a.post_id = p.id), '[]'::jsonb))
  from public.posts p
  where p.manage_code = upper(trim(p_code))
    and p.contact_phone = regexp_replace(p_phone, '[^0-9]', '', 'g');
$$;

-- 시설이 신청을 승인하거나 거절합니다. 정원을 넘겨 승인할 수 없습니다.
create function public.decide_application(p_code text, p_phone text, p_application_id uuid, p_status text)
returns void
language plpgsql security definer set search_path = '' as $$
declare v_post public.posts; v_count int;
begin
  if p_status is null or p_status not in ('승인','거절') then
    raise exception '승인 또는 거절만 고를 수 있습니다.';
  end if;
  select * into v_post from public.posts
  where manage_code = upper(trim(p_code))
    and contact_phone = regexp_replace(p_phone, '[^0-9]', '', 'g')
  for update;
  if not found then
    raise exception '관리번호 또는 전화번호가 맞지 않습니다.';
  end if;
  if p_status = '승인' then
    select count(*) into v_count from public.applications
    where post_id = v_post.id and status = '승인' and id <> p_application_id;
    if v_count >= v_post.capacity then
      raise exception '모집 인원이 모두 찼습니다.';
    end if;
  end if;
  update public.applications set status = p_status where id = p_application_id and post_id = v_post.id;
  if not found then
    raise exception '신청을 찾을 수 없습니다.';
  end if;
end $$;

-- 봉사가 끝나고 30일이 지난 글과 신청 정보를 지웁니다. 홈페이지에서는 부를 수 없습니다.
create function public.delete_old_posts()
returns void
language sql security definer set search_path = '' as $$
  delete from public.posts where work_date < (now() at time zone 'Asia/Seoul')::date - 30;
$$;

-- 4. 함수 사용 권한 -----------------------------------------------------------
revoke execute on function
  public.list_posts(),
  public.submit_post(text,text,text,text,text,text,text,text,date,time,time,int),
  public.apply_post(uuid,text,text,boolean),
  public.check_application(text,text),
  public.facility_view(text,text),
  public.decide_application(text,text,uuid,text),
  public.delete_old_posts()
from public, anon, authenticated;

grant execute on function
  public.list_posts(),
  public.submit_post(text,text,text,text,text,text,text,text,date,time,time,int),
  public.apply_post(uuid,text,text,boolean),
  public.check_application(text,text),
  public.facility_view(text,text),
  public.decide_application(text,text,uuid,text)
to anon, authenticated;

commit;

-- 5. 30일 지난 정보 자동 삭제 (날마다 한국 시간 새벽 3시) ----------------------
create extension if not exists pg_cron;
select cron.schedule('yeonje-delete-old-posts', '0 18 * * *', 'select public.delete_old_posts()');

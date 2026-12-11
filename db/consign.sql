-- 寄賣店家回報（泰安觀止等）— 資料表與函式
-- 已於 2026-12-12 套用到 Supabase（ahrgjhlfbrsfznvbokkf）。這份是備份紀錄。
--
-- 店家：用專屬連結 /consign/?k=<token> 回報「本期售出、現有庫存、收到補貨」。
-- 後台：登記試吃／破損／贈送、補登補貨、作廢填錯的回報、設定各店結算方式、看統計。
-- 所有資料表都開 RLS 且不給任何 policy；只能透過下面的 SECURITY DEFINER 函式存取。

create table if not exists public.mf_consign_stores(
  id uuid primary key default gen_random_uuid(),
  name text not null,
  token text not null unique default encode(extensions.gen_random_bytes(10),'hex'),
  product text not null default '滿福果仁辣醬',
  price int not null default 350,                       -- 零售價
  settle_mode text not null default 'none' check (settle_mode in ('none','percent','fixed')),
  settle_value numeric not null default 0,              -- percent=店家抽成 %；fixed=每罐結算價（付給米樂家）
  contact text not null default '',
  note text not null default '',
  active boolean not null default true,
  created_at timestamptz not null default now()
);
create table if not exists public.mf_consign_logs(
  id bigserial primary key,
  store_id uuid not null references public.mf_consign_stores(id) on delete cascade,
  kind text not null check (kind in ('report','restock','adjust')),
  log_date date not null,
  stock int, sold int, qty int,                         -- report: stock/sold/qty(本次收到補貨)；restock: qty；adjust: qty
  adj_type text,                                        -- 試吃／破損／贈送／其他（adjust 用）
  note text not null default '',
  by_who text not null default 'store',
  voided boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists mf_consign_logs_store on public.mf_consign_logs(store_id, log_date desc, id desc);
alter table public.mf_consign_stores enable row level security;
alter table public.mf_consign_logs enable row level security;
revoke all on public.mf_consign_stores, public.mf_consign_logs from anon, authenticated;

-- 內部：算一間店的統計（不開放給外部呼叫）
create or replace function public.mf_consign_sum(sid uuid) returns jsonb
language plpgsql security definer set search_path=public, extensions as $$
declare s mf_consign_stores; lr mf_consign_logs; restock int; sold int; adj int; book int; est int; diff int;
  r_after int; a_after int; adjd jsonb; mon jsonb; due numeric;
begin
  select * into s from mf_consign_stores where id=sid;
  select coalesce(sum(case when kind in ('report','restock') then coalesce(qty,0) end),0),
         coalesce(sum(case when kind='report' then coalesce(sold,0) end),0),
         coalesce(sum(case when kind='adjust' then coalesce(qty,0) end),0)
    into restock, sold, adj from mf_consign_logs where store_id=sid and not voided;
  select * into lr from mf_consign_logs where store_id=sid and kind='report' and not voided order by log_date desc, id desc limit 1;
  select coalesce(jsonb_object_agg(t,q),'{}'::jsonb) into adjd from
    (select coalesce(adj_type,'其他') t, sum(qty) q from mf_consign_logs where store_id=sid and kind='adjust' and not voided group by 1) x;
  if lr.id is not null then
    select coalesce(sum(case when kind in ('report','restock') then coalesce(qty,0) end),0)
         - coalesce(sum(case when kind='report' then coalesce(sold,0) end),0)
         - coalesce(sum(case when kind='adjust' then coalesce(qty,0) end),0)
      into book from mf_consign_logs where store_id=sid and not voided and log_date<=lr.log_date;
    diff := lr.stock - book;
    select coalesce(sum(case when kind in ('report','restock') then coalesce(qty,0) end),0),
           coalesce(sum(case when kind='adjust' then coalesce(qty,0) end),0)
      into r_after, a_after from mf_consign_logs where store_id=sid and not voided and log_date>lr.log_date;
    est := lr.stock + r_after - a_after;
  else
    est := restock - sold - adj; diff := null;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('m',m,'sold',so,'adj',ad,'restock',re,
      'due', case s.settle_mode when 'fixed' then round(so*s.settle_value)
                                when 'percent' then round(so*s.price*(1-s.settle_value/100)) else null end)
      order by m desc),'[]'::jsonb)
    into mon from (
      select to_char(log_date,'YYYY-MM') m,
        coalesce(sum(sold) filter (where kind='report'),0) so,
        coalesce(sum(qty) filter (where kind='adjust'),0) ad,
        coalesce(sum(qty) filter (where kind in ('report','restock')),0) re
      from mf_consign_logs where store_id=sid and not voided group by 1) q;
  due := case s.settle_mode when 'fixed' then round(sold*s.settle_value)
                            when 'percent' then round(sold*s.price*(1-s.settle_value/100)) else null end;
  return jsonb_build_object('restock',restock,'sold',sold,'adj',adj,'adj_by',adjd,'est_stock',est,
    'last_date',lr.log_date,'last_stock',lr.stock,'last_at',lr.created_at,'diff',diff,'due',due,'months',mon);
end $$;
revoke all on function public.mf_consign_sum(uuid) from public, anon, authenticated;

-- 店家：用連結代碼讀自己的資料
create or replace function public.mf_consign_view(k text) returns jsonb
language plpgsql security definer set search_path=public, extensions as $$
declare s mf_consign_stores; sm jsonb; h jsonb;
begin
  select * into s from mf_consign_stores where k is not null and token=k and active;
  if s.id is null then perform pg_sleep(1); raise exception 'unauthorized' using errcode='28000'; end if;
  sm := mf_consign_sum(s.id);
  select coalesce(jsonb_agg(jsonb_build_object('id',id,'log_date',log_date,'sold',sold,'stock',stock,'recv',qty,'note',note,'created_at',created_at) order by log_date desc,id desc),'[]'::jsonb)
    into h from (select * from mf_consign_logs where store_id=s.id and kind='report' and not voided order by log_date desc,id desc limit 30) x;
  return jsonb_build_object('name',s.name,'product',s.product,'price',s.price,
    'restock',sm->'restock','sold',sm->'sold','last_date',sm->'last_date','last_stock',sm->'last_stock','history',h);
end $$;

-- 店家：送出回報
create or replace function public.mf_consign_report(k text, p jsonb) returns jsonb
language plpgsql security definer set search_path=public, extensions as $$
declare s mf_consign_stores; d date; so int; st int; rc int; nt text; lid bigint; today date := (now() at time zone 'Asia/Taipei')::date;
begin
  select * into s from mf_consign_stores where k is not null and token=k and active;
  if s.id is null then perform pg_sleep(1); raise exception 'unauthorized' using errcode='28000'; end if;
  begin d := (p->>'log_date')::date; exception when others then d := null; end;
  if d is null or d > today + 1 or d < today - 60 then raise exception '日期不正確（只能填最近 60 天內）'; end if;
  begin so := (p->>'sold')::int; st := (p->>'stock')::int; rc := coalesce(nullif(p->>'recv',''),'0')::int;
  exception when others then raise exception '數量請填整數'; end;
  if so is null or st is null or so<0 or st<0 or rc<0 or so>99999 or st>99999 or rc>99999 then raise exception '數量不正確'; end if;
  nt := left(coalesce(p->>'note',''),200);
  select id into lid from mf_consign_logs where store_id=s.id and kind='report' and not voided and log_date=d
     and sold=so and stock=st and coalesce(qty,0)=rc and note=nt and created_at>now()-interval '2 minutes' limit 1;
  if lid is null then
    insert into mf_consign_logs(store_id,kind,log_date,sold,stock,qty,note,by_who) values (s.id,'report',d,so,st,rc,nt,'store') returning id into lid;
  end if;
  return jsonb_build_object('ok',true,'id',lid);
end $$;

-- 後台
create or replace function public.mf_admin_consign_list(code text) returns jsonb
language plpgsql security definer set search_path=public, extensions as $$
begin
  perform mf_chk(code);
  return coalesce((select jsonb_agg(to_jsonb(s) || jsonb_build_object('sum',mf_consign_sum(s.id)) order by s.created_at) from mf_consign_stores s),'[]'::jsonb);
end $$;
create or replace function public.mf_admin_consign_save_store(code text, p jsonb) returns uuid
language plpgsql security definer set search_path=public, extensions as $$
declare sid uuid; mode text;
begin
  perform mf_chk(code);
  mode := coalesce(p->>'settle_mode','none');
  if mode not in ('none','percent','fixed') then raise exception '結算方式不正確'; end if;
  if nullif(trim(p->>'name'),'') is null then raise exception '請填店家名稱'; end if;
  if nullif(p->>'id','') is null then
    insert into mf_consign_stores(name,product,price,settle_mode,settle_value,contact,note,active)
    values (trim(p->>'name'), coalesce(nullif(trim(p->>'product'),''),'滿福果仁辣醬'), coalesce(nullif(p->>'price','')::int,350), mode,
            coalesce(nullif(p->>'settle_value','')::numeric,0), coalesce(p->>'contact',''), coalesce(p->>'note',''), coalesce((p->>'active')::boolean,true))
    returning id into sid;
  else
    update mf_consign_stores set name=trim(p->>'name'), product=coalesce(nullif(trim(p->>'product'),''),product),
      price=coalesce(nullif(p->>'price','')::int,price), settle_mode=mode, settle_value=coalesce(nullif(p->>'settle_value','')::numeric,0),
      contact=coalesce(p->>'contact',contact), note=coalesce(p->>'note',note), active=coalesce((p->>'active')::boolean,active)
    where id=(p->>'id')::uuid returning id into sid;
  end if;
  return sid;
end $$;
create or replace function public.mf_admin_consign_logs(code text, sid uuid) returns setof mf_consign_logs
language plpgsql security definer set search_path=public, extensions as $$
begin perform mf_chk(code); return query select * from mf_consign_logs where store_id=sid order by log_date desc, id desc limit 500; end $$;
create or replace function public.mf_admin_consign_add(code text, p jsonb) returns bigint
language plpgsql security definer set search_path=public, extensions as $$
declare lid bigint; kd text := p->>'kind'; q int := (p->>'qty')::int; d date := coalesce(nullif(p->>'log_date','')::date, (now() at time zone 'Asia/Taipei')::date);
begin
  perform mf_chk(code);
  if kd not in ('restock','adjust') then raise exception '類型不正確'; end if;
  if q is null or q<=0 or q>99999 then raise exception '數量請填大於 0 的整數'; end if;
  if kd='adjust' and coalesce(p->>'adj_type','') not in ('試吃','破損','贈送','其他') then raise exception '請選試吃／破損／贈送／其他'; end if;
  insert into mf_consign_logs(store_id,kind,log_date,qty,adj_type,note,by_who)
  values ((p->>'store_id')::uuid, kd, d, q, case when kd='adjust' then p->>'adj_type' end, left(coalesce(p->>'note',''),200), 'admin') returning id into lid;
  return lid;
end $$;
create or replace function public.mf_admin_consign_void(code text, lid bigint, v boolean) returns void
language plpgsql security definer set search_path=public, extensions as $$
begin perform mf_chk(code); update mf_consign_logs set voided=v where id=lid; end $$;
create or replace function public.mf_admin_consign_new_token(code text, sid uuid) returns text
language plpgsql security definer set search_path=public, extensions as $$
declare t text := encode(extensions.gen_random_bytes(10),'hex');
begin perform mf_chk(code); update mf_consign_stores set token=t where id=sid; return t; end $$;

grant execute on function public.mf_consign_view(text), public.mf_consign_report(text,jsonb),
  public.mf_admin_consign_list(text), public.mf_admin_consign_save_store(text,jsonb), public.mf_admin_consign_logs(text,uuid),
  public.mf_admin_consign_add(text,jsonb), public.mf_admin_consign_void(text,bigint,boolean), public.mf_admin_consign_new_token(text,uuid)
  to anon, authenticated;

insert into public.mf_consign_stores(name,price,note) select '泰安觀止溫泉會館',350,'寄賣；結算方式請在後台「寄賣」設定'
 where not exists (select 1 from public.mf_consign_stores where name like '泰安觀止%');

-- 試吃／贈品紀錄（不限寄賣店家）＋ 寄賣紀錄可編輯 — 已於 2026-12-12 套用到 Supabase
create table if not exists public.mf_samples(
  id bigserial primary key,
  log_date date not null,
  kind text not null check (kind in ('試吃','贈品')),
  qty int not null check (qty>0 and qty<=99999),
  product text not null default '滿福果仁辣醬',
  recipient text not null default '',
  note text not null default '',
  voided boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.mf_samples enable row level security;
revoke all on public.mf_samples from anon, authenticated;

create or replace function public.mf_admin_samples_list(code text) returns setof mf_samples
language plpgsql security definer set search_path=public, extensions as $$
begin perform mf_chk(code); return query select * from mf_samples order by log_date desc, id desc limit 1000; end $$;

create or replace function public.mf_admin_samples_save(code text, p jsonb) returns bigint
language plpgsql security definer set search_path=public, extensions as $$
declare v_id bigint; v_q int; v_k text := p->>'kind'; v_d date;
begin
  perform mf_chk(code);
  if v_k not in ('試吃','贈品') then raise exception '請選試吃或贈品'; end if;
  begin v_q := (p->>'qty')::int; v_d := (p->>'log_date')::date; exception when others then raise exception '日期或數量格式不正確'; end;
  if v_q is null or v_q<=0 or v_q>99999 then raise exception '數量請填大於 0 的整數'; end if;
  if v_d is null then raise exception '請選日期'; end if;
  if nullif(p->>'id','') is null then
    insert into mf_samples(log_date,kind,qty,product,recipient,note)
    values (v_d, v_k, v_q, coalesce(nullif(trim(p->>'product'),''),'滿福果仁辣醬'), left(coalesce(p->>'recipient',''),80), left(coalesce(p->>'note',''),300)) returning id into v_id;
  else
    update mf_samples set log_date=v_d, kind=v_k, qty=v_q, product=coalesce(nullif(trim(p->>'product'),''),product),
      recipient=left(coalesce(p->>'recipient',''),80), note=left(coalesce(p->>'note',''),300), updated_at=now()
    where id=(p->>'id')::bigint returning id into v_id;
  end if;
  return v_id;
end $$;

create or replace function public.mf_admin_samples_void(code text, sid bigint, v boolean) returns void
language plpgsql security definer set search_path=public, extensions as $$
begin perform mf_chk(code); update mf_samples set voided=v, updated_at=now() where id=sid; end $$;

-- 編輯寄賣紀錄（店家回報／補貨／試吃破損贈送）
create or replace function public.mf_admin_consign_update_log(code text, lid bigint, p jsonb) returns void
language plpgsql security definer set search_path=public, extensions as $$
declare l mf_consign_logs; v_d date; v_q int; v_so int; v_st int; v_t text;
begin
  perform mf_chk(code);
  select * into l from mf_consign_logs where id=lid;
  if l.id is null then raise exception '找不到這筆紀錄'; end if;
  begin v_d := (p->>'log_date')::date; exception when others then raise exception '日期格式不正確'; end;
  if v_d is null then raise exception '請選日期'; end if;
  if l.kind='report' then
    begin v_so := (p->>'sold')::int; v_st := (p->>'stock')::int; v_q := coalesce(nullif(p->>'qty',''),'0')::int;
    exception when others then raise exception '數量請填整數'; end;
    if v_so is null or v_st is null or v_so<0 or v_st<0 or v_q<0 or v_so>99999 or v_st>99999 or v_q>99999 then raise exception '數量不正確'; end if;
    update mf_consign_logs set log_date=v_d, sold=v_so, stock=v_st, qty=v_q, note=left(coalesce(p->>'note',''),200) where id=lid;
  else
    begin v_q := (p->>'qty')::int; exception when others then raise exception '數量請填整數'; end;
    if v_q is null or v_q<=0 or v_q>99999 then raise exception '數量請填大於 0 的整數'; end if;
    v_t := p->>'adj_type';
    if l.kind='adjust' and coalesce(v_t,'') not in ('試吃','破損','贈送','其他') then raise exception '請選試吃／破損／贈送／其他'; end if;
    update mf_consign_logs set log_date=v_d, qty=v_q, adj_type=case when l.kind='adjust' then v_t else null end, note=left(coalesce(p->>'note',''),200) where id=lid;
  end if;
end $$;

grant execute on function public.mf_admin_samples_list(text), public.mf_admin_samples_save(text,jsonb), public.mf_admin_samples_void(text,bigint,boolean),
  public.mf_admin_consign_update_log(text,bigint,jsonb) to anon, authenticated;

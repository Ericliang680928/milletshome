-- 試吃贈品：把「對象／場合」拆成「對象」「場合」兩個欄位（2026-12-12 已套用）
alter table public.mf_samples rename column recipient to target;
alter table public.mf_samples add column if not exists occasion text not null default '';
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
    insert into mf_samples(log_date,kind,qty,product,target,occasion,note)
    values (v_d, v_k, v_q, coalesce(nullif(trim(p->>'product'),''),'滿福果仁辣醬'), left(coalesce(p->>'target',''),80), left(coalesce(p->>'occasion',''),80), left(coalesce(p->>'note',''),300)) returning id into v_id;
  else
    update mf_samples set log_date=v_d, kind=v_k, qty=v_q, product=coalesce(nullif(trim(p->>'product'),''),product),
      target=left(coalesce(p->>'target',''),80), occasion=left(coalesce(p->>'occasion',''),80), note=left(coalesce(p->>'note',''),300), updated_at=now()
    where id=(p->>'id')::bigint returning id into v_id;
  end if;
  return v_id;
end $$;

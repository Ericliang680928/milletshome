-- 老客戶自動認人：改價前下過單的客人（用下單電話，或同一台裝置留下的訂單編號）自動套用「老朋友價」
-- 規則本身存在 mf_promos 的一列（auto_old=true），後台「優惠碼」分頁可改單價／贈品／停用。
-- 這一列不能被顧客手動輸入；只套用在主商品頁（page='main'）的商品。

alter table public.mf_promos add column if not exists auto_old boolean not null default false;
alter table public.mf_promos add column if not exists old_before timestamptz;

-- 電話正規化：只留數字；+886 開頭轉成 0 開頭
create or replace function public.mf_tel_norm(t text) returns text
language sql immutable set search_path to 'public','extensions' as $$
  select case when d ~ '^886[0-9]{8,10}$' then '0'||substr(d,4) else d end
  from (select regexp_replace(coalesce(t,''),'[^0-9]','','g') as d) s
$$;

-- 內部用：找出這支電話／這個訂單編號適用的「老客戶自動」規則（沒有就回 null）
create or replace function public.mf_old_find(tel_in text, no_in text)
returns mf_promos language plpgsql security definer set search_path to 'public','extensions' as $$
declare r mf_promos; t text; n text; cnt int;
begin
  t:=mf_tel_norm(tel_in); if length(t)<8 then t:=''; end if;
  n:=upper(btrim(coalesce(no_in,'')));
  if t='' and n='' then return null; end if;
  for r in select * from mf_promos m where m.auto_old and m.active and m.old_before is not null
      and (m.start_at is null or now()>=m.start_at) and (m.end_at is null or now()<=m.end_at)
      order by m.created_at loop
    if r.max_uses is not null then
      select count(*) into cnt from mf_orders where upper(promo_code)=upper(r.code) and status<>'已取消';
      if cnt>=r.max_uses then continue; end if;
    end if;
    if exists(select 1 from mf_orders o where o.status<>'已取消' and o.created_at<r.old_before
        and ((t<>'' and mf_tel_norm(o.tel)=t) or (n<>'' and upper(o.order_no)=n))) then
      return r;
    end if;
  end loop;
  return null;
end $$;
revoke all on function public.mf_old_find(text,text) from public, anon, authenticated;

-- 前台用：這支電話（或這台裝置留下的訂單編號）是不是老客戶？是就回優惠內容（不回代碼）
create or replace function public.mf_check_old(tel_in text, no_in text default '')
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $$
declare r mf_promos; v_by text:='tel';
begin
  r:=mf_old_find(tel_in,'');
  if r.id is null then r:=mf_old_find('',no_in); v_by:='no'; end if;
  if r.id is null then return null; end if;
  return jsonb_build_object('name',r.name,'price',r.price,'gift_mode',r.gift_mode,'promo_buy',r.promo_buy,'promo_free',r.promo_free,'by',v_by);
end $$;
grant execute on function public.mf_check_old(text,text) to anon, authenticated;

-- 手動輸入優惠碼：排除「老客戶自動」那一列
create or replace function public.mf_promo_find(c text, lock_it boolean default false)
returns mf_promos language plpgsql security definer set search_path to 'public','extensions' as $$
declare r mf_promos; n int;
begin
  c:=upper(btrim(coalesce(c,'')));
  if c='' then return null; end if;
  select * into r from mf_promos where upper(code)=c and not auto_old;
  if not found or not r.active then raise exception '優惠碼不正確或已停用'; end if;
  if r.start_at is not null and now()<r.start_at then raise exception '優惠碼尚未開始'; end if;
  if r.end_at is not null and now()>r.end_at then raise exception '優惠碼已過期'; end if;
  if r.max_uses is not null then
    select count(*) into n from mf_orders where upper(promo_code)=c and status<>'已取消';
    if n>=r.max_uses then raise exception '優惠碼已達使用上限'; end if;
  end if;
  return r;
end $$;

-- 下單：有輸入優惠碼就用優惠碼；沒有就看是不是老客戶（電話或 old_no），只套用在主商品，且只會降價不會加價
create or replace function public.mf_place_order(p jsonb)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $$
declare
  it jsonb; pr mf_products; q int; fr int; sub int:=0; shp int:=0; fee int; fo int; up int; pb int; pf int;
  out_items jsonb:='[]'::jsonb; no text; v_deliv text; v_pay text; tries int:=0; v_name text; v_tel text; v_addr text; v_last5 text; v_src text:='';
  pm mf_promos; v_code text:=''; v_auto boolean:=false; v_hit boolean:=false;
begin
  v_name:=btrim(coalesce(p->>'name','')); v_tel:=btrim(coalesce(p->>'tel','')); v_addr:=btrim(coalesce(p->>'addr',''));
  v_deliv:=coalesce(nullif(p->>'delivery',''),'宅配'); v_pay:=coalesce(nullif(p->>'pay',''),'貨到付款');
  v_last5:=regexp_replace(coalesce(p->>'last5',''),'[^0-9]','','g');
  if length(v_name) not between 1 and 40 then raise exception '請填姓名'; end if;
  if v_tel !~ '^[0-9+() -]{8,20}$' then raise exception '電話格式不正確'; end if;
  if v_deliv='宅配' and length(v_addr) not between 5 and 200 then raise exception '請填完整收件地址'; end if;
  if v_deliv<>'宅配' and v_deliv not in (select jsonb_array_elements_text(value) from mf_settings where key='stores') then raise exception '取貨門市不正確'; end if;
  if v_pay not in ('貨到付款','轉帳匯款','門市付款') then raise exception '付款方式不正確'; end if;
  if v_pay<>'轉帳匯款' then v_last5:=''; elsif v_last5<>'' and length(v_last5)<>5 then raise exception '匯款帳號末 5 碼請填 5 個數字'; end if;
  if jsonb_typeof(p->'items')<>'array' or jsonb_array_length(p->'items')=0 or jsonb_array_length(p->'items')>20 then raise exception '購物車是空的'; end if;
  if btrim(coalesce(p->>'promo',''))<>'' then pm:=mf_promo_find(p->>'promo'); v_code:=pm.code;
  else pm:=mf_old_find(v_tel,p->>'old_no'); v_auto:=pm.id is not null; end if;
  for it in select * from jsonb_array_elements(p->'items') loop
    select * into pr from mf_products where id=(it->>'id')::uuid and on_shelf and not sold_out;
    if not found then raise exception '商品已下架或售完，請重新整理頁面'; end if;
    if v_src='' then v_src:=coalesce(pr.source_label,''); end if;
    q:=greatest(1,least(99,coalesce((it->>'qty')::int,1)));
    up:=pr.price; pb:=pr.promo_buy; pf:=pr.promo_free;
    if v_code<>'' then
      if pm.price is not null then up:=pm.price; end if;
      if pm.gift_mode='none' then pb:=0; pf:=0; elsif pm.gift_mode='custom' then pb:=pm.promo_buy; pf:=pm.promo_free; end if;
    elsif v_auto and coalesce(pr.page,'main')='main' then
      v_hit:=true;
      if pm.price is not null and pm.price<pr.price then up:=pm.price; end if;
      if pm.gift_mode='none' then pb:=0; pf:=0; elsif pm.gift_mode='custom' then pb:=pm.promo_buy; pf:=pm.promo_free; end if;
    end if;
    fr:=case when pb>0 and pf>0 then (q/pb)*pf else 0 end;
    sub:=sub+up*q;
    out_items:=out_items||jsonb_build_object('product_id',pr.id,'name',pr.name,'price',up,'orig_price',pr.price,'unit',pr.unit,'qty',q,'free',fr);
  end loop;
  if v_hit then v_code:=pm.code; end if;
  select (value#>>'{}')::int into fee from mf_settings where key='ship_fee';
  select (value#>>'{}')::int into fo from mf_settings where key='free_over';
  if v_deliv='宅配' then shp:=case when sub>=coalesce(fo,0) and coalesce(fo,0)>0 then 0 else coalesce(fee,0) end; end if;
  loop
    no:='MF'||to_char(now() at time zone 'Asia/Taipei','YYMMDD')||'-'||lpad((nextval('mf_order_seq')%10000)::text,4,'0');
    begin
      insert into mf_orders(order_no,name,tel,addr,delivery,pay,note,items,subtotal,ship,total,last5,source,promo_code)
      values(no,v_name,v_tel,case when v_deliv='宅配' then v_addr else '' end,v_deliv,v_pay,left(coalesce(p->>'note',''),300),out_items,sub,shp,sub+shp,v_last5,v_src,v_code);
      exit;
    exception when unique_violation then tries:=tries+1; if tries>5 then raise; end if;
    end;
  end loop;
  return jsonb_build_object('order_no',no,'subtotal',sub,'ship',shp,'total',sub+shp);
end $$;

-- 規則本身（前台上線後才加入，避免舊頁面顯示與實際金額不一致）：
-- insert into mf_promos(code,name,price,gift_mode,promo_buy,promo_free,active,note,auto_old,old_before)
-- select 'OLDFRIEND','老朋友回購價',350,'keep',0,0,true,'系統規則：2026/12/29 改價前下過單的客人自動套用，顧客不需輸入代碼',true,'2026-12-29 00:00+08'
-- where not exists(select 1 from mf_promos where auto_old);

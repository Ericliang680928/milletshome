-- 優惠碼：顧客輸入代碼 → 享優惠單價與（或）自訂贈品方案。於後台「優惠碼」分頁設定。
create table if not exists public.mf_promos(
  id uuid primary key default gen_random_uuid(),
  code text not null,
  name text not null default '',
  price int check (price is null or price>=0),           -- 優惠單價（NT$／罐）；null = 不改價
  gift_mode text not null default 'keep' check (gift_mode in ('keep','none','custom')), -- keep=沿用商品原贈品；none=不贈；custom=下列買 N 送 M
  promo_buy int not null default 0,
  promo_free int not null default 0,
  start_at timestamptz, end_at timestamptz,
  max_uses int check (max_uses is null or max_uses>0),
  active boolean not null default true,
  note text not null default '',
  created_at timestamptz not null default now()
);
create unique index if not exists mf_promos_code_u on public.mf_promos(upper(code));
alter table public.mf_promos enable row level security;           -- 無任何 policy：只能經由下方 SECURITY DEFINER 函式存取
alter table public.mf_orders add column if not exists promo_code text not null default '';

create or replace function public.mf_promo_find(c text, lock_it boolean default false) returns mf_promos
language plpgsql security definer set search_path=public, extensions as $$
declare r mf_promos; n int;
begin
  c:=upper(btrim(coalesce(c,'')));
  if c='' then return null; end if;
  select * into r from mf_promos where upper(code)=c;
  if not found or not r.active then raise exception '優惠碼不正確或已停用'; end if;
  if r.start_at is not null and now()<r.start_at then raise exception '優惠碼尚未開始'; end if;
  if r.end_at is not null and now()>r.end_at then raise exception '優惠碼已過期'; end if;
  if r.max_uses is not null then
    select count(*) into n from mf_orders where upper(promo_code)=c and status<>'已取消';
    if n>=r.max_uses then raise exception '優惠碼已達使用上限'; end if;
  end if;
  return r;
end $$;
revoke all on function public.mf_promo_find(text,boolean) from public, anon, authenticated;

create or replace function public.mf_check_promo(c text) returns jsonb
language plpgsql security definer set search_path=public, extensions as $$
declare r mf_promos;
begin
  r:=mf_promo_find(c);
  if r.id is null then raise exception '請輸入優惠碼'; end if;
  return jsonb_build_object('code',r.code,'name',r.name,'price',r.price,'gift_mode',r.gift_mode,'promo_buy',r.promo_buy,'promo_free',r.promo_free);
end $$;
grant execute on function public.mf_check_promo(text) to anon, authenticated;

-- 下單：套用優惠碼（價格與贈品以伺服器計算為準）
create or replace function public.mf_place_order(p jsonb) returns jsonb
language plpgsql security definer set search_path=public, extensions as $$
declare
  it jsonb; pr mf_products; q int; fr int; sub int:=0; shp int:=0; fee int; fo int; up int; pb int; pf int;
  out_items jsonb:='[]'::jsonb; no text; v_deliv text; v_pay text; tries int:=0; v_name text; v_tel text; v_addr text; v_last5 text; v_src text:='';
  pm mf_promos; v_code text:='';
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
  if btrim(coalesce(p->>'promo',''))<>'' then pm:=mf_promo_find(p->>'promo'); v_code:=pm.code; end if;
  for it in select * from jsonb_array_elements(p->'items') loop
    select * into pr from mf_products where id=(it->>'id')::uuid and on_shelf and not sold_out;
    if not found then raise exception '商品已下架或售完，請重新整理頁面'; end if;
    if v_src='' then v_src:=coalesce(pr.source_label,''); end if;
    q:=greatest(1,least(99,coalesce((it->>'qty')::int,1)));
    up:=pr.price; pb:=pr.promo_buy; pf:=pr.promo_free;
    if v_code<>'' then
      if pm.price is not null then up:=pm.price; end if;
      if pm.gift_mode='none' then pb:=0; pf:=0; elsif pm.gift_mode='custom' then pb:=pm.promo_buy; pf:=pm.promo_free; end if;
    end if;
    fr:=case when pb>0 and pf>0 then (q/pb)*pf else 0 end;
    sub:=sub+up*q;
    out_items:=out_items||jsonb_build_object('product_id',pr.id,'name',pr.name,'price',up,'orig_price',pr.price,'unit',pr.unit,'qty',q,'free',fr);
  end loop;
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
grant execute on function public.mf_place_order(jsonb) to anon, authenticated;

-- 後台
create or replace function public.mf_admin_promos(code text) returns jsonb
language plpgsql security definer set search_path=public, extensions as $$
begin perform mf_chk(code);
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc) from (
    select m.*, (select count(*) from mf_orders o where upper(o.promo_code)=upper(m.code) and o.status<>'已取消')::int as used
    from mf_promos m) x),'[]'::jsonb);
end $$;
create or replace function public.mf_admin_save_promo(code text, p jsonb) returns uuid
language plpgsql security definer set search_path=public, extensions as $$
declare v_id uuid; v_code text; v_mode text; r mf_promos;
begin perform mf_chk(code);
  v_code:=upper(btrim(coalesce(p->>'code','')));
  if v_code !~ '^[A-Z0-9_-]{2,30}$' then raise exception '優惠碼請用 2–30 個英文字母、數字、- 或 _'; end if;
  v_mode:=coalesce(nullif(p->>'gift_mode',''),'keep');
  if v_mode not in ('keep','none','custom') then raise exception '贈品方案不正確'; end if;
  if v_mode='custom' and (coalesce(nullif(p->>'promo_buy','')::int,0)<1 or coalesce(nullif(p->>'promo_free','')::int,0)<1) then raise exception '自訂贈品請填「買幾送幾」（都要 1 以上）'; end if;
  v_id:=nullif(p->>'id','')::uuid;
  if v_id is null then
    insert into mf_promos(code,name,price,gift_mode,promo_buy,promo_free,start_at,end_at,max_uses,active,note)
    values(v_code,btrim(coalesce(p->>'name','')),nullif(p->>'price','')::int,v_mode,
      case when v_mode='custom' then (p->>'promo_buy')::int else 0 end, case when v_mode='custom' then (p->>'promo_free')::int else 0 end,
      nullif(p->>'start_at','')::timestamptz,nullif(p->>'end_at','')::timestamptz,nullif(p->>'max_uses','')::int,coalesce((p->>'active')::boolean,true),left(coalesce(p->>'note',''),300))
    returning id into v_id;
  else
    update mf_promos set code=v_code,name=btrim(coalesce(p->>'name','')),price=nullif(p->>'price','')::int,gift_mode=v_mode,
      promo_buy=case when v_mode='custom' then (p->>'promo_buy')::int else 0 end, promo_free=case when v_mode='custom' then (p->>'promo_free')::int else 0 end,
      start_at=nullif(p->>'start_at','')::timestamptz,end_at=nullif(p->>'end_at','')::timestamptz,max_uses=nullif(p->>'max_uses','')::int,
      active=coalesce((p->>'active')::boolean,true),note=left(coalesce(p->>'note',''),300) where id=v_id;
  end if;
  return v_id;
exception when unique_violation then raise exception '這個優惠碼已經存在，請換一個';
end $$;
create or replace function public.mf_admin_delete_promo(code text, pid uuid) returns void
language plpgsql security definer set search_path=public, extensions as $$
begin perform mf_chk(code); delete from mf_promos where id=pid; end $$;
grant execute on function public.mf_admin_promos(text), public.mf_admin_save_promo(text,jsonb), public.mf_admin_delete_promo(text,uuid) to anon, authenticated;

-- 顧客事後補填／更正匯款帳號末5碼（需訂單編號＋下單電話相符）
create or replace function public.mf_set_last5(no_in text, tel_in text, last5_in text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $$
declare t text; l text; o mf_orders;
begin
  t:=regexp_replace(coalesce(tel_in,''),'[^0-9]','','g'); l:=regexp_replace(coalesce(last5_in,''),'[^0-9]','','g');
  if length(l)<>5 then raise exception '匯款帳號末 5 碼需為 5 位數字'; end if;
  select * into o from mf_orders where upper(order_no)=upper(btrim(coalesce(no_in,''))) and regexp_replace(tel,'[^0-9]','','g')=t;
  if not found then raise exception '找不到這筆訂單，請確認訂單編號與下單電話'; end if;
  if o.pay<>'轉帳匯款' then raise exception '這筆訂單不是轉帳匯款，不需要填寫'; end if;
  if o.status='已取消' then raise exception '這筆訂單已取消'; end if;
  update mf_orders set last5=l where id=o.id;
  return jsonb_build_object('order_no',o.order_no,'last5',l);
end $$;
grant execute on function public.mf_set_last5(text,text,text) to anon, authenticated;

-- 後台「編輯訂單」：mf_admin_update_order(code, oid, p)；金額由伺服器依品項與運費重算，修改前的整筆訂單存入 mf_order_edits
-- （此檔已於 Supabase 執行；留存供重建資料庫時使用）
create table if not exists public.mf_order_edits(id bigint generated always as identity primary key, order_id bigint not null, edited_at timestamptz not null default now(), before jsonb not null);
alter table public.mf_order_edits enable row level security;
revoke all on public.mf_order_edits from anon, authenticated;
-- 函式內容見 Supabase migration「mf_admin_update_order」

// 自助結帳設定：填入 Supabase 專案的值（Project Settings → API）
// anon / publishable key 本來就是公開的，可以放在前端；service_role key 絕對不要放這裡。
window.CHECKOUT_CONFIG = {
  SUPABASE_URL: "https://YOUR-PROJECT.supabase.co",
  SUPABASE_ANON_KEY: "YOUR-ANON-OR-PUBLISHABLE-KEY",
  // 客人付款頁網址；留空則自動使用與 staff.html 同資料夾的 pay.html
  PAY_PAGE_URL: "",
  STORES: ["布萊梅", "貝克街"],
  // 客人付款頁「請店員喝咖啡」小費選項（元）；0 代表「不用了」。單筆上限 2000（資料庫 max_tip()）
  TIP_OPTIONS: [0, 50, 100, 150],
};

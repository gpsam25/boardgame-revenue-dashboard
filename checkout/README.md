# 客人自助 QR 結帳

員工開單 → 桌上顯示／列印 QR Code → 客人用手機掃碼看即時金額 → 綠界付款 → 帳單自動結清，員工端即時跳出「已付款」。

```
員工 staff.html ──開單──▶ Supabase (bills)
                                │  QR: pay.html?t=<帳單代碼>
客人 pay.html ──查帳單（get_bill）─┤
      │ 前往付款
      ▼
Edge Function create-payment ── 鎖定金額、建立綠界訂單 ──▶ 綠界付款頁
                                                            │ 付款成功
Edge Function ecpay-notify ◀──── 綠界伺服器通知（驗章）───────┘
      │ record_payment
      ▼
bills.status = paid ──Realtime──▶ 員工端跳出通知；客人頁顯示「付款完成」
```

## 檔案

| 路徑 | 用途 |
|---|---|
| `checkout/staff.html` | 員工端：登入、開單、顯示 QR、現金結帳、改人數、取消、今日結帳明細 |
| `checkout/pay.html` | 客人端：帳單明細與即時金額、前往付款、付款完成畫面 |
| `checkout/config.js` | 填 Supabase 網址與 anon key |
| `supabase/migrations/…_self_checkout.sql` | 資料表、計費函式、權限 |
| `supabase/functions/create-payment` | 建立綠界訂單 |
| `supabase/functions/ecpay-notify` | 接收綠界付款通知 |

## 計費規則（時段費）

每人費用 ＝ 計費分鐘 ÷ 60 × 每小時單價，超過每人上限以上限計；總額 ＝ 每人費用 × 人數。

- 未滿 `min_minutes`（預設 60 分）以 60 分計
- 之後每 `unit_minutes`（預設 30 分）一級，超過級距 `grace_minutes`（預設 10 分）內不加價
  - 例：70 分 → 1 小時；71 分 → 1.5 小時；100 分 → 1.5 小時；101 分 → 2 小時
- 平日／假日費率在開單時選（依當天星期自動預選，國定假日請手動切換）

**⚠️ 預設價格（平日 60／假日 80 元/小時，上限 240／320）只是範例**，請在 Supabase 的 Table Editor 修改 `pricing_plans`。改完立即生效，進行中的帳單也會以新價格計算。

## 小費（請店員喝咖啡）

客人付款頁可選「不用了／$50／$100／$150／自訂」，跟時段費一起刷卡。

- 選項在 `checkout/config.js` 的 `TIP_OPTIONS` 調整；單筆上限 2000 元（資料庫 `max_tip()`）
- 資料庫分開記錄：`bills.amount` 只有時段費（營收），`bills.tip` 是小費；員工端「營收合計」不含小費，另有小費統計
- 綠界訂單會列兩個品項（時段費、請店員喝咖啡），對帳時一目了然
- 小費會一起撥款到店家的綠界帳戶，再由店內自行分配給店員

金額一律由資料庫的 `quote_bill()` 計算，客人頁面與 Edge Function 都不自己算錢，無法從前端竄改。

## 上線步驟

### 1. 建立 Supabase 專案（免費方案即可）

1. 到 supabase.com 建立專案，區域選 **Northeast Asia (Tokyo)** 或 Singapore
2. SQL Editor → 依檔名順序貼上 `supabase/migrations/` 內的每個 `.sql` 檔執行
3. Authentication → Sign In / Providers：**關閉「Allow new users to sign up」**
4. Authentication → Users → Add user：為每位員工建立帳號（Email + 密碼）
5. 把員工加入名單（SQL Editor）：
   ```sql
   insert into staff (user_id, name)
   select id, '小明' from auth.users where email = 'staff1@example.com';
   ```
6. Table Editor → `pricing_plans`：改成實際價格

### 2. 申請綠界金流

1. 到綠界申請「全方位金流」特約會員（需公司或行號，審核約數個工作天）
2. 審核通過後在綠界廠商後台取得 **MerchantID、HashKey、HashIV**
3. 申請期間可先用綠界公開的測試商店（`ECPAY_ENV=stage`）：
   MerchantID `3002607`、HashKey `pwFHCqoQZGmho4w6`、HashIV `EkRm7iFT261dpevs`，
   測試信用卡 `4311-9522-2222-2222`，安全碼 `222`，有效期限任何未來日期

### 3. 部署 Edge Functions

```bash
npm i -g supabase            # 或 brew install supabase/tap/supabase
supabase login
supabase link --project-ref <你的 project ref>

supabase secrets set \
  ECPAY_ENV=stage \
  ECPAY_MERCHANT_ID=3002607 \
  ECPAY_HASH_KEY=pwFHCqoQZGmho4w6 \
  ECPAY_HASH_IV=EkRm7iFT261dpevs \
  PAY_PAGE_URL=https://<你的網域>/checkout/pay.html

supabase functions deploy create-payment --no-verify-jwt
supabase functions deploy ecpay-notify --no-verify-jwt
```

選用設定：

| 變數 | 預設 | 說明 |
|---|---|---|
| `ECPAY_CHOOSE_PAYMENT` | `ALL` | 只開信用卡可設 `Credit` |
| `ECPAY_IGNORE_PAYMENT` | `ATM#CVS#BARCODE#WebATM` | 排除客人離店後才付的方式；設空字串則全部開放 |

### 4. 發布網頁

1. 修改 `checkout/config.js`，填入 Supabase Project URL 與 anon（publishable）key
2. 把整個 repo 發布到 GitHub Pages（Settings → Pages → Deploy from branch）或任何靜態主機
3. 員工端：`https://<網域>/checkout/staff.html`（建議加到店內平板主畫面）
4. 測試一輪：開單 → 掃 QR → 用測試卡付款 → 確認員工端跳出「已自助付款」

### 5. 正式上線

`supabase secrets set ECPAY_ENV=prod ECPAY_MERCHANT_ID=… ECPAY_HASH_KEY=… ECPAY_HASH_IV=…`，不必重新部署。

## 例外處理

- **客人付款中途離開**：帳單維持「進行中」，可再次付款，金額會以新的時間重算
- **重複付款**（例如開了兩個付款頁都付了）：員工端頂部會出現黃色警示，請到綠界後台退款
- **客人要付現金**：員工端「現金／其他」，可輸入付款方式與實收金額（折扣）
- **有人晚到**：員工端「改人數」，或另開一張單
- **QR 外流**：帳單代碼為 32 碼隨機字串；結帳或取消後就無法再付款

## 測試

```bash
node --test supabase/tests/ecpay.test.ts     # 綠界檢查碼（含官方範例）
bash supabase/tests/run_sql_tests.sh          # 計費、付款流程、權限（需本機 PostgreSQL 15+）
```

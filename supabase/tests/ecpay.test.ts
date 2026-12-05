// node --test supabase/tests/ecpay.test.ts
import { test } from "node:test";
import assert from "node:assert/strict";
import { buildCheckoutParams, checkMacValue, taipeiTradeDate, verifyCheckMacValue } from "../functions/_shared/ecpay.ts";

// 綠界官方文件公開的測試商店與範例
const KEY = "pwFHCqoQZGmho4w6", IV = "EkRm7iFT261dpevs";

test("CheckMacValue 與綠界文件範例一致", async () => {
  const p = {
    ChoosePayment: "ALL", EncryptType: "1", ItemName: "Apple iphone 15", MerchantID: "3002607",
    MerchantTradeDate: "2023/03/12 15:30:23", MerchantTradeNo: "ecpay20230312153023",
    PaymentType: "aio", ReturnURL: "https://www.ecpay.com.tw/receive.php",
    TotalAmount: "30000", TradeDesc: "促銷方案",
  };
  assert.equal(await checkMacValue(p, KEY, IV), "6C51C9E6888DE861FD62FB1DD17029FC742634498FD813DC43D4243B5685B840");
});

test("排序不分大小寫、忽略 CheckMacValue 本身", async () => {
  const a = await checkMacValue({ b: "1", A: "2" }, KEY, IV);
  const b = await checkMacValue({ A: "2", b: "1", CheckMacValue: "x" }, KEY, IV);
  assert.equal(a, b);
});

test("建立的參數可通過驗章，竄改金額則失敗", async () => {
  const p = await buildCheckoutParams({
    merchantId: "3002607", hashKey: KEY, hashIV: IV, merchantTradeNo: "BG261205153000ABC123",
    amount: 480, itemName: "布萊梅 時段費 4人 x 2小時", tradeDesc: "布萊梅 桌遊時段費 A3",
    returnURL: "https://x.supabase.co/functions/v1/ecpay-notify", clientBackURL: "https://e.com/pay.html?t=ab",
    ignorePayment: "ATM#CVS", now: new Date("2026-12-05T07:30:00Z"),
  });
  assert.equal(p.MerchantTradeDate, "2026/12/05 15:30:00");
  assert.ok(await verifyCheckMacValue(p, KEY, IV));
  assert.ok(!(await verifyCheckMacValue({ ...p, TotalAmount: "1" }, KEY, IV)));
  assert.ok(!(await verifyCheckMacValue({ ...p, CheckMacValue: "" }, KEY, IV)));
  await assert.rejects(buildCheckoutParams({ ...p, merchantId: "x", hashKey: KEY, hashIV: IV, merchantTradeNo: "x", amount: 0, itemName: "", tradeDesc: "", returnURL: "" } as never));
});

test("台灣時間午夜顯示 00 時", () => {
  assert.equal(taipeiTradeDate(new Date("2026-12-04T16:00:05Z")), "2026/12/05 00:00:05");
});

test("多品項以 # 串接，品項內的 # 會被移除", async () => {
  const p = await buildCheckoutParams({
    merchantId: "3002607", hashKey: KEY, hashIV: IV, merchantTradeNo: "BG1", amount: 220,
    itemName: ["布萊梅 時段費 2人 x 1小時 120元", "請店員喝咖啡 #100元"], tradeDesc: "t", returnURL: "https://x",
  });
  assert.equal(p.ItemName, "布萊梅 時段費 2人 x 1小時 120元#請店員喝咖啡 100元");
  assert.ok(await verifyCheckMacValue(p, KEY, IV));
});

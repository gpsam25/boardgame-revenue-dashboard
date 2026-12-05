// 綠界付款結果通知（ReturnURL，server-to-server）
// 驗證 CheckMacValue 後寫入資料庫；必須回應純文字 "1|OK"，否則綠界會重送。
import { verifyCheckMacValue, type Params } from "../_shared/ecpay.ts";
import { adminClient, ecpayConfig } from "../_shared/env.ts";

const text = (s: string, status = 200) =>
  new Response(s, { status, headers: { "Content-Type": "text/plain; charset=utf-8" } });

Deno.serve(async (req) => {
  if (req.method !== "POST") return text("method not allowed", 405);

  const cfg = ecpayConfig();
  const form = await req.formData();
  const params: Params = {};
  for (const [k, v] of form.entries()) params[k] = String(v);

  if (!(await verifyCheckMacValue(params, cfg.hashKey, cfg.hashIV))) {
    console.warn("ecpay-notify: bad CheckMacValue", params.MerchantTradeNo);
    return text("0|CheckMacValue Error", 400);
  }
  if (params.MerchantID !== cfg.merchantId) {
    console.warn("ecpay-notify: wrong MerchantID", params.MerchantID);
    return text("0|MerchantID Error", 400);
  }

  // 正式環境中，從綠界後台「模擬付款」不算真的收到錢
  const simulated = params.SimulatePaid === "1";
  const success = params.RtnCode === "1" && !(simulated && cfg.mode === "prod");

  const { data, error } = await adminClient().rpc("record_payment", {
    p_trade_no: params.MerchantTradeNo,
    p_success: success,
    p_amount: Number.parseInt(params.TradeAmt, 10),
    p_provider_trade_no: params.TradeNo ?? null,
    p_payment_type: params.PaymentType ?? null,
    p_payload: params,
  });
  if (error) {
    console.error("record_payment failed", error);
    return text("0|DB Error", 500); // 讓綠界稍後重送
  }

  if (data !== "paid" && data !== "already_paid") {
    console.warn("ecpay-notify:", data, params.MerchantTradeNo, params.RtnCode, params.RtnMsg);
  }
  return text("1|OK");
});

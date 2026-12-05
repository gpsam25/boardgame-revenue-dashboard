// 客人按「前往付款」：鎖定金額、建立綠界訂單，回傳要自動送出的表單欄位
// POST { token: string, tip?: number, back_url?: string }
import { buildCheckoutParams, ECPAY_ENDPOINTS } from "../_shared/ecpay.ts";
import { adminClient, corsHeaders, ecpayConfig, env } from "../_shared/env.ts";

const ERRORS: Record<string, [number, string]> = {
  BILL_NOT_FOUND: [404, "找不到這張帳單"],
  BILL_NOT_OPEN: [409, "這張帳單已結帳或已取消"],
  ZERO_AMOUNT: [409, "目前沒有應付金額"],
  BAD_TIP: [400, "小費金額不正確"],
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json; charset=utf-8" },
  });
}

// 只允許跳回設定好的客人付款頁網域，避免被拿來當跳板
function safeBackUrl(candidate: unknown, token: string): string | undefined {
  const base = Deno.env.get("PAY_PAGE_URL");
  if (!base) return undefined;
  const fallback = `${base}${base.includes("?") ? "&" : "?"}t=${encodeURIComponent(token)}`;
  if (typeof candidate !== "string") return fallback;
  try {
    const u = new URL(candidate), b = new URL(base);
    return u.origin === b.origin && u.pathname === b.pathname ? u.toString() : fallback;
  } catch {
    return fallback;
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405);

  let body: { token?: unknown; tip?: unknown; back_url?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: "bad json" }, 400);
  }
  const token = typeof body.token === "string" ? body.token : "";
  if (!/^[0-9a-f]{32,64}$/.test(token)) return json({ error: "找不到這張帳單" }, 404);
  const tip = body.tip === undefined || body.tip === null ? 0 : body.tip;
  if (typeof tip !== "number" || !Number.isInteger(tip) || tip < 0) return json({ error: ERRORS.BAD_TIP[1] }, 400);

  const cfg = ecpayConfig();
  const db = adminClient();
  const { data, error } = await db.rpc("begin_payment", { p_token: token, p_provider: "ecpay", p_tip: tip });
  if (error) {
    const code = Object.keys(ERRORS).find((k) => error.message.includes(k));
    if (code) return json({ error: ERRORS[code][1], code }, ERRORS[code][0]);
    console.error("begin_payment failed", error);
    return json({ error: "暫時無法建立付款，請洽櫃台" }, 500);
  }

  const q = data.quote;
  const hours = Math.round((q.billable_minutes / 60) * 10) / 10;
  const itemName = [`${data.store} 時段費 ${data.party_size}人 x ${hours}小時` + (q.capped ? "(已達上限)" : "") + ` ${data.fee}元`];
  if (data.tip > 0) itemName.push(`請店員喝咖啡 ${data.tip}元`);

  const fields = await buildCheckoutParams({
    merchantId: cfg.merchantId,
    hashKey: cfg.hashKey,
    hashIV: cfg.hashIV,
    merchantTradeNo: data.merchant_trade_no,
    amount: data.amount,
    itemName,
    tradeDesc: `${data.store} 桌遊時段費` + (data.label ? ` ${data.label}` : ""),
    returnURL: `${env("SUPABASE_URL")}/functions/v1/ecpay-notify`,
    clientBackURL: safeBackUrl(body.back_url, token),
    choosePayment: cfg.choosePayment,
    ignorePayment: cfg.ignorePayment || undefined,
  });

  return json({
    action: ECPAY_ENDPOINTS[cfg.mode],
    fields,
    amount: data.amount,
    fee: data.fee,
    tip: data.tip,
    quote: q,
  });
});

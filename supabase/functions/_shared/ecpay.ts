// 綠界 ECPay 全方位金流（AIO）共用工具
// 規格：https://developers.ecpay.com.tw/?p=2902 （CheckMacValue 檢查碼機制）
// 只用 Web Crypto，Deno（Supabase Edge Functions）與 Node 皆可執行。

export type Params = Record<string, string>;

export const ECPAY_ENDPOINTS = {
  stage: "https://payment-stage.ecpay.com.tw/Cashier/AioCheckOut/V5",
  prod: "https://payment.ecpay.com.tw/Cashier/AioCheckOut/V5",
} as const;

// 等同 .NET HttpUtility.UrlEncode 後轉小寫（綠界指定的編碼方式）
function dotnetUrlEncodeLower(s: string): string {
  return encodeURIComponent(s)
    .replace(/%20/g, "+")
    .replace(/'/g, "%27")
    .replace(/~/g, "%7e")
    .toLowerCase();
}

async function sha256HexUpper(s: string): Promise<string> {
  const buf = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return Array.from(new Uint8Array(buf))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("")
    .toUpperCase();
}

export async function checkMacValue(params: Params, hashKey: string, hashIV: string): Promise<string> {
  const keys = Object.keys(params)
    .filter((k) => k !== "CheckMacValue")
    .sort((a, b) => {
      const x = a.toLowerCase(), y = b.toLowerCase();
      return x < y ? -1 : x > y ? 1 : 0;
    });
  const raw = `HashKey=${hashKey}&` + keys.map((k) => `${k}=${params[k]}`).join("&") + `&HashIV=${hashIV}`;
  return sha256HexUpper(dotnetUrlEncodeLower(raw));
}

// 固定時間比較，避免時序攻擊
export function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

export async function verifyCheckMacValue(params: Params, hashKey: string, hashIV: string): Promise<boolean> {
  const got = (params.CheckMacValue || "").toUpperCase();
  if (!got) return false;
  return safeEqual(got, await checkMacValue(params, hashKey, hashIV));
}

// 綠界要求的 MerchantTradeDate：yyyy/MM/dd HH:mm:ss（台灣時間）
export function taipeiTradeDate(d = new Date()): string {
  const parts = Object.fromEntries(
    new Intl.DateTimeFormat("en-GB", {
      timeZone: "Asia/Taipei",
      year: "numeric", month: "2-digit", day: "2-digit",
      hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false,
    }).formatToParts(d).map((p) => [p.type, p.value]),
  );
  const hour = parts.hour === "24" ? "00" : parts.hour;
  return `${parts.year}/${parts.month}/${parts.day} ${hour}:${parts.minute}:${parts.second}`;
}

// 綠界 ItemName／TradeDesc 不接受部分符號，保守地移除
export function sanitizeText(s: string, max: number): string {
  return s.replace(/[#&<>"'`\\]/g, " ").replace(/\s+/g, " ").trim().slice(0, max);
}

export interface CheckoutInput {
  merchantId: string;
  hashKey: string;
  hashIV: string;
  merchantTradeNo: string;
  amount: number;
  itemName: string | string[];   // 多品項以陣列傳入，會以 # 串接（綠界格式）
  tradeDesc: string;
  returnURL: string;       // 綠界伺服器通知（server-to-server）
  clientBackURL?: string;  // 付款頁「返回商店」按鈕
  choosePayment?: string;  // 預設 ALL
  ignorePayment?: string;  // 例：ATM#CVS#BARCODE
  customField1?: string;
  now?: Date;
}

export async function buildCheckoutParams(i: CheckoutInput): Promise<Params> {
  if (!Number.isInteger(i.amount) || i.amount <= 0) throw new Error("amount must be a positive integer");
  const p: Params = {
    MerchantID: i.merchantId,
    MerchantTradeNo: i.merchantTradeNo,
    MerchantTradeDate: taipeiTradeDate(i.now),
    PaymentType: "aio",
    TotalAmount: String(i.amount),
    TradeDesc: sanitizeText(i.tradeDesc, 200),
    ItemName: (Array.isArray(i.itemName) ? i.itemName : [i.itemName]).map((x) => sanitizeText(x, 200)).join("#").slice(0, 400),
    ReturnURL: i.returnURL,
    ChoosePayment: i.choosePayment || "ALL",
    EncryptType: "1",
  };
  if (i.clientBackURL) p.ClientBackURL = i.clientBackURL;
  if (i.ignorePayment) p.IgnorePayment = i.ignorePayment;
  if (i.customField1) p.CustomField1 = i.customField1.slice(0, 50);
  p.CheckMacValue = await checkMacValue(p, i.hashKey, i.hashIV);
  return p;
}

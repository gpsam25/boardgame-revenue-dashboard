import { createClient } from "jsr:@supabase/supabase-js@2";

export function env(name: string, fallback?: string): string {
  const v = Deno.env.get(name) ?? fallback;
  if (v === undefined || v === "") throw new Error(`missing env ${name}`);
  return v;
}

export function adminClient() {
  return createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), {
    auth: { persistSession: false },
  });
}

export function ecpayConfig() {
  const mode = env("ECPAY_ENV", "stage");
  if (mode !== "stage" && mode !== "prod") throw new Error("ECPAY_ENV must be stage or prod");
  return {
    mode: mode as "stage" | "prod",
    merchantId: env("ECPAY_MERCHANT_ID"),
    hashKey: env("ECPAY_HASH_KEY"),
    hashIV: env("ECPAY_HASH_IV"),
    choosePayment: Deno.env.get("ECPAY_CHOOSE_PAYMENT") || "ALL",
    // 預設排除 ATM／超商代碼／條碼：客人離店後才付款不適合現場結帳
    ignorePayment: Deno.env.get("ECPAY_IGNORE_PAYMENT") ?? "ATM#CVS#BARCODE#WebATM",
  };
}

export const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

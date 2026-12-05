import assert from "node:assert/strict";
import { readFileSync, existsSync } from "node:fs";
import { cashDifferenceRequiresReason, parseDailyCloseRole } from "../src/lib/dailyClosePolicy.mjs";

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
const route = read("../src/app/api/daily-close/route.ts");
assert.equal(existsSync(new URL("../src/app/api/daily-close/prep/route.ts", import.meta.url)), false, "obsolete prepare-only endpoint removed");
const pageShell = read("../src/app/admin/(protected)/daily-close/page.tsx");
const page = read("../src/app/admin/(protected)/daily-close/DailyCloseClient.tsx");
assert.match(pageShell, /dynamic\(\(\) => import\("\.\/DailyCloseClient"\)/);
assert.match(pageShell, /ssr:\s*false/, "Daily Close cold load defers its client-only workspace until hydration");
const reportRoute = read("../src/app/api/reports/daily-close/route.ts");
const report = read("../src/lib/dailyCloseReport.ts");
const money = read("../src/lib/dailyCloseMoney.ts");
const guardedWrites = [
  read("../src/app/api/pos/route.ts"),
  read("../src/app/api/ingredients/adjust/route.ts"),
  read("../src/app/api/cash-movements/route.ts"),
  read("../src/app/api/orders/[id]/cancel/route.ts"),
];

assert.equal(parseDailyCloseRole("owner"), "owner");
assert.equal(parseDailyCloseRole("staff"), "staff");
assert.equal(parseDailyCloseRole("manager"), null, "unknown roles fail closed");
assert.equal(cashDifferenceRequiresReason(0), false, "exact cash does not require a reason");
assert.equal(cashDifferenceRequiresReason(0.001), false, "difference uses money rounding");
assert.equal(cashDifferenceRequiresReason(-0.01), true, "cash shortage requires a reason");
assert.equal(cashDifferenceRequiresReason(0.01), true, "cash overage requires a reason");

assert.match(route, /opening_cash_float is required/);
assert.match(route, /opening_cash_float must be a non-negative number/);
assert.match(route, /status: "draft"/);
assert.match(route, /code: "DAILY_CLOSE_ALREADY_EXISTS"/);
assert.match(route, /parseDailyCloseRole\(membership\.role\)/);
const patchRoute = route.slice(route.indexOf("export async function PATCH"));
assert.doesNotMatch(patchRoute, /if \(role !== "owner"\)/, "staff and owner may finalize");
assert.match(route, /canFinalize: true/);
assert.match(route, /opening_cash_reported_by: auth.user.id/);
assert.match(route, /countedCash = validateCountedCash\(body\.counted_cash\)/, "owner finalization requires counted cash");
assert.match(route, /finalize_daily_close_atomic/, "finalization delegates snapshot computation to the locked database transaction");
assert.doesNotMatch(route, /p_snapshot:|p_cash_difference:/, "finalization does not send caller-computed financial results");
assert.match(route, /code: "CASH_DIFFERENCE_REASON_REQUIRED"/);
assert.match(route, /existingRecord\.status !== "draft"/, "closed rows cannot be finalized again");

assert.match(route, /if \(historyParam === "1"\)[\s\S]*if \(role !== "owner"\)/, "daily-close history is owner-only");
assert.match(reportRoute, /if \(role === "staff"\)/, "staff receives a reduced daily-close report");
assert.match(reportRoute, /cashInTotal: responseReport\.cashMovements\.cashInTotal/);
assert.match(reportRoute, /cashOutTotal: responseReport\.cashMovements\.cashOutTotal/);

assert.match(page, /permissions === null \|\| role !== "owner"/, "staff does not request close history");
assert.match(page, /กำลังโหลดข้อมูลปลายวัน/, "loading state stays neutral before owner/staff role resolves");
assert.match(page, /const staffDailyClose = role === "staff"/);
assert.match(page, /if \(staffDailyClose\)[\s\S]*onClick=\{handleClose\}/);
assert.doesNotMatch(page, /handlePrepareDraft|บันทึกให้เจ้าของตรวจ|รอเจ้าของตรวจและปิดยอด/);
assert.match(page, /นับเงินในลิ้นชักและปิดยอดของวันนี้/);
assert.match(page, /ขาด \/ เกิน \(คำนวณสด\)/);
assert.match(page, /หมายเหตุ \/ สาเหตุ \{cashDifferenceNeedsReason \? "\(จำเป็น\)"/);
assert.match(page, /!countedCashIsValid \|\| !closeReasonIsValid/, "owner submit is disabled until required inputs are complete");
assert.match(page, /disabled=\{closeLoading \|\| loading \|\| !countedCashIsValid \|\| !closeReasonIsValid\}/, "staff save is disabled without counted cash or a required reason");
assert.doesNotMatch(page, /รอเจ้าของตรวจและปิดยอด/);
assert.match(page, /เงินสดที่ผู้ปิดยอดรายงาน/);
const hardening = read("../supabase/migrations/20261204045744_staff_daily_close_hardening.sql");
assert.match(hardening, /v_actor is null or v_role is null or v_role not in/);
assert.match(hardening, /revoke insert, update, delete, truncate, references, trigger on public\.daily_closes from public, anon, authenticated/);
assert.ok(hardening.indexOf("public.lock_business_day") < hardening.indexOf("from public.orders"));
assert.match(hardening, /closed_by=v_actor/);
assert.match(hardening, /CASH_DIFFERENCE_REASON_REQUIRED/);
assert.match(hardening, /revoke insert, update, delete, truncate, references, trigger on public\.cash_movements/);
assert.match(hardening, /new\.cancelled_by_user_id := auth\.uid\(\)/);
assert.match(hardening, /CANCELLATION_ACTOR_IMMUTABLE/);
assert.match(hardening, /adjust_legacy_stock_atomic/);
assert.match(hardening, /STOCK_ADJUSTMENT_REASON_REQUIRED/);
assert.match(hardening, /actor_user_id,adjustment_reason/);
assert.match(guardedWrites[1], /adjust_legacy_stock_atomic/);
assert.match(hardening, /create table public\.daily_close_verifications/);
assert.match(hardening, /m\.role=\x27owner\x27/);
assert.match(hardening, /revoke all on public\.daily_close_verifications from public,anon,authenticated/);
assert.match(page, /ตรวจสอบยอดโดยเจ้าของ \(ไม่บังคับ\)/);
assert.match(report, /cancelledByUserId: row\.cancelled_by_user_id/);

assert.match(money, /openingCash[\s\S]*paidCashSales[\s\S]*cashIn[\s\S]*cashOut/);
assert.match(report, /const paidCashSales = report\.payments\.cash\.sales/);
assert.doesNotMatch(report, /expectedCash[\s\S]{0,160}promptPay/, "PromptPay is not included in expected drawer cash");
assert.match(reportRoute, /applyFinalizedDailyCloseSnapshot\(report, row\)/, "finalized reports use the stored snapshot");
assert.match(reportRoute, /\.in\("status", \["closed", "approved"\]\)/, "closed and approved both use finalized snapshots");
assert.match(report, /summary: "stored_snapshot"/);
assert.match(report, /paymentTotals: "stored_snapshot"/);
assert.match(report, /paymentOrderCounts: "current_not_snapshot"/);
assert.match(page, /ยอดสรุปและยอดแยกตามวิธีชำระเงินถูกเก็บไว้ตอนปิดยอดแล้ว จึงแก้ย้อนหลังไม่ได้/);
assert.match(page, /วันนี้ยังไม่ปิดยอด ตัวเลขจึงอาจเปลี่ยนได้หากมีการแก้ไขรายการขาย/);
assert.match(page, /border-emerald-500\/30 bg-emerald-500\/10[^\n]*text-text-primary/, "finalized banner uses readable theme text");
assert.match(page, /border-amber-500\/30 bg-amber-500\/10[^\n]*text-text-primary/, "live banner uses readable theme text");
assert.doesNotMatch(page, /dark:text-(?:emerald|amber)-100/, "daily-close banners do not use washed-out dark text overrides");
assert.match(page, /cashDifferenceNeedsReason && !closeReasonIsValid \? \(/, "cash difference warning disappears as soon as a reason is valid");
assert.match(page, /isCloseFinalized \? "ยอดที่บันทึกไว้ตอนปิดยอด"/, "finalized totals are not paired with live payment counts");
assert.match(route, /finalize_daily_close_atomic/, "final close uses the canonical atomic database writer");
for (const guardedWrite of guardedWrites) {
  assert.match(guardedWrite, /(?:checkDailyClose\(|atomic|canonical business-day)/, "post-close operational guard remains connected");
}

for (const source of [route, reportRoute]) {
  assert.doesNotMatch(source, /error:\s*(?:auth|membership|existing|insert|update|close|finalized)\w*Error\.message/);
  assert.match(source, /Unexpected server error/, "unexpected failures use a stable sanitized response");
}

console.log("daily close owner/staff flow assertions passed");

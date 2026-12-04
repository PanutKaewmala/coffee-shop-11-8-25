import "server-only";

import { NextRequest, NextResponse } from "next/server";
import { getServerIdentity, getSupabaseServer } from "@/lib/supabaseServer";

export async function POST(req: NextRequest) {
    try {
        const identity = await getServerIdentity();
        if (!identity.user) return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
        if (identity.currentShopRole !== "owner") return NextResponse.json({ error: "Owner required" }, { status: 403 });
        if (!identity.currentShopId || !identity.currentBranchId) return NextResponse.json({ error: "No valid branch selected" }, { status: 409 });
        const raw: unknown = await req.json().catch(() => null);
        if (!raw || typeof raw !== "object") return NextResponse.json({ error: "Invalid body" }, { status: 400 });
        const body = raw as Record<string, unknown>;
        const date = body.business_date;
        if (typeof date !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(date) || !Number.isFinite(Date.parse(date)) || new Date(date).toISOString().slice(0,10) !== date)
            return NextResponse.json({ error: "Invalid date" }, { status: 400 });
        const cash = body.verified_cash ?? null;
        const transfer = body.verified_promptpay ?? null;
        const valid = (n: unknown): n is number | null => n === null || (typeof n === "number" && Number.isFinite(n) && n >= 0);
        if (!valid(cash) || !valid(transfer) || (cash === null && transfer === null))
            return NextResponse.json({ error: "กรุณาระบุยอดที่ตรวจสอบได้อย่างน้อยหนึ่งช่อง" }, { status: 400 });
        const supabase = await getSupabaseServer();
        const { data, error } = await supabase.rpc("record_daily_close_verification", {
            p_shop_id: identity.currentShopId, p_branch_id: identity.currentBranchId,
            p_business_date: date, p_cash: cash, p_promptpay: transfer,
            p_note: typeof body.note === "string" ? body.note.trim().slice(0,500) : null,
        });
        if (error) {
            if (error.message.includes("VERIFICATION_DIFFERENCE_REASON_REQUIRED"))
                return NextResponse.json({ error: "พบส่วนต่าง กรุณาระบุหมายเหตุ หากยังไม่ทราบสาเหตุให้ระบุว่ายังไม่ทราบสาเหตุ" }, { status: 400 });
            if (error.message.includes("DAILY_CLOSE_NOT_FINALIZED"))
                return NextResponse.json({ error: "ต้องปิดยอดก่อนบันทึกผลตรวจสอบ" }, { status: 409 });
            if (error.code === "42501") return NextResponse.json({ error: "Owner required" }, { status: 403 });
            console.error("[daily-close-verification] rpc_failed", error);
            return NextResponse.json({ error: "บันทึกผลตรวจสอบไม่สำเร็จ" }, { status: 500 });
        }
        return NextResponse.json({ verification: data }, { status: 201 });
    } catch (error) {
        console.error("[daily-close-verification] unexpected", error);
        return NextResponse.json({ error: "บันทึกผลตรวจสอบไม่สำเร็จ" }, { status: 500 });
    }
}

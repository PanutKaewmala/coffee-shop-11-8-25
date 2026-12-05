// Manual stock adjustment is performed atomically by the authenticated database RPC.
import { NextRequest, NextResponse } from "next/server";
import { getServerIdentity, getSupabaseServer } from "@/lib/supabaseServer";

export const dynamic = "force-dynamic";

export async function POST(req: NextRequest) {
    try {
        const identity = await getServerIdentity();
        if (!identity.user) return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
        if (!identity.currentShopRole || !identity.currentShopId || !identity.currentBranchId)
            return NextResponse.json({ error: "No valid shop or branch selected" }, { status: 403 });
        const raw: unknown = await req.json().catch(() => null);
        if (!raw || typeof raw !== "object") return NextResponse.json({ error: "Invalid body" }, { status: 400 });
        const body = raw as Record<string, unknown>;
        const id = body.ingredient_id;
        if (typeof id !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id))
            return NextResponse.json({ error: "Invalid ingredient_id" }, { status: 400 });
        const reason = body.reason;
        if (reason !== "in" && reason !== "waste" && reason !== "deduct" && reason !== "count")
            return NextResponse.json({ error: "กรุณาระบุเหตุผลการปรับสต็อก" }, { status: 400 });
        const quantity = reason === "count" ? body.counted_stock : body.amount;
        if (typeof quantity !== "number" || !Number.isFinite(quantity))
            return NextResponse.json({ error: "จำนวนไม่ถูกต้อง" }, { status: 400 });
        const note = typeof body.note === "string" ? body.note.trim().slice(0,500) : null;
        if (reason !== "in" && !note) return NextResponse.json({ error: "กรุณาระบุรายละเอียดการปรับสต็อก" }, { status: 400 });
        const supabase = await getSupabaseServer();
        const { data, error } = await supabase.rpc("adjust_legacy_stock_atomic", {
            p_shop_id: identity.currentShopId, p_branch_id: identity.currentBranchId,
            p_ingredient_id: id, p_mode: reason === "count" ? "set" : "delta", p_quantity: quantity, p_reason: reason, p_note: note,
        });
        if (error) {
            if (error.message.includes("BUSINESS_DAY_CLOSED")) return NextResponse.json({ error: "ปิดยอดของวันนี้แล้ว ไม่สามารถปรับสต็อกได้", code: "BUSINESS_DAY_CLOSED" }, { status: 409 });
            if (error.message.includes("INSUFFICIENT_STOCK")) return NextResponse.json({ error: "จำนวนที่ตัดมากกว่าสต็อกคงเหลือ" }, { status: 400 });
            if (error.message.includes("INGREDIENT_NOT_FOUND")) return NextResponse.json({ error: "ไม่พบวัตถุดิบในสาขานี้" }, { status: 404 });
            if (error.code === "22023") return NextResponse.json({ error: "ข้อมูลการปรับสต็อกไม่ถูกต้อง" }, { status: 400 });
            if (error.code === "42501") return NextResponse.json({ error: "ไม่มีสิทธิ์ปรับสต็อก" }, { status: 403 });
            console.error("[stock-adjustment] atomic_failed", error);
            return NextResponse.json({ error: "ปรับสต็อกไม่สำเร็จ" }, { status: 500 });
        }
        return NextResponse.json({ success: true, ...(data as Record<string, unknown>) });
    } catch (error) {
        console.error("[stock-adjustment] unexpected", error);
        return NextResponse.json({ error: "ปรับสต็อกไม่สำเร็จ" }, { status: 500 });
    }
}

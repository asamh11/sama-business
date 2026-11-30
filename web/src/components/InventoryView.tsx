"use client";
import { type FormEvent, useCallback, useEffect, useRef, useState } from "react";
import { Package, Pencil, Plus, RefreshCw, X } from "lucide-react";
import { supabase } from "@/lib/supabase";
import { formatMinor, parseMinor } from "@/lib/money";
import { resolveBranchSelection } from "@/lib/branch-selection";

type Branch = { id: string; name: string };
type Currency = { code: string; decimals: number; display_name?: string; symbol?: string };
type Product = {
  id: string; sku: string; name: string; unit: string; currency: string;
  price_minor: string; cost_minor: string; tax_bp: number; track_stock: boolean; is_active?: boolean;
};
type Props = {
  orgId: string; role: string | null; branches: Branch[]; currencies: Currency[]; defaultCurrency: string;
  notify: (type: "ok" | "err", text: string) => void;
};

const fmtQty = (q: string) => formatMinor(q, 3).replace(/\.0+$/, "").replace(/(\.\d*?[1-9])0+$/, "$1");
const minorToInput = (value: string | number, decimals: number) => {
  const raw = BigInt(value).toString().padStart(decimals + 1, "0");
  return decimals ? `${raw.slice(0, -decimals)}.${raw.slice(-decimals)}` : raw;
};

export function InventoryView({ orgId, role, branches, currencies, defaultCurrency, notify }: Props) {
  const notifyRef = useRef(notify);
  notifyRef.current = notify;
  const loadRequestRef = useRef(0);
  const lastOrgRef = useRef(orgId);
  const lastBranchRef = useRef("");
  const [busy, setBusy] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [selectedBranchId, setSelectedBranchId] = useState("");
  const [products, setProducts] = useState<Product[]>([]);
  const [stock, setStock] = useState<Record<string, string>>({});
  const [unassignedStock, setUnassignedStock] = useState<Record<string, string>>({});
  const [search, setSearch] = useState("");
  const [sku, setSku] = useState("");
  const [name, setName] = useState("");
  const [unit, setUnit] = useState("قطعة");
  const [curr, setCurr] = useState(defaultCurrency || currencies[0]?.code || "USD");
  const [price, setPrice] = useState("");
  const [cost, setCost] = useState("");
  const [tax, setTax] = useState("0");
  const [track, setTrack] = useState(true);
  const [editingProductId, setEditingProductId] = useState<string | null>(null);
  const [adjustProductId, setAdjustProductId] = useState("");
  const [adjustDirection, setAdjustDirection] = useState<"in" | "out">("in");
  const [adjustQty, setAdjustQty] = useState("");
  const [adjustUnitCost, setAdjustUnitCost] = useState("");
  const [adjustReason, setAdjustReason] = useState("");
  const [adjustRequestKey, setAdjustRequestKey] = useState("");
  const [transferTargetBranchId, setTransferTargetBranchId] = useState("");
  const [transferProductId, setTransferProductId] = useState("");
  const [transferQty, setTransferQty] = useState("");
  const [transferReason, setTransferReason] = useState("");
  const [transferRequestKey, setTransferRequestKey] = useState("");

  const decOf = (c: string) => currencies.find((x) => x.code === c)?.decimals ?? 2;
  const canEdit = role ? ["owner", "admin", "accountant"].includes(role) : false;
  const inventoryOperationPending = Boolean(adjustRequestKey || transferRequestKey);

  const load = useCallback(async () => {
    if (!orgId) return;
    const requestId = ++loadRequestRef.current;
    const orgChanged = lastOrgRef.current !== orgId;
    const branchChanged = lastBranchRef.current !== selectedBranchId;
    lastOrgRef.current = orgId;
    lastBranchRef.current = selectedBranchId;
    if (orgChanged) setProducts([]);
    if (orgChanged || branchChanged) { setStock({}); setUnassignedStock({}); }
    setLoadError(null);
    setBusy(true);
    const pRes = await supabase.from("v_products_safe").select("*").eq("org_id", orgId).order("name");
    if (requestId !== loadRequestRef.current) return;
    if (pRes.error) {
      setLoadError(`تعذر تحميل المنتجات: ${pRes.error.message}`);
      notifyRef.current("err", `تعذر تحميل المنتجات: ${pRes.error.message}`);
      setProducts([]); setStock({}); setUnassignedStock({}); setBusy(false);
      return;
    }
    setProducts((pRes.data as Product[]) ?? []);
    const sRes = await supabase.from("v_stock_on_hand_by_branch")
      .select("branch_id,product_id,qty_milli")
      .eq("org_id", orgId);
    if (requestId !== loadRequestRef.current) return;
    if (sRes.error) {
      setLoadError(`تعذر تحميل أرصدة المخزون: ${sRes.error.message}`);
      notifyRef.current("err", `تعذر تحميل أرصدة المخزون: ${sRes.error.message}`);
      setStock({}); setUnassignedStock({}); setBusy(false);
      return;
    }
    const sm: Record<string, string> = {};
    const um: Record<string, string> = {};
    for (const row of (sRes.data as Array<{ branch_id: string | null; product_id: string; qty_milli: string }> | null) ?? []) {
      if (row.branch_id === null) um[row.product_id] = row.qty_milli;
      else if (row.branch_id === selectedBranchId) sm[row.product_id] = row.qty_milli;
    }
    setStock(sm);
    setUnassignedStock(um);
    setBusy(false);
  }, [orgId, selectedBranchId]);

  useEffect(() => {
    void load();
    return () => { loadRequestRef.current += 1; };
  }, [load]);
  useEffect(() => {
    setSelectedBranchId((current) => resolveBranchSelection(current, branches));
  }, [branches]);

  useEffect(() => {
    setAdjustRequestKey("");
    setTransferRequestKey("");
    setAdjustProductId("");
    setAdjustDirection("in");
    setAdjustQty("");
    setAdjustUnitCost("");
    setAdjustReason("");
    setTransferTargetBranchId("");
    setTransferProductId("");
    setTransferQty("");
    setTransferReason("");
    const adjustStorageKey = `sama.pendingInventoryAdjustment:${orgId}`;
    const transferStorageKey = `sama.pendingInventoryTransfer:${orgId}`;
    let restored = false;
    try {
      const rawAdjust = sessionStorage.getItem(adjustStorageKey);
      if (rawAdjust) {
        const pending = JSON.parse(rawAdjust) as {
          key?: unknown; branchId?: unknown; productId?: unknown; direction?: unknown;
          quantity?: unknown; unitCost?: unknown; reason?: unknown;
        };
        if (
          typeof pending.key === "string" && typeof pending.branchId === "string" &&
          typeof pending.productId === "string" && (pending.direction === "in" || pending.direction === "out") &&
          typeof pending.quantity === "string" && typeof pending.unitCost === "string" &&
          typeof pending.reason === "string"
        ) {
          setAdjustRequestKey(pending.key);
          setSelectedBranchId(pending.branchId);
          setAdjustProductId(pending.productId);
          setAdjustDirection(pending.direction);
          setAdjustQty(pending.quantity);
          setAdjustUnitCost(pending.unitCost);
          setAdjustReason(pending.reason);
          restored = true;
        } else sessionStorage.removeItem(adjustStorageKey);
      }

      const rawTransfer = sessionStorage.getItem(transferStorageKey);
      if (rawTransfer) {
        const pending = JSON.parse(rawTransfer) as {
          key?: unknown; sourceBranchId?: unknown; targetBranchId?: unknown;
          productId?: unknown; quantity?: unknown; reason?: unknown;
        };
        if (
          typeof pending.key === "string" && typeof pending.sourceBranchId === "string" &&
          typeof pending.targetBranchId === "string" && typeof pending.productId === "string" &&
          typeof pending.quantity === "string" && typeof pending.reason === "string"
        ) {
          setTransferRequestKey(pending.key);
          setSelectedBranchId(pending.sourceBranchId);
          setTransferTargetBranchId(pending.targetBranchId);
          setTransferProductId(pending.productId);
          setTransferQty(pending.quantity);
          setTransferReason(pending.reason);
          restored = true;
        } else sessionStorage.removeItem(transferStorageKey);
      }
    } catch {
      // Session storage is optional; the live component state remains authoritative.
    }

    if (!restored) {
      setAdjustRequestKey("");
      setTransferRequestKey("");
    }
  }, [orgId]);
  useEffect(() => { if (defaultCurrency && currencies.some((c) => c.code === defaultCurrency)) setCurr(defaultCurrency); else if (currencies[0] && !currencies.some((c) => c.code === curr)) setCurr(currencies[0].code); }, [defaultCurrency, currencies, curr]);

  function resetProductForm() {
    setEditingProductId(null);
    setSku(""); setName(""); setUnit("قطعة"); setPrice(""); setCost(""); setTax("0"); setTrack(true);
    if (defaultCurrency && currencies.some((c) => c.code === defaultCurrency)) setCurr(defaultCurrency);
  }

  function beginEditProduct(product: Product) {
    const d = decOf(product.currency);
    setEditingProductId(product.id);
    setSku(product.sku); setName(product.name); setUnit(product.unit); setCurr(product.currency);
    setPrice(minorToInput(product.price_minor, d));
    setCost(minorToInput(product.cost_minor, d));
    setTax(minorToInput(product.tax_bp, 2));
    setTrack(product.track_stock);
  }

  async function addProduct(e: FormEvent) {
    e.preventDefault();
    try {
      const d = decOf(curr);
      if (!sku.trim() || !name.trim()) throw new Error("رمز المنتج واسمه مطلوبان");
      const priceMinor = parseMinor(price || "0", d);
      const costMinor = parseMinor(cost || "0", d);
      const taxBp = parseMinor(tax.trim() || "0", 2);
      if (priceMinor < 0n || costMinor < 0n) throw new Error("السعر والتكلفة لا يمكن أن يكونا سالبين");
      if (taxBp < 0n || taxBp > 10000n) throw new Error("الضريبة يجب أن تكون بين 0 و100% وبحد أقصى منزلتين عشريتين");
      setBusy(true);
      const common = {
        sku: sku.trim(), name: name.trim(),
        price_minor: priceMinor.toString(), cost_minor: costMinor.toString(), tax_bp: Number(taxBp),
      };
      const result = editingProductId
        ? await supabase.from("products").update(common).eq("org_id", orgId).eq("id", editingProductId).select("id").maybeSingle()
        : await supabase.from("products").insert({ org_id: orgId, ...common, unit: unit.trim() || "قطعة", currency: curr, track_stock: track }).select("id").maybeSingle();
      setBusy(false);
      if (result.error) return notifyRef.current("err", `${editingProductId ? "تعذر تعديل المنتج" : "تعذر إضافة المنتج"}: ${result.error.message}`);
      if (!result.data) return notifyRef.current("err", "لم يتم حفظ المنتج. تحقق من صلاحياتك وحاول مجدداً.");
      notifyRef.current("ok", editingProductId ? "تم تحديث بيانات المنتج ✓" : "تمت إضافة المنتج بنجاح ✓");
      resetProductForm();
      void load();
    } catch (ex) {
      setBusy(false);
      notifyRef.current("err", ex instanceof Error ? ex.message : "بيانات غير صالحة");
    }
  }

  const list = products.filter((p) => !search.trim() || p.name.toLowerCase().includes(search.toLowerCase()) || p.sku.toLowerCase().includes(search.toLowerCase()));
  const stockProducts = products.filter((product) => product.track_stock && product.is_active !== false);

  const localToday = () => {
    const now = new Date();
    return `${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, "0")}-${String(now.getDate()).padStart(2, "0")}`;
  };

  async function submitInventoryAdjustment(e: FormEvent) {
    e.preventDefault();
    if (!selectedBranchId) return notifyRef.current("err", "اختر الفرع قبل تسوية المخزون.");
    const product = stockProducts.find((item) => item.id === adjustProductId);
    if (!product) return notifyRef.current("err", "اختر صنفاً يتتبع المخزون.");
    if (!adjustReason.trim()) return notifyRef.current("err", "سبب التسوية مطلوب لسجل التدقيق.");
    try {
      const quantity = parseMinor(adjustQty, 3);
      if (quantity <= 0n) throw new Error("أدخل كمية موجبة أكبر من صفر");
      const unitCost = adjustDirection === "in" ? parseMinor(adjustUnitCost || "", decOf(product.currency)) : null;
      if (unitCost !== null && unitCost < 0n) throw new Error("تكلفة الوحدة لا يمكن أن تكون سالبة");
      const delta = adjustDirection === "in" ? quantity : -quantity;
      const key = adjustRequestKey || crypto.randomUUID();
      setAdjustRequestKey(key);
      try {
        sessionStorage.setItem(`sama.pendingInventoryAdjustment:${orgId}`, JSON.stringify({
          key, branchId: selectedBranchId, productId: product.id,
          direction: adjustDirection, quantity: adjustQty, unitCost: adjustUnitCost,
          reason: adjustReason,
        }));
      } catch {
        // Keep the idempotency key in component state when storage is unavailable.
      }
      setBusy(true);
      const { data, error } = await supabase.rpc("record_inventory_adjustment", {
        p_org: orgId,
        p_branch: selectedBranchId,
        p_product: product.id,
        p_delta_qty_milli: delta.toString(),
        p_unit_cost_minor: unitCost?.toString() ?? null,
        p_reason: adjustReason.trim(),
        p_date: localToday(),
        p_key: key,
      });
      setBusy(false);
      if (error) {
        if (typeof error.code === "string" && error.code.length > 0) {
          setAdjustRequestKey("");
          try { sessionStorage.removeItem(`sama.pendingInventoryAdjustment:${orgId}`); } catch { /* ignore */ }
        }
        return notifyRef.current("err", `تعذرت تسوية المخزون: ${error.message}. أعد المحاولة بالبيانات نفسها إذا كان انقطاع الاتصال هو السبب.`);
      }
      const result = data as { qty_after_milli?: string; value_minor?: string; replayed?: boolean } | null;
      if (!result?.qty_after_milli) return notifyRef.current("err", "لم يصل تأكيد واضح من قاعدة البيانات؛ احتفظ بمفتاح العملية وأعد المحاولة دون تغيير البيانات.");
      notifyRef.current("ok", `تمت التسوية. الرصيد الجديد: ${fmtQty(result.qty_after_milli)} ${product.unit}${result.replayed ? " (إعادة آمنة)" : ""}`);
      setAdjustQty(""); setAdjustUnitCost(""); setAdjustReason(""); setAdjustRequestKey("");
      try { sessionStorage.removeItem(`sama.pendingInventoryAdjustment:${orgId}`); } catch { /* ignore */ }
      void load();
    } catch (ex) {
      setBusy(false);
      notifyRef.current("err", ex instanceof Error ? ex.message : "بيانات تسوية غير صالحة");
    }
  }

  async function submitInventoryTransfer(e: FormEvent) {
    e.preventDefault();
    if (!selectedBranchId) return notifyRef.current("err", "اختر الفرع المصدر أولاً.");
    if (!transferTargetBranchId || transferTargetBranchId === selectedBranchId) {
      return notifyRef.current("err", "اختر فرعاً مستلماً مختلفاً عن الفرع المصدر.");
    }
    const product = stockProducts.find((item) => item.id === transferProductId);
    if (!product) return notifyRef.current("err", "اختر صنفاً يتتبع المخزون.");
    if (!transferReason.trim()) return notifyRef.current("err", "سبب التحويل مطلوب لسجل التدقيق.");

    try {
      const quantity = parseMinor(transferQty, 3);
      if (quantity <= 0n) throw new Error("كمية التحويل يجب أن تكون أكبر من صفر.");
      const key = transferRequestKey || crypto.randomUUID();
      setTransferRequestKey(key);
      try {
        sessionStorage.setItem(`sama.pendingInventoryTransfer:${orgId}`, JSON.stringify({
          key, sourceBranchId: selectedBranchId, targetBranchId: transferTargetBranchId,
          productId: product.id, quantity: transferQty, reason: transferReason,
        }));
      } catch {
        // The key stays in component state if session storage is disabled.
      }

      setBusy(true);
      const { data, error } = await supabase.rpc("transfer_inventory_between_branches", {
        p_org: orgId,
        p_source_branch: selectedBranchId,
        p_destination_branch: transferTargetBranchId,
        p_product: product.id,
        p_qty_milli: quantity.toString(),
        p_date: localToday(),
        p_reason: transferReason.trim(),
        p_key: key,
      });
      setBusy(false);
      if (error) {
        if (typeof error.code === "string" && error.code.length > 0) {
          setTransferRequestKey("");
          try { sessionStorage.removeItem(`sama.pendingInventoryTransfer:${orgId}`); } catch { /* ignore */ }
        }
        return notifyRef.current("err", `تعذر نقل المخزون: ${error.message}. أعد المحاولة بالبيانات نفسها إذا كان انقطاع الاتصال هو السبب.`);
      }

      const result = data as {
        qty_milli?: string; unit_cost_minor?: string;
        source_qty_after_milli?: string; destination_qty_after_milli?: string;
        replayed?: boolean;
      } | null;
      if (!result?.source_qty_after_milli || !result.destination_qty_after_milli) {
        return notifyRef.current("err", "لم يصل تأكيد واضح للتحويل؛ احتفظ بمفتاح العملية وأعد المحاولة بالبيانات نفسها.");
      }

      const targetName = branches.find((branch) => branch.id === transferTargetBranchId)?.name ?? "الفرع المستلم";
      notifyRef.current(
        "ok",
        `تم نقل ${fmtQty(result.qty_milli ?? quantity.toString())} ${product.unit} إلى ${targetName} بتكلفة ${formatMinor(result.unit_cost_minor ?? "0", decOf(product.currency))} لكل وحدة. لا يؤثر التحويل على الربح.${result.replayed ? " (إعادة آمنة)" : ""}`,
      );
      setTransferTargetBranchId("");
      setTransferProductId("");
      setTransferQty("");
      setTransferReason("");
      setTransferRequestKey("");
      try { sessionStorage.removeItem(`sama.pendingInventoryTransfer:${orgId}`); } catch { /* ignore */ }
      void load();
    } catch (ex) {
      setBusy(false);
      notifyRef.current("err", ex instanceof Error ? ex.message : "بيانات تحويل المخزون غير صالحة.");
    }
  }

  return (
    <div className="space-y-4">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h2 className="font-bold text-base flex items-center gap-2"><Package className="w-5 h-5" /> المنتجات والمخزون</h2>
        <div className="flex flex-wrap items-center gap-2">
          <label htmlFor="inventory-branch" className="text-xs font-semibold text-slate-500">فرع المخزون</label>
          <select id="inventory-branch" value={selectedBranchId} onChange={(e) => setSelectedBranchId(e.target.value)} disabled={branches.length === 0 || inventoryOperationPending} className="min-w-40 px-3 py-2 text-xs border rounded-xl">
            <option value="">{branches.length > 1 ? "اختر الفرع لعرض رصيده" : "لا يوجد فرع"}</option>
            {branches.map((branch) => <option key={branch.id} value={branch.id}>{branch.name}</option>)}
          </select>
        </div>
        <button type="button" onClick={() => void load()} className="flex items-center gap-1.5 px-3 py-1.5 bg-slate-800 rounded-xl text-xs">
          <RefreshCw className={`w-3.5 h-3.5 ${busy ? "animate-spin" : ""}`} /> تحديث
        </button>
      </div>
      {loadError && <p role="alert" className="rounded-xl border border-rose-300 bg-rose-50 px-3 py-2 text-xs text-rose-700">{loadError}. لن تُعرض الأرصدة على أنها صفر حتى ينجح التحميل.</p>}
      {canEdit && !loadError && (
        <form onSubmit={addProduct} className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
          <div className="flex items-center justify-between gap-2">
            <h3 className="font-bold text-sm">{editingProductId ? "تعديل بيانات المنتج" : "إضافة منتج جديد"}</h3>
            {editingProductId && <button type="button" onClick={resetProductForm} className="text-xs text-slate-400 inline-flex items-center gap-1"><X className="w-3.5 h-3.5" /> إلغاء التعديل</button>}
          </div>
          {editingProductId && <p className="text-[11px] text-slate-400">يمكن تعديل الاسم والرمز والأسعار والضريبة. العملة والوحدة وتتبع المخزون ثابتة لحماية الحركات والفواتير التاريخية.</p>}
          <div className="grid grid-cols-1 sm:grid-cols-3 gap-2.5">
            <input required value={sku} onChange={(e) => setSku(e.target.value)} placeholder="الرمز SKU" className="px-3 py-2 text-sm border" />
            <input required value={name} onChange={(e) => setName(e.target.value)} placeholder="اسم الصنف" className="px-3 py-2 text-sm border" />
            <input value={unit} onChange={(e) => setUnit(e.target.value)} disabled={Boolean(editingProductId)} placeholder="الوحدة (قطعة)" className="px-3 py-2 text-sm border disabled:opacity-60" />
            <select value={curr} onChange={(e) => setCurr(e.target.value)} disabled={Boolean(editingProductId)} className="px-3 py-2 text-sm border disabled:opacity-60">{currencies.map((c) => <option key={c.code} value={c.code}>{c.code} — {c.display_name ?? c.symbol ?? c.code}</option>)}</select>
            <input required value={price} onChange={(e) => setPrice(e.target.value)} inputMode="decimal" placeholder="سعر البيع" className="px-3 py-2 text-sm border" />
            <input value={cost} onChange={(e) => setCost(e.target.value)} inputMode="decimal" placeholder="التكلفة / الجملة" className="px-3 py-2 text-sm border" />
            <input value={tax} onChange={(e) => setTax(e.target.value)} inputMode="decimal" placeholder="الضريبة %" className="px-3 py-2 text-sm border" />
            <label className="flex items-center gap-2 text-xs px-2"><input type="checkbox" checked={track} disabled={Boolean(editingProductId)} onChange={(e) => setTrack(e.target.checked)} /> تتبع المخزون</label>
            <div className="flex flex-wrap gap-2">
              <button disabled={busy} className="bg-emerald-600 text-white py-2 px-4 rounded-xl text-sm font-semibold flex items-center justify-center gap-1.5"><Plus className="w-4 h-4" /> {busy ? "جارٍ الحفظ..." : editingProductId ? "حفظ التعديلات" : "إضافة المنتج"}</button>
              {editingProductId && <button type="button" disabled={busy} onClick={resetProductForm} className="bg-slate-700 text-white py-2 px-4 rounded-xl text-sm">إلغاء</button>}
            </div>
          </div>
        </form>
      )}
      {canEdit && !loadError && (
        <form onSubmit={submitInventoryAdjustment} className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
          <h3 className="font-bold text-sm">تسوية المخزون — زيادة أو نقص</h3>
          <p className="text-[11px] text-slate-400">تُسجّل كل تسوية كحركة جديدة غير قابلة للمحو، وتُرحّل قيمة التسوية إلى قيد متوازن تلقائياً. النقص يُقيّم بمتوسط تكلفة الفرع، ولا يسمح النظام برصيد سالب.</p>
          <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-4 gap-2">
            <select value={adjustProductId} onChange={(e) => setAdjustProductId(e.target.value)} disabled={inventoryOperationPending} required className="px-3 py-2 text-sm border">
              <option value="">اختر الصنف</option>
              {stockProducts.map((product) => <option key={product.id} value={product.id}>{product.sku} — {product.name}</option>)}
            </select>
            <select value={adjustDirection} onChange={(e) => setAdjustDirection(e.target.value as "in" | "out")} disabled={inventoryOperationPending} className="px-3 py-2 text-sm border">
              <option value="in">زيادة المخزون</option><option value="out">نقص المخزون</option>
            </select>
            <input required value={adjustQty} onChange={(e) => setAdjustQty(e.target.value)} disabled={inventoryOperationPending} inputMode="decimal" placeholder="الكمية (حتى 3 منازل)" className="px-3 py-2 text-sm border" />
            {adjustDirection === "in" && <input required value={adjustUnitCost} onChange={(e) => setAdjustUnitCost(e.target.value)} disabled={inventoryOperationPending} inputMode="decimal" placeholder={`تكلفة الوحدة (${stockProducts.find((p) => p.id === adjustProductId)?.currency ?? curr})`} className="px-3 py-2 text-sm border" />}
            <input required value={adjustReason} onChange={(e) => setAdjustReason(e.target.value)} disabled={inventoryOperationPending} maxLength={250} placeholder="سبب التسوية" className="px-3 py-2 text-sm border" />
            <button disabled={busy || !selectedBranchId || stockProducts.length === 0 || (inventoryOperationPending && !adjustRequestKey)} className="bg-amber-600 text-white py-2 px-4 rounded-xl text-sm font-semibold disabled:opacity-50">{busy ? "جارٍ الترحيل..." : adjustRequestKey ? "إعادة المحاولة الآمنة" : "اعتماد التسوية"}</button>
          </div>
          {adjustRequestKey && <p className="text-[11px] text-amber-300">توجد محاولة لم يُحسم تأكيدها. أعد الإرسال بالبيانات نفسها حتى يؤكد النظام نتيجتها دون تكرار.</p>}
          {!selectedBranchId && <p className="text-[11px] text-amber-300">اختر فرعاً أولاً لتفعيل تسوية المخزون.</p>}
        </form>
      )}
      {canEdit && !loadError && (
        <form onSubmit={submitInventoryTransfer} className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
          <div>
            <h3 className="font-bold text-sm">تحويل مخزون بين الفروع</h3>
            <p className="text-[11px] text-slate-400 mt-1">الفرع المحدد أعلاه هو المصدر. يستقبل الفرع الآخر الكمية بالتكلفة المتوسطة نفسها؛ لا يتم تسجيل إيراد أو مصروف أو تغيير إجمالي قيمة المخزون.</p>
          </div>
          <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-5 gap-2">
            <select required value={transferProductId} disabled={inventoryOperationPending} onChange={(e) => setTransferProductId(e.target.value)} className="px-3 py-2 text-sm border">
              <option value="">اختر الصنف</option>
              {stockProducts.map((product) => <option key={product.id} value={product.id}>{product.sku} — {product.name}</option>)}
            </select>
            <select required value={transferTargetBranchId} disabled={inventoryOperationPending} onChange={(e) => setTransferTargetBranchId(e.target.value)} className="px-3 py-2 text-sm border">
              <option value="">إلى الفرع المستلم</option>
              {branches.filter((branch) => branch.id !== selectedBranchId).map((branch) => <option key={branch.id} value={branch.id}>{branch.name}</option>)}
            </select>
            <input required value={transferQty} disabled={inventoryOperationPending} onChange={(e) => setTransferQty(e.target.value)} inputMode="decimal" placeholder="الكمية (حتى 3 منازل)" className="px-3 py-2 text-sm border" />
            <input required value={transferReason} disabled={inventoryOperationPending} onChange={(e) => setTransferReason(e.target.value)} maxLength={250} placeholder="سبب التحويل" className="px-3 py-2 text-sm border" />
            <button disabled={busy || !selectedBranchId || !transferProductId || !transferTargetBranchId || (inventoryOperationPending && !transferRequestKey)} className="bg-blue-600 text-white py-2 px-4 rounded-xl text-sm font-semibold disabled:opacity-50">
              {busy ? "جارٍ نقل المخزون..." : transferRequestKey ? "إعادة المحاولة الآمنة" : "اعتماد التحويل"}
            </button>
          </div>
          {transferRequestKey && <p className="text-[11px] text-amber-300">هناك محاولة نقل لم يصل تأكيدها. الحقول مقفلة؛ أعد الإرسال بالبيانات نفسها حتى يعيد النظام النتيجة دون تكرار.</p>}
          {!selectedBranchId && <p className="text-[11px] text-amber-300">اختر الفرع المصدر أولاً.</p>}
        </form>
      )}
      <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3 overflow-x-auto">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h3 className="font-bold text-sm">الأصناف المتوفرة ({list.length})</h3>
          <input value={search} onChange={(e) => setSearch(e.target.value)} placeholder="بحث..." className="px-3 py-1.5 text-xs border w-48" />
        </div>
        <table className="w-full text-xs">
          <thead className="border-b border-slate-800 text-slate-400">
            <tr><th className="py-2 text-start">الرمز</th><th className="py-2 text-start">الصنف</th><th className="py-2 text-end">البيع</th><th className="py-2 text-end">التكلفة</th><th className="py-2 text-end">رصيد الفرع</th><th className="py-2 text-end">غير مخصص</th>{canEdit && <th className="py-2 text-end">إجراء</th>}</tr>
          </thead>
          <tbody className="divide-y divide-slate-800/70">
            {list.map((p) => {
              const d = decOf(p.currency);
              return (
                <tr key={p.id}>
                  <td className="py-2 font-mono">{p.sku}</td><td className="py-2 font-medium">{p.name}</td>
                  <td className="py-2 text-end font-semibold">{formatMinor(p.price_minor, d)} {p.currency}</td>
                  <td className="py-2 text-end">{formatMinor(p.cost_minor, d)}</td>
                  <td className="py-2 text-end font-bold">{busy ? "جارٍ التحميل..." : loadError ? "غير متاح" : p.track_stock ? (selectedBranchId ? `${fmtQty(stock[p.id] ?? "0")} ${p.unit}` : "اختر فرعاً") : "خدمة"}</td>
                  <td className="py-2 text-end">{busy ? "جارٍ التحميل..." : loadError ? "غير متاح" : p.track_stock ? `${fmtQty(unassignedStock[p.id] ?? "0")} ${p.unit}` : "—"}</td>
                  {canEdit && !loadError && <td className="py-2 text-end"><button type="button" onClick={() => beginEditProduct(p)} className="inline-flex items-center gap-1 rounded-lg border border-slate-700 px-2 py-1 text-[11px] text-sky-300"><Pencil className="w-3 h-3" /> تعديل</button></td>}
                </tr>
              );
            })}
          </tbody>
        </table>
        {branches.length > 1 && !selectedBranchId && <p className="text-xs text-amber-700 py-2">اختر الفرع لعرض رصيده المستقل. لا يتم جمع أرصدة الفروع في رقم واحد حتى لا تختلط الكميات المتاحة للبيع.</p>}
        {!busy && !loadError && list.length === 0 && <p className="text-xs text-slate-400 py-2">لا توجد أصناف بعد — أضف أول صنف ثم أدخل كميته من «المشتريات».</p>}
      </div>
    </div>
  );
}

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
  price_minor: string | number; cost_minor: string | number; tax_bp: number; track_stock: boolean;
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
  const [busy, setBusy] = useState(false);
  const [selectedBranchId, setSelectedBranchId] = useState("");
  const [products, setProducts] = useState<Product[]>([]);
  const [stock, setStock] = useState<Record<string, string>>({});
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

  const decOf = (c: string) => currencies.find((x) => x.code === c)?.decimals ?? 2;
  const canEdit = role ? ["owner", "admin", "accountant"].includes(role) : false;

  const load = useCallback(async () => {
    if (!orgId) return;
    setBusy(true);
    const pRes = await supabase.from("products").select("*").eq("org_id", orgId).order("name");
    if (pRes.error) notifyRef.current("err", `تعذر تحميل المنتجات: ${pRes.error.message}`);
    setProducts((pRes.data as Product[]) ?? []);
    if (!selectedBranchId) {
      setStock({});
      setBusy(false);
      return;
    }
    const sRes = await supabase.from("v_stock_on_hand")
      .select("branch_id,product_id,qty_milli")
      .eq("org_id", orgId)
      .eq("branch_id", selectedBranchId);
    if (sRes.error) notifyRef.current("err", `تعذر تحميل رصيد الفرع: ${sRes.error.message}`);
    const sm: Record<string, string> = {};
    for (const row of (sRes.data as Array<{ branch_id: string; product_id: string; qty_milli: string }> | null) ?? []) {
      sm[row.product_id] = row.qty_milli;
    }
    setStock(sm);
    setBusy(false);
  }, [orgId, selectedBranchId]);

  useEffect(() => { void load(); }, [load]);
  useEffect(() => {
    setSelectedBranchId((current) => resolveBranchSelection(current, branches));
  }, [branches]);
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

  return (
    <div className="space-y-4">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h2 className="font-bold text-base flex items-center gap-2"><Package className="w-5 h-5" /> المنتجات والمخزون</h2>
        <div className="flex flex-wrap items-center gap-2">
          <label htmlFor="inventory-branch" className="text-xs font-semibold text-slate-500">فرع المخزون</label>
          <select id="inventory-branch" value={selectedBranchId} onChange={(e) => setSelectedBranchId(e.target.value)} disabled={branches.length === 0} className="min-w-40 px-3 py-2 text-xs border rounded-xl">
            <option value="">{branches.length > 1 ? "اختر الفرع لعرض رصيده" : "لا يوجد فرع"}</option>
            {branches.map((branch) => <option key={branch.id} value={branch.id}>{branch.name}</option>)}
          </select>
        </div>
        <button type="button" onClick={() => void load()} className="flex items-center gap-1.5 px-3 py-1.5 bg-slate-800 rounded-xl text-xs">
          <RefreshCw className={`w-3.5 h-3.5 ${busy ? "animate-spin" : ""}`} /> تحديث
        </button>
      </div>
      {canEdit && (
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
      <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3 overflow-x-auto">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h3 className="font-bold text-sm">الأصناف المتوفرة ({list.length})</h3>
          <input value={search} onChange={(e) => setSearch(e.target.value)} placeholder="بحث..." className="px-3 py-1.5 text-xs border w-48" />
        </div>
        <table className="w-full text-xs">
          <thead className="border-b border-slate-800 text-slate-400">
            <tr><th className="py-2 text-start">الرمز</th><th className="py-2 text-start">الصنف</th><th className="py-2 text-end">البيع</th><th className="py-2 text-end">التكلفة</th><th className="py-2 text-end">الرصيد</th>{canEdit && <th className="py-2 text-end">إجراء</th>}</tr>
          </thead>
          <tbody className="divide-y divide-slate-800/70">
            {list.map((p) => {
              const d = decOf(p.currency);
              return (
                <tr key={p.id}>
                  <td className="py-2 font-mono">{p.sku}</td><td className="py-2 font-medium">{p.name}</td>
                  <td className="py-2 text-end font-semibold">{formatMinor(p.price_minor, d)} {p.currency}</td>
                  <td className="py-2 text-end">{formatMinor(p.cost_minor, d)}</td>
                  <td className="py-2 text-end font-bold">{p.track_stock ? (selectedBranchId ? `${fmtQty(stock[p.id] ?? "0")} ${p.unit}` : "اختر فرعاً") : "خدمة"}</td>
                  {canEdit && <td className="py-2 text-end"><button type="button" onClick={() => beginEditProduct(p)} className="inline-flex items-center gap-1 rounded-lg border border-slate-700 px-2 py-1 text-[11px] text-sky-300"><Pencil className="w-3 h-3" /> تعديل</button></td>}
                </tr>
              );
            })}
          </tbody>
        </table>
        {branches.length > 1 && !selectedBranchId && <p className="text-xs text-amber-700 py-2">اختر الفرع لعرض رصيده المستقل. لا يتم جمع أرصدة الفروع في رقم واحد حتى لا تختلط الكميات المتاحة للبيع.</p>}
        {list.length === 0 && <p className="text-xs text-slate-400 py-2">لا توجد أصناف بعد — أضف أول صنف ثم أدخل كميته من «المشتريات».</p>}
      </div>
    </div>
  );
}

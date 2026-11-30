"use client";
import { useCallback, useEffect, useRef, useState } from "react";
import { Activity, BarChart3, CheckCircle2, Clock, Gauge, RefreshCw, ShieldCheck } from "lucide-react";
import { supabase } from "@/lib/supabase";
import { formatMinor } from "@/lib/money";

type Currency = { code: string; decimals: number };
type Period = "today" | "7d" | "30d" | "all";
type InvRow = { kind: string; status: string; total_minor: string; currency: string; issue_date: string };
type AuditRow = { id: number; action: string; entity: string; at: string };
type Props = { orgId: string; currencies: Currency[]; branchesCount: number; accountsCount: number };

const ZERO = BigInt(0);
const ACTION_AR: Record<string, string> = {
  post: "ترحيل واعتماد", create: "إنشاء سجل", update: "تعديل بيانات",
  reverse: "عكس قيد", close: "إقفال فترة", activate: "تفعيل اشتراك",
};
const ENTITY_AR: Record<string, string> = {
  invoice: "فاتورة", journal_entry: "قيد محاسبي", account: "حساب",
  branch: "فرع", product: "منتج", contact: "عميل", subscription: "اشتراك",
};

function cutoffISO(period: Period): string | null {
  if (period === "all") return null;
  const d = new Date();
  if (period === "7d") d.setDate(d.getDate() - 6);
  if (period === "30d") d.setDate(d.getDate() - 29);
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
}

export function ActionMetricsPanel({ orgId, currencies, branchesCount, accountsCount }: Props) {
  const loadRequestRef = useRef(0);
  const [period, setPeriod] = useState<Period>("30d");
  const [busy, setBusy] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [latencyMs, setLatencyMs] = useState<number>(0);
  const [invoices, setInvoices] = useState<InvRow[]>([]);
  const [entriesDates, setEntriesDates] = useState<string[]>([]);
  const [movesDates, setMovesDates] = useState<string[]>([]);
  const [productsCount, setProductsCount] = useState(0);
  const [trackedProductsCount, setTrackedProductsCount] = useState(0);
  const [lowStockCount, setLowStockCount] = useState(0);
  const [contactsTotal, setContactsTotal] = useState(0);
  const [contactsSettled, setContactsSettled] = useState(0);
  const [audits, setAudits] = useState<AuditRow[]>([]);

  const decOf = (c: string) => currencies.find((x) => x.code === c)?.decimals ?? 2;

  const loadMetrics = useCallback(async () => {
    if (!orgId) return;
    const requestId = ++loadRequestRef.current;
    setBusy(true);
    setLoadError(null);
    setInvoices([]); setEntriesDates([]); setMovesDates([]); setProductsCount(0); setTrackedProductsCount(0); setLowStockCount(0);
    setContactsTotal(0); setContactsSettled(0); setAudits([]);
    const t0 = performance.now();
    const [invR, jeR, mvR, prR, stR, ctR, debtR, auR] = await Promise.all([
      supabase.from("v_invoices_safe").select("kind,status,total_minor,currency,issue_date").eq("org_id", orgId).order("issue_date", { ascending: false }).limit(500),
      supabase.from("journal_entries").select("entry_date").eq("org_id", orgId).order("entry_date", { ascending: false }).limit(500),
      supabase.from("stock_movements").select("created_at").eq("org_id", orgId).order("created_at", { ascending: false }).limit(500),
      supabase.from("products").select("id,track_stock").eq("org_id", orgId),
      supabase.from("v_stock_on_hand").select("product_id,qty_milli").eq("org_id", orgId),
      supabase.from("contacts").select("id").eq("org_id", orgId),
      supabase.rpc("get_debts_aging_report", { p_org: orgId }),
      supabase.from("audit_logs").select("id,action,entity,at").eq("org_id", orgId).order("at", { ascending: false }).limit(50),
    ]);
    if (requestId !== loadRequestRef.current) return;
    const elapsed = Math.max(1, Math.round(performance.now() - t0));
    setLatencyMs(elapsed);
    const failed = [invR, jeR, mvR, prR, stR, ctR, debtR, auR].find((result) => result.error);
    if (failed?.error) {
      setLoadError(`تعذر تحميل بعض بيانات القياس: ${failed.error.message}`);
      setBusy(false);
      return;
    }
    setInvoices((invR.data as InvRow[]) ?? []);
    setEntriesDates(((jeR.data as Array<{ entry_date: string }>) ?? []).map((x) => x.entry_date));
    setMovesDates(((mvR.data as Array<{ created_at: string }>) ?? []).map((x) => x.created_at.slice(0, 10)));
    const prods = (prR.data as Array<{ id: string; track_stock: boolean }>) ?? [];
    setProductsCount(prods.length);
    setTrackedProductsCount(prods.filter((product) => product.track_stock).length);
    const sm: Record<string, bigint> = {};
    for (const r of (stR.data as Array<{ product_id: string; qty_milli: string }>) ?? []) sm[r.product_id] = BigInt(r.qty_milli);
    setLowStockCount(prods.filter((p) => p.track_stock && (sm[p.id] ?? ZERO) <= BigInt(5000)).length);
    const allContacts = (ctR.data as Array<{ id: string }>) ?? [];
    const openContacts = (debtR.data as { contacts?: Array<{ id: string }> } | null)?.contacts ?? [];
    const openIds = new Set(openContacts.map((c) => c.id));
    setContactsTotal(allContacts.length);
    setContactsSettled(debtR.error ? 0 : allContacts.filter((c) => !openIds.has(c.id)).length);
    setAudits((auR.data as AuditRow[]) ?? []);
    setBusy(false);
  }, [orgId]);

  useEffect(() => {
    void loadMetrics();
    return () => { loadRequestRef.current += 1; };
  }, [loadMetrics]);
  const cut = cutoffISO(period);
  const inRange = (iso: string) => !cut || iso.slice(0, 10) >= cut;

  const sales = invoices.filter((i) => i.kind === "sales" && inRange(i.issue_date));
  const salesPosted = sales.filter((i) => i.status === "posted");
  const purchases = invoices.filter((i) => i.kind === "purchase" && inRange(i.issue_date));
  const purchasesPosted = purchases.filter((i) => i.status === "posted");
  const entriesIn = entriesDates.filter(inRange).length;
  const movesIn = movesDates.filter(inRange).length;
  const auditsIn = audits.filter((a) => inRange(a.at));

  const sumByCurr = (rows: InvRow[]) => {
    const map: Record<string, bigint> = {};
    for (const r of rows) map[r.currency] = (map[r.currency] ?? ZERO) + BigInt(r.total_minor);
    const parts = Object.entries(map).map(([k, v]) => `${formatMinor(v, decOf(k))} ${k}`);
    return parts.length ? parts.join(" | ") : "0";
  };

  const salesPct = sales.length ? Math.round((salesPosted.length / sales.length) * 100) : null;
  const purPct = purchases.length ? Math.round((purchasesPosted.length / purchases.length) * 100) : null;
  const stockPct = trackedProductsCount ? Math.round(((trackedProductsCount - lowStockCount) / trackedProductsCount) * 100) : null;
  const collectPct = contactsTotal ? Math.round((contactsSettled / contactsTotal) * 100) : null;

  const measuredRates = [salesPct, purPct, stockPct, collectPct].filter((value): value is number => value !== null);
  let score: number | null = busy || loadError ? null : 40;
  if (score !== null) {
    if (branchesCount > 0) score += 15;
    if (accountsCount >= 5) score += 15;
    if (entriesIn > 0) score += 10;
    if (measuredRates.length) score += Math.round((measuredRates.reduce((sum, value) => sum + value, 0) / measuredRates.length) * 0.2);
    score = Math.min(100, score);
  }

  const cards = [
    { title: "إجراءات المبيعات", count: `${salesPosted.length} / ${sales.length} مرحّلة`, sub: `القيمة: ${sumByCurr(salesPosted)}`, pct: salesPct ?? 0, pctLabel: salesPct === null ? "—" : `${salesPct}%` },
    { title: "إجراءات المشتريات", count: `${purchasesPosted.length} / ${purchases.length} مرحّلة`, sub: `القيمة: ${sumByCurr(purchasesPosted)}`, pct: purPct ?? 0, pctLabel: purPct === null ? "—" : `${purPct}%` },
    { title: "حركات المخزون", count: `${movesIn} حركة | ${productsCount} صنف`, sub: lowStockCount > 0 ? `${lowStockCount} أصناف متتبعة بإجمالي رصيد عبر الفروع 5 وحدات أو أقل` : "لا توجد أصناف متتبعة دون حد 5 وحدات إجمالياً ✓", pct: stockPct ?? 0, pctLabel: stockPct === null ? "—" : `${stockPct}%` },
    { title: "القيود المحاسبية", count: `${entriesIn} قيد مرحّل`, sub: "راجع ميزان المراجعة للتحقق من اتزان المدين والدائن", pct: 0, pctLabel: "غير مفحوص" },
    { title: "الأطراف بلا ذمم مفتوحة", count: `${contactsSettled} / ${contactsTotal}`, sub: `نسبة الأطراف ذات الرصيد المفتوح الصفري ${collectPct === null ? "غير متاحة" : `${collectPct}%`}`, pct: collectPct ?? 0, pctLabel: collectPct === null ? "—" : `${collectPct}%` },
    { title: "التدقيق والرقابة", count: `${auditsIn.length} إجراء موثّق`, sub: "آخر 50 إجراء؛ نسبة التغطية غير محسوبة لعدم وجود إجمالي مرجعي", pct: 0, pctLabel: "—" },
  ];
  const displayCards = busy || loadError
    ? cards.map((card) => ({ ...card, count: busy ? "جارٍ القياس" : "غير متاح", sub: busy ? "يتم تحميل البيانات" : "تعذر تحميل البيانات", pct: 0, pctLabel: "—" }))
    : cards;

  return (
    <div className="space-y-4 my-4">
      <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-4">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div>
            <h3 className="font-bold text-base flex items-center gap-2"><BarChart3 className="w-5 h-5" /> مقياس الأداء وجميع الإجراءات</h3>
            <p className="text-xs text-slate-400">مؤشرات تشغيلية من أحدث 500 فاتورة وقيد وحركة مخزون، وسجل التدقيق الأخير</p>
          </div>
          <div className="flex flex-wrap items-center gap-1.5">
            {([["today", "اليوم"], ["7d", "7 أيام"], ["30d", "30 يوماً"], ["all", "الكل"]] as Array<[Period, string]>).map(([k, lbl]) => (
              <button key={k} type="button" onClick={() => setPeriod(k)} className={`px-3 py-1.5 rounded-xl text-xs font-bold ${period === k ? "bg-emerald-600 text-white" : "bg-slate-800"}`}>{lbl}</button>
            ))}
            <button type="button" onClick={() => void loadMetrics()} className="p-2 bg-slate-800 rounded-xl" title="إعادة القياس">
              <RefreshCw className={`w-4 h-4 ${busy ? "animate-spin" : ""}`} />
            </button>
          </div>
        </div>

        {loadError && <p role="alert" className="rounded-xl border border-rose-700/60 bg-rose-950/40 px-3 py-2 text-xs text-rose-200">{loadError} — تم إيقاف عرض المؤشرات غير الموثوقة.</p>}

        <div className="grid grid-cols-1 sm:grid-cols-3 gap-2.5 text-xs">
          <div className="p-3 rounded-xl border border-slate-800 flex items-center justify-between">
            <span className="flex items-center gap-1.5 font-bold"><Gauge className="w-4 h-4" /> مؤشر النشاط التقديري</span>
            <strong className="text-base">{score === null ? "—" : `${score} / 100`}</strong>
          </div>
          <div className="p-3 rounded-xl border border-slate-800 flex items-center justify-between">
            <span className="flex items-center gap-1.5 font-bold"><Clock className="w-4 h-4" /> سرعة الاستجابة</span>
            <strong dir="ltr">{busy || loadError ? "—" : `${latencyMs} ms`}</strong>
          </div>
          <div className="p-3 rounded-xl border border-slate-800 flex items-center justify-between">
            <span className="flex items-center gap-1.5 font-bold"><ShieldCheck className="w-4 h-4" /> دقة العمليات</span>
            <strong>يُراجع من ميزان المراجعة</strong>
          </div>
        </div>

        <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3">
          {displayCards.map((c) => (
            <div key={c.title} className="p-3.5 rounded-2xl border border-slate-800 space-y-2">
              <div className="flex items-center justify-between gap-2">
                <span className="font-bold text-sm">{c.title}</span>
                <span className="text-xs font-bold">{c.pctLabel}</span>
              </div>
              <div className="text-xs font-semibold">{c.count}</div>
              <div className="w-full h-2 rounded-full bg-slate-800 overflow-hidden">
                <div className="h-full bg-emerald-600 rounded-full" style={{ width: `${c.pct}%` }} />
              </div>
              <div className="text-xs text-slate-400">{c.sub}</div>
            </div>
          ))}
        </div>
      </div>

      <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-2 overflow-x-auto">
        <h4 className="font-bold text-sm flex items-center gap-2"><Activity className="w-4 h-4" /> سجل قياس أحدث الإجراءات ({auditsIn.length})</h4>
        <table className="w-full text-xs">
          <thead className="border-b border-slate-800 text-slate-400">
            <tr><th className="py-2 text-start">الإجراء</th><th className="py-2 text-start">القسم</th><th className="py-2 text-start">الوقت</th><th className="py-2 text-end">الحالة</th></tr>
          </thead>
          <tbody className="divide-y divide-slate-800/70">
            {auditsIn.slice(0, 10).map((a) => (
              <tr key={a.id}>
                <td className="py-2 font-semibold">{ACTION_AR[a.action] ?? a.action}</td>
                <td className="py-2">{ENTITY_AR[a.entity] ?? a.entity}</td>
                <td className="py-2" dir="ltr">{a.at.replace("T", " ").slice(0, 16)}</td>
                <td className="py-2 text-end"><span className="inline-flex items-center gap-1 font-bold"><CheckCircle2 className="w-3.5 h-3.5" /> مكتمل</span></td>
              </tr>
            ))}
          </tbody>
        </table>
        {busy ? <p className="text-xs text-slate-400 py-2">جارٍ تحميل سجل التدقيق...</p> : loadError ? <p className="text-xs text-rose-300 py-2">تعذر التحقق من سجل التدقيق بسبب خطأ التحميل.</p> : auditsIn.length === 0 && <p className="text-xs text-slate-400 py-2">لا توجد إجراءات مسجلة في هذه الفترة بعد.</p>}
      </div>
    </div>
  );
}

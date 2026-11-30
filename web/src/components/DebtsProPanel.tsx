"use client";

import { type FormEvent, useCallback, useEffect, useRef, useState } from "react";
import { AlertTriangle, Clock, CreditCard, FileText, MessageCircle, Plus, RefreshCw, Users, X } from "lucide-react";
import { supabase } from "@/lib/supabase";
import { formatMinor, parseMinor } from "@/lib/money";
import { resolveBranchSelection } from "@/lib/branch-selection";

type Branch = { id: string; name: string };
type Currency = { code: string; decimals: number; display_name?: string; symbol?: string };
type Cashbox = { id: string; org_id: string; branch_id: string | null; name: string; currency: string };
type AgingSum = {
  account_side: "receivable" | "payable"; currency: string; total_minor: string;
  current_minor: string; overdue_1_30: string; overdue_31_60: string; overdue_60_plus: string; debtors_count: number;
};
type DebtContact = {
  id: string; name: string; phone: string | null; kind: "customer" | "supplier" | "both";
  account_side: "receivable" | "payable"; currency: string; balance_minor: string;
  credit_limit_minor: string; due_date: string | null; notes: string | null;
  overdue_days: number; utilization_pct: number;
};
type ContactMaster = {
  id: string; name: string; phone: string | null; kind: "customer" | "supplier" | "both";
  currency: string; credit_limit_minor: string; notes: string | null;
};
type TxRow = {
  id: string; kind: string; amount_minor: string; balance_after_minor: string;
  currency: string; note: string | null; due_date: string | null; created_at: string;
};
type Props = {
  orgId: string; role: string | null; branches: Branch[]; currencies: Currency[];
  notify: (type: "ok" | "err", text: string) => void;
  askConfirm: (title: string, msg: string, run: () => void) => void;
  onReload: () => void;
};

const ZERO = 0n;
const todayISO = () => {
  const d = new Date();
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
};

export function DebtsProPanel({ orgId, role, branches, currencies, notify, askConfirm, onReload }: Props) {
  const notifyRef = useRef(notify);
  notifyRef.current = notify;
  const loadRequestRef = useRef(0);
  const statementRequestRef = useRef(0);
  const lastOrgRef = useRef(orgId);
  const [busy, setBusy] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [selectedBranchId, setSelectedBranchId] = useState("");
  const [summary, setSummary] = useState<AgingSum[]>([]);
  const [contacts, setContacts] = useState<DebtContact[]>([]);
  const [cashboxes, setCashboxes] = useState<Cashbox[]>([]);
  const [filterOnlyDebt, setFilterOnlyDebt] = useState(false);
  const [name, setName] = useState("");
  const [phone, setPhone] = useState("");
  const [kind, setKind] = useState<"customer" | "supplier" | "both">("customer");
  const [curr, setCurr] = useState(currencies[0]?.code ?? "USD");
  const [bal, setBal] = useState("0");
  const [limit, setLimit] = useState("0");
  const [due, setDue] = useState("");
  const [payAmounts, setPayAmounts] = useState<Record<string, string>>({});
  const [stmtContact, setStmtContact] = useState<DebtContact | null>(null);
  const [stmtRows, setStmtRows] = useState<TxRow[]>([]);

  const canOperate = !loadError && !busy && (role ? ["owner", "admin", "accountant", "cashier"].includes(role) : false);
  const decOf = (code: string) => currencies.find((x) => x.code === code)?.decimals ?? 2;

  const loadDebts = useCallback(async () => {
    if (!orgId) return;
    const requestId = ++loadRequestRef.current;
    const orgChanged = lastOrgRef.current !== orgId;
    lastOrgRef.current = orgId;
    if (orgChanged) {
      setSummary([]); setContacts([]); setCashboxes([]); setPayAmounts({});
      setStmtContact(null); setStmtRows([]);
      statementRequestRef.current += 1;
    }
    setLoadError(null);
    setBusy(true);
    const [reportRes, contactRes, boxRes] = await Promise.all([
      supabase.rpc("get_debts_aging_report", { p_org: orgId }),
      supabase.from("v_contacts_safe").select("id,name,phone,kind,currency,credit_limit_minor,notes").eq("org_id", orgId).eq("is_active", true).order("name"),
      supabase.from("cashboxes").select("id,org_id,branch_id,name,currency").eq("org_id", orgId).order("name"),
    ]);
    if (requestId !== loadRequestRef.current) return;
    const failures = [
      ["دفتر الأطراف", reportRes.error], ["العملاء والموردون", contactRes.error], ["الصناديق", boxRes.error],
    ].filter((item) => item[1] !== null);
    if (failures.length) {
      const message = `تعذر تحميل بيانات الديون كاملة: ${failures.map(([name, error]) => `${name}: ${(error as { message?: string } | null)?.message ?? "خطأ غير معروف"}`).join("؛ ")}`;
      setLoadError(message);
      setSummary([]); setContacts([]); setCashboxes([]);
      setBusy(false);
      notifyRef.current("err", message);
      return;
    }
    setBusy(false);

    const report = reportRes.data as { summary?: AgingSum[]; contacts?: DebtContact[] } | null;
    const masters = (contactRes.data ?? []) as ContactMaster[];
    const openItems = report?.contacts ?? [];
    const entries: DebtContact[] = [];
    for (const master of masters) {
      const activeRows = openItems.filter((x) => x.id === master.id);
      if (activeRows.length) {
        entries.push(...activeRows);
      } else {
        entries.push({
          id: master.id, name: master.name, phone: master.phone, kind: master.kind,
          account_side: master.kind === "supplier" ? "payable" : "receivable",
          currency: master.currency, balance_minor: "0",
          credit_limit_minor: master.credit_limit_minor, due_date: null,
          notes: master.notes, overdue_days: 0, utilization_pct: 0,
        });
      }
    }
    setSummary(report?.summary ?? []);
    setContacts(entries);
    setCashboxes(boxRes.data ?? []);
  }, [orgId]);

  useEffect(() => {
    void loadDebts();
    return () => {
      loadRequestRef.current += 1;
      statementRequestRef.current += 1;
    };
  }, [loadDebts]);
  useEffect(() => {
    if (currencies.length && !currencies.some((x) => x.code === curr)) setCurr(currencies[0].code);
  }, [currencies, curr]);
  useEffect(() => {
    setSelectedBranchId((current) => resolveBranchSelection(current, branches));
  }, [branches]);

  async function addContact(e: FormEvent) {
    e.preventDefault();
    if (!selectedBranchId) return notify("err", "اختر الفرع الذي سيُسجّل عليه رصيد البداية أو الطرف.");
    try {
      const d = decOf(curr);
      const openingMinor = parseMinor(bal || "0", d);
      const creditLimitMinor = parseMinor(limit || "0", d);
      if (openingMinor < ZERO || creditLimitMinor < ZERO) return notify("err", "القيم لا يمكن أن تكون سالبة");
      if (!name.trim()) return notify("err", "اسم العميل أو المورد مطلوب");

      setBusy(true);
      const side = kind === "supplier" ? "payable" : "receivable";
      const { error } = await supabase.rpc("create_contact", {
        p_org: orgId,
        p_name: name.trim(),
        p_kind: kind,
        p_currency: curr,
        p_phone: phone.trim() || null,
        p_email: null,
        p_credit_limit_minor: creditLimitMinor.toString(),
        p_notes: null,
        p_opening_balance_minor: openingMinor.toString(),
        p_opening_side: side,
        p_opening_due_date: due || null,
        p_branch: selectedBranchId,
        p_key: crypto.randomUUID(),
      });
      setBusy(false);
      if (error) return notify("err", `تعذر إنشاء الطرف: ${error.message}`);
      setName(""); setPhone(""); setBal("0"); setLimit("0"); setDue("");
      notify("ok", "تم إنشاء الطرف. رصيد البداية، إن وجد، سُجّل بقيد محاسبي وحركة طرفية.");
      await loadDebts();
      onReload();
    } catch (ex) {
      setBusy(false);
      notify("err", ex instanceof Error ? ex.message : "بيانات غير صالحة");
    }
  }

  function collect(contact: DebtContact) {
    const branchId = selectedBranchId;
    if (!branchId) return notify("err", "اختر الفرع أولاً لتسجيل سند القبض أو الدفع.");
    const cashbox = cashboxes.find((x) => x.currency === contact.currency && x.branch_id === branchId)
      ?? cashboxes.find((x) => x.currency === contact.currency && x.branch_id === null);
    if (!cashbox) return notify("err", `لا يوجد صندوق بعملة ${contact.currency} للفرع المحدد`);

    try {
      const decimals = decOf(contact.currency);
      const typed = (payAmounts[contact.id + ":" + contact.account_side + ":" + contact.currency] ?? "").trim();
      const amount = typed ? parseMinor(typed, decimals) : BigInt(contact.balance_minor);
      if (amount <= ZERO || amount > BigInt(contact.balance_minor)) {
        return notify("err", "المبلغ يجب أن يكون موجباً وألا يتجاوز الرصيد المفتوح");
      }
      const action = contact.account_side === "receivable" ? "قبض من العميل" : "دفع للمورد";
      askConfirm(action, `${formatMinor(amount, decimals)} ${contact.currency} — ${contact.name}. سيتم ترحيل القيد وتخصيص المبلغ لأقدم المستحقات المفتوحة.`, async () => {
        setBusy(true);
        const { error } = await supabase.rpc("post_contact_payment", {
          p_contact: contact.id,
          p_side: contact.account_side,
          p_branch: branchId,
          p_cashbox: cashbox.id,
          p_currency: contact.currency,
          p_amount_minor: amount.toString(),
          p_date: todayISO(),
          p_key: crypto.randomUUID(),
        });
        setBusy(false);
        if (error) return notify("err", `تعذر ترحيل الحركة: ${error.message}`);
        setPayAmounts((prev) => ({ ...prev, [contact.id + ":" + contact.account_side + ":" + contact.currency]: "" }));
        notify("ok", "تم ترحيل الحركة وتخصيصها وتحديث دفتر الأستاذ.");
        await loadDebts();
        onReload();
      });
    } catch (ex) {
      notify("err", ex instanceof Error ? ex.message : "مبلغ غير صالح");
    }
  }

  async function openStatement(contact: DebtContact) {
    const requestId = ++statementRequestRef.current;
    setStmtContact(contact);
    setStmtRows([]);
    const { data, error } = await supabase.rpc("get_contact_statement", {
      p_org: orgId, p_contact: contact.id, p_side: contact.account_side, p_currency: contact.currency,
    });
    if (requestId !== statementRequestRef.current) return;
    if (error) {
      setStmtContact(null);
      return notifyRef.current("err", `تعذر تحميل كشف الحساب: ${error.message}`);
    }
    setStmtRows((data as TxRow[]) ?? []);
  }

  function shareReminder(contact: DebtContact) {
    const amount = `${formatMinor(contact.balance_minor, decOf(contact.currency))} ${contact.currency}`;
    const dueText = contact.due_date ? ` (الاستحقاق: ${contact.due_date})` : "";
    const message = `السلام عليكم ${contact.name}، تذكير بالرصيد المستحق ${amount}${dueText}. شكراً لتعاملكم.`;
    if (!navigator.clipboard?.writeText) return notifyRef.current("err", "ميزة النسخ غير متاحة في هذا المتصفح.");
    void navigator.clipboard.writeText(message)
      .then(() => notifyRef.current("ok", "تم نسخ رسالة التذكير."))
      .catch(() => notifyRef.current("err", "تعذر نسخ الرسالة؛ انسخها يدوياً."));
  }

  const shown = filterOnlyDebt ? contacts.filter((x) => BigInt(x.balance_minor) > ZERO) : contacts;

  return (
    <div className="space-y-4">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="flex flex-wrap items-center gap-2">
          <label htmlFor="debts-operation-branch" className="text-xs font-semibold text-slate-500">فرع العمليات</label>
          <select id="debts-operation-branch" value={selectedBranchId} onChange={(e) => setSelectedBranchId(e.target.value)} disabled={branches.length === 0} className="min-w-36 px-3 py-2 text-xs border rounded-xl">
            <option value="">{branches.length > 1 ? "اختر الفرع" : "لا يوجد فرع"}</option>
            {branches.map((branch) => <option key={branch.id} value={branch.id}>{branch.name}</option>)}
          </select>
        </div>
        <h2 className="font-bold text-base flex items-center gap-2"><Users className="w-5 h-5" /> العملاء والموردون والذمم</h2>
        <div className="flex gap-2">
          <button type="button" onClick={() => setFilterOnlyDebt((v) => !v)} className={`px-3 py-1.5 rounded-xl text-xs font-bold ${filterOnlyDebt ? "bg-blue-600 text-white" : "bg-slate-800"}`}>
            {filterOnlyDebt ? "ذوو الأرصدة فقط ✓" : "عرض الأرصدة المفتوحة"}
          </button>
          <button type="button" onClick={() => void loadDebts()} className="px-3 py-1.5 bg-slate-800 rounded-xl text-xs inline-flex items-center gap-1"><RefreshCw className={`w-3.5 h-3.5 ${busy ? "animate-spin" : ""}`} /> تحديث</button>
        </div>
      </div>

      {loadError && <p role="alert" className="rounded-xl border border-rose-300 bg-rose-50 px-3 py-2 text-xs text-rose-700">{loadError}. أوقفنا عمليات القبض والدفع حتى تكتمل القراءة.</p>}

      {summary.map((row) => {
        const decimals = decOf(row.currency);
        const label = row.account_side === "receivable" ? "ذمم العملاء المدينة" : "ذمم الموردين الدائنة";
        return (
          <section key={row.account_side + ":" + row.currency} className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-2">
            <div className="flex items-center justify-between gap-2 text-sm font-bold">
              <span>{label} ({row.currency}) — {row.debtors_count} طرف</span>
              <span dir="ltr">{formatMinor(row.total_minor, decimals)} {row.currency}</span>
            </div>
            <div className="grid grid-cols-2 sm:grid-cols-4 gap-2 text-xs">
              <div className="p-2.5 rounded-xl border border-slate-800"><div className="text-slate-400">حالي</div><strong>{formatMinor(row.current_minor, decimals)}</strong></div>
              <div className="p-2.5 rounded-xl border border-slate-800"><div className="text-slate-400">متأخر 1–30 يوماً</div><strong>{formatMinor(row.overdue_1_30, decimals)}</strong></div>
              <div className="p-2.5 rounded-xl border border-slate-800"><div className="text-slate-400">متأخر 31–60 يوماً</div><strong>{formatMinor(row.overdue_31_60, decimals)}</strong></div>
              <div className="p-2.5 rounded-xl border border-slate-800"><div className="text-slate-400">أكثر من 60 يوماً</div><strong>{formatMinor(row.overdue_60_plus, decimals)}</strong></div>
            </div>
          </section>
        );
      })}

      {canOperate && (
        <form onSubmit={addContact} className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
          <h3 className="font-bold text-sm flex items-center gap-1.5"><Plus className="w-4 h-4" /> إضافة عميل أو مورد</h3>
          <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-3 gap-2">
            <input required value={name} onChange={(e) => setName(e.target.value)} placeholder="اسم العميل أو المورد" className="px-3 py-2 text-sm border" />
            <input value={phone} onChange={(e) => setPhone(e.target.value)} placeholder="رقم الهاتف" className="px-3 py-2 text-sm border" />
            <select value={kind} onChange={(e) => setKind(e.target.value as "customer" | "supplier" | "both")} className="px-3 py-2 text-sm border">
              <option value="customer">عميل</option><option value="supplier">مورد</option><option value="both">عميل ومورد</option>
            </select>
            <select value={curr} onChange={(e) => setCurr(e.target.value)} className="px-3 py-2 text-sm border">
              {currencies.map((x) => <option key={x.code} value={x.code}>{x.code} — {x.display_name ?? x.code}</option>)}
            </select>
            <input value={bal} onChange={(e) => setBal(e.target.value)} inputMode="decimal" placeholder="رصيد افتتاحي (اتركه صفراً إن لم يوجد)" className="px-3 py-2 text-sm border" />
            <input value={limit} onChange={(e) => setLimit(e.target.value)} inputMode="decimal" placeholder="حد ائتماني" className="px-3 py-2 text-sm border" />
            <input type="date" value={due} onChange={(e) => setDue(e.target.value)} title="تاريخ استحقاق الرصيد الافتتاحي" className="px-3 py-2 text-sm border" />
          </div>
          <p className="text-xs text-slate-500">ترحيل رصيد افتتاحي يتطلب إعداد حساب الذمم وحساب حقوق الملكية الافتتاحية في إعدادات الحسابات.</p>
          <button disabled={busy} className="bg-blue-600 text-white px-4 py-2 rounded-xl text-sm font-bold inline-flex items-center gap-1 disabled:opacity-50"><Plus className="w-4 h-4" /> حفظ الطرف</button>
        </form>
      )}

      <div className="grid grid-cols-1 xl:grid-cols-2 gap-3">
        {shown.map((contact) => {
          const decimals = decOf(contact.currency);
          const hasBalance = BigInt(contact.balance_minor) > ZERO;
          const isReceivable = contact.account_side === "receivable";
          const key = contact.id + ":" + contact.account_side + ":" + contact.currency;
          return (
            <article key={key} className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3 text-sm">
              <div className="flex items-start justify-between gap-3">
                <div className="min-w-0">
                  <div className="font-bold">{contact.name}</div>
                  <div className="text-xs text-slate-500">{contact.kind === "supplier" ? "مورد" : contact.kind === "both" ? "عميل ومورد" : "عميل"} · {contact.phone ?? "بدون هاتف"}</div>
                </div>
                <div className="text-end shrink-0">
                  <div className="font-bold" dir="ltr">{formatMinor(contact.balance_minor, decimals)} {contact.currency}</div>
                  <div className="text-xs text-slate-500">{isReceivable ? "مستحق لنا" : "مستحق علينا"}</div>
                  {contact.overdue_days > 0 && <span className="text-xs text-amber-700 inline-flex items-center gap-1"><AlertTriangle className="w-3.5 h-3.5" /> متأخر {contact.overdue_days} يوماً</span>}
                </div>
              </div>
              {BigInt(contact.credit_limit_minor) > ZERO && isReceivable && (
                <div className="space-y-1">
                  <div className="flex justify-between text-xs text-slate-500">
                    <span>الحد الائتماني: {formatMinor(contact.credit_limit_minor, decimals)} {contact.currency}</span>
                    <span>{contact.utilization_pct}%</span>
                  </div>
                  <div className="w-full h-2 rounded-full bg-slate-100 overflow-hidden">
                    <div className="h-full bg-blue-600 rounded-full" style={{ width: `${Math.min(100, contact.utilization_pct)}%` }} />
                  </div>
                </div>
              )}
              {hasBalance && canOperate && (
                <div className="flex flex-col sm:flex-row gap-2">
                  <input
                    value={payAmounts[key] ?? ""}
                    onChange={(e) => setPayAmounts((prev) => ({ ...prev, [key]: e.target.value }))}
                    inputMode="decimal" placeholder="مبلغ جزئي أو اتركه فارغاً للتسوية الكاملة"
                    className="flex-1 min-w-0 px-3 py-2 border text-sm"
                  />
                  <button type="button" disabled={busy} onClick={() => collect(contact)} className="px-4 py-2 bg-blue-600 text-white rounded-xl font-bold disabled:opacity-50">
                    {isReceivable ? "تسجيل قبض" : "تسجيل دفع"}
                  </button>
                </div>
              )}
              <div className="flex gap-2">
                <button type="button" onClick={() => void openStatement(contact)} className="flex-1 py-2 bg-slate-800 rounded-xl inline-flex items-center justify-center gap-1 text-xs"><FileText className="w-3.5 h-3.5" /> كشف الحساب</button>
                {hasBalance && isReceivable && <button type="button" onClick={() => shareReminder(contact)} className="flex-1 py-2 bg-slate-800 rounded-xl inline-flex items-center justify-center gap-1 text-xs"><MessageCircle className="w-3.5 h-3.5" /> تذكير</button>}
              </div>
            </article>
          );
        })}
      </div>

      {stmtContact && (
        <section className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
          <div className="flex items-center justify-between gap-2">
            <h3 className="font-bold text-sm flex items-center gap-1.5"><Clock className="w-4 h-4" /> كشف حساب: {stmtContact.name}</h3>
            <button type="button" onClick={() => { statementRequestRef.current += 1; setStmtContact(null); setStmtRows([]); }} className="p-2 bg-slate-800 rounded-lg" aria-label="إغلاق كشف الحساب"><X className="w-4 h-4" /></button>
          </div>
          <div className="overflow-x-auto">
            <table className="w-full min-w-[560px] text-xs">
              <thead className="border-b border-slate-200 text-slate-500"><tr><th className="py-2 text-start">التاريخ</th><th className="py-2 text-start">النوع</th><th className="py-2 text-start">المرجع</th><th className="py-2 text-end">المبلغ</th><th className="py-2 text-end">الرصيد</th></tr></thead>
              <tbody className="divide-y divide-slate-200">
                {stmtRows.map((row) => (
                  <tr key={row.id}>
                    <td className="py-2" dir="ltr">{row.created_at.replace("T", " ").slice(0, 16)}</td>
                    <td className="py-2">{row.kind}</td>
                    <td className="py-2">{row.note || "—"}</td>
                    <td className="py-2 text-end" dir="ltr">{formatMinor(row.amount_minor, decOf(row.currency))}</td>
                    <td className="py-2 text-end" dir="ltr">{formatMinor(row.balance_after_minor, decOf(row.currency))}</td>
                  </tr>
                ))}
              </tbody>
            </table>
            {stmtRows.length === 0 && <p className="text-xs text-slate-500 py-2">لا توجد حركات مسجلة لهذا الطرف بهذه العملة.</p>}
          </div>
        </section>
      )}
    </div>
  );
}

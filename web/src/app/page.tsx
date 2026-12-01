"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import type { User } from "@supabase/supabase-js";
import {
  AlertCircle,
  Building2,
  CheckCircle2,
  Download,
  Languages,
  Printer,
  Lock,
  LogOut,
  Plus,
  RefreshCw,
  RotateCcw,
  Home,
  Calculator,
  ShoppingCart,
  ShoppingBasket,
  Boxes,
  UsersRound,
  Wallet,
  GitBranch,
  ChartNoAxesCombined,
  Sparkles,
  Settings,
  Crown,
} from "lucide-react";
import { isSupabaseConfigured, supabase } from "@/lib/supabase";
import { formatMinor, parseMinor } from "@/lib/money";
import schema from "@/lib/schema.json";
import { translate, dirOf, LANGS, type Lang } from "@/lib/i18n";
import { ACCOUNT_MODES, CAN, navFor, roleAllows, type AccountMode, type NavId } from "@/lib/nav";
import { deriveAlerts, statements, toCSV, trialBalance } from "@/lib/reports";
import { InventoryView } from "@/components/InventoryView";
import { SmartAiHub } from "@/components/SmartAiHub";
import { RoyalHomeDashboard } from "@/components/RoyalHomeDashboard";
import { RoyalStatusStrip } from "@/components/RoyalStatusStrip";
import { VoiceAndThermalSuite } from "@/components/VoiceAndThermalSuite";
import { DebtsProPanel } from "@/components/DebtsProPanel";
import { CompleteLedgerView } from "@/components/CompleteLedgerView";
import { ActionMetricsPanel } from "@/components/ActionMetricsPanel";
import { InvoicesView } from "@/components/InvoicesView";
import { resolveBranchSelection } from "@/lib/branch-selection";
import { createAuthSessionGate } from "@/lib/auth-session-gate";
import { buildCashboxTransfer } from "@/lib/cashbox-transfer";

type Currency = { code: string; decimals: number; display_name?: string; symbol?: string; is_active?: boolean };
type Org = { id: string; name: string; base_currency: string; default_currency?: string; created_at: string };
type Branch = { id: string; org_id: string; name: string };
type Account = { id: string; org_id: string; code: string; name: string; type: string; is_active: boolean };
type Cashbox = { id: string; org_id: string; branch_id: string | null; name: string; currency: string; account_id: string };
type JournalEntry = {
  id: string;
  branch_id: string;
  entry_date: string;
  memo: string | null;
  reverses_entry_id: string | null;
  created_at: string;
};
type JournalLine = {
  id: number;
  entry_id: string;
  account_id: string;
  currency: string;
  debit: string;
  credit: string;
};
type AuditLog = { id: number; action: string; entity: string; at: string };
type DraftLine = { account_id: string; currency: string; debit: string; credit: string };

const NAV_ICONS: Record<NavId, typeof Home> = {
  home: Home,
  accounting: Calculator,
  sales: ShoppingCart,
  purchases: ShoppingBasket,
  inventory: Boxes,
  contacts: UsersRound,
  cash: Wallet,
  hr: UsersRound,
  branches: GitBranch,
  reports: ChartNoAxesCombined,
  ai: Sparkles,
  settings: Settings,
};

const ACC_TYPE_AR: Record<string, string> = {
  asset: "أصول",
  liability: "التزامات",
  equity: "حقوق ملكية",
  revenue: "إيرادات",
  income: "إيرادات",
  expense: "مصروفات",
};

const todayISO = () => {
  const now = new Date();
  const local = new Date(now.getTime() - now.getTimezoneOffset() * 60_000);
  return local.toISOString().slice(0, 10);
};

export default function HomePage() {
  const orgLoadRequestRef = useRef(0);
  const baseLoadRequestRef = useRef(0);
  const orgDataContextRef = useRef("");
  const [user, setUser] = useState<User | null>(null);
  const [authLoading, setAuthLoading] = useState(true);
  const [authMode, setAuthMode] = useState<"login" | "signup">("login");
  const [isPasswordRecovery, setIsPasswordRecovery] = useState(false);
  const [newPassword, setNewPassword] = useState("");
  const [confirmNewPassword, setConfirmNewPassword] = useState("");
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");

  const [msg, setMsg] = useState<{ type: "ok" | "err"; text: string } | null>(null);
  const [busy, setBusy] = useState(false);

  const [currencyCatalog, setCurrencyCatalog] = useState<Currency[]>([
    { code: "USD", decimals: 2, display_name: "US Dollar", symbol: "$" },
    { code: "SYP", decimals: 2, display_name: "Syrian Pound", symbol: "ل.س" },
  ]);
  const [currencies, setCurrencies] = useState<Currency[]>([
    { code: "USD", decimals: 2, display_name: "US Dollar", symbol: "$" },
    { code: "SYP", decimals: 2, display_name: "Syrian Pound", symbol: "ل.س" },
  ]);
  const [enabledCurrencyCodes, setEnabledCurrencyCodes] = useState<string[]>(["USD", "SYP"]);
  const [currencyDefault, setCurrencyDefault] = useState("USD");
  const [savingCurrencies, setSavingCurrencies] = useState(false);
  const [organizationCurrencySchemaMissing, setOrganizationCurrencySchemaMissing] = useState(false);
  const [orgs, setOrgs] = useState<Org[]>([]);
  const [activeOrgId, setActiveOrgId] = useState<string>("");
  const [section, setSection] = useState<NavId>("home");
  const [lang, setLang] = useState<Lang>("ar");
  const [mode, setMode] = useState<AccountMode>("enterprise");
  const [role, setRole] = useState<string | null>(null);
  const [isOwner, setIsOwner] = useState(false);
  const [confirmReq, setConfirmReq] = useState<{ title: string; msg: string; run: () => void } | null>(null);
  const askConfirm = (title: string, msg: string, run: () => void) => setConfirmReq({ title, msg, run });
  const [ownerRows, setOwnerRows] = useState<Array<Record<string, string | number | null>>>([]);
  const [issuedCode, setIssuedCode] = useState<string | null>(null);
  const [codePlan, setCodePlan] = useState("shop");
  const [codeMonths, setCodeMonths] = useState("12");
  const t = (key: string, params?: Record<string, string>) => translate(lang, key, params);
  const dir = dirOf(lang);

  const [branches, setBranches] = useState<Branch[]>([]);
  const [accounts, setAccounts] = useState<Account[]>([]);
  const [cashboxes, setCashboxes] = useState<Cashbox[]>([]);
  const [entries, setEntries] = useState<JournalEntry[]>([]);
  const [lines, setLines] = useState<JournalLine[]>([]);
  const [audits, setAudits] = useState<AuditLog[]>([]);

  // Forms
  const [newOrgName, setNewOrgName] = useState("");
  const [newOrgCurr, setNewOrgCurr] = useState("USD");
  const [newBranchName, setNewBranchName] = useState("");
  const [accCode, setAccCode] = useState("");
  const [accName, setAccName] = useState("");
  const [accType, setAccType] = useState(schema.accountTypes[0] ?? "asset");
  const [cbName, setCbName] = useState("");
  const [cbBranch, setCbBranch] = useState("");
  const [cbAccount, setCbAccount] = useState("");
  const [cbCurr, setCbCurr] = useState("USD");
  const [transferSourceId, setTransferSourceId] = useState("");
  const [transferTargetId, setTransferTargetId] = useState("");
  const [transferAmount, setTransferAmount] = useState("");
  const [transferMemo, setTransferMemo] = useState("");
  const [transferDate, setTransferDate] = useState(todayISO());
  const [transferRequestKey, setTransferRequestKey] = useState("");

  // Journal form
  const [jeBranch, setJeBranch] = useState("");
  const [jeDate, setJeDate] = useState(todayISO());
  const [jeMemo, setJeMemo] = useState("");
  const [jeLines, setJeLines] = useState<DraftLine[]>([
    { account_id: "", currency: "USD", debit: "", credit: "" },
    { account_id: "", currency: "USD", debit: "", credit: "" },
  ]);

  // Controls
  const [closeDate, setCloseDate] = useState(todayISO());
  const [actCode, setActCode] = useState("");

  const activeOrg = orgs.find((o) => o.id === activeOrgId) ?? null;
  const authenticatedUserId = user?.id ?? "";
  const decimalsOf = (code: string) => currencies.find((c) => c.code === code)?.decimals ?? 2;

  const notify = (type: "ok" | "err", text: string) => setMsg({ type, text });

  function switchOrganization(nextOrgId: string) {
    orgLoadRequestRef.current += 1;
    orgDataContextRef.current = nextOrgId;
    setBranches([]); setAccounts([]); setCashboxes([]); setEntries([]); setLines([]); setAudits([]);
    setRole(null); setIsOwner(false); setOwnerRows([]); setConfirmReq(null);
    setSection("home");
    setActiveOrgId(nextOrgId);
  }

  const loadBase = useCallback(async () => {
    const requestId = ++baseLoadRequestRef.current;
    const [currRes, orgRes] = await Promise.all([
      supabase.from("currencies").select("code,decimals,display_name,symbol,is_active").order("code"),
      supabase.from("organizations").select("id,name,base_currency,default_currency,created_at").order("created_at"),
    ]);
    if (requestId !== baseLoadRequestRef.current) return;
    if (orgRes.error) {
      notify(
        "err",
        `تعذر قراءة الجداول (${orgRes.error.message}). تأكد من تطبيق جميع ترحيلات Supabase بالترتيب حتى آخر إصدار داخل مجلد supabase/migrations.`
      );
      return;
    }
    if (currRes.data && currRes.data.length > 0) {
      const catalog = currRes.data as Currency[];
      setCurrencyCatalog(catalog);
      const activeCurrencies = catalog.filter((x) => x.is_active !== false);
      setCurrencies(activeCurrencies);
      const preferred = activeCurrencies.some((x) => x.code === "USD") ? "USD" : (activeCurrencies[0]?.code ?? "USD");
      setNewOrgCurr(preferred);
      setCbCurr(preferred);
      setCurrencyDefault(preferred);
      setEnabledCurrencyCodes(currRes.data.map((x) => x.code));
    }
    const list = orgRes.data ?? [];
    setOrgs(list);
    if (list.length > 0) {
      setActiveOrgId((prev) => (list.some((o) => o.id === prev) ? prev : list[0].id));
    }
  }, []);

  const loadOrgData = useCallback(async (orgId: string) => {
    if (!orgId) return;
    const requestId = ++orgLoadRequestRef.current;
    if (orgDataContextRef.current !== orgId) {
      orgDataContextRef.current = orgId;
      setBranches([]); setAccounts([]); setCashboxes([]); setEntries([]); setLines([]); setAudits([]);
      setRole(null); setOwnerRows([]);
    }
    setBusy(true);
    const [bRes, aRes, cRes, eRes, lRes, auRes, curRes] = await Promise.all([
      supabase.from("branches").select("*").eq("org_id", orgId).order("name"),
      supabase.from("accounts").select("*").eq("org_id", orgId).order("code"),
      supabase.from("cashboxes").select("*").eq("org_id", orgId).order("name"),
      supabase.from("journal_entries").select("*").eq("org_id", orgId).order("created_at", { ascending: false }).limit(50),
      supabase.from("v_account_balances").select("*").eq("org_id", orgId),
      supabase.from("audit_logs").select("id,action,entity,at").eq("org_id", orgId).order("at", { ascending: false }).limit(30),
      supabase.from("organization_currencies").select("currency_code,enabled,is_default").eq("org_id", orgId).eq("enabled", true),
    ]);
    if (requestId !== orgLoadRequestRef.current) return;
    // لا نعود إلى journal_lines الخام: BIGINT قد يتحول إلى Number ويفقد الدقة.
    const lineRows = lRes.data;
    const lineErr = lRes.error;
    if (requestId !== orgLoadRequestRef.current) return;
    const currencyTableMissing = Boolean(
      curRes.error &&
      (curRes.error.code === "PGRST205" ||
        curRes.error.code === "42P01" ||
        /could not find the table.*organization_currencies.*schema cache|relation .*organization_currencies.*does not exist/i.test(curRes.error.message))
    );
    setOrganizationCurrencySchemaMissing(currencyTableMissing);
    // Keep the organization usable with its base currency while the missing migrations are applied.
    const failed = [
      bRes, aRes, cRes, eRes, auRes, { error: lineErr },
      { error: currencyTableMissing ? null : curRes.error },
    ].find((result) => result.error);
    if (failed?.error) notify("err", "تعذر تحميل بيانات المنشأة: " + failed.error.message);
    const enabled = (curRes.data ?? []).map((x) => x.currency_code);
    const safeEnabled = enabled.length ? enabled : [orgs.find((o) => o.id === orgId)?.base_currency ?? "USD"];
    setEnabledCurrencyCodes(safeEnabled);
    const orgDefault = orgs.find((o) => o.id === orgId)?.default_currency ?? safeEnabled[0];
    setCurrencyDefault(safeEnabled.includes(orgDefault) ? orgDefault : safeEnabled[0]);
    setCurrencies(currencyCatalog.filter((x) => safeEnabled.includes(x.code)));
    setBranches(bRes.data ?? []);
    setAccounts(aRes.data ?? []);
    setCashboxes(cRes.data ?? []);
    setEntries(eRes.data ?? []);
    setLines(lineRows ?? []);
    setAudits(auRes.data ?? []);
    if (aRes.data?.[0]) {
      setCbAccount((p) => p || aRes.data![0].id);
    }
    setBusy(false);
  }, [currencyCatalog, orgs]);

  useEffect(() => {
    const sessionGate = createAuthSessionGate();

    // Subscribe before reading the initial session. If a sign-in/sign-out event
    // wins the race, a late getSession() response must not overwrite that newer state.
    const { data: sub } = supabase.auth.onAuthStateChange((event, session) => {
      if (!sessionGate.registerAuthEvent()) return;
      if (event === "PASSWORD_RECOVERY") setIsPasswordRecovery(true);
      if (event === "SIGNED_IN" || event === "SIGNED_OUT") setIsPasswordRecovery(false);
      setUser(session?.user ?? null);
      setAuthLoading(false);
    });

    void supabase.auth.getSession().then(({ data, error }) => {
      if (!sessionGate.mayApplyInitialSession()) return;
      if (error) notify("err", `تعذر التحقق من جلسة الدخول: ${error.message}`);
      setUser(data.session?.user ?? null);
      setAuthLoading(false);
    }).catch((error: unknown) => {
      if (!sessionGate.mayApplyInitialSession()) return;
      notify("err", error instanceof Error ? error.message : "تعذر الاتصال بخدمة تسجيل الدخول");
      setAuthLoading(false);
    });

    return () => {
      sessionGate.dispose();
      sub.subscription.unsubscribe();
    };
  }, []);

  useEffect(() => {
    try {
      const l = localStorage.getItem("sama.lang");
      const m = localStorage.getItem("sama.mode");
      if (l && (LANGS as string[]).includes(l)) setLang(l as Lang);
      if (m && (ACCOUNT_MODES as string[]).includes(m)) setMode(m as AccountMode);
    } catch { /* التخزين غير متاح: نبقى على الإعدادات الافتراضية */ }
  }, []);

  useEffect(() => {
    document.documentElement.lang = lang;
    document.documentElement.dir = dir;
    try { localStorage.setItem("sama.lang", lang); localStorage.setItem("sama.mode", mode); } catch { /* تجاهل */ }
  }, [lang, mode, dir]);

  // مالك المنصة: الجواب true لك فقط، وأي خطأ أو false يبقي الواجهة كما هي دون أي أثر.
  useEffect(() => {
    if (!user) { setIsOwner(false); return; }
    supabase.rpc("is_platform_owner").then(({ data, error }) => setIsOwner(!error && data === true));
  }, [user]);

  useEffect(() => {
    let isCurrent = true;
    if (!isOwner || (section as string) !== "owner") {
      setOwnerRows([]);
      return () => { isCurrent = false; };
    }

    void supabase.rpc("owner_overview").then(({ data, error }) => {
      if (!isCurrent) return;
      if (error) notify("err", `تعذر تحميل لوحة المالك: ${error.message}`);
      else setOwnerRows((data as Array<Record<string, string | number | null>>) ?? []);
    });

    return () => { isCurrent = false; };
  }, [isOwner, section]);

  function issueCode() {
    askConfirm("تأكيد إصدار كود", `سيُصدر كود باقة ${codePlan} لمدة ${codeMonths} شهر. هل تريد المتابعة؟`, doIssueCode);
  }
  async function doIssueCode() {
    setIssuedCode(null);
    const { data, error } = await supabase.rpc("owner_issue_code", { p_plan: codePlan, p_months: Number(codeMonths) });
    if (error) notify("err", `تعذر إصدار الكود: ${error.message}`);
    else setIssuedCode(String(data));
  }

  useEffect(() => {
    let isCurrent = true;
    if (!user || !activeOrgId) {
      setRole(null);
      return () => { isCurrent = false; };
    }

    // Clear the previous organization's role immediately. A slow response from an
    // earlier organization must never leave stale permissions visible after a switch.
    setRole(null);
    void supabase.from("memberships")
      .select("role")
      .eq("org_id", activeOrgId)
      .eq("user_id", user.id)
      .maybeSingle()
      .then(({ data, error }) => {
        if (!isCurrent) return;
        // Fail closed: missing membership or a read error means a read-only UI.
        setRole(error ? null : ((data?.role as string | undefined) ?? null));
      });

    return () => { isCurrent = false; };
  }, [user, activeOrgId]);

  useEffect(() => {
    baseLoadRequestRef.current += 1;
    orgLoadRequestRef.current += 1;
    orgDataContextRef.current = "";
    setOrgs([]);
    setActiveOrgId("");
    setBranches([]);
    setAccounts([]);
    setCashboxes([]);
    setEntries([]);
    setLines([]);
    setAudits([]);
    setRole(null);
    setIsOwner(false);
    setOwnerRows([]);
    if (authenticatedUserId) void loadBase();
    return () => {
      baseLoadRequestRef.current += 1;
      orgLoadRequestRef.current += 1;
    };
  }, [authenticatedUserId, loadBase]);

  useEffect(() => {
    if (activeOrgId) loadOrgData(activeOrgId);
    return () => { orgLoadRequestRef.current += 1; };
  }, [activeOrgId, loadOrgData]);

  useEffect(() => {
    setJeBranch((current) => resolveBranchSelection(current, branches));
    setCbBranch((current) => resolveBranchSelection(current, branches));
  }, [branches]);

  useEffect(() => {
    const storageKey = activeOrgId ? `sama.pendingCashTransfer:${activeOrgId}` : "";
    if (storageKey) {
      try {
        const raw = sessionStorage.getItem(storageKey);
        if (raw) {
          const pending = JSON.parse(raw) as {
            key?: unknown; sourceId?: unknown; targetId?: unknown;
            amount?: unknown; memo?: unknown; date?: unknown;
          };
          if (
            typeof pending.key === "string" && pending.key.length > 0 &&
            typeof pending.sourceId === "string" && typeof pending.targetId === "string" &&
            typeof pending.amount === "string" && typeof pending.memo === "string" &&
            typeof pending.date === "string"
          ) {
            setTransferRequestKey(pending.key);
            setTransferSourceId(pending.sourceId);
            setTransferTargetId(pending.targetId);
            setTransferAmount(pending.amount);
            setTransferMemo(pending.memo);
            setTransferDate(pending.date);
            return;
          }
          sessionStorage.removeItem(storageKey);
        }
      } catch {
        // Storage is optional; the live component state still preserves the request.
      }
    }
    setTransferSourceId("");
    setTransferTargetId("");
    setTransferAmount("");
    setTransferMemo("");
    setTransferDate(todayISO());
    setTransferRequestKey("");
  }, [activeOrgId]);

  function authErrorMessage(error: { message: string; code?: string }) {
    const code = error.code ?? "";
    const message = error.message.toLowerCase();
    if (code === "invalid_credentials" || message.includes("invalid login credentials")) {
      return "البريد الإلكتروني أو كلمة المرور غير صحيحة. تحقق منهما ثم حاول مجدداً.";
    }
    if (code === "email_not_confirmed" || message.includes("email not confirmed")) {
      return "لم يتم تأكيد بريدك الإلكتروني بعد. افتح رسالة التأكيد أو أعد إرسالها من هنا.";
    }
    if (code === "user_already_exists" || message.includes("already registered")) {
      return "هذا البريد مسجل مسبقاً. انتقل إلى تسجيل الدخول أو استخدم استعادة كلمة المرور.";
    }
    if (code === "too_many_requests" || message.includes("rate limit")) {
      return "محاولات كثيرة خلال وقت قصير. انتظر قليلاً ثم أعد المحاولة.";
    }
    if (message.includes("failed to fetch") || message.includes("network")) {
      return "تعذر الاتصال بخدمة الدخول. تحقق من الإنترنت وإعدادات ربط Supabase.";
    }
    return error.message || "تعذر إكمال عملية المصادقة. حاول مجدداً.";
  }

  async function handleAuth(e: React.FormEvent) {
    e.preventDefault();
    const normalizedEmail = email.trim().toLowerCase();
    if (!normalizedEmail || !password) return notify("err", "أدخل البريد الإلكتروني وكلمة المرور.");
    setMsg(null);
    setBusy(true);
    try {
      if (authMode === "login") {
        const { error } = await supabase.auth.signInWithPassword({
          email: normalizedEmail,
          password,
        });
        if (error) notify("err", authErrorMessage(error));
      } else {
        const { data, error } = await supabase.auth.signUp({
          email: normalizedEmail,
          password,
          options: { emailRedirectTo: window.location.origin },
        });
        if (error) {
          notify("err", authErrorMessage(error));
        } else if (data.session) {
          setUser(data.session.user);
          notify("ok", "تم إنشاء الحساب وتسجيل الدخول بنجاح.");
        } else {
          notify("ok", "تم إنشاء الحساب. أرسلنا رابط تأكيد إلى بريدك الإلكتروني. افتح الرسالة واضغط رابط التأكيد، ثم ارجع إلى التطبيق وسجّل الدخول.");
          setAuthMode("login");
        }
      }
    } catch (error) {
      notify("err", error instanceof Error ? authErrorMessage({ message: error.message }) : "حدث خطأ غير متوقع أثناء تسجيل الدخول.");
    } finally {
      setBusy(false);
    }
  }

  async function handleResendConfirmation() {
    const normalizedEmail = email.trim().toLowerCase();
    if (!normalizedEmail) return notify("err", "أدخل بريدك الإلكتروني أولاً.");
    setBusy(true);
    setMsg(null);
    try {
      const { error } = await supabase.auth.resend({
        type: "signup",
        email: normalizedEmail,
        options: { emailRedirectTo: window.location.origin },
      });
      if (error) notify("err", authErrorMessage(error));
      else notify("ok", "تم إرسال رسالة تأكيد جديدة إذا كان الحساب بحاجة إلى التأكيد. تحقق من الوارد والرسائل غير المرغوب فيها.");
    } catch (error) {
      notify("err", error instanceof Error ? error.message : "تعذر إرسال رسالة التأكيد.");
    } finally {
      setBusy(false);
    }
  }

  async function handleForgotPassword() {
    const normalizedEmail = email.trim().toLowerCase();
    if (!normalizedEmail) return notify("err", "أدخل بريدك الإلكتروني أولاً.");
    setBusy(true);
    setMsg(null);
    try {
      const { error } = await supabase.auth.resetPasswordForEmail(normalizedEmail, {
        redirectTo: window.location.origin,
      });
      if (error) notify("err", authErrorMessage(error));
      else notify("ok", "إذا كان البريد مسجلاً، فستصلك رسالة لاستعادة كلمة المرور. افتح الرابط للعودة إلى التطبيق وتعيين كلمة مرور جديدة.");
    } catch (error) {
      notify("err", error instanceof Error ? error.message : "تعذر إرسال رابط الاستعادة.");
    } finally {
      setBusy(false);
    }
  }

  async function handlePasswordUpdate(e: React.FormEvent) {
    e.preventDefault();
    if (newPassword.length < 8) return notify("err", "يجب أن تتكون كلمة المرور الجديدة من 8 أحرف على الأقل.");
    if (newPassword !== confirmNewPassword) return notify("err", "كلمتا المرور غير متطابقتين.");
    setBusy(true);
    setMsg(null);
    try {
      const { error } = await supabase.auth.updateUser({ password: newPassword });
      if (error) notify("err", authErrorMessage(error));
      else {
        setIsPasswordRecovery(false);
        setNewPassword("");
        setConfirmNewPassword("");
        setPassword("");
        notify("ok", "تم تحديث كلمة المرور بنجاح. يمكنك الآن استخدام كلمة المرور الجديدة.");
      }
    } catch (error) {
      notify("err", error instanceof Error ? error.message : "تعذر تحديث كلمة المرور.");
    } finally {
      setBusy(false);
    }
  }

  async function handleCreateOrg(e: React.FormEvent) {
    e.preventDefault();
    if (!newOrgName.trim()) return;
    setBusy(true);
    setMsg(null);
    const { data, error } = await supabase.rpc("create_organization", {
      p_name: newOrgName.trim(),
      p_base_currency: newOrgCurr,
    });
    setBusy(false);
    if (error) return notify("err", error.message);
    setNewOrgName("");
    notify("ok", "تم إنشاء الشركة بنجاح");
    await loadBase();
    if (typeof data === "string") switchOrganization(data);
  }

  async function handleAddBranch(e: React.FormEvent) {
    e.preventDefault();
    if (!activeOrgId || !newBranchName.trim()) return;
    setBusy(true);
    const { error } = await supabase.from("branches").insert({ org_id: activeOrgId, name: newBranchName.trim() });
    setBusy(false);
    if (error) return notify("err", error.message);
    setNewBranchName("");
    notify("ok", "تمت إضافة الفرع");
    loadOrgData(activeOrgId);
  }

  async function handleAddAccount(e: React.FormEvent) {
    e.preventDefault();
    if (!activeOrgId || !accCode.trim() || !accName.trim()) return;
    setBusy(true);
    const { error } = await supabase.from("accounts").insert({
      org_id: activeOrgId,
      code: accCode.trim(),
      name: accName.trim(),
      type: accType,
      is_active: true,
    });
    setBusy(false);
    if (error) return notify("err", error.message);
    setAccCode("");
    setAccName("");
    notify("ok", "تمت إضافة الحساب");
    loadOrgData(activeOrgId);
  }

  async function handleAddCashbox(e: React.FormEvent) {
    e.preventDefault();
    if (!activeOrgId || !cbName.trim() || !cbBranch || !cbAccount) return;
    setBusy(true);
    const { error } = await supabase.from("cashboxes").insert({
      org_id: activeOrgId,
      branch_id: cbBranch,
      name: cbName.trim(),
      currency: cbCurr,
      account_id: cbAccount,
    });
    setBusy(false);
    if (error) return notify("err", error.message);
    setCbName("");
    notify("ok", "تمت إضافة الصندوق");
    loadOrgData(activeOrgId);
  }

  function handleCashboxTransfer(e: React.FormEvent) {
    e.preventDefault();
    askConfirm(
      "تأكيد التحويل بين الصناديق",
      "سيُسجّل التحويل كقيد مزدوج بين حسابي الصندوقين في العملة نفسها، ولن يُحتسب إيراداً أو ربحاً. هل تريد المتابعة؟",
      () => { void doCashboxTransfer(); },
    );
  }

  async function doCashboxTransfer() {
    const source = cashboxes.find((cashbox) => cashbox.id === transferSourceId);
    const destination = cashboxes.find((cashbox) => cashbox.id === transferTargetId);
    if (!activeOrgId || !source || !destination) return notify("err", "اختر صندوق المصدر والصندوق المستلم.");
    const sourceAccount = accounts.find((account) => account.id === source.account_id);
    const destinationAccount = accounts.find((account) => account.id === destination.account_id);
    if (!sourceAccount?.is_active || !destinationAccount?.is_active || sourceAccount.type !== "asset" || destinationAccount.type !== "asset") {
      return notify("err", "يجب ربط الصندوقين بحسابين نشطين من نوع الأصول.");
    }
    try {
      const amountMinor = parseMinor(transferAmount, decimalsOf(source.currency));
      buildCashboxTransfer(source, destination, amountMinor);
      const key = transferRequestKey || crypto.randomUUID();
      setTransferRequestKey(key);
      try {
        sessionStorage.setItem(`sama.pendingCashTransfer:${activeOrgId}`, JSON.stringify({
          key, sourceId: source.id, targetId: destination.id,
          amount: transferAmount, memo: transferMemo, date: transferDate,
        }));
      } catch {
        // The idempotency key remains in component state even when storage is unavailable.
      }
      setBusy(true);
      const { data, error } = await supabase.rpc("transfer_cashbox_balance", {
        p_org: activeOrgId,
        p_source_cashbox: source.id,
        p_destination_cashbox: destination.id,
        p_amount_minor: amountMinor.toString(),
        p_date: transferDate,
        p_memo: transferMemo.trim() || null,
        p_key: key,
      });
      setBusy(false);
      if (error) {
        // A returned database error means the transaction was rejected; release the
        // pending payload so the user can correct it. Network errors retain the key.
        if (typeof error.code === "string" && error.code.length > 0) {
          setTransferRequestKey("");
          try { sessionStorage.removeItem(`sama.pendingCashTransfer:${activeOrgId}`); } catch { /* ignore */ }
        }
        return notify("err", `تعذر تأكيد التحويل: ${error.message}. أعد المحاولة بالبيانات نفسها إذا كان انقطاع الاتصال هو السبب.`);
      }
      if (typeof data !== "string" || !data) {
        return notify("err", "لم يصل رقم القيد من الخادم؛ احتفظ بمفتاح العملية وأعد المحاولة بالبيانات نفسها.");
      }
      notify("ok", `تم تحويل ${formatMinor(amountMinor, decimalsOf(source.currency))} ${source.currency} من «${source.name}» إلى «${destination.name}». القيد ${data.slice(0, 8)}، ولم يُسجّل كإيراد أو ربح.`);
      setTransferSourceId("");
      setTransferTargetId("");
      setTransferAmount("");
      setTransferMemo("");
      setTransferDate(todayISO());
      setTransferRequestKey("");
      try { sessionStorage.removeItem(`sama.pendingCashTransfer:${activeOrgId}`); } catch { /* ignore unavailable storage */ }
      await loadOrgData(activeOrgId);
    } catch (error) {
      setBusy(false);
      notify("err", error instanceof Error ? error.message : "تعذر إعداد تحويل صحيح بين الصناديق.");
    }
  }

  async function handleSaveCurrencySettings() {
    if (!activeOrgId || !activeOrg) return;
    if (organizationCurrencySchemaMissing) {
      return notify("err", "إعداد العملات المتعددة غير متاح عبر واجهة قاعدة البيانات. تحقّق من تطبيق ترحيلات Supabase من 0012 إلى 0016، أو حدّث مخطط PostgREST إذا كان الجدول موجوداً؛ ستبقى المنشأة على عملتها الأساسية دون تغيير الأرصدة.");
    }
    if (!enabledCurrencyCodes.includes(activeOrg.base_currency)) {
      return notify("err", "لا يمكن تعطيل العملة الأساسية للمنشأة");
    }
    if (!enabledCurrencyCodes.includes(currencyDefault)) {
      return notify("err", "اختر العملة الافتراضية من العملات المفعّلة");
    }
    setSavingCurrencies(true);
    const { error } = await supabase.rpc("set_organization_currencies", {
      p_org: activeOrgId, p_enabled_codes: enabledCurrencyCodes, p_default_code: currencyDefault,
    });
    setSavingCurrencies(false);
    if (error) return notify("err", "تعذر حفظ العملات: " + error.message);
    notify("ok", "تم حفظ العملات المفعّلة والعملة الافتراضية. لم يتم تحويل الأرصدة التاريخية.");
    await loadBase();
    await loadOrgData(activeOrgId);
  }

  function toggleOrganizationCurrency(code: string, enabled: boolean) {
    setEnabledCurrencyCodes((current) => {
      const next = enabled ? [...new Set([...current, code])] : current.filter((x) => x !== code);
      if (!enabled && currencyDefault === code) setCurrencyDefault(activeOrg?.base_currency ?? "USD");
      return next;
    });
  }

  function handlePostJournal(e: React.FormEvent) {
    e.preventDefault();
    askConfirm("تأكيد ترحيل القيد", "بعد الترحيل لا يمكن تعديل القيد أو حذفه، ويمكن عكسه بقيد عكسي فقط. هل تريد المتابعة؟", () => doPostJournal(e));
  }
  async function doPostJournal(e: React.FormEvent) {
    e.preventDefault();
    if (!activeOrgId || !jeBranch) return notify("err", "اختر الفرع أولاً");
    setMsg(null);
    try {
      const totals = new Map<string, { dr: bigint; cr: bigint }>();
      const rpcLines = jeLines.map((l, idx) => {
        if (!l.account_id) throw new Error(`اختر الحساب في السطر ${idx + 1}`);
        const dec = decimalsOf(l.currency);
        const dr = parseMinor(l.debit, dec);
        const cr = parseMinor(l.credit, dec);
        if ((dr > BigInt(0) && cr > BigInt(0)) || (dr === BigInt(0) && cr === BigInt(0))) {
          throw new Error(`السطر ${idx + 1}: أدخل مبلغاً في المدين أو الدائن فقط`);
        }
        const cur = totals.get(l.currency) ?? { dr: BigInt(0), cr: BigInt(0) };
        cur.dr += dr;
        cur.cr += cr;
        totals.set(l.currency, cur);
        return {
          [schema.lineKeys.account]: l.account_id,
          [schema.lineKeys.currency]: l.currency,
          // أرسل الوحدات الصغرى كسلاسل عشرية حتى لا يفقد JSON/Number دقة BigInt.
          [schema.lineKeys.debit]: dr.toString(),
          [schema.lineKeys.credit]: cr.toString(),
        };
      });

      if (rpcLines.length < 2) throw new Error("يجب أن يحتوي القيد على سطرين على الأقل");
      for (const [curr, sum] of totals.entries()) {
        if (sum.dr !== sum.cr) {
          throw new Error(`القيد غير متوازن لعملة ${curr} (مدين ${formatMinor(sum.dr, decimalsOf(curr))} ≠ دائن ${formatMinor(sum.cr, decimalsOf(curr))})`);
        }
      }

      setBusy(true);
      const { error } = await supabase.rpc("post_journal_entry_safe", {
        p_org: activeOrgId,
        p_branch: jeBranch,
        p_date: jeDate,
        p_memo: jeMemo.trim() || "قيد يومية",
        p_key: crypto.randomUUID(),
        p_lines: rpcLines,
      });
      setBusy(false);
      if (error) return notify("err", error.message);
      setJeMemo("");
      setJeLines([
        { account_id: "", currency: activeOrg?.base_currency ?? "USD", debit: "", credit: "" },
        { account_id: "", currency: activeOrg?.base_currency ?? "USD", debit: "", credit: "" },
      ]);
      notify("ok", "تم ترحيل القيد المحاسبي بنجاح");
      loadOrgData(activeOrgId);
    } catch (err) {
      notify("err", err instanceof Error ? err.message : "خطأ غير متوقع");
    }
  }

  function handleReverse(entryId: string) {
    askConfirm("تأكيد عكس القيد", "يمكن عكس القيود اليدوية فقط من هنا. القيود المرتبطة بفواتير أو دفعات أو مخزون يجب معالجتها من المستند الأصلي حتى لا يختل دفتر الأطراف أو المخزون.", () => doReverse(entryId));
  }
  async function doReverse(entryId: string) {
    setBusy(true);
    setMsg(null);
    const { error } = await supabase.rpc("reverse_journal_entry", {
      p_entry: entryId,
      p_key: crypto.randomUUID(),
      p_memo: "قيد عكسي",
      p_date: todayISO(),
    });
    setBusy(false);
    if (error) return notify("err", error.message);
    notify("ok", "تم إنشاء القيد العكسي بنجاح");
    loadOrgData(activeOrgId);
  }

  function handleCloseBooks(e: React.FormEvent) {
    e.preventDefault();
    askConfirm("تأكيد إقفال الفترة", `سيُمنع أي قيد بتاريخ حتى ${closeDate}، ولا توجد إعادة فتح للفترات المقفلة. هل أنت متأكد؟`, () => doCloseBooks(e));
  }
  async function doCloseBooks(e: React.FormEvent) {
    e.preventDefault();
    if (!activeOrgId) return;
    setBusy(true);
    const { data, error } = await supabase.rpc("close_books", {
      p_org: activeOrgId,
      p_through: closeDate,
    });
    setBusy(false);
    if (error) return notify("err", error.message);
    notify("ok", `تم إقفال الفترة المحاسبية حتى تاريخ ${data ?? closeDate}`);
    loadOrgData(activeOrgId);
  }

  function handleRedeem(e: React.FormEvent) {
    e.preventDefault();
    askConfirm("تأكيد تفعيل الكود", "يُستهلك الكود مرة واحدة ويمدد الاشتراك فوراً. هل تريد المتابعة؟", () => doRedeem(e));
  }
  async function doRedeem(e: React.FormEvent) {
    e.preventDefault();
    if (!activeOrgId || !actCode.trim()) return;
    setBusy(true);
    const { data, error } = await supabase.rpc("redeem_activation_code", {
      p_org: activeOrgId,
      p_code: actCode.trim(),
    });
    setBusy(false);
    if (error) return notify("err", error.message);
    if (!data) return notify("err", "رمز التفعيل غير صالح أو مستخدم مسبقاً");
    setActCode("");
    notify("ok", `تم تفعيل الاشتراك بنجاح حتى ${new Date(data).toLocaleDateString("ar")}`);
  }

  // Compute account balances per currency
  const balancesByAcc = new Map<string, Map<string, bigint>>();
  for (const l of lines) {
    const accMap = balancesByAcc.get(l.account_id) ?? new Map<string, bigint>();
    const prev = accMap.get(l.currency) ?? BigInt(0);
    accMap.set(l.currency, prev + BigInt(l.debit || 0) - BigInt(l.credit || 0));
    balancesByAcc.set(l.account_id, accMap);
  }

  const reversedIds = new Set(entries.map((e) => e.reverses_entry_id).filter(Boolean));

  const trial = trialBalance(accounts, lines);
  const stmts = statements(trial.rows);
  const truncated = lines.length >= 1000;
  const alerts = deriveAlerts({
    branches: branches.length, accounts: accounts.length, cashboxes: cashboxes.length,
    entries: entries.length, totals: trial.totals, orphanAccounts: trial.orphanAccounts, truncated,
  });
  const cashAccountIds = new Set(cashboxes.map((c) => c.account_id));
  const cashBalances = new Map<string, bigint>();
  for (const r of trial.rows) if (cashAccountIds.has(r.accountId)) cashBalances.set(r.currency, (cashBalances.get(r.currency) ?? BigInt(0)) + r.balance);
  const navItems = navFor(mode);
  const canPost = roleAllows(role, CAN.post);
  const canReverse = roleAllows(role, CAN.reverse);
  const canClose = roleAllows(role, CAN.closeBooks);
  const canRedeem = roleAllows(role, CAN.redeem);

  function exportTrialCsv() {
    const rows: string[][] = [[t("reports.code"), t("reports.account"), t("reports.currency"), t("reports.debit"), t("reports.credit"), t("reports.balanceCol")]];
    for (const r of trial.rows) {
      const d = decimalsOf(r.currency);
      rows.push([r.code, r.name, r.currency, formatMinor(r.debit, d), formatMinor(r.credit, d), formatMinor(r.balance, d)]);
    }
    const blob = new Blob([toCSV(rows)], { type: "text/csv;charset=utf-8" });
    const url = URL.createObjectURL(blob);
    const a = document.createElement("a");
    a.href = url; a.download = `trial-balance-${todayISO()}.csv`; a.click();
    URL.revokeObjectURL(url);
  }

  if (!isSupabaseConfigured) {
    return (
      <main className="max-w-lg mx-auto p-6 mt-12 bg-slate-900 border border-rose-500/40 rounded-2xl">
        <h1 className="text-xl font-bold text-rose-400 mb-2">ملف الربط غير مهيأ</h1>
        <p className="text-sm text-slate-300">أضف متغيرات NEXT_PUBLIC_SUPABASE_URL و NEXT_PUBLIC_SUPABASE_ANON_KEY داخل web/.env.local ثم أعد تشغيل الخادم.</p>
      </main>
    );
  }

  if (authLoading) {
    return <main className="min-h-screen flex items-center justify-center text-slate-400">جاري التحميل...</main>;
  }

  if (!user || isPasswordRecovery) {
    return (
      <main className="min-h-screen flex items-center justify-center p-4">
        <div className="w-full max-w-md bg-slate-900 border border-slate-800 rounded-2xl p-6 shadow-xl">
          <div className="flex items-center gap-3 mb-6">
            <div className="w-11 h-11 rounded-xl bg-emerald-500/20 text-emerald-400 flex items-center justify-center">
              <Building2 className="w-6 h-6" />
            </div>
            <div>
              <h1 className="text-xl font-bold">Sama Business</h1>
              <p className="text-xs text-slate-400">نظام المحاسبة السحابي الآمن</p>
            </div>
          </div>

          {!isPasswordRecovery ? (
            <>
          <div className="grid grid-cols-2 gap-2 mb-5 bg-slate-950 p-1 rounded-xl">
            <button
              type="button"
              onClick={() => setAuthMode("login")}
              className={`py-2 rounded-lg text-sm font-medium ${authMode === "login" ? "bg-emerald-600 text-white" : "text-slate-400"}`}
            >
              تسجيل الدخول
            </button>
            <button
              type="button"
              onClick={() => setAuthMode("signup")}
              className={`py-2 rounded-lg text-sm font-medium ${authMode === "signup" ? "bg-emerald-600 text-white" : "text-slate-400"}`}
            >
              حساب جديد
            </button>
          </div>

          {msg && (
            <div className={`mb-4 p-3 rounded-xl text-sm flex gap-2 ${msg.type === "err" ? "bg-rose-950/70 text-rose-300 border border-rose-500/30" : "bg-emerald-950/70 text-emerald-300 border border-emerald-500/30"}`}>
              {msg.type === "err" ? <AlertCircle className="w-4 h-4 shrink-0 mt-0.5" /> : <CheckCircle2 className="w-4 h-4 shrink-0 mt-0.5" />}
              <span>{msg.text}</span>
            </div>
          )}

          <form onSubmit={handleAuth} className="space-y-4">
            <div>
              <label className="block text-xs text-slate-400 mb-1">البريد الإلكتروني</label>
              <input
                type="email"
                required
                value={email}
                onChange={(e) => setEmail(e.target.value)}
                placeholder="name@example.com"
                dir="ltr"
                className="w-full bg-slate-950 border border-slate-800 rounded-xl px-3.5 py-2.5 text-sm focus:outline-none focus:border-emerald-500"
              />
            </div>
            <div>
              <label className="block text-xs text-slate-400 mb-1">كلمة المرور</label>
              <input
                type="password"
                required
                minLength={6}
                value={password}
                onChange={(e) => setPassword(e.target.value)}
                placeholder="••••••••"
                dir="ltr"
                className="w-full bg-slate-950 border border-slate-800 rounded-xl px-3.5 py-2.5 text-sm focus:outline-none focus:border-emerald-500"
              />
            </div>
            <button
              disabled={busy}
              className="w-full bg-emerald-600 hover:bg-emerald-500 disabled:opacity-50 text-white font-semibold py-2.5 rounded-xl text-sm transition"
            >
              {busy ? "جاري التنفيذ..." : authMode === "login" ? "دخول إلى النظام" : "إنشاء الحساب"}
            </button>
          </form>
          <div className="mt-3 flex flex-wrap justify-between gap-3 text-xs">
            {authMode === "login" && (
              <button type="button" disabled={busy} onClick={() => void handleForgotPassword()} className="text-blue-400 hover:text-blue-300 disabled:opacity-50">نسيت كلمة المرور؟</button>
            )}
            {authMode === "login" && (
              <button type="button" disabled={busy} onClick={() => void handleResendConfirmation()} className="text-slate-400 hover:text-white disabled:opacity-50">إعادة إرسال تأكيد البريد</button>
            )}
          </div>
            </>
          ) : (
            <>
            {msg && (
              <div role="status" className={`mb-4 p-3 rounded-xl text-sm ${msg.type === "err" ? "bg-rose-950/70 text-rose-300 border border-rose-500/30" : "bg-emerald-950/70 text-emerald-300 border border-emerald-500/30"}`}>
                {msg.text}
              </div>
            )}
            <form onSubmit={handlePasswordUpdate} className="space-y-4">
              <h2 className="font-semibold text-lg">تعيين كلمة مرور جديدة</h2>
              <p className="text-sm text-slate-400">أدخل كلمة المرور الجديدة مرتين لتأكيدها.</p>
              <input type="password" required minLength={8} autoComplete="new-password" value={newPassword} onChange={(e) => setNewPassword(e.target.value)} placeholder="كلمة المرور الجديدة" className="w-full bg-slate-950 border border-slate-800 rounded-xl px-3.5 py-3 text-sm" dir="ltr" />
              <input type="password" required minLength={8} autoComplete="new-password" value={confirmNewPassword} onChange={(e) => setConfirmNewPassword(e.target.value)} placeholder="تأكيد كلمة المرور الجديدة" className="w-full bg-slate-950 border border-slate-800 rounded-xl px-3.5 py-3 text-sm" dir="ltr" />
              <button disabled={busy} className="w-full bg-emerald-600 hover:bg-emerald-500 disabled:opacity-50 text-white font-semibold py-2.5 rounded-xl text-sm">{busy ? "جارٍ الحفظ..." : "حفظ كلمة المرور الجديدة"}</button>
            </form>
            </>
          )}
        </div>
      </main>
    );
  }

  return (
    <div dir={dir} className="sama-app-shell w-full max-w-[1600px] mx-auto px-3 py-4 sm:px-5 lg:px-8 lg:py-6 pb-24 space-y-5">
      {/* Header */}
      <header className="sama-clean-topbar sama-royal-header bg-slate-900 border border-slate-800 rounded-2xl p-4 flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-center gap-3">
          <div className="w-10 h-10 rounded-xl bg-emerald-500/20 text-emerald-400 flex items-center justify-center">
            <Building2 className="w-5 h-5" />
          </div>
          <div>
            <h1 className="font-bold text-lg leading-tight">Sama Business</h1>
            <p className="text-xs text-slate-400">{user.email}</p>
          </div>
        </div>

        <div className="flex items-center gap-2 flex-wrap">
          {orgs.length > 0 && (
            <select
              value={activeOrgId}
              onChange={(e) => switchOrganization(e.target.value)}
              className="bg-slate-950 border border-slate-700 rounded-xl px-3 py-2 text-sm"
            >
              {orgs.map((o) => (
                <option key={o.id} value={o.id}>
                  {o.name} ({o.base_currency})
                </option>
              ))}
            </select>
          )}
          {activeOrgId && currencies.length > 0 && (
            <label className="flex items-center gap-2 rounded-xl border border-slate-200 bg-slate-50 px-2 py-1.5 text-xs">
              <span className="text-slate-500 whitespace-nowrap">عملة الإدخال</span>
              <select
                value={currencyDefault}
                disabled={organizationCurrencySchemaMissing}
                onChange={async (e) => {
                  const next = e.target.value;
                  setCurrencyDefault(next);
                  const { error } = await supabase.rpc("set_organization_currencies", {
                    p_org: activeOrgId, p_enabled_codes: enabledCurrencyCodes, p_default_code: next,
                  });
                  if (error) { notify("err", error.message); return; }
                  await loadBase();
                }}
                className="border-0 bg-transparent px-1 py-1 text-xs"
                aria-label="عملة الإدخال الافتراضية"
              >
                {currencies.map((cc) => <option key={cc.code} value={cc.code}>{cc.code}</option>)}
              </select>
            </label>
          )}
          <select
            value={mode}
            onChange={(e) => setMode(e.target.value as AccountMode)}
            aria-label={t("mode.label")}
            className="bg-slate-950 border border-slate-700 rounded-xl px-3 py-2 text-sm"
          >
            {ACCOUNT_MODES.map((m) => <option key={m} value={m}>{t(`mode.${m}`)}</option>)}
          </select>
          <button
            onClick={() => setLang(lang === "ar" ? "en" : "ar")}
            className="flex items-center gap-1.5 px-3 py-2 bg-slate-800 hover:bg-slate-700 rounded-xl text-xs"
          >
            <Languages className="w-4 h-4" />
            {lang === "ar" ? "English" : "العربية"}
          </button>
          <button
            onClick={() => (activeOrgId ? loadOrgData(activeOrgId) : loadBase())}
            className="p-2 bg-slate-800 hover:bg-slate-700 rounded-xl text-slate-300"
            title="تحديث"
          >
            <RefreshCw className={`w-4 h-4 ${busy ? "animate-spin" : ""}`} />
          </button>
          <button
            onClick={() => supabase.auth.signOut()}
            className="flex items-center gap-1.5 px-3 py-2 bg-slate-800 hover:bg-rose-900/60 text-slate-200 rounded-xl text-xs"
          >
            <LogOut className="w-4 h-4" />
            خروج
          </button>
        </div>
      </header>

      {organizationCurrencySchemaMissing && (
        <div role="status" className="p-3.5 rounded-xl text-sm flex items-start gap-2 bg-amber-50 text-amber-900 border border-amber-200">
          <AlertCircle className="w-4 h-4 shrink-0 mt-0.5" />
          <span>جدول organization_currencies غير ظاهر حالياً عبر واجهة قاعدة البيانات؛ قد يكون ترحيل العملات غير مطبق أو قد يحتاج مخطط PostgREST إلى تحديث. يستمر التطبيق بالعملة الأساسية فقط؛ تحقّق من ترحيلات 0012 إلى 0016، أو حدّث المخطط إذا كان الجدول موجوداً.</span>
        </div>
      )}
      {msg && (
        <div className={`p-3.5 rounded-xl text-sm flex items-start gap-2 ${msg.type === "err" ? "bg-rose-950/70 text-rose-300 border border-rose-500/30" : "bg-emerald-950/70 text-emerald-300 border border-emerald-500/30"}`}>
          {msg.type === "err" ? <AlertCircle className="w-4 h-4 shrink-0 mt-0.5" /> : <CheckCircle2 className="w-4 h-4 shrink-0 mt-0.5" />}
          <span>{msg.text}</span>
        </div>
      )}

      {/* No org yet */}
      {orgs.length === 0 ? (
        <section className="bg-slate-900 border border-slate-800 rounded-2xl p-6 max-w-lg mx-auto">
          <h2 className="text-lg font-bold mb-1">إنشاء أول شركة / منشأة</h2>
          <p className="text-xs text-slate-400 mb-4">سيتم تأسيس شركتك وتعيينك مالكاً لها تلقائياً في قاعدة البيانات.</p>
          <form onSubmit={handleCreateOrg} className="space-y-4">
            <div>
              <label className="block text-xs text-slate-400 mb-1">اسم المنشأة</label>
              <input
                required
                value={newOrgName}
                onChange={(e) => setNewOrgName(e.target.value)}
                placeholder="مثال: مركز هواوي للاتصالات"
                className="w-full bg-slate-950 border border-slate-800 rounded-xl px-3.5 py-2.5 text-sm"
              />
            </div>
            <div>
              <label className="block text-xs text-slate-400 mb-1">العملة الأساسية</label>
              <select
                value={newOrgCurr}
                onChange={(e) => setNewOrgCurr(e.target.value)}
                className="w-full bg-slate-950 border border-slate-800 rounded-xl px-3.5 py-2.5 text-sm"
              >
                {currencies.map((c) => (
                  <option key={c.code} value={c.code}>{c.code}</option>
                ))}
              </select>
            </div>
            <button disabled={busy} className="w-full bg-emerald-600 hover:bg-emerald-500 text-white py-2.5 rounded-xl font-semibold text-sm">
              إنشاء الشركة والبدء
            </button>
          </form>
        </section>
      ) : (
        <>
          {/* القائمة الرئيسية (حسب نمط الحساب والمواصفات) */}
          <nav className="sama-main-nav" aria-label={lang === "ar" ? "التنقل الرئيسي" : "Main navigation"}>
            {navItems.map((item) => {
              const active = section === item.id;
              const ItemIcon = NAV_ICONS[item.id];
              return (
                <button
                  key={item.id}
                  type="button"
                  data-nav-id={item.id}
                  onClick={() => setSection(item.id)}
                  aria-current={active ? "page" : undefined}
                  className={`sama-nav-item flex items-center justify-center gap-2 py-2.5 px-3 rounded-xl text-sm font-medium border transition ${
                    active
                      ? "is-active bg-emerald-600/20 border-emerald-500 text-emerald-300"
                      : "bg-slate-900 border-slate-800 text-slate-400 hover:text-slate-200"
                  }`}
                >
                  <span className="sama-nav-icon-tile"><ItemIcon className="sama-nav-icon w-[18px] h-[18px] shrink-0" aria-hidden="true" /></span>
                  <span>{t(`nav.${item.id}`)}</span>
                  {item.status === "soon" && (
                    <span className="text-[10px] bg-slate-800 text-slate-400 px-1.5 py-0.5 rounded">{t("soon.badge")}</span>
                  )}
                </button>
              );
            })}
            {isOwner && (
              <button
                type="button"
                data-nav-id="owner"
                onClick={() => setSection("owner" as NavId)}
                aria-current={(section as string) === "owner" ? "page" : undefined}
                className={`sama-nav-item flex items-center justify-center gap-2 py-2.5 px-3 rounded-xl text-sm font-medium border transition ${
                  (section as string) === "owner" ? "is-active bg-emerald-600/20 border-emerald-500 text-emerald-300" : "bg-slate-900 border-slate-800 text-slate-400 hover:text-slate-200"
                }`}
              >
                <span className="sama-nav-icon-tile sama-nav-icon-tile--crown"><Crown className="sama-nav-icon w-[18px] h-[18px] shrink-0" aria-hidden="true" /></span>
                <span>لوحة المالك</span>
              </button>
            )}
          </nav>

          {role && (
            <p className="text-xs text-slate-400">{t("role.label")}: {t(`role.${role}`)}</p>
          )}

          {/* TAB 1: OVERVIEW */}
          {section === "home" && <RoyalHomeDashboard orgId={activeOrgId} orgName={orgs.find((o) => o.id === activeOrgId)?.name ?? "Sama Business"} baseCurrency={(orgs.find((o) => o.id === activeOrgId) as { base_currency?: string } | undefined)?.base_currency ?? currencies[0]?.code ?? "USD"} currencies={currencies} branchesCount={branches.length} accountsCount={accounts.length} onNavigate={(s) => setSection(s as never)} />}
          {(section === "home" || section === "sales" || section === "inventory") && <VoiceAndThermalSuite orgId={activeOrgId} role={role} branches={branches} currencies={currencies} notify={notify} onReload={() => void loadOrgData(activeOrgId)} />}
          {section === "home" && <SmartAiHub mode="home" orgId={activeOrgId} role={role} branches={branches} accounts={accounts} currencies={currencies} notify={notify} askConfirm={askConfirm} onReload={() => void loadOrgData(activeOrgId)} />}
          
          {section === "home" && (
            <details className="sama-classic-home-details bg-white border border-[#E4EAF2] rounded-2xl p-3.5 my-3">
              <summary className="cursor-pointer list-none flex items-center justify-between text-xs font-bold text-[#152743]">
                <span>تفاصيل المؤشرات لجميع العملات، التنبيهات، وميزان المراجعة السريع</span>
                <span className="text-[#2869DB]">عرض / إخفاء ▾</span>
              </summary>
              <div className="mt-4 space-y-4">

            <div className="space-y-4">
              <h2 className="font-bold">{t("home.title")}</h2>
              <p className="text-xs text-slate-400">{t("home.scope")}</p>

              <div className="grid grid-cols-2 sm:grid-cols-4 gap-3">
                {Object.entries(stmts).flatMap(([cur, st]) => {
                  const d = decimalsOf(cur);
                  return [
                    { k: `rev-${cur}`, label: `${t("kpi.revenue")} (${cur})`, val: formatMinor(st.revenue, d) },
                    { k: `exp-${cur}`, label: `${t("kpi.expense")} (${cur})`, val: formatMinor(st.expense, d) },
                    { k: `net-${cur}`, label: `${t("kpi.net")} (${cur})`, val: formatMinor(st.netIncome, d) },
                    { k: `ast-${cur}`, label: `${t("kpi.assets")} (${cur})`, val: formatMinor(st.assets, d) },
                    { k: `lia-${cur}`, label: `${t("kpi.liabilities")} (${cur})`, val: formatMinor(st.liabilities, d) },
                  ];
                }).concat([...cashBalances.entries()].map(([cur, bal]) => ({
                  k: `cash-${cur}`, label: `${t("kpi.cash")} (${cur})`, val: formatMinor(bal, decimalsOf(cur)),
                }))).map((c) => (
                  <div key={c.k} className="bg-slate-900 border border-slate-800 rounded-2xl p-4">
                    <p className="text-xs text-slate-400">{c.label}</p>
                    <p className="text-lg font-bold mt-1 text-emerald-400 font-mono" dir="ltr">{c.val}</p>
                  </div>
                ))}
              </div>

              <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-2">
                <h3 className="font-bold text-sm flex items-center gap-2"><AlertCircle className="w-4 h-4 text-amber-400" />{t("alerts.title")}</h3>
                {alerts.length === 0 ? (
                  <p className="text-xs text-slate-400">{t("alerts.none")}</p>
                ) : (
                  <ul className="space-y-1.5 text-xs">
                    {alerts.map((al) => (
                      <li key={al.id} className={`px-3 py-2 rounded-lg border ${al.level === "high" ? "bg-rose-950/60 border-rose-500/30 text-rose-300" : al.level === "medium" ? "bg-amber-950/40 border-amber-500/30 text-amber-300" : "bg-slate-950 border-slate-800 text-slate-300"}`}>
                        {t(`alert.${al.key}`, al.params)}
                      </li>
                    ))}
                  </ul>
                )}
              </div>

              <div className="grid grid-cols-2 sm:grid-cols-4 gap-3">
                {[
                  { label: "الفروع", val: branches.length },
                  { label: "الحسابات", val: accounts.length },
                  { label: "الصناديق", val: cashboxes.length },
                  { label: "القيود المرحّلة", val: entries.length },
                ].map((c) => (
                  <div key={c.label} className="bg-slate-900 border border-slate-800 rounded-2xl p-4">
                    <p className="text-xs text-slate-400">{c.label}</p>
                    <p className="text-2xl font-bold mt-1 text-emerald-400">{c.val}</p>
                  </div>
                ))}
              </div>

              <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4">
                <h2 className="font-bold text-sm mb-3">ميزان المراجعة السريع (أرصدة الحسابات)</h2>
                {accounts.length === 0 ? (
                  <p className="text-xs text-slate-400">لا توجد حسابات بعد. انتقل إلى تبويب «الحسابات والصناديق» لإضافتها.</p>
                ) : (
                  <div className="overflow-x-auto">
                    <table className="w-full text-sm">
                      <thead className="text-xs text-slate-400 border-b border-slate-800">
                        <tr>
                          <th className="py-2 text-right">الرمز</th>
                          <th className="py-2 text-right">الحساب</th>
                          <th className="py-2 text-right">النوع</th>
                          <th className="py-2 text-right">الرصيد (مدين − دائن)</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-slate-800/70">
                        {accounts.map((a) => {
                          const map = balancesByAcc.get(a.id);
                          return (
                            <tr key={a.id}>
                              <td className="py-2 font-mono text-xs text-slate-400">{a.code}</td>
                              <td className="py-2 font-medium">{a.name}</td>
                              <td className="py-2 text-xs text-slate-400">{ACC_TYPE_AR[a.type] ?? a.type}</td>
                              <td className="py-2 font-mono text-xs">
                                {!map || map.size === 0
                                  ? "0"
                                  : [...map.entries()].map(([curr, bal]) => (
                                      <span key={curr} className="inline-block ml-2 px-2 py-0.5 rounded bg-slate-800">
                                        {formatMinor(bal, decimalsOf(curr))} {curr}
                                      </span>
                                    ))}
                              </td>
                            </tr>
                          );
                        })}
                      </tbody>
                    </table>
                  </div>
                )}
              </div>
            </div>
          
              </div>
            </details>
          )}

          {/* TAB 2: ACCOUNTS & CASHBOXES */}
          {(section === "branches" || section === "accounting" || section === "cash") && (
            <div className="grid md:grid-cols-2 gap-4">
              {/* Branches */}
              {section === "branches" && <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
                <h2 className="font-bold text-sm">الفروع ({branches.length})</h2>
                <form onSubmit={handleAddBranch} className="flex gap-2">
                  <input
                    required
                    value={newBranchName}
                    onChange={(e) => setNewBranchName(e.target.value)}
                    placeholder="اسم الفرع (مثلاً: الفرع الرئيسي)"
                    className="flex-1 bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm"
                  />
                  <button className="bg-emerald-600 hover:bg-emerald-500 px-3 py-2 rounded-xl text-sm">إضافة</button>
                </form>
                <ul className="space-y-1.5 text-sm">
                  {branches.map((b) => (
                    <li key={b.id} className="bg-slate-950 px-3 py-2 rounded-xl border border-slate-800/80">{b.name}</li>
                  ))}
                </ul>
              </div>}

              {/* Add Account */}
              {section === "accounting" && <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
                <h2 className="font-bold text-sm">إضافة حساب محاسبي جديد</h2>
                <form onSubmit={handleAddAccount} className="space-y-2.5">
                  <div className="grid grid-cols-3 gap-2">
                    <input
                      required
                      value={accCode}
                      onChange={(e) => setAccCode(e.target.value)}
                      placeholder="الرمز (1010)"
                      className="bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm"
                    />
                    <input
                      required
                      value={accName}
                      onChange={(e) => setAccName(e.target.value)}
                      placeholder="اسم الحساب (الصندوق الرئيسي)"
                      className="col-span-2 bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm"
                    />
                  </div>
                  <div className="flex gap-2">
                    <select
                      value={accType}
                      onChange={(e) => setAccType(e.target.value)}
                      className="flex-1 bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm"
                    >
                      {schema.accountTypes.map((t) => (
                        <option key={t} value={t}>{ACC_TYPE_AR[t] ?? t} ({t})</option>
                      ))}
                    </select>
                    <button className="bg-emerald-600 hover:bg-emerald-500 px-4 py-2 rounded-xl text-sm">حفظ</button>
                  </div>
                </form>
              </div>}

              {/* Cashboxes */}
              {section === "cash" && <div className="md:col-span-2 bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
                <h2 className="font-bold text-sm">الصناديق ({cashboxes.length})</h2>
                <form onSubmit={handleAddCashbox} className="grid sm:grid-cols-5 gap-2">
                  <input
                    required
                    value={cbName}
                    onChange={(e) => setCbName(e.target.value)}
                    placeholder="اسم الصندوق"
                    className="bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm"
                  />
                  <select value={cbBranch} onChange={(e) => setCbBranch(e.target.value)} className="bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm">
                    <option value="">اختر الفرع</option>
                    {branches.map((b) => <option key={b.id} value={b.id}>{b.name}</option>)}
                  </select>
                  <select value={cbAccount} onChange={(e) => setCbAccount(e.target.value)} className="bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm">
                    <option value="">حساب الصندوق (أصول)</option>
                    {accounts.map((a) => <option key={a.id} value={a.id}>{a.code} - {a.name}</option>)}
                  </select>
                  <select value={cbCurr} onChange={(e) => setCbCurr(e.target.value)} className="bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm">
                    {currencies.map((c) => <option key={c.code} value={c.code}>{c.code}</option>)}
                  </select>
                  <button className="bg-emerald-600 hover:bg-emerald-500 py-2 rounded-xl text-sm">إضافة صندوق</button>
                </form>
                <form onSubmit={handleCashboxTransfer} className="rounded-2xl border border-slate-700 bg-slate-950/70 p-4 space-y-3">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <div>
                      <h3 className="font-bold text-sm">تحويل داخلي بين الصناديق</h3>
                      <p className="text-[11px] text-slate-400 mt-1">قيد مزدوج بين أصلين: لا يغيّر الإيرادات أو المصروفات أو صافي الربح.</p>
                    </div>
                    <span className="text-[10px] rounded-lg border border-emerald-500/30 bg-emerald-500/10 px-2 py-1 text-emerald-300">بدون أثر على الربح</span>
                  </div>
                  <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-5 gap-2">
                    <select required value={transferSourceId} disabled={Boolean(transferRequestKey)} onChange={(e) => { setTransferSourceId(e.target.value); setTransferTargetId(""); }} className="bg-slate-900 border border-slate-700 rounded-xl px-3 py-2 text-sm">
                      <option value="">من الصندوق المصدر</option>
                      {cashboxes.map((cashbox) => <option key={cashbox.id} value={cashbox.id}>{cashbox.name} · {cashbox.currency}</option>)}
                    </select>
                    <select required value={transferTargetId} disabled={Boolean(transferRequestKey) || !transferSourceId} onChange={(e) => setTransferTargetId(e.target.value)} className="bg-slate-900 border border-slate-700 rounded-xl px-3 py-2 text-sm">
                      <option value="">إلى الصندوق المستلم</option>
                      {cashboxes.filter((cashbox) => {
                        const source = cashboxes.find((item) => item.id === transferSourceId);
                        return source && source.branch_id !== null && cashbox.branch_id !== null && cashbox.id !== source.id && cashbox.branch_id === source.branch_id && cashbox.currency === source.currency;
                      }).map((cashbox) => <option key={cashbox.id} value={cashbox.id}>{cashbox.name}</option>)}
                    </select>
                    <input required value={transferAmount} disabled={Boolean(transferRequestKey)} onChange={(e) => setTransferAmount(e.target.value)} inputMode="decimal" placeholder="مبلغ التحويل" className="bg-slate-900 border border-slate-700 rounded-xl px-3 py-2 text-sm" />
                    <input required type="date" value={transferDate} disabled={Boolean(transferRequestKey)} onChange={(e) => setTransferDate(e.target.value)} className="bg-slate-900 border border-slate-700 rounded-xl px-3 py-2 text-sm" />
                    <input value={transferMemo} disabled={Boolean(transferRequestKey)} onChange={(e) => setTransferMemo(e.target.value)} maxLength={180} placeholder="ملاحظة (اختياري)" className="bg-slate-900 border border-slate-700 rounded-xl px-3 py-2 text-sm" />
                  </div>
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <p className="text-[11px] text-slate-400">التحويل متاح حالياً بين صندوقين في الفرع نفسه وبالعملة نفسها. اختر حسابين نشطين من الأصول.</p>
                    <button disabled={busy || !canPost || !transferSourceId || !transferTargetId} className="bg-blue-600 hover:bg-blue-500 disabled:opacity-40 px-4 py-2 rounded-xl text-sm font-semibold">
                      {busy ? "جارٍ ترحيل التحويل..." : transferRequestKey ? "إعادة المحاولة الآمنة" : "تأكيد التحويل"}
                    </button>
                  </div>
                  {transferRequestKey && <p className="text-[11px] text-amber-300">هناك محاولة تحويل لم يصل تأكيدها. الحقول مقفلة؛ أعد الإرسال بالبيانات نفسها حتى يعيد النظام النتيجة دون إنشاء تحويل مكرر.</p>}
                </form>
                <div className="grid sm:grid-cols-3 gap-2">
                  {cashboxes.map((cb) => (
                    <div key={cb.id} className="bg-slate-950 border border-slate-800 rounded-xl p-3 text-sm">
                      <p className="font-semibold">{cb.name}</p>
                      <p className="text-xs text-slate-400">العملة: {cb.currency}</p>
                    </div>
                  ))}
                </div>
              </div>}
            </div>
          )}

          {/* TAB 3: JOURNAL ENTRIES */}
          {(section === "accounting" || section === "reports") && <CompleteLedgerView orgId={activeOrgId} defaultCurrency={activeOrg?.default_currency ?? activeOrg?.base_currency ?? "USD"} currencies={currencies} />}
          {section === "accounting" && (
            <div className="space-y-4">
              <form onSubmit={handlePostJournal} className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-4">
                <h2 className="font-bold text-sm">ترحيل قيد يومية جديد (قيد مزدوج متوازن)</h2>
                <div className="grid sm:grid-cols-3 gap-2">
                  <select value={jeBranch} onChange={(e) => setJeBranch(e.target.value)} className="bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm">
                    <option value="">اختر الفرع</option>
                    {branches.map((b) => <option key={b.id} value={b.id}>{b.name}</option>)}
                  </select>
                  <input type="date" value={jeDate} onChange={(e) => setJeDate(e.target.value)} className="bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm" />
                  <input value={jeMemo} onChange={(e) => setJeMemo(e.target.value)} placeholder="البيان / الوصف" className="bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm" />
                </div>

                <div className="space-y-2">
                  {jeLines.map((line, i) => (
                    <div key={i} className="grid grid-cols-2 sm:grid-cols-12 gap-2 bg-slate-950 p-2.5 rounded-xl border border-slate-800">
                      <select
                        value={line.account_id}
                        onChange={(e) => setJeLines((ls) => ls.map((x, idx) => idx === i ? { ...x, account_id: e.target.value } : x))}
                        className="col-span-2 sm:col-span-5 bg-slate-900 border border-slate-700 rounded-lg px-2.5 py-2 text-xs"
                      >
                        <option value="">اختر الحساب</option>
                        {accounts.map((a) => <option key={a.id} value={a.id}>{a.code} - {a.name}</option>)}
                      </select>
                      <select
                        value={line.currency}
                        onChange={(e) => setJeLines((ls) => ls.map((x, idx) => idx === i ? { ...x, currency: e.target.value } : x))}
                        className="sm:col-span-2 bg-slate-900 border border-slate-700 rounded-lg px-2 py-2 text-xs"
                      >
                        {currencies.map((c) => <option key={c.code} value={c.code}>{c.code}</option>)}
                      </select>
                      <input
                        placeholder="مدين"
                        value={line.debit}
                        onChange={(e) => setJeLines((ls) => ls.map((x, idx) => idx === i ? { ...x, debit: e.target.value, credit: "" } : x))}
                        className="sm:col-span-2 bg-slate-900 border border-slate-700 rounded-lg px-2.5 py-2 text-xs"
                      />
                      <input
                        placeholder="دائن"
                        value={line.credit}
                        onChange={(e) => setJeLines((ls) => ls.map((x, idx) => idx === i ? { ...x, credit: e.target.value, debit: "" } : x))}
                        className="sm:col-span-2 bg-slate-900 border border-slate-700 rounded-lg px-2.5 py-2 text-xs"
                      />
                      <button
                        type="button"
                        disabled={jeLines.length <= 2}
                        onClick={() => setJeLines((ls) => ls.filter((_, idx) => idx !== i))}
                        className="col-span-2 sm:col-span-1 text-rose-400 disabled:opacity-30 text-xs"
                      >
                        حذف
                      </button>
                    </div>
                  ))}
                </div>

                <div className="flex flex-wrap justify-between gap-2">
                  <button
                    type="button"
                    onClick={() => setJeLines((ls) => [...ls, { account_id: "", currency: activeOrg?.base_currency ?? "USD", debit: "", credit: "" }])}
                    className="flex items-center gap-1 px-3 py-2 bg-slate-800 hover:bg-slate-700 rounded-xl text-xs"
                  >
                    <Plus className="w-4 h-4" /> سطر إضافي
                  </button>
                  <button disabled={busy || !canPost} className="bg-emerald-600 hover:bg-emerald-500 disabled:opacity-40 px-5 py-2 rounded-xl text-sm font-semibold">
                    ترحيل القيد الآن
                  </button>
                </div>
              </form>

              <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
                <h2 className="font-bold text-sm">سجل القيود المرحّلة ({entries.length})</h2>
                {entries.length === 0 ? (
                  <p className="text-xs text-slate-400">لم تُسجّل أي قيود بعد.</p>
                ) : (
                  <div className="space-y-3">
                    {entries.map((en) => {
                      const enLines = lines.filter((l) => l.entry_id === en.id);
                      const isReversed = reversedIds.has(en.id) || Boolean(en.reverses_entry_id);
                      return (
                        <div key={en.id} className="bg-slate-950 border border-slate-800 rounded-xl p-3 space-y-2">
                          <div className="flex flex-wrap items-center justify-between gap-2">
                            <div>
                              <span className="text-xs font-mono text-emerald-400 ml-2">{en.entry_date}</span>
                              <span className="text-sm font-semibold">{en.memo || "قيد يومية"}</span>
                              {en.reverses_entry_id && (
                                <span className="mr-2 text-[11px] bg-amber-500/20 text-amber-300 px-2 py-0.5 rounded">قيد عكسي</span>
                              )}
                            </div>
                            {!isReversed && canReverse && (
                              <button
                                onClick={() => handleReverse(en.id)}
                                disabled={busy}
                                className="flex items-center gap-1 text-xs px-2.5 py-1.5 bg-amber-600/20 hover:bg-amber-600/30 text-amber-300 rounded-lg"
                              >
                                <RotateCcw className="w-3.5 h-3.5" /> عكس القيد
                              </button>
                            )}
                          </div>
                          <div className="text-xs text-slate-300 space-y-1">
                            {enLines.map((l) => {
                              const acc = accounts.find((a) => a.id === l.account_id);
                              const dec = decimalsOf(l.currency);
                              return (
                                <div key={l.id} className="flex justify-between border-t border-slate-800/60 pt-1">
                                  <span>{acc ? `${acc.code} - ${acc.name}` : l.account_id}</span>
                                  <span className="font-mono">
                                    {BigInt(String(l.debit ?? "0")) > 0n
                                      ? `مدين ${formatMinor(l.debit, dec)} ${l.currency}`
                                      : `دائن ${formatMinor(l.credit, dec)} ${l.currency}`}
                                  </span>
                                </div>
                              );
                            })}
                          </div>
                        </div>
                      );
                    })}
                  </div>
                )}
              </div>
            </div>
          )}

          {/* TAB 4: CONTROLS & AUDIT */}
          {section === "settings" && (
            <div className="grid md:grid-cols-2 gap-4">
              <form onSubmit={handleCloseBooks} className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
                <h2 className="font-bold text-sm flex items-center gap-2"><Lock className="w-4 h-4 text-amber-400" /> إقفال الفترة المحاسبية</h2>
                <p className="text-xs text-slate-400">يمنع ترحيل أو عكس أي قيد بتاريخ يساوي أو يسبق تاريخ الإقفال.</p>
                <div className="flex gap-2">
                  <input type="date" value={closeDate} onChange={(e) => setCloseDate(e.target.value)} className="flex-1 bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm" />
                  <button disabled={!canClose} className="bg-amber-600 hover:bg-amber-500 disabled:opacity-40 px-4 py-2 rounded-xl text-sm font-semibold">إقفال</button>
                </div>
              </form>

              <form onSubmit={handleRedeem} className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
                <h2 className="font-bold text-sm">تفعيل اشتراك عبر رمز التفعيل</h2>
                <div className="flex gap-2">
                  <input
                    value={actCode}
                    onChange={(e) => setActCode(e.target.value)}
                    placeholder="أدخل رمز التفعيل"
                    className="flex-1 bg-slate-950 border border-slate-800 rounded-xl px-3 py-2 text-sm"
                  />
                  <button disabled={!canRedeem} className="bg-emerald-600 hover:bg-emerald-500 disabled:opacity-40 px-4 py-2 rounded-xl text-sm font-semibold">تفعيل</button>
                </div>
              </form>

              <div className="md:col-span-2 bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-2">
                <h2 className="font-bold text-sm">سجل التدقيق الأخير ({audits.length})</h2>
                {audits.length === 0 ? (
                  <p className="text-xs text-slate-400">لا توجد سجلات تدقيق بعد.</p>
                ) : (
                  <div className="space-y-1.5 text-xs">
                    {audits.map((au) => (
                      <div key={au.id} className="flex justify-between bg-slate-950 px-3 py-2 rounded-lg border border-slate-800">
                        <span>{au.entity} — <strong className="text-emerald-400">{au.action}</strong></span>
                        <span className="text-slate-400 font-mono">{new Date(au.at).toLocaleString("ar")}</span>
                      </div>
                    ))}
                  </div>
                )}
              </div>
            </div>
          )}

          {/* التقارير المالية: ميزان المراجعة وقائمة الدخل والميزانية (لكل عملة على حدة) */}
          {section === "reports" && <ActionMetricsPanel orgId={activeOrgId} currencies={currencies} branchesCount={branches.length} accountsCount={accounts.length} />}
          {section === "reports" && (
            <div className="space-y-4">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <h2 className="font-bold">{t("reports.title")}</h2>
                <div className="flex gap-2 print:hidden">
                  <button onClick={exportTrialCsv} className="flex items-center gap-1.5 px-3 py-2 bg-slate-800 hover:bg-slate-700 rounded-xl text-xs"><Download className="w-4 h-4" />{t("reports.exportCsv")}</button>
                  <button onClick={() => window.print()} className="flex items-center gap-1.5 px-3 py-2 bg-slate-800 hover:bg-slate-700 rounded-xl text-xs"><Printer className="w-4 h-4" />{t("reports.print")}</button>
                </div>
              </div>
              <p className="text-xs text-slate-400">{t("reports.source")} — {t("reports.asOf")} {todayISO()}</p>

              {trial.rows.length === 0 ? (
                <p className="text-xs text-slate-400">{t("reports.empty")}</p>
              ) : (
                <>
                  <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 overflow-x-auto">
                    <h3 className="font-bold text-sm mb-3">{t("reports.trial")}</h3>
                    <table className="w-full text-sm">
                      <thead className="text-xs text-slate-400 border-b border-slate-800">
                        <tr>
                          <th className="py-2 text-start">{t("reports.code")}</th>
                          <th className="py-2 text-start">{t("reports.account")}</th>
                          <th className="py-2 text-start">{t("reports.currency")}</th>
                          <th className="py-2 text-end">{t("reports.debit")}</th>
                          <th className="py-2 text-end">{t("reports.credit")}</th>
                          <th className="py-2 text-end">{t("reports.balanceCol")}</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-slate-800/70 font-mono text-xs">
                        {trial.rows.map((r) => {
                          const d = decimalsOf(r.currency);
                          return (
                            <tr key={`${r.accountId}-${r.currency}`}>
                              <td className="py-2 text-slate-400">{r.code}</td>
                              <td className="py-2 font-sans">{r.name}</td>
                              <td className="py-2">{r.currency}</td>
                              <td className="py-2 text-end" dir="ltr">{formatMinor(r.debit, d)}</td>
                              <td className="py-2 text-end" dir="ltr">{formatMinor(r.credit, d)}</td>
                              <td className="py-2 text-end" dir="ltr">{formatMinor(r.balance, d)}</td>
                            </tr>
                          );
                        })}
                      </tbody>
                      <tfoot className="text-xs border-t border-slate-700">
                        {Object.entries(trial.totals).map(([cur, tot]) => {
                          const d = decimalsOf(cur);
                          return (
                            <tr key={cur}>
                              <td colSpan={3} className="py-2 font-semibold">{t("reports.total")} {cur} — <span className={tot.balanced ? "text-emerald-400" : "text-rose-400"}>{tot.balanced ? t("reports.balanced") : t("reports.notBalanced")}</span></td>
                              <td className="py-2 text-end font-mono" dir="ltr">{formatMinor(tot.debit, d)}</td>
                              <td className="py-2 text-end font-mono" dir="ltr">{formatMinor(tot.credit, d)}</td>
                              <td />
                            </tr>
                          );
                        })}
                      </tfoot>
                    </table>
                  </div>

                  <div className="grid md:grid-cols-2 gap-4">
                    {Object.entries(stmts).map(([cur, st]) => {
                      const d = decimalsOf(cur);
                      const row = (label: string, v: bigint, strong = false) => (
                        <div className={`flex justify-between py-1 ${strong ? "font-bold border-t border-slate-700 mt-1 pt-2" : ""}`}>
                          <span>{label}</span><span className="font-mono" dir="ltr">{formatMinor(v, d)}</span>
                        </div>
                      );
                      return (
                        <div key={cur} className="contents">
                          <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 text-sm">
                            <h3 className="font-bold text-sm mb-2">{t("reports.income")} ({cur})</h3>
                            {row(t("reports.revenue"), st.revenue)}
                            {row(t("reports.expense"), st.expense)}
                            {row(t("reports.netIncome"), st.netIncome, true)}
                          </div>
                          <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 text-sm">
                            <h3 className="font-bold text-sm mb-2">{t("reports.balance")} ({cur})</h3>
                            {row(t("reports.assets"), st.assets, true)}
                            {row(t("reports.liabilities"), st.liabilities)}
                            {row(t("reports.equity"), st.equity)}
                            {row(t("reports.currentEarnings"), st.netIncome)}
                            {row(t("reports.liabEquity"), st.liabilities + st.equity + st.netIncome, true)}
                            <p className={`text-xs mt-2 ${st.imbalance === BigInt(0) ? "text-emerald-400" : "text-rose-400"}`}>{t("reports.check")}: {formatMinor(st.imbalance, d)}</p>
                          </div>
                        </div>
                      );
                    })}
                  </div>
                </>
              )}
            </div>
          )}

          {section === "ai" && <SmartAiHub mode="ai" orgId={activeOrgId} role={role} branches={branches} accounts={accounts} currencies={currencies} notify={notify} askConfirm={askConfirm} onReload={() => void loadOrgData(activeOrgId)} />}
          {section === "contacts" && <DebtsProPanel orgId={activeOrgId} role={role} branches={branches} currencies={currencies} notify={notify} askConfirm={askConfirm} onReload={() => void loadOrgData(activeOrgId)} />}
          {section === "inventory" && <InventoryView orgId={activeOrgId} role={role} branches={branches} currencies={currencies} defaultCurrency={activeOrg?.default_currency ?? activeOrg?.base_currency ?? "USD"} notify={notify} />}
          {(section === "sales" || section === "purchases") && <InvoicesView kind={section === "purchases" ? "purchase" : "sales"} orgId={activeOrgId} userId={user.id} role={role} branches={branches} accounts={accounts} cashboxes={cashboxes} currencies={currencies} defaultCurrency={activeOrg?.default_currency ?? activeOrg?.base_currency ?? "USD"} notify={notify} askConfirm={askConfirm} onPosted={() => void loadOrgData(activeOrgId)} />}
          {/* وحدات مخططة ولم تُبنَ بعد: لا تُعرض كمكتملة */}
          {navItems.find((n) => n.id === section)?.status === "soon" && (
            <div className="bg-slate-900 border border-slate-800 rounded-2xl p-5 space-y-3">
              <h2 className="font-bold">{t(`nav.${section}`)} <span className="text-[10px] bg-slate-800 text-slate-400 px-1.5 py-0.5 rounded">{t("soon.badge")}</span></h2>
              <p className="text-sm text-amber-300">{t("soon.title")}</p>
              <p className="text-xs text-slate-400">{t("soon.note")}</p>
              <ul className="list-disc ps-5 space-y-1 text-sm text-slate-300">
                {t(`soon.${section}`).split("|").map((x) => <li key={x}>{x}</li>)}
              </ul>
            </div>
          )}

          {/* لوحة مالك المنصة: لا تُعرض إلا إن أكّدت قاعدة البيانات أنك المالك */}
          {isOwner && (section as string) === "owner" && (
            <div className="space-y-4">
              <h2 className="font-bold">لوحة المالك</h2>
              <p className="text-xs text-slate-400">أعداد فقط، بلا أي مبالغ مالية للشركات.</p>
              <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 overflow-x-auto">
                <table className="w-full text-sm">
                  <thead className="text-xs text-slate-400 border-b border-slate-800">
                    <tr>
                      <th className="py-2 text-start">الشركة</th><th className="py-2 text-start">الباقة</th>
                      <th className="py-2 text-start">ينتهي</th><th className="py-2 text-end">الأعضاء</th><th className="py-2 text-end">القيود</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-slate-800/70 text-xs">
                    {ownerRows.map((r) => (
                      <tr key={String(r.org_id)}>
                        <td className="py-2">{r.org_name}</td>
                        <td className="py-2">{r.plan_code ?? "-"}</td>
                        <td className="py-2" dir="ltr">{r.period_end ? String(r.period_end).slice(0, 10) : "-"}</td>
                        <td className="py-2 text-end">{r.members}</td>
                        <td className="py-2 text-end">{r.entries}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
                {ownerRows.length === 0 && <p className="text-xs text-slate-400 py-2">لا توجد شركات بعد.</p>}
              </div>
              <div className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
                <h3 className="font-bold text-sm">إصدار كود تفعيل</h3>
                <div className="flex flex-wrap gap-2">
                  <select value={codePlan} onChange={(e) => setCodePlan(e.target.value)} className="px-3 py-2 text-sm border">
                    <option value="free">free</option><option value="shop">shop</option><option value="mall">mall</option>
                  </select>
                  <input value={codeMonths} onChange={(e) => setCodeMonths(e.target.value)} inputMode="numeric" className="w-24 px-3 py-2 text-sm border" aria-label="الأشهر" />
                  <button onClick={issueCode} className="bg-emerald-600 px-4 py-2 rounded-xl text-sm font-semibold">إصدار</button>
                </div>
                {issuedCode && (
                  <p className="text-sm">الكود (يظهر مرة واحدة، انسخه الآن): <span className="font-mono text-emerald-400" dir="ltr">{issuedCode}</span></p>
                )}
              </div>
            </div>
          )}

          {/* فحص شامل للنظام: يعتمد على البيانات المحمّلة فقط (قراءة، لا يغيّر شيئاً) */}
          {section === "settings" && (
            <div className="space-y-4">
              <section className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-3">
                <div className="flex flex-wrap items-start justify-between gap-3">
                  <div>
                    <h3 className="font-bold text-sm">إعدادات العملات الدولية</h3>
                    <p className="text-xs text-slate-500 mt-1">اختر العملات التي تستخدمها المنشأة، وحدد العملة الافتراضية للمعاملات الجديدة.</p>
                  </div>
                  <span className="text-xs rounded-full bg-blue-50 text-blue-700 border border-blue-100 px-3 py-1">Base: {activeOrg?.base_currency ?? "—"}</span>
                </div>
                <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-3 gap-2 max-h-[420px] overflow-y-auto">
                  {currencyCatalog.map((cc) => {
                    const checked = enabledCurrencyCodes.includes(cc.code);
                    const base = cc.code === activeOrg?.base_currency;
                    return (
                      <label key={cc.code} className="flex items-center gap-3 rounded-xl border border-slate-200 p-3 bg-white hover:bg-slate-50">
                        <input type="checkbox" checked={checked || base} disabled={organizationCurrencySchemaMissing || base || (cc.is_active === false && !checked)} onChange={(e) => toggleOrganizationCurrency(cc.code, e.target.checked)} className="w-4 h-4" />
                        <span className="min-w-0 flex-1">
                          <span className="block font-semibold text-sm">{cc.display_name ?? cc.code}</span>
                          <span className="block text-xs text-slate-500" dir="ltr">{cc.code} · {cc.symbol ?? cc.code} · {cc.decimals} decimals</span>
                        </span>
                        {base ? <span className="text-[10px] font-bold text-blue-700">الأساسية</span> : cc.is_active === false ? <span className="text-[10px] font-bold text-amber-700">تاريخية</span> : null}
                      </label>
                    );
                  })}
                </div>
                <div className="grid grid-cols-1 sm:grid-cols-3 gap-2">
                  <label className="sm:col-span-2 text-xs space-y-1">
                    <span className="block font-semibold text-slate-600">العملة الافتراضية للمعاملات الجديدة</span>
                    <select value={currencyDefault} disabled={organizationCurrencySchemaMissing} onChange={(e) => setCurrencyDefault(e.target.value)} className="w-full px-3 py-2 border rounded-xl">
                      {currencyCatalog.filter((cc) => enabledCurrencyCodes.includes(cc.code) || cc.code === activeOrg?.base_currency).map((cc) => (
                        <option key={cc.code} value={cc.code}>{cc.code} — {cc.display_name ?? cc.code}</option>
                      ))}
                    </select>
                  </label>
                  <button disabled={savingCurrencies || organizationCurrencySchemaMissing} onClick={() => void handleSaveCurrencySettings()} className="self-end bg-blue-600 text-white rounded-xl px-4 py-2 text-sm font-bold disabled:opacity-50">
                    {savingCurrencies ? "جارٍ الحفظ..." : "حفظ إعدادات العملات"}
                  </button>
                </div>
                <p className="text-xs text-amber-700 bg-amber-50 border border-amber-100 rounded-xl p-3">
                  ملاحظة محاسبية: العملة الأساسية لا تتغير هنا. هذه الإعدادات تحدد العملات المسموح بها والعملة الافتراضية فقط؛ لا تنفذ تحويلاً تلقائياً ولا تعيد تفسير الأرصدة التاريخية.
                </p>
              </section>
              <section className="bg-slate-900 border border-slate-800 rounded-2xl p-4 space-y-2">
                <h3 className="font-bold text-sm">فحص شامل للعمليات</h3>
              {[
                { ok: Object.values(trial.totals).every((x) => x.balanced), label: "ميزان المراجعة متوازن لكل عملة" },
                { ok: trial.orphanAccounts.length === 0, label: "كل الحركات على حسابات معروفة" },
                { ok: !truncated, label: "الأرصدة كاملة (غير مقتطعة)" },
                { ok: branches.length > 0, label: "يوجد فرع واحد على الأقل" },
                { ok: accounts.length > 0, label: "دليل الحسابات غير فارغ" },
                { ok: cashboxes.length > 0, label: "يوجد صندوق واحد على الأقل" },
              ].map((c) => (
                <p key={c.label} className={`text-xs flex items-center gap-2 ${c.ok ? "text-emerald-400" : "text-rose-400"}`}>
                  <span aria-hidden>{c.ok ? "✓" : "✗"}</span>{c.label}
                </p>
              ))}
              </section>
            </div>
          )}

          {confirmReq && (
            <div role="dialog" aria-modal="true" className="fixed inset-0 z-50 flex items-center justify-center p-4 bg-black/70">
              <div className="bg-slate-900 border border-slate-700 rounded-2xl p-5 max-w-sm w-full space-y-4">
                <h3 className="font-bold">{confirmReq.title}</h3>
                <p className="text-sm text-slate-300">{confirmReq.msg}</p>
                <div className="flex gap-2 justify-end">
                  <button onClick={() => setConfirmReq(null)} className="bg-slate-800 px-4 py-2 rounded-xl text-sm">إلغاء</button>
                  <button
                    onClick={() => { const run = confirmReq.run; setConfirmReq(null); run(); }}
                    className="bg-emerald-600 px-4 py-2 rounded-xl text-sm font-semibold"
                  >
                    تأكيد
                  </button>
                </div>
              </div>
            </div>
          )}
        </>
      )}
    </div>
  );
}

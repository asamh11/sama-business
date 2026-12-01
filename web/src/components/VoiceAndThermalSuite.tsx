"use client";
import { type ChangeEvent, type FormEvent, useCallback, useEffect, useRef, useState } from "react";
import {
  Camera, CheckCircle2, Loader2, Mic, MicOff, Package, Plus,
  ScanLine, ShoppingCart, Sparkles, Trash2, Upload, Volume2, VolumeX, X
} from "lucide-react";
import { supabase } from "@/lib/supabase";
import { invokeAiCommand, invokeAiOcr, type AiCommandResult, type AiOcrResult } from "@/lib/aiBrain";
import { formatMinor, parseMinor } from "@/lib/money";
import { resolveBranchSelection } from "@/lib/branch-selection";
import { computeInvoice } from "@/lib/invoice";
import {
  cashboxesForBranch,
  cashboxesForBranchCurrency,
  resolveCashboxSelection,
} from "@/lib/cashbox-selection";

type Branch = { id: string; name: string };
type Currency = { code: string; decimals: number };
type Cashbox = { id: string; branch_id: string | null; name: string; currency: string; account_id: string };
type SaleContact = { id: string; name: string; kind: string; currency: string };
type ProductRow = {
  id: string; sku: string; name: string; unit: string; currency: string;
  price_minor: string; cost_minor: string; tax_bp: number; track_stock: boolean;
};
type CartItem = {
  product_id: string; sku: string; name: string; currency: string;
  unit_minor: bigint; qty: number;
};
type PanelMode = "none" | "invoice_ocr" | "barcode_in" | "barcode_sale";
type Props = {
  orgId: string; role: string | null; branches: Branch[]; currencies: Currency[]; cashboxes: Cashbox[];
  notify: (type: "ok" | "err", text: string) => void;
  onReload: () => void;
};
type SpeechRecEvent = { results: ArrayLike<ArrayLike<{ transcript: string }>> };
type SpeechRecLike = {
  lang: string; interimResults: boolean; maxAlternatives: number;
  onresult: ((e: SpeechRecEvent) => void) | null;
  onerror: (() => void) | null;
  onend: (() => void) | null;
  start: () => void; stop: () => void;
};

const ZERO = BigInt(0);
const todayISO = () => {
  const d = new Date();
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
};
const fmtQty = (q: string) => formatMinor(q, 3).replace(/\.0+$/, "").replace(/(\.\d*?[1-9])0+$/, "$1");

function playBeep() {
  try {
    const AudioCtx = window.AudioContext || (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
    if (!AudioCtx) return;
    const ctx = new AudioCtx();
    const osc = ctx.createOscillator();
    const gain = ctx.createGain();
    osc.type = "sine";
    osc.frequency.value = 1100;
    gain.gain.value = 0.08;
    osc.connect(gain);
    gain.connect(ctx.destination);
    osc.start();
    osc.stop(ctx.currentTime + 0.09);
  } catch {}
}

export function VoiceAndThermalSuite({ orgId, role, branches, currencies, cashboxes, notify, onReload }: Props) {
  const notifyRef = useRef(notify);
  notifyRef.current = notify;
  const [voiceMode, setVoiceMode] = useState(false);
  const [listening, setListening] = useState(false);
  const [aiBusy, setAiBusy] = useState(false);
  const [transcript, setTranscript] = useState("");
  const [pendingCmd, setPendingCmd] = useState<AiCommandResult | null>(null);
  const [pendingOcr, setPendingOcr] = useState<AiOcrResult | null>(null);
  const [selectedBranchId, setSelectedBranchId] = useState("");

  const [panel, setPanel] = useState<PanelMode>("none");
  const [camActive, setCamActive] = useState(false);
  const [camHint, setCamHint] = useState("");

  // بيانات الأصناف والمخزون للبحث السريع بالباركود
  const [products, setProducts] = useState<ProductRow[]>([]);
  const [stockMap, setStockMap] = useState<Record<string, string>>({});

  // حالة إدخال المخزون بالباركود
  const [inCode, setInCode] = useState("");
  const [inMatched, setInMatched] = useState<ProductRow | null>(null);
  const [inName, setInName] = useState("");
  const [inCurr, setInCurr] = useState(currencies[0]?.code ?? "USD");
  const [inCost, setInCost] = useState("");
  const [inPrice, setInPrice] = useState("");
  const [inQty, setInQty] = useState("1");

  // حالة البيع السريع بالباركود
  const [saleCode, setSaleCode] = useState("");
  const [saleCart, setSaleCart] = useState<CartItem[]>([]);
  const [saleContactId, setSaleContactId] = useState("");
  const [saleContacts, setSaleContacts] = useState<SaleContact[]>([]);
  const [saleCashboxId, setSaleCashboxId] = useState("");
  const [salePayMode, setSalePayMode] = useState<"cash" | "credit">("cash");

  const recRef = useRef<SpeechRecLike | null>(null);
  const videoRef = useRef<HTMLVideoElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const streamRef = useRef<MediaStream | null>(null);
  const rafRef = useRef<number>(0);
  const panelRef = useRef<PanelMode>(panel);
  panelRef.current = panel;
  const lastScanRef = useRef<{ code: string; at: number }>({ code: "", at: 0 });
  const productsRef = useRef<ProductRow[]>(products);
  productsRef.current = products;
  const loadRequestRef = useRef(0);

  const canOperate = role ? ["owner", "admin", "accountant", "cashier"].includes(role) : false;
  const decOf = useCallback((c: string) => currencies.find((x) => x.code === c)?.decimals ?? 2, [currencies]);
  const pickCurr = useCallback((c?: string) => (c && currencies.some((x) => x.code === c.toUpperCase()) ? c.toUpperCase() : (currencies[0]?.code ?? "USD")), [currencies]);
  const cartCurr = saleCart[0]?.currency ?? (currencies[0]?.code ?? "USD");
  const saleCashboxOptions = cashboxesForBranchCurrency(cashboxes, selectedBranchId, cartCurr);
  const saleCashboxOptionsForBranch = cashboxesForBranch(cashboxes, selectedBranchId);
  const resolvedSaleCashboxId = resolveCashboxSelection(cashboxes, selectedBranchId, cartCurr, saleCashboxId);

  useEffect(() => {
    let active = true;
    void (async () => {
      const { data, error } = await supabase.from("v_contacts_safe")
        .select("id,name,kind,currency")
        .eq("org_id", orgId)
        .eq("is_active", true);
      if (!active) return;
      if (error) {
        notifyRef.current("err", `تعذر تحميل العملاء للبيع السريع: ${error.message}`);
        setSaleContacts([]);
        return;
      }
      setSaleContacts((data as SaleContact[]) ?? []);
    })();
    return () => { active = false; };
  }, [orgId]);

  useEffect(() => {
    try { setVoiceMode(window.localStorage.getItem("sama_voice_mode") === "1"); } catch {}
  }, []);

  useEffect(() => {
    setSelectedBranchId((current) => resolveBranchSelection(current, branches));
  }, [branches]);

  useEffect(() => {
    if (currencies[0] && !currencies.some((c) => c.code === inCurr)) setInCurr(currencies[0].code);
  }, [currencies, inCurr]);

  const loadProducts = useCallback(async () => {
    if (!orgId) return;
    const requestId = ++loadRequestRef.current;
    const pRes = await supabase.from("v_products_safe")
      .select("id,sku,name,unit,currency,price_minor,cost_minor,tax_bp,track_stock")
      .eq("org_id", orgId);
    if (requestId !== loadRequestRef.current) return;
    if (pRes.error) notifyRef.current("err", `تعذر تحميل المنتجات: ${pRes.error.message}`);
    setProducts((pRes.data as ProductRow[]) ?? []);

    if (!selectedBranchId) {
      setStockMap({});
      return;
    }

    const sRes = await supabase.from("v_stock_on_hand_by_branch")
      .select("product_id,qty_milli")
      .eq("org_id", orgId)
      .eq("branch_id", selectedBranchId);
    if (requestId !== loadRequestRef.current) return;
    if (sRes.error) notifyRef.current("err", `تعذر تحميل مخزون الفرع: ${sRes.error.message}`);
    const sm: Record<string, string> = {};
    for (const row of (sRes.data as Array<{ product_id: string; qty_milli: string }> | null) ?? []) {
      sm[row.product_id] = row.qty_milli;
    }
    setStockMap(sm);
  }, [orgId, selectedBranchId]);

  useEffect(() => {
    void loadProducts();
    return () => { loadRequestRef.current += 1; };
  }, [loadProducts]);

  const speakAr = useCallback((text: string) => {
    if (!voiceMode || typeof window === "undefined" || !("speechSynthesis" in window)) return;
    try {
      window.speechSynthesis.cancel();
      const u = new SpeechSynthesisUtterance(text);
      u.lang = "ar-SA";
      u.rate = 1.02;
      window.speechSynthesis.speak(u);
    } catch {}
  }, [voiceMode]);

  function toggleVoiceMode() {
    const next = !voiceMode;
    setVoiceMode(next);
    try { window.localStorage.setItem("sama_voice_mode", next ? "1" : "0"); } catch {}
    notify("ok", next ? "تم تفعيل الوضع الصوتي المرتبط بـ Gemini AI" : "تم إيقاف الوضع الصوتي");
  }

  const stopCamera = useCallback(() => {
    window.cancelAnimationFrame(rafRef.current);
    streamRef.current?.getTracks().forEach((t) => t.stop());
    streamRef.current = null;
    setCamActive(false);
  }, []);

  useEffect(() => () => stopCamera(), [stopCamera]);

  const handleBarcodeForStockIn = useCallback((rawCode: string) => {
    const code = rawCode.trim().toUpperCase();
    if (!code) return;
    setInCode(code);
    const found = productsRef.current.find((p) => p.sku.trim().toUpperCase() === code) ?? null;
    setInMatched(found);
    if (found) {
      setInName(found.name);
      setInCurr(found.currency);
      setInCost(formatMinor(found.cost_minor, decOf(found.currency)).replace(/,/g, ""));
      setInPrice(formatMinor(found.price_minor, decOf(found.currency)).replace(/,/g, ""));
      notify("ok", `تم التعرّف على الصنف: ${found.name} — أدخل الكمية واضغط إدخال للمخزون`);
    } else {
      setInName("");
      setInCost("");
      setInPrice("");
      notify("ok", `باركود جديد (${code}) — أدخل اسم الصنف والسعر والكمية لتسجيله وإدخاله للمخزون`);
    }
  }, [decOf, notify]);

  const handleBarcodeForSale = useCallback((rawCode: string) => {
    const code = rawCode.trim().toUpperCase();
    if (!code) return;
    const found = productsRef.current.find((p) => p.sku.trim().toUpperCase() === code);
    if (!found) {
      notify("err", `الباركود (${code}) غير مسجّل بالمخزون — أضفه أولاً من «إدخال للمخزون بالباركود»`);
      return;
    }
    setSaleCart((prev) => {
      if (prev.length > 0 && prev[0].currency !== found.currency) {
        notify("err", `عملة الصنف (${found.currency}) تختلف عن عملة السلة (${prev[0].currency})`);
        return prev;
      }
      const ex = prev.find((i) => i.product_id === found.id);
      if (ex) {
        return prev.map((i) => i.product_id === found.id ? { ...i, qty: i.qty + 1 } : i);
      }
      return [...prev, {
        product_id: found.id, sku: found.sku, name: found.name,
        currency: found.currency, unit_minor: BigInt(found.price_minor), qty: 1,
      }];
    });
    notify("ok", `أُضيف للسلة: ${found.name} ✓`);
    speakAr(`تمت إضافة ${found.name}`);
  }, [notify, speakAr]);

  const startLiveCamera = useCallback(async (targetMode: PanelMode) => {
    stopCamera();
    if (!navigator.mediaDevices?.getUserMedia) {
      setCamHint("الكاميرا المباشرة غير مدعومة — استخدم الإدخال اليدوي أو رفع صورة الفاتورة.");
      return;
    }
    setCamHint("");
    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        video: { facingMode: "environment", width: { ideal: 1280 }, height: { ideal: 720 } },
        audio: false,
      });
      streamRef.current = stream;
      setCamActive(true);
      await new Promise((r) => window.setTimeout(r, 60));
      if (videoRef.current) {
        videoRef.current.srcObject = stream;
        await videoRef.current.play();
      }

      type DetectorLike = { detect: (src: HTMLVideoElement) => Promise<Array<{ rawValue: string }>> };
      const bw = window as unknown as { BarcodeDetector?: { new (opts?: { formats?: string[] }): DetectorLike; getSupportedFormats?: () => Promise<string[]> } };
      let detector: DetectorLike | null = null;
      if (targetMode !== "invoice_ocr" && bw.BarcodeDetector) {
        try {
          const supported = bw.BarcodeDetector.getSupportedFormats ? await bw.BarcodeDetector.getSupportedFormats() : [];
          const wanted = ["ean_13", "ean_8", "code_128", "code_39", "upc_a", "upc_e", "qr_code"].filter((f) => !supported.length || supported.includes(f));
          detector = new bw.BarcodeDetector(wanted.length ? { formats: wanted } : undefined);
        } catch {
          detector = new bw.BarcodeDetector();
        }
      } else if (targetMode !== "invoice_ocr") {
        setCamHint("هذا المتصفح لا يدعم قراءة الباركود التلقائية بالكاميرا — استخدم متصفح Chrome أو اكتب/امسح بقارئ USB في الحقل أدناه.");
      }

      let frame = 0;
      const loop = () => {
        const video = videoRef.current;
        if (!video || !streamRef.current) return;
        if (detector && panelRef.current !== "invoice_ocr" && video.readyState >= 2 && frame % 12 === 0) {
          void detector.detect(video).then((codes) => {
            const val = codes[0]?.rawValue?.trim();
            if (!val) return;
            const now = Date.now();
            if (lastScanRef.current.code === val && now - lastScanRef.current.at < 1800) return;
            lastScanRef.current = { code: val, at: now };
            playBeep();
            if (panelRef.current === "barcode_in") handleBarcodeForStockIn(val);
            if (panelRef.current === "barcode_sale") handleBarcodeForSale(val);
          }).catch(() => {});
        }
        frame++;
        rafRef.current = window.requestAnimationFrame(loop);
      };
      rafRef.current = window.requestAnimationFrame(loop);
    } catch {
      stopCamera();
      notify("err", "تعذر فتح الكاميرا — تأكد من منح إذن الكاميرا وفتح الرابط عبر HTTPS");
    }
  }, [stopCamera, handleBarcodeForStockIn, handleBarcodeForSale, notify]);

  function openPanelMode(next: PanelMode) {
    if (panel === next) {
      stopCamera();
      setPanel("none");
      return;
    }
    setPanel(next);
    void loadProducts();
    void startLiveCamera(next);
  }
  async function analyzeBase64Receipt(b64: string, mime: string) {
    setAiBusy(true);
    setPendingOcr(null);
    try {
      const res = await invokeAiOcr(orgId, b64, mime);
      setAiBusy(false);
      setPendingOcr(res.result);
      notify("ok", `قرأ Gemini الفاتورة بدقة (${res.result.confidence}) ✓`);
      speakAr(`تمت قراءة الفاتورة بقيمة ${res.result.total_amount} ${res.result.currency}`);
    } catch (ex) {
      setAiBusy(false);
      notify("err", `تعذر قراءة الفاتورة: ${ex instanceof Error ? ex.message : "خطأ"}`);
    }
  }

  function handleFileUpload(e: ChangeEvent<HTMLInputElement>) {
    const file = e.target.files?.[0];
    e.target.value = "";
    if (!file) return;
    const reader = new FileReader();
    reader.onload = () => {
      const b64 = String(reader.result ?? "").split(",")[1] ?? "";
      if (b64) void analyzeBase64Receipt(b64, file.type || "image/jpeg");
    };
    reader.readAsDataURL(file);
  }

  function captureInvoiceForOcr() {
    const video = videoRef.current;
    const canvas = canvasRef.current;
    if (!video || !canvas || !video.videoWidth) return notify("err", "انتظر لحظة حتى تعمل الكاميرا بوضوح");
    const w = Math.min(1280, video.videoWidth);
    const h = Math.round((video.videoHeight / video.videoWidth) * w);
    canvas.width = w;
    canvas.height = h;
    const ctx = canvas.getContext("2d");
    if (!ctx) return;
    ctx.drawImage(video, 0, 0, w, h);
    const b64 = canvas.toDataURL("image/jpeg", 0.88).split(",")[1] ?? "";
    if (b64) void analyzeBase64Receipt(b64, "image/jpeg");
  }

  async function saveOcrInvoice(kind: "sales" | "purchase") {
    if (!pendingOcr) return;
    const br = selectedBranchId;
    const { data: uData } = await supabase.auth.getUser();
    const uid = uData.user?.id;
    if (!br || !uid) return notify("err", "اختر فرعاً صالحاً وتأكد من تسجيل الدخول قبل حفظ الفاتورة.");

    try {
      const curr = pickCurr(pendingOcr.currency);
      const d = decOf(curr);
      const ocrTotal = parseMinor(pendingOcr.total_amount || "0", d);
      if (ocrTotal <= ZERO) throw new Error("إجمالي الفاتورة المقروءة يجب أن يكون أكبر من صفر");
      const items = pendingOcr.items?.length
        ? pendingOcr.items
        : [{ name: pendingOcr.summary_ar || (kind === "sales" ? "مبيعات OCR للمراجعة" : "مشتريات OCR للمراجعة"), qty: "1", unit_price: pendingOcr.total_amount }];

      setAiBusy(true);
      const resolvedLines: Array<{ product_id: string; qty_milli: bigint; unit_minor: bigint; discount_bp: number; tax_bp: number }> = [];
      for (const item of items) {
        const name = item.name.trim();
        if (!name) throw new Error("يوجد صنف بلا اسم في قراءة OCR؛ صحح القراءة قبل الحفظ");
        const qtyMilli = parseMinor(item.qty || "1", 3);
        const unitMinor = parseMinor(item.unit_price || "0", d);
        if (qtyMilli <= ZERO) throw new Error(`كمية الصنف «${name}» يجب أن تكون أكبر من صفر`);

        const existing = productsRef.current.find((product) =>
          product.currency === curr && product.name.trim().toLowerCase() === name.toLowerCase()
        );
        let productId = existing?.id ?? "";
        if (!productId) {
          const { data: product, error: productError } = await supabase.rpc("upsert_quick_product", {
            p_org: orgId, p_name: name, p_currency: curr,
            p_price_minor: unitMinor.toString(), p_cost_minor: kind === "purchase" ? unitMinor.toString() : "0",
            p_track_stock: kind === "purchase",
          });
          if (productError || !(product as { id?: string } | null)?.id) {
            throw new Error(`تعذر تجهيز الصنف «${name}»: ${productError?.message ?? "لم يُرجع النظام معرف الصنف"}`);
          }
          productId = (product as { id: string }).id;
        }
        resolvedLines.push({
          product_id: productId, qty_milli: qtyMilli, unit_minor: unitMinor, discount_bp: 0, tax_bp: 0,
        });
      }

      const totals = computeInvoice(resolvedLines.map((line) => ({
        qtyMilli: line.qty_milli,
        unitMinor: line.unit_minor,
        discountBp: line.discount_bp,
        taxBp: line.tax_bp,
      })));
      if (totals.total <= ZERO) throw new Error("مجموع سطور OCR يجب أن يكون أكبر من صفر");
      const issueDate = /^\d{4}-\d{2}-\d{2}$/.test(pendingOcr.issue_date ?? "") ? pendingOcr.issue_date! : todayISO();

      const { data: inv, error: invoiceError } = await supabase.from("invoices").insert({
        org_id: orgId, branch_id: br, kind,
        number: `${kind === "sales" ? "INV-OCR" : "PUR-OCR"}-${Date.now().toString().slice(-5)}`,
        party_name: pendingOcr.party_name || (kind === "sales" ? "عميل — مراجعة OCR" : "مورد — مراجعة OCR"),
        currency: curr, issue_date: issueDate,
        status: "draft", total_minor: totals.total.toString(), created_by: uid,
      }).select("id").single();
      if (invoiceError || !inv) throw new Error(invoiceError?.message ?? "تعذر إنشاء مسودة الفاتورة");

      const { error: linesError } = await supabase.from("invoice_lines").insert(resolvedLines.map((line) => ({
        invoice_id: inv.id, org_id: orgId, product_id: line.product_id,
        qty_milli: line.qty_milli.toString(), unit_minor: line.unit_minor.toString(),
        discount_bp: line.discount_bp, tax_bp: line.tax_bp,
      })));
      if (linesError) {
        notify("err", `أُنشئت المسودة ${inv.id} لكن تعذر حفظ سطورها؛ لم يتم ترحيل أي قيد: ${linesError.message}`);
        onReload();
        return;
      }

      const mismatch = ocrTotal !== totals.total;
      const mismatchText = mismatch
        ? ` — تنبيه: إجمالي السطور ${formatMinor(totals.total, d)} ${curr} يختلف عن الإجمالي المقروء ${formatMinor(ocrTotal, d)} ${curr}؛ راجع المسودة قبل الترحيل`
        : " — راجع بياناتها قبل الترحيل";
      notify("ok", `حُفظت مسودة ${kind === "sales" ? "بيع" : "شراء"} من OCR بإجمالي السطور الدقيق ${formatMinor(totals.total, d)} ${curr}${mismatchText}`);
      setPendingOcr(null);
      void loadProducts();
      onReload();
    } catch (ex) {
      notify("err", ex instanceof Error ? ex.message : "خطأ أثناء حفظ مسودة OCR");
    } finally {
      setAiBusy(false);
    }
  }

  async function submitBarcodeStockIn(e: FormEvent) {
    e.preventDefault();
    const br = selectedBranchId;
    if (!br) return notify("err", "اضغط التهيئة الذكية أولاً لإنشاء الفرع");
    try {
      const d = decOf(inCurr);
      const qtyMilli = parseMinor(inQty || "1", 3);
      const costMinor = parseMinor(inCost || "0", d);
      const priceMinor = parseMinor(inPrice || "0", d);
      setAiBusy(true);
      const { data, error } = await supabase.rpc("barcode_stock_in", {
        p_org: orgId, p_branch: br, p_barcode: inCode.trim(),
        p_name: inName.trim(), p_currency: inCurr,
        p_price_minor: priceMinor.toString(), p_cost_minor: costMinor.toString(),
        p_qty_milli: qtyMilli.toString(), p_post_entry: true,
        p_key: `bc-in-${inCode.trim()}-${Date.now()}`,
      });
      setAiBusy(false);
      if (error) return notify("err", `تعذر الإدخال للمخزون: ${error.message}`);
      const res = data as { name: string; sku: string; qty_after_milli: string };
      notify("ok", `تم إدخال «${res.name}» (${res.sku}) للمخزون ✓ الرصيد الجديد: ${fmtQty(res.qty_after_milli)}`);
      setInCode(""); setInMatched(null); setInName(""); setInQty("1");
      void loadProducts();
      onReload();
    } catch (ex) { setAiBusy(false); notify("err", ex instanceof Error ? ex.message : "بيانات غير صالحة"); }
  }

  async function confirmBarcodeQuickSale() {
    if (!saleCart.length) return notify("err", "امسح باركود منتج واحد على الأقل أولاً");
    const br = selectedBranchId;
    const { data: uData } = await supabase.auth.getUser();
    const uid = uData.user?.id;
    if (!br || !uid) return notify("err", "اختر فرع العمليات وتأكد من تسجيل الدخول.");
    try {
      const curr = saleCart[0].currency;
      const totalMinor = saleCart.reduce((sum, item) => sum + item.unit_minor * BigInt(item.qty), ZERO);
      const paidMinor = salePayMode === "credit" ? ZERO : totalMinor;
      const contact = saleContacts.find((item) =>
        item.id === saleContactId && item.currency === curr && ["customer", "both"].includes(item.kind)
      );
      if (paidMinor < totalMinor && !contact) {
        throw new Error("اختر عميلاً مسجلاً بعملة الفاتورة للبيع الآجل؛ الاسم النصي وحده لا ينشئ ذمة محاسبية");
      }
      const cashboxId = paidMinor > ZERO
        ? resolveCashboxSelection(cashboxes, br, curr, saleCashboxId)
        : "";
      if (paidMinor > ZERO && !cashboxId) {
        throw new Error("اختر صندوقاً مطابقاً لفرع الفاتورة وعملتها قبل الترحيل");
      }

      setAiBusy(true);
      const invNum = `POS-${Date.now().toString().slice(-6)}`;
      const { data: inv, error: invoiceError } = await supabase.from("invoices").insert({
        org_id: orgId, branch_id: br, kind: "sales", number: invNum,
        party_name: contact?.name ?? null, contact_id: contact?.id ?? null, currency: curr,
        issue_date: todayISO(), status: "draft", total_minor: totalMinor.toString(),
        paid_minor: paidMinor.toString(), created_by: uid,
      }).select("id").single();
      if (invoiceError || !inv) throw new Error(invoiceError?.message ?? "تعذر إنشاء الفاتورة");

      const { error: linesError } = await supabase.from("invoice_lines").insert(saleCart.map((item) => ({
        invoice_id: inv.id, org_id: orgId, product_id: item.product_id,
        qty_milli: (BigInt(item.qty) * 1000n).toString(),
        unit_minor: item.unit_minor.toString(), discount_bp: 0, tax_bp: 0,
      })));
      if (linesError) throw new Error(`حُفظت مسودة ${invNum} لكن تعذر حفظ سطورها: ${linesError.message}`);

      const { error: postError } = await supabase.rpc("post_sales_invoice_pro", {
        p_invoice: inv.id, p_paid_minor: paidMinor.toString(),
        p_contact_id: contact?.id ?? null, p_due_date: null, p_key: `pos-bc-${inv.id}`,
        p_cashbox_id: cashboxId || null,
      });
      if (postError) throw new Error(`حُفظت المسودة ${invNum} لكن تعذر الترحيل: ${postError.message}`);

      notify("ok", `تم إصدار وترحيل فاتورة البيع ${invNum} عبر الباركود ✓`);
      speakAr("تم إصدار فاتورة البيع بالباركود بنجاح");
      setSaleCart([]); setSaleContactId(""); setSaleCashboxId(""); setSaleCode("");
      void loadProducts();
      onReload();
    } catch (ex) {
      notify("err", ex instanceof Error ? ex.message : "خطأ بالبيع");
    } finally {
      setAiBusy(false);
    }
  }

  async function runVoiceWithGemini(spoken: string) {
    const clean = spoken.trim();
    if (!clean) return;
    setTranscript(clean);
    setAiBusy(true);
    setPendingCmd(null);
    try {
      const res = await invokeAiCommand(orgId, clean);
      setAiBusy(false);
      if (res.result.action === "question") { notify("ok", res.result.reply_ar); speakAr(res.result.reply_ar); return; }
      setPendingCmd(res.result);
      speakAr(`فهمت أمرك: ${res.result.summary_ar}. اضغط اعتماد للتنفيذ.`);
    } catch (ex) {
      setAiBusy(false);
      notify("err", `تعذر الاتصال بعقل Gemini: ${ex instanceof Error ? ex.message : "خطأ"}`);
    }
  }

  async function executePendingCommand() {
    if (!pendingCmd) return;
    const br = selectedBranchId;
    const curr = pickCurr(pendingCmd.currency);
    const d = decOf(curr);
    setAiBusy(true);
    try {
      if (pendingCmd.action === "expense") {
        if (!br) throw new Error("اضغط التهيئة الذكية أولاً لإنشاء الفرع");
        const amt = parseMinor(pendingCmd.amount ?? "0", d);
        const { error } = await supabase.rpc("post_smart_expense", {
          p_org: orgId, p_branch: br, p_date: todayISO(), p_currency: curr,
          p_amount_minor: amt.toString(), p_memo: pendingCmd.memo || pendingCmd.summary_ar, p_key: `ai-exp-${Date.now()}`,
        });
        if (error) throw new Error(error.message);
      } else if (pendingCmd.action === "debt_in") {
        if (!br) throw new Error("اضغط التهيئة الذكية أولاً لإنشاء الفرع");
        const amt = parseMinor(pendingCmd.amount ?? "0", d);
        const { error } = await supabase.rpc("post_smart_debt_in", {
          p_org: orgId, p_branch: br, p_date: todayISO(), p_currency: curr,
          p_amount_minor: amt.toString(), p_party: pendingCmd.party_name || "دائن",
          p_memo: pendingCmd.memo || pendingCmd.summary_ar, p_key: `ai-debt-${Date.now()}`,
        });
        if (error) throw new Error(error.message);
      } else if (pendingCmd.action === "add_product") {
        const price = parseMinor(pendingCmd.amount ?? "0", d);
        const { error } = await supabase.rpc("upsert_quick_product", {
          p_org: orgId, p_name: pendingCmd.product_name || pendingCmd.summary_ar,
          p_currency: curr, p_price_minor: price.toString(), p_cost_minor: "0", p_track_stock: false,
        });
        if (error) throw new Error(error.message);
      } else if (pendingCmd.action === "debt_collect") {
        if (!br || !pendingCmd.contact_id) throw new Error("لم يتم تحديد العميل للتحصيل");
        const amt = parseMinor(pendingCmd.amount ?? "0", d);
        const { error } = await supabase.rpc("post_debt_collection", {
          p_org: orgId, p_branch: br, p_contact: pendingCmd.contact_id, p_date: todayISO(),
          p_amount_minor: amt.toString(), p_key: `ai-col-${Date.now()}`,
        });
        if (error) throw new Error(error.message);
      } else if (pendingCmd.action === "quick_sale") {
        if (!br) throw new Error("اضغط التهيئة الذكية أولاً لإنشاء الفرع");
        const { data: uData } = await supabase.auth.getUser();
        const uid = uData.user?.id;
        if (!uid) throw new Error("سجّل الدخول مجدداً");
        let pid = pendingCmd.product_id || "";
        const qtyMilli = parseMinor(pendingCmd.qty || "1", 3);
        const totalMinor = parseMinor(pendingCmd.amount || "0", d);
        if (qtyMilli <= ZERO || totalMinor <= ZERO) throw new Error("كمية البيع وإجمالي الفاتورة يجب أن يكونا أكبر من صفر");
        const unitMinor = roundDiv(totalMinor * 1000n, qtyMilli);
        const verifiedTotal = roundDiv(qtyMilli * unitMinor, 1000n);
        if (verifiedTotal !== totalMinor) throw new Error("الكمية والإجمالي لا ينتجان سعراً دقيقاً بوحدات العملة الصغرى؛ عدّل تفاصيل البيع قبل الترحيل");
        const paidMinor = pendingCmd.payment_mode === "credit"
          ? ZERO
          : pendingCmd.payment_mode === "partial"
            ? parseMinor(pendingCmd.paid_amount || "0", d)
            : totalMinor;
        if (paidMinor < ZERO || paidMinor > totalMinor) throw new Error("المبلغ المدفوع يجب أن يكون بين صفر وإجمالي الفاتورة");
        if (paidMinor < totalMinor && !pendingCmd.contact_id) {
          throw new Error("البيع الآجل أو الجزئي يحتاج اختيار عميل مسجل حتى تُثبت الذمة بشكل صحيح");
        }
        const cashboxId = paidMinor > ZERO
          ? resolveCashboxSelection(cashboxes, br, curr, saleCashboxId)
          : "";
        if (paidMinor > ZERO && !cashboxId) {
          throw new Error("اختر صندوقاً مطابقاً لفرع البيع وعملته؛ لا يمكن ترحيل قبض دون تحديد الصندوق");
        }
        if (!pid) {
          const { data: qp, error: qe } = await supabase.rpc("upsert_quick_product", {
            p_org: orgId, p_name: pendingCmd.product_name || "مبيعات عامة",
            p_currency: curr, p_price_minor: unitMinor.toString(), p_cost_minor: "0", p_track_stock: false,
          });
          if (qe || !(qp as { id?: string } | null)?.id) throw new Error(qe?.message ?? "تعذر إنشاء الصنف");
          pid = (qp as { id: string }).id;
        }
        const { data: inv, error: invoiceError } = await supabase.from("invoices").insert({
          org_id: orgId, branch_id: br, kind: "sales", number: `AI-${Date.now().toString().slice(-6)}`,
          party_name: pendingCmd.party_name || null, contact_id: pendingCmd.contact_id || null,
          currency: curr, issue_date: todayISO(), status: "draft",
          total_minor: totalMinor.toString(), paid_minor: paidMinor.toString(), created_by: uid,
        }).select("id").single();
        if (invoiceError || !inv) throw new Error(invoiceError?.message ?? "تعذر إنشاء الفاتورة");
        const { error: lineError } = await supabase.from("invoice_lines").insert({
          invoice_id: inv.id, org_id: orgId, product_id: pid,
          qty_milli: qtyMilli.toString(), unit_minor: unitMinor.toString(), discount_bp: 0, tax_bp: 0,
        });
        if (lineError) throw new Error(`حُفظت مسودة البيع لكن تعذر حفظ سطرها: ${lineError.message}`);
        const { error: postError } = await supabase.rpc("post_sales_invoice_pro", {
          p_invoice: inv.id, p_paid_minor: paidMinor.toString(),
          p_contact_id: pendingCmd.contact_id || null, p_due_date: null, p_key: `ai-sale-${inv.id}`,
          p_cashbox_id: cashboxId || null,
        });
        if (postError) throw new Error(`حُفظت المسودة لكن تعذر الترحيل: ${postError.message}`);
      }
      setAiBusy(false);
      notify("ok", `تم التنفيذ بنجاح بدقة BigInt 100%: ${pendingCmd.summary_ar} ✓`);
      setPendingCmd(null);
      onReload();
    } catch (ex) { setAiBusy(false); notify("err", ex instanceof Error ? ex.message : "تعذر التنفيذ"); }
  }

  function startListening() {
    const w = window as unknown as { SpeechRecognition?: new () => SpeechRecLike; webkitSpeechRecognition?: new () => SpeechRecLike };
    const Ctor = w.SpeechRecognition ?? w.webkitSpeechRecognition;
    if (!Ctor) return notify("err", "المتصفح لا يدعم الإملاء الصوتي — استخدم متصفح Chrome");
    if (listening && recRef.current) { recRef.current.stop(); setListening(false); return; }
    const rec = new Ctor();
    rec.lang = "ar-SA"; rec.interimResults = false; rec.maxAlternatives = 1;
    rec.onresult = (e) => { const text = e.results?.[0]?.[0]?.transcript ?? ""; setListening(false); void runVoiceWithGemini(text); };
    rec.onerror = () => { setListening(false); notify("err", "تعذر التقاط الصوت — تأكد من إذن الميكروفون"); };
    rec.onend = () => setListening(false);
    recRef.current = rec; setListening(true); rec.start();
  }

  const cartTotal = saleCart.reduce((s, i) => s + i.unit_minor * BigInt(i.qty), ZERO);

  return (
    <div className="bg-white border border-[#E4EAF2] rounded-2xl p-3.5 sm:p-4 space-y-3 mb-4 shadow-xs">
      <div className="flex flex-wrap items-center gap-2 rounded-xl border border-[#E4EAF2] bg-[#F7F9FC] px-3 py-2">
        <label htmlFor="voice-operation-branch" className="text-xs font-semibold text-[#68778D]">فرع الترحيل</label>
        <select id="voice-operation-branch" value={selectedBranchId} onChange={(e) => setSelectedBranchId(e.target.value)} disabled={branches.length === 0} className="min-w-40 rounded-lg border border-[#E4EAF2] bg-white px-3 py-2 text-xs text-[#152743]">
          <option value="">{branches.length > 1 ? "اختر الفرع قبل الترحيل" : "لا يوجد فرع"}</option>
          {branches.map((branch) => <option key={branch.id} value={branch.id}>{branch.name}</option>)}
        </select>
      </div>
      {/* شريط الأزرار الذكي (بدون كاميرا حرارية: صوت + قراءة فواتير OCR + باركود مخزون + باركود بيع) */}
      <div className="flex flex-wrap items-center gap-2">
        <button type="button" onClick={() => openPanelMode("invoice_ocr")} className={`px-3 py-2 rounded-xl text-xs font-bold inline-flex items-center gap-1.5 transition ${panel === "invoice_ocr" ? "bg-[#2869DB] text-white" : "bg-[#F7F9FC] text-[#152743] border border-[#E4EAF2]"}`}>
          <Camera className="w-4 h-4" /> كاميرا قراءة الفواتير (OCR)
        </button>

        {canOperate && (
          <label className="cursor-pointer px-3 py-2 rounded-xl bg-[#F7F9FC] hover:bg-[#EDF2F8] text-[#152743] border border-[#E4EAF2] text-xs font-bold inline-flex items-center gap-1.5">
            <Upload className="w-4 h-4 text-[#2869DB]" /> رفع صورة فاتورة
            <input type="file" accept="image/*" capture="environment" className="hidden" onChange={handleFileUpload} />
          </label>
        )}

        {canOperate && (
          <button type="button" onClick={() => openPanelMode("barcode_in")} className={`px-3 py-2 rounded-xl text-xs font-bold inline-flex items-center gap-1.5 transition ${panel === "barcode_in" ? "bg-[#152743] text-white" : "bg-[#F7F9FC] text-[#152743] border border-[#E4EAF2]"}`}>
            <Package className="w-4 h-4 text-[#C5A46D]" /> إدخال للمخزون بالباركود
          </button>
        )}

        {canOperate && (
          <button type="button" onClick={() => openPanelMode("barcode_sale")} className={`px-3 py-2 rounded-xl text-xs font-bold inline-flex items-center gap-1.5 transition ${panel === "barcode_sale" ? "bg-[#2869DB] text-white" : "bg-[#F7F9FC] text-[#152743] border border-[#E4EAF2]"}`}>
            <ScanLine className="w-4 h-4 text-[#15803D]" /> بيع عبر الباركود
          </button>
        )}

        <button type="button" disabled={aiBusy} onClick={startListening} className={`px-3 py-2 rounded-xl text-xs font-bold inline-flex items-center gap-1.5 ${listening ? "bg-[#B91C1C] text-white animate-pulse" : "bg-[#F7F9FC] text-[#152743] border border-[#E4EAF2]"}`}>
          {aiBusy ? <Loader2 className="w-4 h-4 animate-spin" /> : listening ? <MicOff className="w-4 h-4" /> : <Mic className="w-4 h-4 text-[#2869DB]" />}
          {listening ? "تحدث الآن..." : "أمر صوتي"}
        </button>

        <button type="button" onClick={toggleVoiceMode} className="p-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2] text-[#152743]" title={voiceMode ? "إيقاف الرد الصوتي" : "تفعيل الرد الصوتي"}>
          {voiceMode ? <Volume2 className="w-4 h-4 text-[#2869DB]" /> : <VolumeX className="w-4 h-4 text-[#68778D]" />}
        </button>
      </div>

      {transcript && <div className="text-xs text-[#68778D]">آخر أمر صوتي: «{transcript}»</div>}

      {/* لوحة الكاميرا الحية (قراءة فواتير واضحة أو باركود مخزون أو باركود بيع) */}
      {panel !== "none" && (
        <div className="border border-[#E4EAF2] rounded-2xl p-3.5 bg-[#F7F9FC] space-y-3">
          <div className="flex items-center justify-between gap-2">
            <div className="font-bold text-xs sm:text-sm text-[#152743] flex items-center gap-1.5">
              {panel === "invoice_ocr" && <><Camera className="w-4 h-4 text-[#2869DB]" /> كاميرا قراءة الفواتير الورقية (Gemini OCR)</>}
              {panel === "barcode_in" && <><Package className="w-4 h-4 text-[#152743]" /> قراءة باركود لإدخال البضاعة للمخزون</>}
              {panel === "barcode_sale" && <><ShoppingCart className="w-4 h-4 text-[#15803D]" /> البيع السريع عبر الباركود</>}
            </div>
            <button type="button" onClick={() => { stopCamera(); setPanel("none"); }} className="p-1.5 rounded-lg bg-white border border-[#E4EAF2] text-[#152743]"><X className="w-4 h-4" /></button>
          </div>

          <canvas ref={canvasRef} className="hidden" />

          {camActive && (
            <div className="relative rounded-xl overflow-hidden border-2 border-[#2869DB]/40 max-w-md mx-auto bg-black">
              <video ref={videoRef} playsInline muted className="w-full block max-h-64 object-cover" />
              {panel !== "invoice_ocr" && (
                <div className="pointer-events-none absolute inset-x-6 top-1/2 -translate-y-1/2 h-0.5 bg-[#2869DB] shadow-[0_0_8px_#2869DB]" />
              )}
            </div>
          )}

          {camHint && <p className="text-xs text-[#C2410C] font-semibold">{camHint}</p>}

          {/* أ. أزرار وضع قراءة الفواتير OCR */}
          {panel === "invoice_ocr" && (
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="text-xs text-[#68778D]">وجّه الكاميرا نحو الفاتورة بوضوح ثم اضغط التقاط</span>
              <button type="button" disabled={aiBusy} onClick={captureInvoiceForOcr} className="px-4 py-2.5 bg-[#2869DB] text-white rounded-xl text-xs font-bold inline-flex items-center gap-1.5">
                {aiBusy ? <Loader2 className="w-4 h-4 animate-spin" /> : <Sparkles className="w-4 h-4" />} التقاط وقراءة الفاتورة بـ Gemini
              </button>
            </div>
          )}

          {/* ب. نموذج إدخال المخزون بالباركود */}
          {panel === "barcode_in" && (
            <form onSubmit={submitBarcodeStockIn} className="bg-white border border-[#E4EAF2] rounded-xl p-3 space-y-2.5 text-xs">
              <div className="grid grid-cols-1 sm:grid-cols-3 gap-2">
                <div className="flex gap-1.5 sm:col-span-2">
                  <input
                    required
                    value={inCode}
                    onChange={(e) => setInCode(e.target.value)}
                    onKeyDown={(e) => { if (e.key === "Enter") { e.preventDefault(); handleBarcodeForStockIn(inCode); } }}
                    placeholder="الباركود (يُملأ تلقائياً بالكاميرا أو قارئ USB)"
                    className="flex-1 min-w-0 px-3 py-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2] font-mono text-[#152743]"
                  />
                  <button type="button" onClick={() => handleBarcodeForStockIn(inCode)} className="px-3 py-2 rounded-xl bg-[#EDF2F8] text-[#152743] font-bold shrink-0">فحص</button>
                </div>
                <select value={inCurr} onChange={(e) => setInCurr(e.target.value)} className="px-3 py-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2] text-[#152743]">
                  {currencies.map((c) => <option key={c.code} value={c.code}>{c.code}</option>)}
                </select>
              </div>

              {inMatched && (
                <div className="p-2 rounded-lg bg-[#ECFDF3] border border-[#BBF7D0] text-[#15803D] font-bold">
                  صنف مسجّل: {inMatched.name} — الرصيد الحالي بالمخزون: {fmtQty(stockMap[inMatched.id] ?? "0")} {inMatched.unit}
                </div>
              )}

              <div className="grid grid-cols-2 sm:grid-cols-4 gap-2">
                <input required value={inName} onChange={(e) => setInName(e.target.value)} placeholder="اسم المنتج / القطعة" className="col-span-2 sm:col-span-1 px-3 py-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2] text-[#152743]" />
                <input required value={inQty} onChange={(e) => setInQty(e.target.value)} inputMode="decimal" placeholder="الكمية المُدخلة" className="px-3 py-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2] text-[#152743]" />
                <input value={inCost} onChange={(e) => setInCost(e.target.value)} inputMode="decimal" placeholder={`سعر التكلفة (${inCurr})`} className="px-3 py-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2] text-[#152743]" />
                <input value={inPrice} onChange={(e) => setInPrice(e.target.value)} inputMode="decimal" placeholder={`سعر البيع (${inCurr})`} className="px-3 py-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2] text-[#152743]" />
              </div>

              <button type="submit" disabled={aiBusy} className="w-full sm:w-auto px-5 py-2.5 bg-[#152743] text-white rounded-xl font-bold inline-flex items-center justify-center gap-1.5">
                {aiBusy ? <Loader2 className="w-4 h-4 animate-spin" /> : <Plus className="w-4 h-4" />} إدخال الكمية للمخزون الآن
              </button>
            </form>
          )}

          {/* ج. سلة البيع السريع عبر الباركود */}
          {panel === "barcode_sale" && (
            <div className="bg-white border border-[#E4EAF2] rounded-xl p-3 space-y-3 text-xs">
              <form
                onSubmit={(e) => { e.preventDefault(); handleBarcodeForSale(saleCode); setSaleCode(""); }}
                className="flex gap-1.5"
              >
                <input
                  value={saleCode}
                  onChange={(e) => setSaleCode(e.target.value)}
                  placeholder="امسح الباركود بالكاميرا أو بقارئ USB ثم Enter لإضافته للفاتورة..."
                  className="flex-1 min-w-0 px-3 py-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2] font-mono text-[#152743]"
                />
                <button type="submit" className="px-3.5 py-2 rounded-xl bg-[#2869DB] text-white font-bold shrink-0">إضافة</button>
              </form>

              {saleCart.length > 0 ? (
                <div className="space-y-2">
                  {saleCart.map((it) => (
                    <div key={it.product_id} className="p-2.5 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2] flex items-center justify-between gap-2">
                      <div className="min-w-0">
                        <div className="font-bold text-[#152743] truncate">{it.name}</div>
                        <div className="text-[11px] text-[#68778D] font-mono">{it.sku} • {formatMinor(it.unit_minor, decOf(it.currency))} {it.currency}</div>
                      </div>
                      <div className="flex items-center gap-1.5 shrink-0">
                        <button type="button" onClick={() => setSaleCart((p) => p.map((x) => x.product_id === it.product_id ? { ...x, qty: x.qty - 1 } : x).filter((x) => x.qty > 0))} className="w-7 h-7 rounded-lg bg-white border border-[#E4EAF2] font-bold">-</button>
                        <span className="w-7 text-center font-bold">{it.qty}</span>
                        <button type="button" onClick={() => setSaleCart((p) => p.map((x) => x.product_id === it.product_id ? { ...x, qty: x.qty + 1 } : x))} className="w-7 h-7 rounded-lg bg-white border border-[#E4EAF2] font-bold">+</button>
                        <button type="button" onClick={() => setSaleCart((p) => p.filter((x) => x.product_id !== it.product_id))} className="p-1.5 text-[#B91C1C]"><Trash2 className="w-3.5 h-3.5" /></button>
                      </div>
                    </div>
                  ))}

                  <div className="grid grid-cols-1 sm:grid-cols-2 gap-2 pt-1">
                    <select value={salePayMode} onChange={(e) => setSalePayMode(e.target.value as "cash" | "credit")} className="px-3 py-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2]">
                      <option value="cash">دفع نقدي كامل</option>
                      <option value="credit">آجل — على حساب عميل مسجل</option>
                    </select>
                    {salePayMode === "credit" ? (
                      <select value={saleContactId} onChange={(e) => setSaleContactId(e.target.value)} className="px-3 py-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2]" aria-label="عميل البيع الآجل">
                        <option value="">اختر عميلاً مسجلاً بعملة {cartCurr}</option>
                        {saleContacts.filter((contact) => contact.currency === cartCurr && ["customer", "both"].includes(contact.kind)).map((contact) => (
                          <option key={contact.id} value={contact.id}>{contact.name}</option>
                        ))}
                      </select>
                    ) : (
                      <select value={resolvedSaleCashboxId} onChange={(e) => setSaleCashboxId(e.target.value)} className="px-3 py-2 rounded-xl bg-[#F7F9FC] border border-[#E4EAF2]" aria-label="صندوق قبض البيع">
                        <option value="">اختر صندوقاً مطابقاً لعملة {cartCurr}</option>
                        {saleCashboxOptions.map((cashbox) => (
                          <option key={cashbox.id} value={cashbox.id}>{cashbox.name} — {cashbox.currency}</option>
                        ))}
                      </select>
                    )}
                  </div>

                  <div className="flex flex-wrap items-center justify-between gap-2 pt-2 border-t border-[#E4EAF2]">
                    <div className="font-bold text-sm text-[#152743]">الإجمالي: <span className="text-[#2869DB]">{formatMinor(cartTotal, decOf(cartCurr))} {cartCurr}</span></div>
                    <button type="button" disabled={aiBusy} onClick={() => void confirmBarcodeQuickSale()} className="px-4 py-2.5 bg-[#2869DB] text-white rounded-xl font-bold inline-flex items-center gap-1.5">
                      {aiBusy ? <Loader2 className="w-4 h-4 animate-spin" /> : <CheckCircle2 className="w-4 h-4" />} إصدار وترحيل فاتورة البيع
                    </button>
                  </div>
                </div>
              ) : (
                <p className="text-[#68778D] text-center py-2">السلة فارغة — وجّه الكاميرا نحو باركود المنتج لإضافته تلقائياً.</p>
              )}
            </div>
          )}
        </div>
      )}

      {/* بطاقة تأكيد الأمر الصوتي الذكي */}
      {pendingCmd && (
        <div className="p-3.5 rounded-2xl bg-[#ECFDF3] border border-[#BBF7D0] space-y-2 text-xs text-[#152743]">
          <div className="font-bold flex items-center justify-between">
            <span className="inline-flex items-center gap-1.5 text-[#15803D]"><Sparkles className="w-4 h-4" /> فهم Gemini أمرك الصوتي — راجع ثم اعتمد:</span>
            <button type="button" onClick={() => setPendingCmd(null)}><X className="w-4 h-4" /></button>
          </div>
          <div>الوصف: <strong>{pendingCmd.summary_ar}</strong> | المبلغ: <strong>{pendingCmd.amount ?? "—"} {pickCurr(pendingCmd.currency)}</strong></div>
          {canOperate && pendingCmd.action === "quick_sale" && pendingCmd.payment_mode !== "credit" && (
            <div className="space-y-1">
              <label htmlFor="voice-ai-sale-cashbox" className="font-semibold">صندوق القبض لعملة {pickCurr(pendingCmd.currency)}</label>
              <select id="voice-ai-sale-cashbox" value={resolveCashboxSelection(cashboxes, selectedBranchId, pickCurr(pendingCmd.currency), saleCashboxId)} onChange={(e) => setSaleCashboxId(e.target.value)} className="w-full rounded-xl border border-[#E4EAF2] bg-white p-2">
                <option value="">اختر صندوقاً مطابقاً أو اتركه للاختيار التلقائي عند وجود واحد فقط</option>
                {cashboxesForBranchCurrency(cashboxes, selectedBranchId, pickCurr(pendingCmd.currency)).map((cashbox) => (
                  <option key={cashbox.id} value={cashbox.id}>{cashbox.name} — {cashbox.currency}</option>
                ))}
              </select>
            </div>
          )}
          {canOperate && (
            <div className="flex gap-2">
              <button type="button" disabled={aiBusy} onClick={() => void executePendingCommand()} className="px-4 py-2 bg-[#2869DB] text-white rounded-xl font-bold inline-flex items-center gap-1"><CheckCircle2 className="w-4 h-4" /> اعتماد وترحيل</button>
              <button type="button" onClick={() => setPendingCmd(null)} className="px-3 py-2 bg-white border border-[#E4EAF2] rounded-xl font-bold">إلغاء</button>
            </div>
          )}
        </div>
      )}

      {/* بطاقة نتيجة قراءة الفاتورة بـ Gemini OCR — تشمل الإضافة المباشرة كفاتورة بيع أو شراء أو مصروف */}
      {pendingOcr && (
        <div className="p-3.5 rounded-2xl bg-[#F0F6FF] border border-[#BFDBFE] space-y-2.5 text-xs text-[#152743]">
          <div className="font-bold flex items-center justify-between">
            <span className="inline-flex items-center gap-1.5 text-[#2869DB]"><Camera className="w-4 h-4" /> تمت قراءة الفاتورة بـ Gemini OCR (ثقة: {pendingOcr.confidence})</span>
            <button type="button" onClick={() => setPendingOcr(null)}><X className="w-4 h-4" /></button>
          </div>
          <div>الطرف: <strong>{pendingOcr.party_name || "غير محدد"}</strong> • التاريخ: <strong>{pendingOcr.issue_date || todayISO()}</strong></div>
          <div>الإجمالي: <strong className="text-sm text-[#2869DB]">{pendingOcr.total_amount} {pickCurr(pendingOcr.currency)}</strong> — {pendingOcr.summary_ar}</div>
          {pendingOcr.items && pendingOcr.items.length > 0 && (
            <div className="p-2.5 rounded-xl bg-white border border-[#E4EAF2] space-y-1">
              {pendingOcr.items.map((it, idx) => (
                <div key={idx} className="flex justify-between"><span>{it.name} × {it.qty}</span><strong>{it.unit_price}</strong></div>
              ))}
            </div>
          )}
          {canOperate && (
            <div className="flex flex-wrap gap-2 pt-1">
              <button type="button" disabled={aiBusy} onClick={() => void saveOcrInvoice("sales")} className="px-3.5 py-2 bg-[#2869DB] text-white rounded-xl font-bold inline-flex items-center gap-1">
                <ShoppingCart className="w-3.5 h-3.5" /> حفظ مسودة بيع للمراجعة
              </button>
              <button type="button" disabled={aiBusy} onClick={() => void saveOcrInvoice("purchase")} className="px-3.5 py-2 bg-white border border-[#E4EAF2] text-[#152743] rounded-xl font-bold">
                حفظ مسودة فاتورة شراء
              </button>
            </div>
          )}
        </div>
      )}
    </div>
  );
}

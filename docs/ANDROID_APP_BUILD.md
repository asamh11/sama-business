# Sama Business — بناء تطبيق Android

## نموذج التغليف

تُبنى واجهة Next.js كملفات Static Export ثم تُغلف عبر Capacitor داخل Android WebView. نفس الواجهة المتجاوبة تخدم الويب والكمبيوتر والهاتف.

- معرف التطبيق: `com.sama.business`
- الاسم: `Sama Business`
- ملفات الويب الناتجة: `web/out`
- إصدار Capacitor المستخدم في CI: `8.6.3`
- ناتج Workflow الحالي: APK من نوع **Debug** للاختبار الداخلي، وليس إصدار متجر موقّعاً.

لا يوجد مشروع Android مولد ومُلتزم به داخل المستودع؛ الـ Workflow يولده أثناء البناء ثم يزامن ملفات الويب.

## تشغيل GitHub Actions

الملف: `.github/workflows/android-apk.yml`.

يعمل عند دفع تغييرات ذات صلة إلى:
- `main`
- `feat/update-6-global-platform-v3`
- `feat/party-subledger-foundation`

كما يمكن تشغيله يدوياً عبر **Actions → Android APK → Run workflow**.

يتطلب نجاح البناء إعداد هذه القيم في GitHub Actions Variables أو Secrets:
- `NEXT_PUBLIC_SUPABASE_URL`
- `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` أو `NEXT_PUBLIC_SUPABASE_ANON_KEY`

**إذا غاب عنوان Supabase أو المفتاح العام، يتوقف البناء بخطأ.** لا ينتج Workflow الحالي APK تجريبياً بقيم placeholder. لا تضع مطلقاً مفتاح `service_role` أو كلمة مرور قاعدة البيانات ضمن متغيرات `NEXT_PUBLIC_*`.

بعد نجاح المهمة، يكون Artifact باسم `sama-business-android-debug` ويحتوي:
`app-debug.apk`.

هذا ملف Debug للتجربة والتثبيت اليدوي. لا يُستخدم كملف Play Store، ولا يُعد إصداراً موقعاً بمفتاح نشر إنتاجي.

## البناء المحلي

المتطلبات: Node.js 22.18+، وJDK 21، وAndroid Studio/SDK.

من جذر المستودع:

```bash
cd web
npm ci
npm run build
npm install --no-save --package-lock=false @capacitor/core@8.6.3 @capacitor/cli@8.6.3 @capacitor/android@8.6.3
npx cap add android
npx cap sync android
cd android
./gradlew assembleDebug
```

المسار المتوقع:
`web/android/app/build/outputs/apk/debug/app-debug.apk`.

## ما يلزم قبل إصدار إنتاجي

1. إعداد مفتاح Android upload/signing منفصل ومحمي في GitHub Actions.
2. إنشاء Workflow مستقل لإنتاج AAB/APK موقع والتحقق من بصمته وسلامة الأسرار.
3. اختبار التثبيت والتحديث والترحيل على نسخ Android مدعومة وأحجام شاشات مختلفة.
4. اختبار تسجيل الدخول وتبديل الشركات والفروع ورفع الملفات والطباعة الحرارية وقارئ الباركود.
5. التحقق من روابط العودة من Auth وإعادة تعيين كلمة المرور داخل WebView.
6. مراجعة سياسة الخصوصية والأذونات ونسخ التطبيق قبل النشر.

## حدود عدم الاتصال والبيانات

- Service Worker يخزن الموارد الثابتة وصفحة Offline فقط.
- لا يخزن صفحات موثقة أو بيانات مالية أو ردود RPC أو ملفات العملاء.
- لا توجد حتى الآن طوابير مسودات مالية محلية أو آلية مزامنة تعارضات مكتملة.
- ترحيل القيود والفواتير والتحصيلات والسداد وحركات المخزون وإقفال الفترات يجب أن يبقى مؤكداً من الخادم حتى تُصمم وتختبر مزامنة آمنة.
- وجود APK Debug لا يثبت توافقاً ميدانياً ولا يعني أن التطبيق جاهز للنشر العام.
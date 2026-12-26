# سمسم فون — Android

تطبيق Android مستقل. الواجهة تعمل محليًا داخل التطبيق باستخدام AndroidX WebKit Asset Loader، وتتصل مباشرة بـ Supabase.

## Backend
- Supabase project: xerzbwytlmarxueosaas
- API: https://xerzbwytlmarxueosaas.supabase.co/functions/v1/api
- لا يتم تضمين service_role أو أي مفتاح سري داخل التطبيق.

## البناء
GitHub Actions يبني APK تجريبيًا عند تغيير ملفات Android أو عند تشغيل workflow يدويًا.
اسم الـ artifact: smsm-phone-debug-apk

## التوافق
الحد الأدنى Android 6.0 (API 23)، باستخدام Java 17 وAndroid System WebView.

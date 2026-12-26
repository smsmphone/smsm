# سمسم فون — Android

تطبيق Android باسم «سمسم فون» يفتح نسخة النظام المنشورة على GitHub Pages داخل WebView آمن، لذلك يستخدم نفس الواجهة وقاعدة البيانات والصلاحيات الموجودة في نسخة الويب دون نسخ قديمة من الشاشة.

## رابط النظام
- https://smsmphone.github.io/smsm/

## Backend
- Supabase project: xerzbwytlmarxueosaas
- API: https://xerzbwytlmarxueosaas.supabase.co/functions/v1/api
- لا يتم تضمين service_role أو أي مفتاح سري داخل التطبيق.

## البناء
GitHub Actions يبني APK تجريبيًا عند تغيير ملفات Android أو عند تشغيل workflow يدويًا.
اسم الـ artifact: smsm-phone-debug-apk

## التوافق
الحد الأدنى Android 6.0 (API 23)، باستخدام Java 17 وAndroid System WebView. يتطلب اتصال إنترنت للوصول إلى النظام.

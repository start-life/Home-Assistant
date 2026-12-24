# ‏Home Assistant: בית חכם מקומי על Proxmox

סקריפטים ומדריכים להפעלת בית חכם **מקומי לגמרי**, בלי ענן, על שרת Proxmox ביתי. המטרה: Home Assistant
עם עוזר קולי בעברית, שכל הרכיבים שלו (זיהוי דיבור, מודל שפה, הקראה) רצים על המחשב בבית ומנצלים את
הכרטיס הגרפי המובנה.

## איך זה מתחבר

1. אומרים פקודה למכשיר הקולי, למשל [ReSpeaker Lite](respeaker-lite.md).
2. ‏**Whisper** הופך את הדיבור לטקסט. או, בלי כרטיס גרפי: ‏**tinyasr** על המעבד, כתוסף ל-Home Assistant.
3. ‏**Home Assistant** מבין את הפקודה ומבצע אותה. לשיחה חופשית הוא נעזר ב-**Ollama**, עם
   [הנחיות](llm-instructions.md) שגורמות לו להפעיל מכשירים באמת ולא רק לענות "ביצעתי". למזגן יש
   [סקריפט ואוטומציה](ac-voice-control.md) שמבינים מצב, מעלות ומהירות מאוורר במשפט אחד, עם Ollama או בלעדיו.
4. ‏**BlueTTS** מקריא את התשובה בעברית. אפשר להוריד גם את Piper + Phonikud ואת Kokoro ולבחור ביניהם.

כל רכיב רץ בקונטיינר LXC נפרד ב-Proxmox, או כתוסף בתוך Home Assistant:

| רכיב | מה עושה | רץ על | פורט ל-Home Assistant | דף הגדרות | זמן שנמדד |
|---|---|---|---|---|---|
| [Whisper](whisper-amd-lxc.md) | דיבור לטקסט, עם מודל עברי של ivrit.ai | הכרטיס הגרפי | ‏10300 (Wyoming) | ‏`http://<IP>:10301` | ‏0.77 שנ' למשפט |
| [Ollama](ollama-amd-lxc.md) | מודל שפה לשיחה חופשית (לא חובה) | הכרטיס הגרפי | ‏11434 | | |
| [הקראה (BlueTTS)](hebrew-tts-lxc.md) | טקסט לדיבור, 15 קולות עבריים, ועוד שני מנועים להורדה | המעבד | ‏10200 (Wyoming) | ‏`http://<IP>:10201` | צליל ראשון אחרי 0.3 שנ' |
| [זיהוי דיבור (תוסף)](hebrew-stt-addon/DOCS.md) | דיבור לטקסט עם ‏tinyasr, עברית ועוד 72 שפות, תוך כדי הדיבור | המעבד, בתוך Home Assistant | מתגלה לבד (Wyoming) | תפריט הצד: **זיהוי דיבור** | הטקסט מוכן 0.12 עד 0.17 שנ' אחרי סוף הפקודה |
| [הקראה (תוסף)](hebrew-tts-addon/DOCS.md) | אותה הקראה ואותם מנועים, כתוסף | המעבד, בתוך Home Assistant | מתגלה לבד (Wyoming) | תפריט הצד: **קול עברי** | |

‏Whisper וההקראה עובדים גם בלי Ollama: ‏Home Assistant מבין לבד פקודות בסיסיות ("הדלק את האור בסלון"), וגם
את [השליטה במזגן](ac-voice-control.md).

בלי Proxmox, למשל על Raspberry Pi, מספיקים שני התוספים: [הקראה](hebrew-tts-addon/DOCS.md) (אותו שרת כמו
בקונטיינר) ו[זיהוי דיבור](hebrew-stt-addon/DOCS.md). מתקינים את שניהם מאותו מאגר בחנות התוספים.

## מה יש במאגר

| קובץ | מה הוא |
|---|---|
| [`ollama-amd-lxc.sh`](ollama-amd-lxc.sh) | סקריפט שמתקין **Ollama** (מודלי שפה מקומיים) בקונטיינר LXC, עם האצה בכרטיס גרפי מובנה של AMD דרך Vulkan. כולל תפריטים ועדכון |
| [`ollama-amd-lxc.md`](ollama-amd-lxc.md) | **המדריך המלא לסקריפט:** התקנה, כל מסך בתפריט, כל ערך, תוצאות מדידה, חיבור ל-Home Assistant ופתרון תקלות |
| [`whisper-amd-lxc.sh`](whisper-amd-lxc.sh) | סקריפט שמתקין **Whisper** (זיהוי דיבור) בקונטיינר LXC על אותו כרטיס, עם מודל עברי של ivrit.ai. כולל תפריטים, עדכון והחלפת מודל |
| [‎`whisper-web/`‎](whisper-web/) | דף ההגדרות של Whisper (`server.py`, ‏`index.html`) שהסקריפט מתקין: מצב, ניסוי של הקלטה, החלפה, הורדה ומחיקה של מודלים, סיסמה אופציונלית |
| [`whisper-amd-lxc.md`](whisper-amd-lxc.md) | **המדריך המלא לסקריפט של Whisper:** כל מסך, המודלים והמדידות, דף ההגדרות והסיסמה, חיבור ל-Home Assistant, עדכון והחלפת מודל |
| [`hebrew-tts-lxc.sh`](hebrew-tts-lxc.sh) | סקריפט שמתקין **הקראה בעברית** בקונטיינר LXC, על המעבד: ‏BlueTTS עם 15 קולות, ולבחירה גם Piper + Phonikud ו-Kokoro. כולל דף הגדרות בדפדפן לבחירת קול, מהירות ואיכות, לניסוי משפטים, ולהורדה, הפעלה, כיבוי ומחיקה של מנועים |
| [`hebrew-tts-lxc.md`](hebrew-tts-lxc.md) | **המדריך המלא לסקריפט ההקראה:** השוואת המנועים והקולות שנבדקו, המנועים הנוספים, כל מסך, דף ההגדרות והסיסמה, חיבור ל-Home Assistant ועדכון |
| [‎`hebrew-tts/`‎](hebrew-tts/) | השרת (`server.py`) ודף ההגדרות (`index.html`) שהסקריפט והתוסף מתקינים, ו-‎`samples/`‎: דוגמאות האזנה מכל מנוע שנבדק |
| [‎`hebrew-tts-addon/`‎](hebrew-tts-addon/) | **ההקראה כתוסף ל-Home Assistant**, למי שאין לו Proxmox (למשל Raspberry Pi): אותו שרת, אותם שלושה מנועים (מפעילים ומכבים אותם באפשרויות התוסף, ומנוע כבוי שומר את הקבצים), ודף ההגדרות בתפריט הצד של Home Assistant. המדריך: [`DOCS.md`](hebrew-tts-addon/DOCS.md) |
| [‎`hebrew-stt-addon/`‎](hebrew-stt-addon/) | **זיהוי דיבור כתוסף ל-Home Assistant**, על המעבד ובלי כרטיס גרפי: ‏[tinyasr](https://github.com/dkaraush/tinyasr), עברית ועוד 72 שפות, עם דף הגדרות בתפריט הצד (ניסוי, פקודות אחרונות, שפה, מודלים ומונחים). לצד Whisper, לא במקומו. המדריך: [`DOCS.md`](hebrew-stt-addon/DOCS.md) |
| `repository.yaml` | מאפשר להוסיף את המאגר לחנות התוספים של Home Assistant |
| [`llm-instructions.md`](llm-instructions.md) | **הנחיות למודל השפה** של העוזר הקולי (Ollama או אחר): ההנחיה המומלצת להעתקה, איך מגדירים אותה, למה כל כלל, ואיך בודקים שהמודל באמת מפעיל מכשירים |
| [`ac-voice-control.md`](ac-voice-control.md) | **שליטה קולית במזגן**, עם מודל שפה או בלעדיו: סקריפט ואוטומציה להעתקה, שמבינים מצב, מעלות ומהירות מאוורר במשפט אחד ובכל סדר, גם עם שגיאות זיהוי, חיבור ל-Ollama, ומה אפשר לומר |
| [`respeaker-lite.md`](respeaker-lite.md) | **מדריך ל-ReSpeaker Lite** כמיקרופון ורמקול של העוזר הקולי: בחירת קושחה, התקנה מהדפדפן, חיבור ל-Home Assistant, מילת הפעלה ורגישות, עדכון שבב השמע, ותקלות לפי היומן |
| [הפרדת רשת IoT ושליטה מלאה מהרשת הראשית בנתב](<הפרדת רשת IoT ושליטה מלאה מהרשת הראשית בנתב.md>) | **מדריך לנתב GL.iNet:** רשת נפרדת למכשירי הבית החכם, חוקי חומת אש מצומצמים ל-Home Assistant, שיקוף גילוי (mDNS), בדיקות וחזרה אחורה |
| [אימות שרת זמן (NTP), יירוט בקשות זמן והסרה בראוטר](<אימות שרת זמן (NTP), יירוט בקשות זמן והסרה בראוטר.md>) | **מדריך לנתב GL.iNet:** הנתב כשרת זמן גם לרשת ה-IoT, ויירוט של בקשות זמן למכשירים עם שרת קבוע בקוד |
| [`LICENSE`](LICENSE) | רישיון MIT |
| ‎`.gitattributes`‎ | שומר את הסקריפטים עם סיומות שורה של לינוקס |

## התקנה מהירה: Home Assistant

‏Home Assistant עצמו מותקן כ-VM עם הסקריפט של [community-scripts](https://github.com/community-scripts/ProxmoxVE).
במאגר הזה אין לו סקריפט, אבל כדאי להריץ את הסקריפט שלהם עם כמה הגדרות שמחליפות את ברירות המחדל שלו:

```bash
VM_UNATTENDED=1 VM_CPU=host VM_CORES=6 VM_RAM=7168 \
VM_STORAGE=local-lvm VM_KEEP_IMAGE=no DIAGNOSTICS=no \
bash -c "$(curl -fsSL https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/vm/haos-vm.sh)"
```

| משתנה | ברירת המחדל של הסקריפט | כאן | למה |
|---|---|---|---|
| `VM_UNATTENDED=1` | שואל בתפריטים | בלי שאלות | בלי זה הסקריפט מתעלם מכל שאר המשתנים |
| `VM_CPU=host` | ‏`kvm64` | המעבד האמיתי | ‏`kvm64` הוא מעבד בסיסי ישן, בלי AVX ו-AVX2, שההקראה ו-Whisper משתמשים בהם. החיסרון של `host`: אי אפשר להעביר את ה-VM לשרת אחר בזמן ריצה, וזה לא משנה בשרת יחיד |
| `VM_CORES` | 2 | 6 | שתי ליבות ל-Home Assistant, ועוד ארבע [להקראה כתוסף](#התקנה-מהירה-הקראה-בעברית-כתוסף-ל-home-assistant), כמו בבדיקה ההוגנת. אם ההקראה בקונטיינר: `VM_CORES=2` |
| `VM_RAM` | 4096 | 7168 | הערך ב-MB: ‏4GB ל-Home Assistant, ועוד 3GB לתוסף ההקראה. אם ההקראה בקונטיינר: `VM_RAM=4096` |
| `VM_STORAGE` | שואל | ‏`local-lvm` | השם בהתקנה רגילה של Proxmox. הרשימה אצלכם: `pvesm status` |
| `VM_KEEP_IMAGE=no` | שומר את תמונת ההתקנה (כ-0.5GB) ב-‎`/var/lib/vz/template/cache/`‎ | מוחק אותה | ההתקנה הבאה מורידה בכל מקרה את הגרסה העדכנית |
| `DIAGNOSTICS=no` | לפי הקובץ ‎`/usr/local/community-scripts/diagnostics`‎ | לא שולח | נתוני ההתקנה (גודל דיסק, ליבות, זיכרון, גרסת Proxmox) לא נשלחים לאתר של community-scripts, גם אם בקובץ כתוב `yes` |

- **אותה כתובת IP אחרי התקנה מחדש:** מוסיפים ‎`VM_MAC=<MAC>`‎ עם ה-MAC הקודם, מהשמירה בנתב (DHCP Reservation).
  בלי זה ה-MAC אקראי, והנתב נותן כתובת חדשה.
- **גודל הדיסק:** ‏32GB כברירת מחדל. משנים עם `VM_DISK_SIZE=<GB>G`.

## התקנה מהירה: Ollama עם כרטיס AMD

במעטפת של שרת ה-Proxmox, כ-root:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/start-life/Home-Assistant/main/ollama-amd-lxc.sh)"
```

אותה פקודה משמשת גם לעדכון. הסבר מלא: [ollama-amd-lxc.md](ollama-amd-lxc.md).

**למה לא הסקריפט של community-scripts:** הסקריפט המקורי מתקין על כרטיסי AMD מובנים את ROCm, שלא
תומך בהם, ולא מתקין את דרייבר ה-Vulkan. לכן Ollama רץ שם על המעבד. כאן הוא רץ על הכרטיס: עיבוד
בקשה מהיר פי 5, וכתיבת תשובה מהירה פי 2.

**ההנחיות למודל:** כדי שהמודל באמת יפעיל מכשירים ולא רק יענה "ביצעתי", מדביקים בהגדרות של Ollama את
[ההנחיה המומלצת](llm-instructions.md). למזגן צריך גם סקריפט משלו: [שליטה קולית במזגן](#שליטה-קולית-במזגן).

## התקנה מהירה: Whisper בעברית עם כרטיס AMD

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/start-life/Home-Assistant/main/whisper-amd-lxc.sh)"
```

אותה פקודה משמשת גם לעדכון ולהחלפת מודל. הסבר מלא: [whisper-amd-lxc.md](whisper-amd-lxc.md).

אחרי ההתקנה יש **דף הגדרות** בדפדפן, בפורט 10301: מצב, ניסוי של הקלטה, החלפה, הורדה ומחיקה של מודלים,
ו-beam. השרת והדף רצים כמשתמש מוגבל (`whisper`), לא כ-root.

**למה לא התוסף Whisper של Home Assistant:** התוסף רץ על המעבד, בתוך ה-VM של Home Assistant. במדידה
על 20 הקלטות בעברית, הסקריפט הזה (מודל של ivrit.ai על הכרטיס) עשה **פחות ממחצית השגיאות**
(7.1% לעומת 16%), והיה **מהיר פי 10** (0.77 שניות לעומת 8.2).

## התקנה מהירה: הקראה בעברית

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts-lxc.sh)"
```

אותה פקודה משמשת גם לעדכון. הסבר מלא: [hebrew-tts-lxc.md](hebrew-tts-lxc.md).

אחרי ההתקנה יש **דף הגדרות** בדפדפן, בפורט 10201: בחירת קול, מהירות, איכות ועוצמה, וניסוי של משפטים עם
הורדה של הקובץ. דוגמאות האזנה מכל המנועים שנבדקו: [hebrew-tts/samples](hebrew-tts/samples).

**למה לא Piper:** ל-Piper, ההקראה הרגילה של Home Assistant, אין קול עברי. מבין 9 קולות עבריים שבדקנו,
BlueTTS נשמע הכי טבעי, קורא מספרים ושעות כמילים, ומילים באנגלית באמצע משפט. תשובה ארוכה של מודל שפה
מתחילה להישמע אחרי פחות מחצי שנייה, כי השרת מקריא משפט אחרי משפט תוך כדי כתיבה.

**עוד שני מנועים, לבחירה:** שני המנועים שהגיעו אחריו בהשוואה אפשר להוריד מדף ההגדרות (או כבר בהתקנה),
ולמחוק שם:

| מנוע | קולות | משפט קצר | הורדה | זיכרון | שגיאות | רישיון |
|---|---|---|---|---|---|---|
| ‏**BlueTTS** (תמיד מותקן) | 15 | ‏0.53 שנ' | ‏1.8GB | ‏2.0GB | ‏8.5% | ‏MIT |
| ‏**Piper + Phonikud** | ‏3 גברים | ‏0.15 שנ' | ‏0.5GB | ‏0.8GB | ‏9.6–11.7% | לא מסחרי |
| ‏**Kokoro** | גבר אחד | ‏0.68 שנ' | ‏0.6GB | ‏0.9GB | ‏10.6% | לא מסחרי |

‏Piper + Phonikud מהיר פי 4 וחסכוני, אבל נשמע רובוטי יותר. הסבר מלא:
[מנועים נוספים](hebrew-tts-lxc.md#מנועים-נוספים).

**זיכרון למנועים יחד:** ‏BlueTTS ו-Piper + Phonikud תופסים 2.8GB, ושלושתם 2.9GB. ‏Piper + Phonikud ו-Kokoro
משתמשים באותו מודל ניקוד, ולכן השני מביניהם מוסיף רק כ-0.15GB. הטבלה המלאה:
[כמה זיכרון](hebrew-tts-lxc.md#כמה-זיכרון).

## התקנה מהירה: הקראה בעברית כתוסף ל-Home Assistant

בלי Proxmox, למשל על Raspberry Pi: אותה הקראה ואותם שלושה מנועים, כתוסף מחנות התוספים, עם דף ההגדרות
בתפריט הצד. את המנועים מפעילים ומכבים באפשרויות התוסף.

**תוסף או קונטיינר?** בבדיקה הוגנת, כשה-VM של Home Assistant קיבל בדיוק את מה שהקונטיינר תופס (3GB
ו-4 ליבות), התוסף היה מהיר ב-10% עם BlueTTS וב-25% עם Piper + Phonikud, חסך כ-0.5GB אחסון, ונמחק בלי
שאריות. לכן הוא עדיף, למי שיכול להגדיל את ה-VM לפי המנועים: כ-2.5GB ל-BlueTTS, ו-3.5GB ל-BlueTTS עם
מנוע נוסף. בלי הגדלה, ‏BlueTTS ו-Whisper כתוספים לא נכנסו יחד ב-VM של 5GB. קונטיינר עדיף כשאי אפשר
להגדיל את ה-VM. הפרטים: [מה נמדד](hebrew-tts-addon/DOCS.md#מה-נמדד)
ו-[כמה זיכרון](hebrew-tts-addon/DOCS.md#כמה-זיכרון).

[![הוספת המאגר ל-Home Assistant](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fstart-life%2FHome-Assistant)

הכפתור מוסיף את המאגר לחנות התוספים. אחר כך מתקינים את **Hebrew TTS**. המדריך:
[hebrew-tts-addon/DOCS.md](hebrew-tts-addon/DOCS.md), ושם גם [ההשוואה לקונטיינר](hebrew-tts-addon/DOCS.md#תוסף-או-קונטיינר).

## התקנה מהירה: זיהוי דיבור כתוסף ל-Home Assistant

מאותו מאגר, בחנות התוספים: ‏**Hebrew STT**. זיהוי דיבור על המעבד עם [tinyasr](https://github.com/dkaraush/tinyasr),
בלי כרטיס גרפי ובלי Proxmox. המודל העברי שוקל 42MB, והתוסף כולו תופס כ-0.1GB זיכרון. הזיהוי עובד בזמן
הדיבור, כך שבשרת הטקסט מוכן 0.12 עד 0.17 שנ' אחרי סוף הפקודה ([מה נמדד](hebrew-stt-addon/DOCS.md#מה-נמדד)).

**תוסף או Whisper?** ‏Whisper בקונטיינר מדויק יותר: ‏18.5% שגיאות לעומת 20.4% במשפטים כלליים, ו-0.1% לעומת
1.0% בפקודות. התוסף מהיר יותר, קטן פי 10, ולא צריך כרטיס גרפי. אפשר להתקין את שניהם ולבחור בכל עוזר קולי.
הפרטים: ‏[hebrew-stt-addon/DOCS.md](hebrew-stt-addon/DOCS.md).

[![הוספת המאגר ל-Home Assistant](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fstart-life%2FHome-Assistant)

1. הכפתור מוסיף את המאגר לחנות התוספים (מי שהתקין את Hebrew TTS כבר הוסיף אותו). בחנות: **⋮ ← בדיקת
   עדכונים**.
2. ‏**Hebrew STT** ← **התקנה**, ואז **הפעלה**. בהפעלה הראשונה יורד המודל העברי.
3. **הגדרות ← מכשירים ושירותים**: מאשרים את **Wyoming Protocol** שהתגלה.
4. **הגדרות ← עוזרים קוליים ←** העוזר ← **המרת דיבור לטקסט:** ‏`hebrew-stt`.

המדריך המלא: [התקנה](hebrew-stt-addon/DOCS.md#התקנה) ו-[חיבור לעוזר הקולי](hebrew-stt-addon/DOCS.md#חיבור-לעוזר-הקולי).

## שליטה קולית במזגן

ל-Home Assistant אין פקודה קולית לבחירת קירור או חימום, ו"תדליק את המזגן" בוחר מצב אוטומטי. מודל השפה נוטה
לקבוע רק טמפרטורה, לענות "הפעלתי", והמזגן נשאר כבוי. [המדריך](ac-voice-control.md) נותן שני חלקים להעתקה:

- **סקריפט "שליטה במזגן":** מצב, טמפרטורה ומהירות מאוורר בקריאה אחת, ומשפט תשובה בעברית.
- **אוטומציה:** תופסת כל משפט עם "מזגן" ומוצאת בו מילות מפתח בכל סדר, גם עם שגיאות זיהוי כמו "מעוורר".
  למשל "אתה יכול להפעיל את המזגן על חימום 30 מעלות, מהירות מאוורר נמוך". שאלות נענות מהמצב של המזגן.

הכול עובד בלי מודל שפה. עם Ollama, הסקריפט חשוף לו ככלי, כך שגם הוא שולט במזגן נכון. נבדק עם מזגן
Tornado דרך Athom RF IR Remote.

## דפי ההגדרות

ל-Whisper ולהקראה יש דף בעברית שנפתח בכל דפדפן ברשת הביתית, גם בטלפון. הכתובת מודפסת בסוף ההתקנה.
במקום ‎`<IP>`‎ כותבים את הכתובת של הקונטיינר, למשל `http://192.168.8.50:10301`:

| דף | כתובת | מה משנים בו |
|---|---|---|
| ‏Whisper | ‏`http://<IP>:10301` | החלפה, הורדה ומחיקה של מודלים, ‏beam, וסיסמה לשינויים |
| הקראה | ‏`http://<IP>:10201` | קול, מהירות, צעדים, דיוק, הפסקה, עוצמה, הורדה, הפעלה, כיבוי ומחיקה של מנועים |

- **נבדק לפני שמשתנה:** כל שינוי שמפעיל את השרת מחדש נבדק אחר כך. אם השרת לא עובד, ההגדרות הקודמות חוזרות
  אוטומטית.
- **סיסמה:** בלי סיסמה כברירת מחדל. בכל דף אפשר להגדיר סיסמה לשינויים. המצב והניסוי נשארים פתוחים.
- **שכחתם את הסיסמה?** מוחקים את קובץ הסיסמה מהמעטפת של Proxmox: הסבר מלא ב-[Whisper](whisper-amd-lxc.md#סיסמה)
  וב-[הקראה](hebrew-tts-lxc.md#סיסמה).
- **מחוץ לבית** הדפים לא נגישים. הם פתוחים רק ברשת הביתית.

לתוספים אין כתובת משלהם: הדף שלהם נפתח מתפריט הצד של Home Assistant (**קול עברי** ו**זיהוי דיבור**), רק למי
שמחובר, ובלי סיסמה נפרדת.

## הרשת: נתב GL.iNet

שני מדריכים להגדרת הנתב (נבדקו מול GL-MT3000, קושחה 4.x), בסדר הזה:

1. **[הפרדת רשת IoT](<הפרדת רשת IoT ושליטה מלאה מהרשת הראשית בנתב.md>):** מכשירי הבית החכם עוברים לרשת
   Wi-Fi נפרדת, בלי גישה למחשבים ולטלפונים. ‏Home Assistant ממשיך לשלוט בהם ולגלות אותם.
2. **[שרת זמן ויירוט NTP](<אימות שרת זמן (NTP), יירוט בקשות זמן והסרה בראוטר.md>):** מכשירים ברשת שחסומה
   לאינטרנט מקבלים שעה מהנתב.

כל מה שאפשר נעשה בממשק הרגיל של הנתב. רק חוקי חומת האש והגיבוי נעשים בממשק המתקדם (LuCI), והשיקוף
וההרשאות בשרת הזמן ב-SSH.

## החומרה שעליה זה נבדק

| רכיב | |
|---|---|
| מחשב | GMKtec NucBox K8 Plus |
| מעבד | ‏AMD Ryzen 7 8845HS (8 ליבות, 16 תהליכונים) |
| כרטיס גרפי | ‏Radeon 780M מובנה (RDNA3, gfx1103), ‏3GB זיכרון ב-BIOS |
| זיכרון | ‏16GB DDR5-5600 |
| וירטואליזציה | Proxmox VE 9.3.1 |
| Home Assistant | ‏HA OS 18.4 ב-VM, ‏Home Assistant 2026.12 |
| Ollama | ‏0.40.19 בקונטיינר LXC עם Ubuntu 24.04 (המדידות). הסקריפט מתקין עכשיו על Ubuntu 26.04 |
| Whisper | ‏wyoming-vulkan-whisper v0.2.0 עם whisper.cpp 1.9.5, בקונטיינר LXC עם Ubuntu 26.04 |
| הקראה | ‏BlueTTS v3 (‏blue-onnx 3.1.0), ‏Piper + Phonikud (‏phonikud 0.4.1) ו-Kokoro (‏kokoro-onnx 0.6.1) על המעבד, בקונטיינר LXC עם Ubuntu 26.04 ובתוסף ל-Home Assistant 2026.12 |
| תוסף זיהוי הדיבור | התוסף 1.0.1 עם ‏tinyasr-cli 1.3.1. הזמן והזיכרון נמדדו בשרת הזה. מבחן הדיוק רץ על מחשב אחר (‏Intel Core Ultra 9 275HX) |
| מיקרופון ורמקול | ‏ReSpeaker Lite ([המדריך](respeaker-lite.md)) |
| מזגן | ‏Tornado, דרך ‏Athom RF IR Remote (‏ESPHome, פרוטוקול coolix) |
| נתב | ‏GL.iNet GL-MT3000 (Beryl AX), קושחה 4.x |

כרטיסים מובנים אחרים של AMD עם הדרייבר `amdgpu` אמורים לעבוד באותה צורה, אבל לא נבדקו.

## הערות למי שמעתיק או משנה

- **פקודות ההתקנה מורידות את הסקריפטים מהענף `main`.** לכן המאגר חייב להיות ציבורי, והסקריפטים חייבים
  להישאר בתיקייה הראשית בשמות `ollama-amd-lxc.sh`, ‏`whisper-amd-lxc.sh` ו-`hebrew-tts-lxc.sh`.
- **דפי ההגדרות יורדים מהמאגר בזמן ההתקנה והעדכון:** סקריפט ההקראה מוריד את `hebrew-tts/server.py`
  ו-`hebrew-tts/index.html`, וסקריפט ה-Whisper את `whisper-web/server.py` ו-`whisper-web/index.html`. אם מעבירים
  אותם, מעדכנים את הכתובת בראש הסקריפט, במדריך שלו ובקובץ הזה.
- **התוסף מוריד את אותם שני קבצים בזמן הבנייה** (`hebrew-tts-addon/Dockerfile`). ‏Home Assistant בונה אותו מחדש
  רק כשהגרסה ב-`hebrew-tts-addon/config.yaml` עולה, אז אחרי שינוי בשרת מעלים גם אותה.
- **תוסף זיהוי הדיבור מוריד בזמן הבנייה את tinyasr-cli** מהגרסה שלו ב-[start-life/tinyasr-cli](https://github.com/start-life/tinyasr-cli/releases)
  (`TINYASR_CLI_VERSION` ב-`hebrew-stt-addon/Dockerfile`). השרת והדף שלו נמצאים בתוך התוסף
  (‏‎`hebrew-stt-addon/rootfs/opt/stt/`‎), וגם כאן מעלים את הגרסה אחרי שינוי.
- **אל תמחקו את ‎`.gitattributes`‎.** בלעדיו, העלאה מ-Windows עלולה לשמור את הסקריפט עם סיומות שורה של
  Windows, והוא ייכשל ב-Proxmox עם השגיאה ‎`$'\r': command not found`‎.
- **בדיקה אחרי שינוי:** לפתוח בדפדפן
  `https://raw.githubusercontent.com/start-life/Home-Assistant/main/ollama-amd-lxc.sh`.
  צריך לראות את הסקריפט כטקסט רגיל.

## רישיון

‏MIT. ראה [LICENSE](LICENSE).
הסקריפט של Ollama מבוסס על [community-scripts/ProxmoxVE](https://github.com/community-scripts/ProxmoxVE),
גם הוא ברישיון MIT, ולכן הודעת זכויות היוצרים המקורית נשמרת ב-LICENSE.
הסקריפט של Whisper מתקין את [wyoming-vulkan-whisper](https://github.com/frauhottelmann/wyoming-vulkan-whisper)
(MIT) ואת המודל של [ivrit.ai](https://huggingface.co/ivrit-ai) (Apache-2.0), ומוריד אותם מהמקור בזמן ההתקנה.
סקריפט ההקראה מתקין את [BlueTTS](https://github.com/maxmelichov/BlueTTS) (MIT) ואת הקולות שלו, גם הם
מהמקור בזמן ההתקנה. ‏Piper + Phonikud ו-Kokoro (הקוד של [Phonikud](https://github.com/thewh1teagle/phonikud):
MIT, המודלים: לשימוש לא מסחרי) יורדים מהמקור רק כשבוחרים בהם.
תוסף זיהוי הדיבור מריץ את [tinyasr](https://github.com/dkaraush/tinyasr) והמודלים שלו (‏GPL-3.0-or-later) דרך
[tinyasr-cli](https://github.com/start-life/tinyasr-cli) (‏GPL-3.0-or-later), ומוריד אותם בזמן הבנייה ובשימוש.

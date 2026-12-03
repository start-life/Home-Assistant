# ‏Home Assistant: בית חכם מקומי על Proxmox

סקריפטים ומדריכים להפעלת בית חכם **מקומי לגמרי**, בלי ענן, על שרת Proxmox ביתי. המטרה: Home Assistant
עם עוזר קולי בעברית, שכל הרכיבים שלו (מודל שפה, זיהוי דיבור) רצים על המחשב בבית ומנצלים את
הכרטיס הגרפי המובנה.

## מה יש במאגר

| קובץ | מה הוא |
|---|---|
| [`ollama-amd-lxc.sh`](ollama-amd-lxc.sh) | סקריפט שמתקין **Ollama** (מודלי שפה מקומיים) בקונטיינר LXC, עם האצה בכרטיס גרפי מובנה של AMD דרך Vulkan. כולל תפריטים ועדכון |
| [`ollama-amd-lxc.md`](ollama-amd-lxc.md) | **המדריך המלא לסקריפט:** התקנה, כל מסך בתפריט, כל ערך, תוצאות מדידה, חיבור ל-Home Assistant ופתרון תקלות |
| [`whisper-amd-lxc.sh`](whisper-amd-lxc.sh) | סקריפט שמתקין **Whisper** (זיהוי דיבור) בקונטיינר LXC על אותו כרטיס, עם מודל עברי של ivrit.ai. כולל תפריטים, עדכון והחלפת מודל |
| [`whisper-web/`](whisper-web/) | דף ההגדרות של Whisper (`server.py`, ‏`index.html`) שהסקריפט מתקין: מצב, ניסוי של הקלטה, החלפה, הורדה ומחיקה של מודלים |
| [`whisper-amd-lxc.md`](whisper-amd-lxc.md) | **המדריך המלא לסקריפט של Whisper:** כל מסך, המודלים והמדידות, חיבור ל-Home Assistant, עדכון והחלפת מודל |
| [`hebrew-tts-lxc.sh`](hebrew-tts-lxc.sh) | סקריפט שמתקין **הקראה בעברית** (BlueTTS, 15 קולות) בקונטיינר LXC, על המעבד. כולל דף הגדרות בדפדפן לבחירת קול, מהירות ואיכות ולניסוי משפטים |
| [`hebrew-tts-lxc.md`](hebrew-tts-lxc.md) | **המדריך המלא לסקריפט ההקראה:** השוואת הקולות שנבדקו, כל מסך, דף ההגדרות, חיבור ל-Home Assistant ועדכון |
| [`hebrew-tts/`](hebrew-tts/) | השרת (`server.py`) ודף ההגדרות (`index.html`) שהסקריפט מתקין, ו-`samples/`: דוגמאות האזנה מכל מנוע שנבדק |
| [הפרדת רשת IoT ושליטה מלאה מהרשת הראשית בנתב](<הפרדת רשת IoT ושליטה מלאה מהרשת הראשית בנתב.md>) | **מדריך לנתב GL.iNet:** רשת נפרדת למכשירי הבית החכם, חוקי חומת אש מצומצמים ל-Home Assistant, שיקוף גילוי (mDNS), בדיקות וחזרה אחורה |
| [אימות שרת זמן (NTP), יירוט בקשות זמן והסרה בראוטר](<אימות שרת זמן (NTP), יירוט בקשות זמן והסרה בראוטר.md>) | **מדריך לנתב GL.iNet:** הנתב כשרת זמן גם לרשת ה-IoT, ויירוט של בקשות זמן למכשירים עם שרת קבוע בקוד |
| [`LICENSE`](LICENSE) | רישיון MIT |
| `.gitattributes` | שומר את הסקריפטים עם סיומות שורה של לינוקס |

## התקנה מהירה: Ollama עם כרטיס AMD

במעטפת של שרת ה-Proxmox, כ-root:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/start-life/Home-Assistant/main/ollama-amd-lxc.sh)"
```

אותה פקודה משמשת גם לעדכון. הסבר מלא: [ollama-amd-lxc.md](ollama-amd-lxc.md).

**למה לא הסקריפט של community-scripts:** הסקריפט המקורי מתקין על כרטיסי AMD מובנים את ROCm, שלא
תומך בהם, ולא מתקין את דרייבר ה-Vulkan. לכן Ollama רץ שם על המעבד. כאן הוא רץ על הכרטיס: עיבוד
בקשה מהיר פי 5, וכתיבת תשובה מהירה פי 2.

## התקנה מהירה: Whisper בעברית עם כרטיס AMD

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/start-life/Home-Assistant/main/whisper-amd-lxc.sh)"
```

אותה פקודה משמשת גם לעדכון ולהחלפת מודל. אחרי ההתקנה יש גם דף הגדרות בדפדפן (פורט 10301): ניסוי של
הקלטה, והחלפה, הורדה ומחיקה של מודלים. הסבר מלא: [whisper-amd-lxc.md](whisper-amd-lxc.md).

**למה לא התוסף Whisper של Home Assistant:** התוסף רץ על המעבד, בתוך ה-VM של Home Assistant. במדידה
על 20 הקלטות בעברית, הסקריפט הזה (מודל של ivrit.ai על הכרטיס) עשה **פחות ממחצית השגיאות**
(7.1% לעומת 16%), והיה **מהיר פי 10** (0.77 שניות לעומת 8.2).

## התקנה מהירה: הקראה בעברית

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts-lxc.sh)"
```

אותה פקודה משמשת גם לעדכון. הסבר מלא: [hebrew-tts-lxc.md](hebrew-tts-lxc.md).

**למה לא Piper:** ל-Piper, ההקראה הרגילה של Home Assistant, אין קול עברי. מבין 9 קולות עבריים שבדקנו,
BlueTTS נשמע הכי טבעי, קורא מספרים ושעות כמילים, ומילים באנגלית באמצע משפט. תשובה ארוכה של מודל שפה
מתחילה להישמע אחרי פחות מחצי שנייה, כי השרת מקריא משפט אחרי משפט תוך כדי כתיבה.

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
| Home Assistant | ‏HA OS 18.4 ב-VM |
| Ollama | ‏0.40.19 בקונטיינר LXC עם Ubuntu 24.04 |
| Whisper | ‏wyoming-vulkan-whisper v0.2.0 עם whisper.cpp 1.9.5, בקונטיינר LXC עם Ubuntu 26.04 |
| הקראה | ‏BlueTTS v3 (‏blue-onnx 3.1.0) על המעבד, בקונטיינר LXC עם Ubuntu 26.04 |
| נתב | ‏GL.iNet GL-MT3000 (Beryl AX), קושחה 4.x |

כרטיסים מובנים אחרים של AMD עם הדרייבר `amdgpu` אמורים לעבוד באותה צורה, אבל לא נבדקו.

## הערות למי שמעתיק או משנה

- **פקודות ההתקנה מורידות את הסקריפטים מהענף `main`.** לכן המאגר חייב להיות ציבורי, והסקריפטים חייבים
  להישאר בתיקייה הראשית בשמות `ollama-amd-lxc.sh`, ‏`whisper-amd-lxc.sh` ו-`hebrew-tts-lxc.sh`. סקריפט
  ההקראה מוריד גם את `hebrew-tts/server.py` ו-`hebrew-tts/index.html`, וסקריפט ה-Whisper את `whisper-web/server.py`
  ו-`whisper-web/index.html`. אם מעבירים אותם, מעדכנים את
  הכתובת בראש הסקריפט, במדריך שלו ובקובץ הזה.
- **אל תמחקו את `.gitattributes`.** בלעדיו, העלאה מ-Windows עלולה לשמור את הסקריפט עם סיומות שורה של
  Windows, והוא ייכשל ב-Proxmox עם השגיאה `$'\r': command not found`.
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
מהמקור בזמן ההתקנה.

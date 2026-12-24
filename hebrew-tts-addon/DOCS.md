# הקראה בעברית: תוסף ל-Home Assistant

התוסף מקריא בעברית את התשובות של העוזר הקולי, על המעבד של המחשב שמריץ את Home Assistant, בלי ענן.
זה אותו שרת ואותו דף הגדרות כמו ב[קונטיינר ל-Proxmox](https://github.com/start-life/Home-Assistant/blob/main/hebrew-tts-lxc.md).

יש בו שלושה מנועים עבריים. **BlueTTS** פעיל כברירת מחדל, ו-**Piper + Phonikud** ו-**Kokoro** יורדים רק
אם מפעילים אותם ([מנועים](#מנועים)).

באותו מאגר יש גם **Hebrew STT**, זיהוי דיבור על המעבד ([המדריך](https://github.com/start-life/Home-Assistant/blob/main/hebrew-stt-addon/DOCS.md)).
עם שני התוספים, כל העוזר הקולי בעברית רץ בתוך Home Assistant.

## תוסף או קונטיינר?

| | תוסף | קונטיינר ב-Proxmox |
|---|---|---|
| מתאים ל | ‏Home Assistant בלבד: ‏Raspberry Pi, מחשב ייעודי, או VM בלי גישה לשרת | שרת Proxmox שמריץ גם את Home Assistant |
| התקנה | מחנות התוספים | סקריפט במעטפת של Proxmox |
| זיכרון | בא מהזיכרון של Home Assistant. אם זה VM, מגדילים אותו לפי המנועים ([כמה זיכרון](#כמה-זיכרון)) | אותה כמות, ועוד כ-0.1GB למערכת. זיכרון נפרד, עם מגבלה משלו |
| ליבות | הליבות של Home Assistant, כולל אלה שהוא לא משתמש בהן ברגע זה | כמה שמגדירים, בלי לגעת ב-VM |
| אחסון | כ-0.7GB לתוכנה, ועוד המנועים | כ-1.2GB למערכת ולתוכנה, ועוד המנועים |
| מהירות | עם אותם משאבים, מהיר ב-10% (BlueTTS) עד 25% (Piper + Phonikud) ([מה נמדד](#מה-נמדד)) | |
| דף ההגדרות | בתפריט הצד של Home Assistant | כתובת נפרדת בפורט 10201 |
| הפעלה וכיבוי של מנועים | באפשרויות התוסף | בדף ההגדרות |
| מחיקה של מנוע כבוי | באפשרות **מחיקת מודלים**, או בדף ההגדרות | בדף ההגדרות |
| גיבוי | ההגדרות נכנסות לגיבוי של Home Assistant | גיבוי של Proxmox |
| הפעלה מחדש של Home Assistant | גם ההקראה מופעלת מחדש | ההקראה לא נפגעת |
| הסרה | בלי שאריות ([הסרה](#הסרה)) | מוחקים את הקונטיינר |

לא מתקינים את שניהם: בוחרים אחד.

### מה נמדד

אותו שרת, אותן ספריות ואותם משפטים, על אותו מחשב (Ryzen 7 8845HS). כל מנוע נמדד פעמיים, לסירוגין
בתוסף ובקונטיינר. כל אחד קיבל בדיוק את מה שקונטיינר ההקראה תופס:
- **קונטיינר:** ‏3GB ו-4 ליבות משלו.
- **תוסף:** ה-VM של Home Assistant גדל מ-4GB ו-2 ליבות ל-7GB ו-6 ליבות. התוסף של Whisper היה כבוי,
  כי הזיהוי רץ בקונטיינר ([Whisper בקונטיינר](https://github.com/start-life/Home-Assistant/blob/main/whisper-amd-lxc.md)).

| | קונטיינר | תוסף |
|---|---|---|
| ‏BlueTTS, משפט של 75 תווים | ‏1.04–1.05 שנ' | ‏0.93–0.95 שנ' |
| ‏BlueTTS, משפט של 16 תווים | ‏0.41–0.43 שנ' | ‏0.36–0.37 שנ' |
| ‏Piper + Phonikud, משפט של 75 תווים | ‏0.32–0.33 שנ' | ‏0.25 שנ' |
| זיכרון, ‏BlueTTS ו-Piper + Phonikud בזיכרון | ‏2.7GB, ועוד כ-0.1GB למערכת | ‏2.7GB. ב-VM נשארו 3.2GB פנויים |
| אחסון | ‏3.4GB: מערכת הפעלה 0.84GB, תוכנה 0.32GB, מנועים 2.25GB | ‏2.9GB: תוכנה 0.65GB, מנועים 2.25GB |

- **עם אותם משאבים, התוסף מהיר יותר:** בכ-10% עם BlueTTS ובכ-25% עם Piper + Phonikud. ההקראה משתמשת
  גם בליבות של Home Assistant כשהן פנויות, ו-Home Assistant רוב הזמן לא עסוק. קונטיינר נעול על
  הליבות שלו: ‏Proxmox מצמיד אותו לתהליכוני מעבד קבועים, ושניים מהם יכולים להיות על אותה ליבה פיזית.
- **התוסף חוסך כ-0.5GB אחסון**, כי אין לו מערכת הפעלה נפרדת.
- **מה שקובע הוא הזיכרון.** בבדיקה קודמת, ב-VM של 5GB בלי תוספת, ‏BlueTTS ו-Whisper כתוספים לא נכנסו
  יחד: ‏Whisper נסגר בגלל חוסר זיכרון כל 3–4 שניות, ‏Home Assistant עבר ל-swap, וההקראה הייתה איטית פי
  2.5.
- ‏**2GB נוספים לא מספיקים ל-BlueTTS ול-Piper + Phonikud יחד**, גם בקונטיינר: הוא מילא את הזיכרון ואת
  ה-swap ונתקע.
- **מסקנה: מי שיכול להגדיל את ה-VM ([כמה זיכרון](#כמה-זיכרון)), עדיף התוסף:** מהיר יותר, חוסך אחסון,
  מנוהל ומגובה מתוך Home Assistant, ונמחק בלי שאריות. קונטיינר עדיף כשאי אפשר להגדיל את ה-VM, או כשרוצים
  שההקראה תהיה מבודדת מ-Home Assistant. היתרון שלו בזמן הפעלה מחדש של Home Assistant קטן, כי בלי
  Home Assistant העוזר הקולי ממילא לא עובד.

**הורדה:** ‏BlueTTS כ-4 דקות, ‏Piper + Phonikud כ-2 דקות, ‏Kokoro דקה עד 2. זה תלוי באינטרנט.

## מנועים

נבדקו על 6 ליבות של Ryzen, על 16 משפטים של בית חכם. "שגיאות" הן המילים ש-Whisper שמע אחרת מהמקור,
כלומר כמה ההקראה **מובנת**. כמה היא **נעימה** נבדק בהאזנה. ההשוואה המלאה:
[איך נבחר המודל](https://github.com/start-life/Home-Assistant/blob/main/hebrew-tts-lxc.md#איך-נבחר-המודל).

| מנוע | קולות | משפט קצר | הורדה | זיכרון | שגיאות | רישיון |
|---|---|---|---|---|---|---|
| ‏**BlueTTS** (פעיל כברירת מחדל) | ‏15: 7 גברים, 8 נשים | ‏0.53 שנ' | ‏1.8GB | ‏2.0GB | ‏8.5% | ‏MIT |
| ‏**Piper + Phonikud** | ‏3 גברים: מיכאל, שאול, בסיסי | ‏0.15 שנ' | ‏0.5GB | ‏0.8GB | ‏9.6–11.7% | לשימוש לא מסחרי |
| ‏**Kokoro** | גבר אחד: שאול | ‏0.68 שנ' | ‏0.6GB | ‏0.9GB | ‏10.6% | לשימוש לא מסחרי |

הזיכרון בטבלה הוא של כל מנוע לבד. כמה תופסים כמה מנועים יחד: [כמה זיכרון](#כמה-זיכרון).

- ‏**BlueTTS** נשמע הכי טבעי, וקורא שעות ומספרים כמו שמדברים: "07:30" נקרא "שבע וחצי". מילים באנגלית
  באמצע משפט נקראות באנגלית.
- ‏**Piper + Phonikud** מהיר פי 4 וחסכוני פי 3, ומתאים למחשב חלש כמו Raspberry Pi. אבל הוא נשמע שטוח
  ורובוטי יותר, ו-"07:30" יוצא "שבע ו-30 דקות".
- ‏**Kokoro** חסכוני בזיכרון, אבל לא מהיר יותר מ-BlueTTS, ויש לו קול אחד.

**רישיון:** הקוד של Piper + Phonikud ושל Kokoro פתוח, אבל המודלים שלהם מיועדים לשימוש לא מסחרי. בבית
זה בסדר. התוסף לא מפיץ אותם: הם יורדים מהמקור, רק אם מפעילים אותם.

### דוגמאות להאזנה

לחיצה על מספר משמיעה את ההקלטה בדפדפן. כל ההקלטות (16 משפטים מכל קול):
[hebrew-tts/samples](https://github.com/start-life/Home-Assistant/tree/main/hebrew-tts/samples).

| מנוע וקול | "הדוד… לכבות אותו?" | "בוקר טוב! היום צפוי…" | "השעה 07:30…" |
|---|---|---|---|
| ‏BlueTTS דוד | [03](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/bluetts-david/03.mp3) | [06](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/bluetts-david/06.mp3) | [16](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/bluetts-david/16.mp3) |
| ‏BlueTTS נועה | [03](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/bluetts-noa/03.mp3) | [06](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/bluetts-noa/06.mp3) | [16](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/bluetts-noa/16.mp3) |
| ‏BlueTTS יעל | [03](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/bluetts-yael/03.mp3) | [06](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/bluetts-yael/06.mp3) | [16](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/bluetts-yael/16.mp3) |
| ‏Piper + Phonikud מיכאל | [03](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/phonikud-piper-michael/03.mp3) | [06](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/phonikud-piper-michael/06.mp3) | [16](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/phonikud-piper-michael/16.mp3) |
| ‏Piper + Phonikud שאול | [03](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/phonikud-piper-shaul/03.mp3) | [06](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/phonikud-piper-shaul/06.mp3) | [16](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/phonikud-piper-shaul/16.mp3) |
| ‏Piper + Phonikud בסיסי | [03](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/phonikud-piper-default/03.mp3) | [06](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/phonikud-piper-default/06.mp3) | [16](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/phonikud-piper-default/16.mp3) |
| ‏Kokoro שאול | [03](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/kokoro-shaul/03.mp3) | [06](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/kokoro-shaul/06.mp3) | [16](https://raw.githubusercontent.com/start-life/Home-Assistant/main/hebrew-tts/samples/kokoro-shaul/16.mp3) |

ההקלטות של BlueTTS נוצרו במהירות 1.0 ועם 8 צעדים. ברירת המחדל בתוסף היא 1.15 ו-16 צעדים.

## דרישות

- ‏**מעבד 64 ביט:** ‏`amd64` (מחשב רגיל) או `aarch64` (‏Raspberry Pi 4 או 5 עם מערכת 64 ביט).
- ‏**זיכרון פנוי:** לפי המנועים שמשתמשים בהם. עם BlueTTS לבד, כ-2.5GB ([כמה זיכרון](#כמה-זיכרון)).
- ‏**דיסק:** כ-**0.7GB** לתוכנה, ועוד ההורדות של המנועים הפעילים (בטבלה למעלה).
- **אינטרנט בהפעלה הראשונה**, ובכל פעם שמפעילים מנוע חדש.

### כמה זיכרון

נמדד בתוסף, אחרי הקראה בכל מנוע, בדיוק int8 (ברירת המחדל). ב-fp32, ‏BlueTTS תופס כ-0.3GB יותר.
יש שלושה מנועים, וכל אחד מופעל במתג משלו באפשרויות התוסף. שורה עם כמה מנועים היא כמה מתגים מופעלים יחד.

| מנועים פעילים ובשימוש | זיכרון | כמה להוסיף ל-VM של Home Assistant |
|---|---|---|
| ‏BlueTTS | ‏2.0GB | ‏2.5GB |
| ‏Piper + Phonikud | ‏0.8GB | ‏1.5GB |
| ‏Kokoro | ‏0.9GB | ‏1.5GB |
| ‏Piper + Phonikud, וגם Kokoro | כ-1.0GB (חישוב) | ‏1.5GB |
| ‏BlueTTS, וגם Piper + Phonikud | ‏2.8GB | ‏3.5GB |
| ‏BlueTTS, וגם Kokoro | כ-2.9GB (חישוב) | ‏3.5GB |
| שלושת המנועים | ‏2.9GB | ‏3.5GB |

**איך לחשב:**
- ‏**BlueTTS:** כ-2GB.
- **המנוע Piper + Phonikud והמנוע Kokoro** משתמשים באותו מודל ניקוד (Phonikud, כ-0.7GB). הראשון מביניהם תופס
  0.8–0.9GB, והשני מוסיף רק כ-0.15GB.
- **כמה להוסיף:** הזיכרון של המנועים, ועוד כחצי GB מרווח. בבדיקה, VM של 5GB עם התוסף של Whisper הוגדל
  ב-3GB, ושלושת המנועים רצו בלי swap ועם 1GB פנוי.
- **רק מה שבשימוש נטען:** מנוע נטען לזיכרון כשמשתמשים בקול שלו בפעם הראשונה, ונשאר שם עד שהתוסף מופעל
  מחדש. יוצא מן הכלל: המנוע של קול ברירת המחדל נטען כבר כשהתוסף עולה. מנוע פעיל שאף עוזר קולי לא
  משתמש בקולות שלו לא תופס זיכרון, ולכן מחשבים לפי המנועים שבאמת בשימוש.

**מהירות:** על 6 ליבות של Ryzen, משפט קצר עם BlueTTS לוקח 0.7 שניות בהגדרות ברירת המחדל. על Raspberry
Pi זה לא נמדד, וזה יהיה איטי יותר.

## התקנה

1. מוסיפים את המאגר לחנות התוספים בלחיצה:

   [![הוספת המאגר ל-Home Assistant](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fstart-life%2FHome-Assistant)

   או ידנית: **הגדרות ← תוספים ← חנות התוספים ← ⋮ ← מאגרים**, ומדביקים:
   ```
   https://github.com/start-life/Home-Assistant
   ```
2. מרעננים את החנות, פותחים את **Hebrew TTS** ולוחצים **התקנה**.
   ‏Home Assistant בונה את התוסף על המחשב. במחשב רגיל זה לקח 4 דקות.
3. **לפני ההפעלה, אם רוצים מנוע אחר:** בלשונית **הגדרות** של התוסף מסמנים או מבטלים מנועים
   ([אפשרויות התוסף](#אפשרויות-התוסף)), ושומרים.
4. לוחצים **הפעלה**. בהפעלה הראשונה התוסף מוריד את המנועים הפעילים (BlueTTS: כ-1.8GB). ההתקדמות
   מופיעה בלשונית **יומן**. כשהכול מוכן מופיעה השורה `Wyoming server on tcp://0.0.0.0:10200`.

## חיבור לעוזר הקולי

1. ‏Home Assistant מזהה את התוסף לבד: ב**הגדרות ← מכשירים ושירותים** מופיע **Wyoming Protocol** תחת
   "התגלו". לוחצים **הגדרה** ומאשרים. אם זה לא מופיע, מפעילים מחדש את התוסף.
2. **הגדרות ← עוזרים קוליים ←** העוזר שלך **← המרת טקסט לדיבור:** ‏`hebrew-tts`. שפה: עברית.
3. **קול:** "ברירת מחדל (מדף ההגדרות)" כדי להחליף קול מהדף, או קול מסוים כדי לקבע אותו לעוזר הזה.
   הקולות של BlueTTS בשמות שלהם (`david`, ‏`noa`...). של המנועים האחרים: ‏`phonikud-michael`,
   ‏`phonikud-shaul`, ‏`phonikud-base`, ‏`kokoro-shaul`.

## דף ההגדרות

בתפריט הצד של Home Assistant: **קול עברי**. אם הוא לא שם, מפעילים **הצגה בסרגל הצד** בדף התוסף.

בדף בוחרים קול, מהירות, צעדים, דיוק, הפסקה בין משפטים ועוצמה, ומנסים משפטים. הצעדים והדיוק הם של
BlueTTS בלבד. בכרטיס **מנועי הקראה** רואים איזה מנוע פעיל, איזה כבוי ואיזה בזיכרון, ויש כפתור **מחק**
למנוע כבוי. מפעילים ומכבים מנועים באפשרויות התוסף, לא בדף. ההסבר על כל ערך:
[מה יש בדף](https://github.com/start-life/Home-Assistant/blob/main/hebrew-tts-lxc.md#מה-יש-בדף).

- רק מי שמחובר ל-Home Assistant יכול לפתוח את הדף. הסיסמה שבדף לא נחוצה כאן, אבל אפשר להגדיר אותה.
- ההגדרות נשמרות בתוסף ונכנסות לגיבוי של Home Assistant.

## אפשרויות התוסף

בלשונית **הגדרות** של התוסף. שינוי נכנס לתוקף אחרי **הפעלה מחדש** של התוסף:

| אפשרות | ברירת מחדל | מה עושה |
|---|---|---|
| ‏BlueTTS | פעיל | המנוע הראשי |
| ‏Piper + Phonikud | כבוי | מנוע מהיר וחסכוני |
| ‏Kokoro | כבוי | מנוע חסכוני בזיכרון |
| מחיקת מודלים | ‏(ריק) | מנועים כבויים למחיקה מהדיסק ([למטה](#מחיקה)) |
| בדיקת עדכונים | פעיל | בכל הפעלה בודק אם יש קבצים מעודכנים למנועים הפעילים, ומוריד רק מה שהשתנה. בלי אינטרנט ממשיך עם מה שכבר הורד |
| ליבות מעבד | ‏`0` | ‏0 = אוטומטי (ליבות המחשב, עד 8). יותר ליבות = תשובה מהירה יותר |
| יומן מפורט | כבוי | רושם ביומן כל משפט וכמה זמן לקח |

### הפעלה וכיבוי

- **מנוע שמפעילים** יורד בהפעלה הבאה של התוסף, אם הוא עוד לא על הדיסק. הקולות שלו מגיעים ל-Home Assistant.
- **מנוע שמכבים** נעלם מרשימת הקולות, אבל **הקבצים שלו נשארים**. כך אפשר להחליף בין מנועים בלי להוריד
  שוב: מכבים אחד, מפעילים אחר, ומפעילים מחדש את התוסף.
- אם הקול שנבחר בדף היה של מנוע שכובה, הקול חוזר לקול הראשון של מנוע פעיל.
- צריך להשאיר לפחות מנוע אחד פעיל.
- **אפשר כמה מנועים פעילים יחד.** כל הקולות שלהם מופיעים ב-Home Assistant, וכל עוזר קולי או אוטומציה
  בוחרים קול. כל מנוע נטען לזיכרון רק כשמשתמשים בקול שלו, ונשאר שם עד הפעלה מחדש של התוסף, אז
  שני מנועים שבשימוש תופסים את הזיכרון של שניהם ([דרישות](#דרישות)).
- **אחרי שינוי**, כדי ש-Home Assistant יראה את רשימת הקולות החדשה: **הגדרות ← מכשירים ושירותים ←
  Wyoming Protocol ← ⋮ ← טעינה מחדש**.

### מחיקה

מחיקה מפנה את המקום בדיסק. מוחקים רק מנוע **כבוי**, באחת משתי דרכים:
- **באפשרויות התוסף:** ב**מחיקת מודלים** בוחרים את המנועים, שומרים ומפעילים מחדש את התוסף. המחיקה
  קורית בהפעלה, והבחירה מתאפסת לבד. מנוע שנבחר אבל עדיין פעיל לא נמחק, וביומן מופיעה אזהרה.
- **בדף ההגדרות:** בכרטיס **מנועי הקראה**, **מחק** ליד מנוע כבוי. נמחק מיד.

מנוע שנמחק יורד שוב אם מפעילים אותו.

**פורט 10200:** סגור כברירת מחדל, כי Home Assistant מתחבר לתוסף ברשת הפנימית. פותחים אותו רק כדי
להשתמש בקול משרת Home Assistant אחר.

## עדכון

- ‏**התוסף:** ‏Home Assistant בודק את המאגר ב-GitHub מדי פעם, ומיד כשלוחצים "בדוק עדכונים" בחנות
  התוספים. עדכון מופיע כשמספר הגרסה עולה, ומה השתנה כתוב בחלון העדכון ובקישור **יומן שינויים** בדף התוסף
  ([CHANGELOG.md](CHANGELOG.md)). בעדכון, ‏Home Assistant בונה את התוסף מחדש. ההגדרות והמנועים נשארים.
- ‏**המנועים:** נבדקים בכל הפעלה, אם "בדיקת עדכונים" פעיל.
- **תוסף שהותקן מתיקייה מקומית** (‏`addons/local`) לא מתעדכן מ-GitHub. כדי לקבל עדכונים, מתקינים מהמאגר.

## הסרה

**הגדרות ← תוספים ← Hebrew TTS ← הסר.** ‏Home Assistant מוחק את כל מה שהתוסף יצר:

| מה | איפה | גודל |
|---|---|---|
| קובצי המנועים, ההגדרות והסיסמה | תיקיית הנתונים של התוסף (‏‎`/data`‎) | עד 2.9GB |
| התוכנה | האימג' שנבנה, ומטמון הבנייה שלו | כ-0.65GB |
| דף ההגדרות | תפריט הצד | |
| ההודעה על שרת חדש | התראות Home Assistant | |

התוסף לא כותב לשום מקום אחר: לא ל-‎`/config`‎, לא ל-‎`/share`‎ ולא ל-‎`/addon_configs`‎.

**מה נשאר, ומוחקים ביד:**
1. אם הוספתם את התוסף כשירות Wyoming: **הגדרות ← מכשירים ושירותים ← Wyoming Protocol** ← הרשומה של
   התוסף ← **מחק**.
2. בעוזר הקולי (**הגדרות ← עוזרים קוליים**), בוחרים מנוע הקראה אחר. אחרת אין תשובה קולית.
3. אם לא נשאר מהמאגר תוסף נוסף: **חנות התוספים ← ⋮ ← מאגרים** ← מוחקים את
   ‏`https://github.com/start-life/Home-Assistant`.
4. אם הגדלתם את ה-VM בשביל התוסף, אפשר להחזיר את הזיכרון ([כמה זיכרון](#כמה-זיכרון)).

## גיבוי

הגיבוי של Home Assistant כולל את ההגדרות ואת הסיסמה, בלי קבצי המנועים. אחרי שחזור, התוסף מוריד את
המנועים הפעילים מחדש בהפעלה הראשונה.

## פתרון תקלות

| מה רואים ביומן | מה עושים |
|---|---|
| ‏`Not every engine could be downloaded` | ל-Home Assistant אין אינטרנט. התוסף עולה עם מה שכבר הורד. בודקים את החיבור ומפעילים מחדש |
| ‏`No engine is installed` | אף מנוע לא הורד, בדרך כלל כי אין אינטרנט. בודקים את החיבור ומפעילים מחדש |
| ‏`No engine is turned on` | כל המנועים כבויים באפשרויות. מפעילים לפחות אחד |
| ‏‎`... is on, so it was not deleted`‎ | ב**מחיקת מודלים** נבחר מנוע פעיל. מכבים אותו, בוחרים אותו שוב ומפעילים מחדש |
| התוסף נעצר מיד אחרי ההפעלה, אחרי שינוי דיוק, או כשמשתמשים בקול של מנוע נוסף | חסר זיכרון. חוזרים ל-int8, משתמשים בפחות מנועים, או מגדילים את הזיכרון של ה-VM |
| תוסף אחר (למשל Whisper) נעצר ועולה שוב ושוב, ו-Home Assistant איטי | חסר זיכרון ב-VM ([מה נמדד](#מה-נמדד)). מכבים את BlueTTS ומשתמשים ב-Piper + Phonikud, או מגדילים את הזיכרון של ה-VM |
| ההקראה איטית | פחות צעדים (8) בדף ההגדרות, יותר ליבות ל-Home Assistant, או Piper + Phonikud |
| קולות חדשים לא מופיעים ב-Home Assistant | טעינה מחדש של Wyoming Protocol (ראו [אפשרויות התוסף](#אפשרויות-התוסף)) |
| ‏Wyoming Protocol לא מופיע תחת "התגלו" | מפעילים מחדש את התוסף. אם עדיין לא: **הוספת שילוב ← Wyoming Protocol**, ‏Host: השם שמופיע בדף ההגדרות, ‏Port: ‏`10200` |
| הדף ריק או "403" | פותחים אותו מתפריט הצד של Home Assistant, לא מכתובת ישירה |

## מקור ורישיון

- התוסף: MIT, ‏[start-life/Home-Assistant](https://github.com/start-life/Home-Assistant).
- ‏[BlueTTS](https://github.com/maxmelichov/BlueTTS) והקולות שלו: MIT.
- ‏[Phonikud](https://github.com/thewh1teagle/phonikud) (הקוד: MIT) והמודלים של Piper + Phonikud
  ו-[Kokoro עברית](https://huggingface.co/thewh1teagle/kokoro-hebrew-nc): לשימוש לא מסחרי.

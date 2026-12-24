# ‏ReSpeaker Lite כעוזר קולי ל-Home Assistant

> חלק מהמאגר [start-life/Home-Assistant](README.md). איך לצרוב ל-ReSpeaker Lite קושחה שהופכת אותו
> למיקרופון ורמקול של העוזר הקולי בעברית, ולחבר אותו ל-Home Assistant.

**נבדק עם:** קושחה formatBCE 2026.12.0, שבב שמע 1.1.0, Home Assistant 2026.11.3, המכשיר ברשת IoT
נפרדת. מסוף הדיבור ועד שהתשובה מתחילה להישמע עובר בערך שנייה.

---

## תוכן

1. [שני שבבים, שתי קושחות](#שני-שבבים-שתי-קושחות)
2. [צריבת הקושחה](#צריבת-הקושחה)
3. [חיבור ל-Home Assistant](#חיבור-ל-home-assistant)
4. [מילת ההפעלה והרגישות](#מילת-ההפעלה-והרגישות)
5. [רשת וחומת אש](#רשת-וחומת-אש)
6. [יומן המכשיר](#יומן-המכשיר)
7. [פתרון תקלות לפי היומן](#פתרון-תקלות-לפי-היומן)

---

## שני שבבים, שתי קושחות

| שבב | מה הוא עושה | שקע USB-C לצריבה | הקושחה |
|---|---|---|---|
| ‏**XIAO ESP32-S3** (הלוח הקטן) | ‏Wi-Fi, ESPHome, מילת ההפעלה, ניגון | של ה-XIAO | [formatBCE](https://github.com/formatBCE/Respeaker-ESPHome-integration) |
| ‏**XMOS XU316** (הלוח הגדול) | עיבוד שמע: ביטול הד, הנחתת רעשים | של הלוח הגדול, ליד שקע ה-3.5 מ"מ | ‏I2S 48kHz, גרסה 1.1.0 ומעלה |

**למה formatBCE:** היא מתוחזקת, וגם Seeed מפנים אליה. הקוד שבמדריך של Seeed עצמו נשבר בגרסאות
החדשות של ESPHome. שאר הגרסאות הקהילתיות ישנות, ניסיוניות או תלויות בענן.

**על המכשיר אין מודל דיבור.** הוא מזהה את מילת ההפעלה ומזרים את הקול ל-Home Assistant. הזיהוי
([Whisper](whisper-amd-lxc.md), או [התוסף על המעבד](hebrew-stt-addon/DOCS.md)) וההקראה ([BlueTTS](hebrew-tts-lxc.md))
רצים בשרת.

---

## צריבת הקושחה

ברוב המקרים מספיקים שלבים 1 ו-2. ה-ESP32 מעדכן את שבב השמע בעצמו.

**לפני שמתחילים:**
- מחשב עם Edge או Chrome. הצריבה עובדת דרך הדפדפן, ו-Firefox לא תומך.
- כבל USB-C **עם נתונים**. כבל טעינה בלבד לא יראה את המכשיר.
- **הלחמה של USR אל D2 ו-MUTE אל D3** ([ההסבר של formatBCE](https://github.com/formatBCE/Respeaker-ESPHome-integration/blob/main/readme/lite/README.md)).
  בלי זה הכפתורים לא עובדים, והפין של USR "צף" ומדמה לחיצות. אפשר לצרוב גם לפני ההלחמה.

### שלב 1: צריבת ה-ESP32

1. מחברים את **ה-USB-C של ה-XIAO** (הלוח הקטן) למחשב.
2. פותחים את **[אתר ההתקנה של formatBCE](https://formatbce.github.io/Respeaker-ESPHome-integration/lite/)**.
3. ‏**Connect**, בוחרים את המכשיר (בדרך כלל `USB JTAG/serial debug unit`), ושוב **Connect**.
4. ‏**Install**. בצריבה ראשונה מאשרים מחיקה (**Erase**).
5. מחכים לסיום, דקה עד שתיים. **לא לנתק באמצע.**
6. האתר מציע להגדיר **Wi-Fi**. בוחרים רשת ומזינים סיסמה. ה-ESP32 תומך רק ב-2.4GHz.

**אם Connect לא מוצא את המכשיר:** מנסים כבל אחר. אם זה לא עוזר, נכנסים למצב צריבה: מחזיקים את הכפתור
**B** (BOOT) **שעל ה-XIAO**, מחברים את הכבל, ומשחררים ([ההסבר של Seeed](https://wiki.seeedstudio.com/xiao_esp32s3_getting_started/#bootloader-mode)).
אחרי הצריבה מנתקים ומחברים שוב.

**אם אתר ההתקנה לא עובד: צריבה מקובץ דרך ESPHome Web.**
1. ב[דף הגרסה האחרונה](https://github.com/formatBCE/Respeaker-ESPHome-integration/releases/latest), תחת
   **Assets**, מורידים את `lite-firmware-esp32s3-<version>.bin`. **לא** את ‎`.ota.bin`‎, ולא את הקבצים של koala
   או xvf3800, שהם לוחות אחרים.
2. פותחים את [ESPHome Web](https://web.esphome.io/), לוחצים **Connect** ובוחרים את המכשיר.
3. ‏**Install**, בוחרים את הקובץ, ומחכים לסיום.
4. את ה-Wi-Fi מגדירים אחר כך באתר ההתקנה של formatBCE: **Connect** ואז **Change Wi-Fi**.

**החלפת רשת בהמשך:** מחברים בכבל, אותו אתר, **Connect** ואז **Change Wi-Fi**. לא צריך לצרוב שוב.

### שלב 2: בדיקת שבב השמע

אחרי ש[מחברים את המכשיר ל-Home Assistant](#חיבור-ל-home-assistant), בודקים בדף המכשיר את החיישן
**XMOS firmware version**:

| הגרסה | מה עושים |
|---|---|
| **1.1.0 ומעלה** | כלום. הכול מוכן |
| **1.0.8 עד 1.0.9** | מחכים. ה-ESP32 צורב את שבב השמע לבד: הנורית מהבהבת בלבן ואז ירוק. **לא לנתק בזמן הלבן** |
| **מתחת ל-1.0.8**, או הנורית מראה שגיאה | שלב 3. ה-ESP32 לא מעדכן גרסאות כאלה, כי זה עלול למחוק את קושחת המפעל ([#94](https://github.com/formatBCE/Respeaker-ESPHome-integration/issues/94)) |

### שלב 3: עדכון ידני של שבב השמע

רק אם שלב 2 הפנה לכאן. **המדריך הרשמי של Seeed:** [reSpeaker Lite: Update firmware](https://wiki.seeedstudio.com/reSpeaker_usb_v3/#update-firmware),
ובמאגר שלהם [מדריך DFU](https://github.com/respeaker/ReSpeaker_Lite/blob/master/xmos_firmwares/dfu_guide.md) עם הפלט של כל פקודה.
למטה אותו תהליך ב-Windows, עם הקובץ שהקושחה של formatBCE צריכה.

**1. מורידים לאותה תיקייה:**
- הקושחה: [`respeaker_lite_i2s_dfu_firmware_48k_v1.1.0.bin`](https://github.com/formatBCE/Respeaker-ESPHome-integration/raw/main/respeaker_lite_i2s_dfu_firmware_48k_v1.1.0.bin)
- תוכנת הצריבה: [`dfu-util-0.11-binaries.tar.xz`](https://dfu-util.sourceforge.net/releases/dfu-util-0.11-binaries.tar.xz)

**2. פותחים את dfu-util:** בתיקייה, קליק ימני > **Open in Terminal**:

```powershell
tar -xf dfu-util-0.11-binaries.tar.xz
copy .\dfu-util-0.11-binaries\win64\* .
```

* ‏**`tar -xf`**: פותח את הארכיון.
* ‏**`copy`**: מעתיק את `dfu-util.exe` לתיקייה, ליד קובץ הקושחה.

**3. מחברים את ה-USB-C של הלוח הגדול**, ליד שקע ה-3.5 מ"מ, ובודקים שהמכשיר נראה:

```powershell
.\dfu-util.exe -l
```

* **תקין:** שורות ‎`Found DFU: [2886:0019]`‎ עם `DFU FACTORY` ו-`DFU UPGRADE`.
* ‏**`LIBUSB_ERROR_NOT_SUPPORTED`:** חסר דרייבר. ב-[Zadig](https://zadig.akeo.ie/): **Options** > **List All
  Devices**, בוחרים `ReSpeaker Lite`, בוחרים **WinUSB**, ו-**Install Driver**. אחר כך מנתקים, מחברים, ובודקים שוב.
* **אין שורות:** מחובר השקע של ה-XIAO, או כבל טעינה בלבד.

**4. צורבים:**

```powershell
.\dfu-util.exe -R -e -a 1 -D respeaker_lite_i2s_dfu_firmware_48k_v1.1.0.bin
```

* ‏**‎`-a 1`‎**: כותב למחיצת העדכון. קושחת המפעל שבמחיצה 0 נשארת כגיבוי, ולכן אם הצריבה נקטעת פשוט מריצים שוב.
* ‏**‎`-D`‎**: הקובץ לצריבה. **‎`-R -e`‎**: מאתחל את השבב בסוף.
* הצריבה הצליחה אם בסוף כתוב **‎`Done!`‎**. האזהרה `Invalid DFU suffix signature` רגילה.

**5.** מחברים את המכשיר לחשמל ובודקים שוב את **XMOS firmware version**.

### עדכונים בהמשך

- **יש למכשיר אינטרנט:** עדכון מופיע בדף המכשיר ב-Home Assistant.
- **רשת IoT בלי אינטרנט:** מעדכנים בכבל דרך [אתר ההתקנה](https://formatbce.github.io/Respeaker-ESPHome-integration/lite/),
  **בלי** לאשר Erase, כדי שה-Wi-Fi וההגדרות יישמרו.
- **שבב השמע** מתעדכן לבד יחד עם הקושחה.

---

## חיבור ל-Home Assistant

1. **הגדרות** > **מכשירים ושירותים**. המכשיר מופיע תחת **התגלו** (`respeaker-lite-xxxxxx`). **הגדר**, **שלח**.
   אם הוא ברשת אחרת והגילוי לא עובד: **הוספת אינטגרציה** > **ESPHome**, וכתובת ה-IP שלו.
2. בדף המכשיר, **Configuration** > **Assistant**: בוחרים את העוזר הקולי. בעוזר עצמו (**הגדרות** >
   **עוזרים קוליים**):

   | שדה | ערך |
   |---|---|
   | שפה | עברית |
   | סוכן שיחה | ‏**Home Assistant**, או Ollama אם הוא פועל |
   | העדפה לטיפול מקומי בפקודות | מופעל |
   | דיבור לטקסט | ‏Whisper מהקונטיינר, או `hebrew-stt` מהתוסף |
   | טקסט לדיבור | ההקראה, מהקונטיינר או מהתוסף (`hebrew-tts`) |

   סוכן שיחה שלא זמין מחזיר שגיאה בכל פקודה שלא זוהתה מקומית (`Error preparing LLM API`).
3. **שיוך לחדר:** בדף המכשיר, בעיפרון שליד השם, בוחרים **אזור**. אז "תדליק את האור" מדליק את האור בחדר
   שבו המכשיר עומד.
4. **עוצמת השמע** נשלטת מנגן המדיה של המכשיר ב-Home Assistant. אין כפתור עוצמה על הלוח.

---

## מילת ההפעלה והרגישות

**בחירה:** **Configuration** > **Wake word**. האפשרויות: **Okay Nabu** (ברירת מחדל), **Hey Jarvis**, Hey
Mycroft, Kenobi. אין מודל מוכן בעברית. אומרים את המילה באנגלית וממשיכים בעברית.

**רגישות:** **Configuration** > **Wake word sensitivity**. ככל שהסף נמוך יותר, המכשיר קולט מרחוק יותר,
אבל גם מתעורר סתם יותר:

| רמה | Okay Nabu | Hey Jarvis |
|---|---|---|
| ‏Slightly sensitive (ברירת מחדל) | 0.85 | 0.97 |
| Moderately sensitive | 0.69 | 0.92 |
| Very sensitive | 0.56 | 0.83 |

אצלנו, ב-Slightly sensitive, ‏Hey Jarvis זוהה מקרוב בציון 0.97 עד 1.00, ומעט רחוק יותר כבר לא. כדאי
להתחיל ב-**Moderately**, לעלות ל-**Very** אם מרחוק הוא לא מגיב, ולרדת אם הוא מתעורר סתם.
**Okay Nabu** קולט מרחוק טוב יותר מ-Hey Jarvis.

---

## רשת וחומת אש

אם המכשיר ברשת IoT נפרדת, לפי [מדריך הפרדת הרשת](<הפרדת רשת IoT ושליטה מלאה מהרשת הראשית בנתב.md>),
הוא צריך את שלושת החוקים שם. הנקודה החשובה: **חוק 2 חייב לפתוח את הפורט ש-Home Assistant באמת מאזין
בו.** המכשיר מוריד ממנו את קובץ התשובה. אצלנו זה פורט **80**, לא 8123. כשנפתח רק 8123, הפקודות
התבצעו אבל לא נשמעה תשובה.

---

## יומן המכשיר

באתר ההתקנה: **Connect** ואז **Logs**.

**חיבור היומן בכבל מאתחל את המכשיר** (ביומן: `Reset Reason: USB peripheral`). אחרי אתחול, התשובה
הראשונה עלולה להיכשל (`error 12` בטבלה למטה). בשימוש רגיל מחברים את המכשיר למטען, לא למחשב.

---

## פתרון תקלות לפי היומן

כל השורות כאן הופיעו אצלנו בזמן ההתקנה.

| מה מופיע ביומן | מה קרה | מה עושים |
|---|---|---|
| ‏‎`Failed to connect to URL: http://192.168.8.171/api/...`‎ ו-`Connection reset by peer` | חומת האש חוסמת את הורדת התשובה מ-Home Assistant | לפתוח בחוק 2 את הפורט של Home Assistant ([רשת וחומת אש](#רשת-וחומת-אש)) |
| ‎`Failed to fetch manifest from https://formatbce.github.io/...`‎ | אין למכשיר אינטרנט, אז הוא לא בודק עדכונים | כלום ([עדכונים](#עדכונים-בהמשך)) |
| ‏`Signal strength: -93 dB` או `TCP buffer full` | האות חלש מכדי להזרים את הקול | לקרב את המכשיר לנקודת הגישה. אצלנו אחרי ההזזה: ‎-53 dBm |
| ‏`Event Type: 2` מיד אחרי `Requesting start` | בקשה קודמת נתקעה, בדרך כלל בגלל אות חלש | לתקן את האות ולהפעיל את המכשיר מחדש |
| ‎`Response: "Error preparing LLM API"`‎ | הפקודה לא זוהתה מקומית, וסוכן השיחה לא זמין | סוכן שיחה Home Assistant, או להפעיל את Ollama |
| `Failed to create thread 'md_decoder': error 12` | חסר זיכרון לניגון. קרה רק בתשובה הראשונה אחרי אתחול | לא לפתוח יומן בכבל בשימוש רגיל |
| מילת ההפעלה מזוהה רק מקרוב | הסף גבוה מדי למרחק | [רגישות](#מילת-ההפעלה-והרגישות) |
| הנורית נשארת דולקת בטורקיז | פין USR לא מולחם | להלחים (ראה [לפני שמתחילים](#צריבת-הקושחה)) |

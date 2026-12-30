# ערכת כלים ל-Windows 11 - קריאה בלבד

## הורדה והרצה

שתי דרכים, אותה תוכנה:

1. **גרסה ניידת (מומלצת)** - `Win11Toolbox-2.0-portable.zip` מדף ה-[Releases](https://github.com/yehuda1988/win11-toolbox/releases/latest). מחלצים לתיקייה ומריצים `Win11Toolbox.exe`. בתיקייה: `ui/index.html`, `lib/` (רכיבי WebView2 של מיקרוסופט) ו-`Reports/` (נוצר בהרצה). ה-EXE טוען את הקבצים שלידו ולא כותב דבר לתיקיית המשתמש.
2. **קובץ בודד** - `Win11Toolbox.exe` מדף ה-[Releases](https://github.com/yehuda1988/win11-toolbox/releases/latest). הכל ארוז בפנים, כולל הממשק והסקריפט. (הריפו מכיל את הקוד והמקורות; קובצי ההרצה נמצאים ב-Releases.)

אם Windows Defender חוסם את ה-EXE (זיהוי שגוי מוכר בגרסה הלא חתומה): מריצים `Start.bat`, שמריץ את `Win11Toolbox.ps1` ישירות בלי EXE. הכלי עובד זהה.

## Download

Two equivalent ways to run it:

1. **Portable build (recommended)** - `Win11Toolbox-2.0-portable.zip` from [Releases](https://github.com/yehuda1988/win11-toolbox/releases/latest): extract and run `Win11Toolbox.exe`. The UI, the Microsoft WebView2 components and the report folder live next to the exe, and the launcher writes nothing into the user profile.
2. **Single file** - `Win11Toolbox.exe` from [Releases](https://github.com/yehuda1988/win11-toolbox/releases/latest): everything embedded. (The repo holds the code and sources; runnable binaries live in Releases.)

If Windows Defender blocks the exe (a known false positive on the unsigned build), run `Start.bat`, which runs `Win11Toolbox.ps1` directly without the exe.


גרסה 2.0. ממשק כהה מודרני עם כרטיסים וגרפים חיים, חיפוש, מסך הגדרות, בדיקת ניתוב לייב, תעבורת רשת בזמן אמת ומצב Wi-Fi.
הכלי קורא נתונים בלבד: לא משנה הגדרות, לא מוחק, לא מתקין, לא מוריד ולא שולח מידע לשום מקום.

## הדרך הכי פשוטה: קובץ EXE אחד

\`Win11Toolbox.exe\` - קובץ בודד, דאבל-קליק, בלי התקנה ובלי קבצים לידו.

- הממשק הוא דף HTML פנימי שרץ בתוך WebView2 (מובנה ב-Windows 11). שום דבר לא נטען מהאינטרנט.
- אם אין WebView2 במחשב, הכלי עובר אוטומטית לממשק הקודם (WinForms) וממשיך לעבוד.
- אם Windows מציג אזהרת SmartScreen: "מידע נוסף" ואז "הפעל בכל זאת". הקובץ לא חתום.
- דוח HTML בלי ממשק: \`Win11Toolbox.exe /report\`.
- דוחות ולוג נשמרים ב-\`%LOCALAPPDATA%\Win11Toolbox\\\`.

## הרצה מהסקריפט (חלופה)

1. מחלצים את כל הקבצים לאותה תיקייה.
2. דאבל-קליק על \`Start.bat\` (ממשק WinForms הישן).
3. רוצים רק דוח? \`Start-CLI.bat\` מייצר דוח HTML ופותח אותו בדפדפן, בלי ממשק.

## הורדה עם git

\`\`\`
git clone https://github.com/yehuda1988/win11-toolbox.git
\`\`\`

## מה חדש ב-2.0

- **ממשק כהה חדש**: כרטיסים, גרפי קו חיים, טבלאות עם כותרת דביקה. בלי התנגשות כרטיסים: כל כרטיס בגריד משלו, עם גלילה אנכית ואופקית. עובד גם בחלון קטן (900x600) וגם במסך גדול.
- **חיפוש**: תיבת חיפוש למעלה מסננת את מה שמוצג - ממצאים, כוננים, התקנים, מתאמים, תהליכים וטבלאות. מה שלא תואם מסתתר.
- **הגדרות**: עדכון חי (דלוק/כבוי), קצב דגימה (1/2/5 שניות), תצוגה צפופה, הסתרת מידע כללי, ומסך אודות.
- **רשת - מסלול חי**: שער, DNS ואינטרנט נדגמים כל שתי שניות ומוצגים כמסלול עם זמני תגובה.
- **רשת - מסלול מלא (tracert)**: כפתור שמריץ \`tracert\` ומציג את כל הנתבים עד היעד.
- **רשת - תעבורת רשת בזמן אמת**: גרף הורדה/העלאה לפי קצב (KB/s) לאורך זמן, ולא רק מונה מצטבר.
- **רשת - Wi-Fi**: SSID, BSSID, פס (2.4/5/6 GHz), ערוץ, עוצמת קליטה, מהירות קישור, אבטחה ותקן.

## הלשוניות

| לשונית | מה רואים |
|---|---|
| סקירה | ארבעה כרטיסי מדדים חיים (מעבד, זיכרון, דיסק, רשת), ממצאים מהחמור לקל, פרטי מחשב ומצב לפי נושא |
| אחסון | נפח פנוי לכל כונן עם פס שימוש, בריאות, שחיקה, טמפרטורה ושעות עבודה |
| חומרה | מעבד, לוח אם, BIOS, מודולי זיכרון וחריצים פנויים, כרטיסים גרפיים, סוללה, התקנים עם קוד שגיאה |
| קירור | טמפרטורות ומאווררים (דורש LibreHardwareMonitor, אופציונלי) |
| רשת | מסלול חי, תעבורת רשת חיה, Wi-Fi, tracert, מתאמים, IP ושער, DNS |
| יישומים | מעבד, זיכרון, דיסק ומספר חיבורי רשת לכל תהליך, ועדכון חי |
| הגדרות | עדכון חי, קצב דגימה, תצוגה צפופה, הסתרת מידע כללי, אודות |

## הרשאות

בלי הרשאת מנהל רוב המידע זמין. עם מנהל (קליק ימני ואז "הפעל כמנהל") נוספים נתוני SMART, שחיקת דיסקים וחלק מנתוני הסוללה. הכלי מסמן בדוח מה לא נאסף.

## קירור ומאווררים (אופציונלי)

1. מורידים את LibreHardwareMonitor מהמקור הרשמי בלבד:
 https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases
 הקובץ \`LibreHardwareMonitor.zip\`.
2. מריצים אותו כמנהל ומשאירים אותו פתוח.
3. אם יש בתפריט Options אפשרות WMI Provider, מפעילים אותה.
4. מריצים שוב את הערכה. הכלי עצמו לא מוריד ולא מתקין כלום.

בלי LibreHardwareMonitor הכלי עדיין מציג טמפרטורות דיסקים (בהרצה כמנהל) ואת שאר הנתונים.

## דוח HTML

- כפתור "דוח HTML" בממשק, \`Win11Toolbox.exe /report\`, או \`Start-CLI.bat\`.
- הדוח נשמר ונפתח בדפדפן. אפשר להדפיס או לשלוח למישהו.
- הדוח כולל שורה תחתונה עם כל הממצאים, ואחריה כל הנתונים.
- \`sample-report.html\` הוא דוח לדוגמה עם נתוני דמה, רק כדי לראות איך זה נראה.

## קבצים

\`\`\`
Win11Toolbox.exe הקובץ המוכן להרצה - בהורדה מדף ה-Releases (הממשק והסקריפט ארוזים בפנים)
Win11Toolbox.ps1 כל הקוד
ui/index.html הממשק החדש (ארוז בתוך ה-EXE, למי שרוצה לראות או לשנות)
Start.bat הפעלה עם ממשק WinForms מהסקריפט
Start-CLI.bat הפעלה בלי ממשק, דוח בלבד
README.md הקובץ הזה
sample-report.html דוח לדוגמה
\`\`\`

## מגבלות

- אין פעולות: לא מסיים תהליכים, לא מוחק קבצים, לא מנטרל פריטי אתחול. הכלי קריאה בלבד.
- נפח תעבורה לפי תהליך דורש כלי מדידה נפרד (ETW). מוצג מספר חיבורים לכל תהליך, לא נפח.
- תעבורת הרשת החיה היא קצב כולל של כל המתאמים יחד, לא לפי תהליך.
- tracert רץ עם \`-d\` (בלי DNS לאחור) ועד 12 נתבים, כדי לא לעכב את הממשק.
- מהירות מאווררים תלויה בחומרה ובחיישנים שחושפים אותה. במחשבים רבים אין חיישן מאוורר זמין.
- הסריקה הראשונה לוקחת כמה שניות, אבל החלון והממשק עולים מיד: כל כרטיס מציג שלד טעינה ומתמלא כשהשלב שלו מסתיים (מערכת, אחסון, חומרה, קירור, רשת, יישומים).

## הרחבה בהמשך

הקוד בנוי כך שאפשר להוסיף פעולות בשלב הבא (סיום תהליך, ניקוי, ניטרול פריט אתחול).
כל פעולה חייבת לעבור דרך \`Invoke-ConfirmedAction\`, שמבקש אישור מפורש מהמשתמש לפני שהיא רצה ומתעד אותה בלוג.


## Code signing policy / מדיניות חתימת קוד

Free code signing provided by SignPath.io, certificate by SignPath Foundation.

- Committers and reviewers: [yehuda1988](https://github.com/yehuda1988)
- Approvers: [yehuda1988](https://github.com/yehuda1988)
- Privacy policy: This program will not transfer any information to other networked systems unless specifically requested by the user or the person installing or operating it.
- License: MIT, see [LICENSE](LICENSE).

חתימת קוד (Code signing) ניתנת בחינם על ידי SignPath.io, עם תעודה של SignPath Foundation.
התוכנית לא שולחת מידע לשום מערכת ברשת אלא אם המשתמש ביקש זאת במפורש.

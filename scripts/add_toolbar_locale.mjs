// add_toolbar_locale.mjs — merge the rd450x toolbar strings into noVNC's
// app/locale/<lang>.json files (which the rd450x-bridge-i18n-<lang> packages
// serve). Run from the repo root:
//
//   node scripts/add_toolbar_locale.mjs
//
// Keys are the exact English source strings used with noVNC's _() in
// rd450x/js/{power,keyboard}.js. Strings already present in noVNC ("Power",
// "Keyboard", "Reset") are reused, not re-added here. REMOVED lists keys that
// used to be toolbar strings and should be dropped from the locale files.

import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const LOCALE_DIR = join(ROOT, "internal/webui/novnc/app/locale");

// English key → { lang: translation }.
const TR = {
  "Power control": {
    cs: "Správa napájení", de: "Energieverwaltung", el: "Έλεγχος τροφοδοσίας",
    es: "Control de energía", fr: "Contrôle de l'alimentation", hr: "Upravljanje napajanjem",
    hu: "Tápellátás-vezérlés", it: "Controllo alimentazione", ja: "電源制御",
    ko: "전원 제어", nl: "Energiebeheer", pl: "Sterowanie zasilaniem",
    "pt_BR": "Controle de energia", ru: "Управление питанием", sv: "Strömhantering",
    tr: "Güç kontrolü", "zh_CN": "电源控制", "zh_TW": "電源控制",
  },
  "Power On": {
    cs: "Zapnout", de: "Einschalten", el: "Ενεργοποίηση", es: "Encender",
    fr: "Allumer", hr: "Uključi", hu: "Bekapcsolás", it: "Accendi",
    ja: "電源オン", ko: "전원 켜기", nl: "Inschakelen", pl: "Włącz",
    "pt_BR": "Ligar", ru: "Включить питание", sv: "Slå på", tr: "Aç",
    "zh_CN": "开机", "zh_TW": "開機",
  },
  "Graceful Shutdown": {
    cs: "Čisté vypnutí", de: "Ordentliches Herunterfahren", el: "Κανονικός τερματισμός",
    es: "Apagado limpio", fr: "Arrêt propre", hr: "Čisto isključivanje",
    hu: "Szabályos leállítás", it: "Arresto pulito", ja: "正常シャットダウン",
    ko: "정상 종료", nl: "Netjes afsluiten", pl: "Czyste zamknięcie",
    "pt_BR": "Desligamento limpo", ru: "Корректное выключение", sv: "Ren avstängning",
    tr: "Temiz kapatma", "zh_CN": "正常关机", "zh_TW": "正常關機",
  },
  "Power Off": {
    cs: "Vypnout", de: "Ausschalten", el: "Απενεργοποίηση", es: "Apagar",
    fr: "Éteindre", hr: "Isključi", hu: "Kikapcsolás", it: "Spegni",
    ja: "電源オフ", ko: "전원 끄기", nl: "Uitschakelen", pl: "Wyłącz",
    "pt_BR": "Desligar", ru: "Принудительное выключение", sv: "Stäng av", tr: "Kapat",
    "zh_CN": "关机", "zh_TW": "關機",
  },
  "Power Cycle": {
    cs: "Cyklus napájení", de: "Neustart der Stromversorgung", el: "Κύκλος τροφοδοσίας",
    es: "Ciclo de energía", fr: "Cycle d'alimentation", hr: "Ciklus napajanja",
    hu: "Tápfeszültség-ciklus", it: "Ciclo di alimentazione", ja: "電源サイクル",
    ko: "전원 주기", nl: "Powercycle", pl: "Cykl zasilania",
    "pt_BR": "Ciclo de energia", ru: "Перезапуск питания", sv: "Strömcykel",
    tr: "Güç döngüsü", "zh_CN": "电源循环", "zh_TW": "電源循環",
  },
  "Sending...": {
    cs: "Odesílání...", de: "Senden...", el: "Αποστολή...", es: "Enviando...",
    fr: "Envoi...", hr: "Slanje...", hu: "Küldés...", it: "Invio...",
    ja: "送信中...", ko: "전송 중...", nl: "Verzenden...", pl: "Wysyłanie...",
    "pt_BR": "Enviando...", ru: "Отправка...", sv: "Skickar...", tr: "Gönderiliyor...",
    "zh_CN": "发送中...", "zh_TW": "傳送中...",
  },
  On: {
    cs: "Zapnuto", de: "Ein", el: "Ενεργό", es: "Encendido", fr: "Marche",
    hr: "Uključeno", hu: "Be", it: "Acceso", ja: "オン", ko: "켜짐",
    nl: "Aan", pl: "Wł.", "pt_BR": "Ligado", ru: "Вкл.", sv: "På",
    tr: "Açık", "zh_CN": "开", "zh_TW": "開",
  },
  Off: {
    cs: "Vypnuto", de: "Aus", el: "Ανενεργό", es: "Apagado", fr: "Arrêt",
    hr: "Isključeno", hu: "Ki", it: "Spento", ja: "オフ", ko: "꺼짐",
    nl: "Uit", pl: "Wył.", "pt_BR": "Desligado", ru: "Выкл.", sv: "Av",
    tr: "Kapalı", "zh_CN": "关", "zh_TW": "關",
  },
  Unavailable: {
    cs: "Nedostupné", de: "Nicht verfügbar", el: "Μη διαθέσιμο", es: "No disponible",
    fr: "Indisponible", hr: "Nedostupno", hu: "Nem érhető el", it: "Non disponibile",
    ja: "利用不可", ko: "사용 불가", nl: "Niet beschikbaar", pl: "Niedostępne",
    "pt_BR": "Indisponível", ru: "Недоступно", sv: "Otillgänglig", tr: "Kullanılamıyor",
    "zh_CN": "不可用", "zh_TW": "無法使用",
  },
  Failed: {
    cs: "Selhalo", de: "Fehlgeschlagen", el: "Απέτυχε", es: "Error",
    fr: "Échec", hr: "Neuspjelo", hu: "Sikertelen", it: "Non riuscito",
    ja: "失敗", ko: "실패", nl: "Mislukt", pl: "Niepowodzenie",
    "pt_BR": "Falhou", ru: "Ошибка", sv: "Misslyckades", tr: "Başarısız",
    "zh_CN": "失败", "zh_TW": "失敗",
  },
  Sent: {
    cs: "Odesláno", de: "Gesendet", el: "Εστάλη", es: "Enviado",
    fr: "Envoyé", hr: "Poslano", hu: "Elküldve", it: "Inviato",
    ja: "送信済み", ko: "전송됨", nl: "Verzonden", pl: "Wysłano",
    "pt_BR": "Enviado", ru: "Отправлено", sv: "Skickat", tr: "Gönderildi",
    "zh_CN": "已发送", "zh_TW": "已傳送",
  },
  "Keyboard layout": {
    cs: "Rozložení klávesnice", de: "Tastaturlayout", el: "Διάταξη πληκτρολογίου",
    es: "Distribución del teclado", fr: "Disposition du clavier", hr: "Raspored tipkovnice",
    hu: "Billentyűzetkiosztás", it: "Layout tastiera", ja: "キーボードレイアウト",
    ko: "키보드 레이아웃", nl: "Toetsenbordindeling", pl: "Układ klawiatury",
    "pt_BR": "Layout do teclado", ru: "Раскладка клавиатуры", sv: "Tangentbordslayout",
    tr: "Klavye düzeni", "zh_CN": "键盘布局", "zh_TW": "鍵盤配置",
  },
  "Pass physical keys to host": {
    cs: "Odesílat fyzické klávesy hostiteli", de: "Physische Tasten an den Host senden",
    el: "Αποστολή φυσικών πλήκτρων στον κεντρικό υπολογιστή", es: "Enviar teclas físicas al host",
    fr: "Envoyer les touches physiques à l'hôte", hr: "Šalji fizičke tipke računalu",
    hu: "Fizikai billentyűk küldése a gazdagépnek", it: "Invia i tasti fisici all'host",
    ja: "物理キーをホストに送信", ko: "물리 키를 호스트로 보내기",
    nl: "Fysieke toetsen naar de host sturen", pl: "Wysyłaj fizyczne klawisze do hosta",
    "pt_BR": "Enviar teclas físicas ao host", ru: "Передавать физические клавиши на хост",
    sv: "Skicka fysiska tangenter till värden", tr: "Fiziksel tuşları ana makineye gönder",
    "zh_CN": "向主机发送物理按键", "zh_TW": "向主機傳送實體按鍵",
  },
  "Sends physical key positions so the host's own layout applies. Disable to use the client layout (US).": {
    cs: "Odesílá fyzické pozice kláves, aby platilo rozložení hostitele. Vypněte pro rozložení klienta (US).",
    de: "Sendet physische Tastenpositionen, sodass das Layout des Hosts gilt. Deaktivieren für das Client-Layout (US).",
    el: "Στέλνει τις φυσικές θέσεις των πλήκτρων, ώστε να ισχύει η διάταξη του κεντρικού υπολογιστή. Απενεργοποιήστε για τη διάταξη του πελάτη (US).",
    es: "Envía las posiciones físicas de las teclas para que se aplique la distribución del host. Desactívelo para usar la distribución del cliente (US).",
    fr: "Envoie les positions physiques des touches afin que la disposition de l'hôte s'applique. Désactivez pour utiliser la disposition du client (US).",
    hr: "Šalje fizičke položaje tipki kako bi vrijedio raspored računala. Isključite za raspored klijenta (US).",
    hu: "A billentyűk fizikai pozícióját küldi, hogy a gazdagép kiosztása érvényesüljön. Kapcsolja ki a kliens kiosztásához (US).",
    it: "Invia le posizioni fisiche dei tasti affinché si applichi il layout dell'host. Disattiva per usare il layout del client (US).",
    ja: "キーの物理位置を送信し、ホスト側のレイアウトを適用します。クライアントのレイアウト（US）を使う場合は無効にします。",
    ko: "키의 물리적 위치를 보내 호스트의 레이아웃을 적용합니다. 클라이언트 레이아웃(US)을 쓰려면 비활성화하세요.",
    nl: "Stuurt fysieke toetsposities zodat de indeling van de host geldt. Schakel uit voor de clientindeling (US).",
    pl: "Wysyła fizyczne pozycje klawiszy, aby obowiązywał układ hosta. Wyłącz dla układu klienta (US).",
    "pt_BR": "Envia as posições físicas das teclas para que o layout do host se aplique. Desative para usar o layout do cliente (US).",
    ru: "Передаёт физические позиции клавиш, чтобы применялась раскладка хоста. Отключите для клиентской раскладки (US).",
    sv: "Skickar fysiska tangentpositioner så att värdens layout gäller. Stäng av för klientens layout (US).",
    tr: "Fiziksel tuş konumlarını gönderir, böylece ana makinenin düzeni geçerli olur. İstemci düzenini (US) kullanmak için kapatın.",
    "zh_CN": "发送按键的物理位置，以便应用主机自身的布局。要使用客户端布局（US），请禁用。",
    "zh_TW": "傳送按鍵的實體位置，以套用主機自身的配置。若要使用用戶端配置（US），請停用。",
  },
};

// Strings that used to be toolbar keys and must be removed from the locale files.
const REMOVED = [
  "Pass physical keys to host (international layouts)",
  "Passes physical key positions to the host so its own layout applies. Disable for the client layout (US).",
];

const LANGS = [
  "cs", "de", "el", "es", "fr", "hr", "hu", "it", "ja", "ko", "nl", "pl",
  "pt_BR", "ru", "sv", "tr", "zh_CN", "zh_TW",
];

let added = 0;
let removed = 0;
let missing = [];
for (const lang of LANGS) {
  const file = join(LOCALE_DIR, `${lang}.json`);
  const dict = JSON.parse(readFileSync(file, "utf8"));
  for (const key of REMOVED) {
    if (dict[key] !== undefined) {
      delete dict[key];
      removed++;
    }
  }
  for (const [key, byLang] of Object.entries(TR)) {
    if (dict[key] !== undefined) continue; // already present, don't overwrite
    if (!(lang in byLang)) {
      missing.push(`${lang}: ${key}`);
      continue;
    }
    dict[key] = byLang[lang];
    added++;
  }
  writeFileSync(file, JSON.stringify(dict, null, 4) + "\n");
}

console.log(`added ${added} translations, removed ${removed} stale keys`);
if (missing.length) {
  console.error("missing translations:");
  for (const m of missing) console.error("  " + m);
  process.exit(1);
}

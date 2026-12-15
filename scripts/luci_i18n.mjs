// luci_i18n.mjs — generate the LuCI translation catalogs for luci-app-rd450x.
//
// Two outputs:
//   1. po/<lang>/rd450x.po  — gettext source, consumed by luci.mk in the CI.
//   2. <out>/rd450x.<lang>.lmo — LuCI binary catalogs (SuperFastHash index),
//      packaged into the rd450x-bridge-i18n-<lang> packages.
//
// Usage:
//   node scripts/luci_i18n.mjs [--lmo-out DIR]   (default DIR = /tmp/luci-lmo)
//
// The .lmo writer reimplements luci-base's po2lmo: data section (msgstr values,
// 4-byte padded) + sorted 16-byte index entries (key_id, val_id, offset,
// length, all big-endian) + a trailing u32 data offset.

import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const PO_DIR = join(ROOT, "openwrt/luci-app-rd450x/po");
let LMO_OUT = "/tmp/luci-lmo";
for (let i = 2; i < process.argv.length; i++) {
  if (process.argv[i] === "--lmo-out") LMO_OUT = process.argv[++i];
}

// [noVNC code, LuCI po dir, LuCI lmo alias]. LuCI keys Chinese as zh_Hans/zh_Hant
// and lowercases region tags to pt-br / zh-cn / zh-tw in the .lmo filename.
const LOCALES = [
  ["cs", "cs", "cs"], ["de", "de", "de"], ["el", "el", "el"], ["es", "es", "es"],
  ["fr", "fr", "fr"], ["hr", "hr", "hr"], ["hu", "hu", "hu"], ["it", "it", "it"],
  ["ja", "ja", "ja"], ["ko", "ko", "ko"], ["nl", "nl", "nl"], ["pl", "pl", "pl"],
  ["pt_BR", "pt_BR", "pt-br"], ["ru", "ru", "ru"], ["sv", "sv", "sv"], ["tr", "tr", "tr"],
  ["zh_CN", "zh_Hans", "zh-cn"], ["zh_TW", "zh_Hant", "zh-tw"],
];

// English source → { lang: translation }.
const TR = {
  "RD450X Console": {
    cs: "Konzole RD450X", de: "RD450X-Konsole", el: "Κονσόλα RD450X",
    es: "Consola RD450X", fr: "Console RD450X", hr: "Konzola RD450X",
    hu: "RD450X konzol", it: "Console RD450X", ja: "RD450X コンソール",
    ko: "RD450X 콘솔", nl: "RD450X-console", pl: "Konsola RD450X",
    "pt_BR": "Console RD450X", ru: "Консоль RD450X", sv: "RD450X-konsol",
    tr: "RD450X Konsolu", "zh_CN": "RD450X 控制台", "zh_TW": "RD450X 主控台",
  },
  "Lenovo RD450X BMC console profiles.": {
    cs: "Profily BMC konzole Lenovo RD450X.", de: "BMC-Konsolenprofile des Lenovo RD450X.",
    el: "Προφίλ κονσόλας BMC του Lenovo RD450X.", es: "Perfiles de consola BMC del Lenovo RD450X.",
    fr: "Profils de console BMC du Lenovo RD450X.", hr: "Profili BMC konzole Lenovo RD450X.",
    hu: "A Lenovo RD450X BMC-konzol profiljai.", it: "Profili console BMC del Lenovo RD450X.",
    ja: "Lenovo RD450X BMC コンソールプロファイル。", ko: "Lenovo RD450X BMC 콘솔 프로필.",
    nl: "BMC-consoleprofielen van de Lenovo RD450X.", pl: "Profile konsoli BMC Lenovo RD450X.",
    "pt_BR": "Perfis de console BMC do Lenovo RD450X.", ru: "Профили BMC-консоли Lenovo RD450X.",
    sv: "BMC-konsolprofiler för Lenovo RD450X.", tr: "Lenovo RD450X BMC konsol profilleri.",
    "zh_CN": "Lenovo RD450X BMC 控制台配置文件。", "zh_TW": "Lenovo RD450X BMC 主控台設定檔。",
  },
  Servers: {
    cs: "Servery", de: "Server", el: "Διακομιστές", es: "Servidores",
    fr: "Serveurs", hr: "Poslužitelji", hu: "Szerverek", it: "Server",
    ja: "サーバー", ko: "서버", nl: "Servers", pl: "Serwery",
    "pt_BR": "Servidores", ru: "Серверы", sv: "Servrar", tr: "Sunucular",
    "zh_CN": "服务器", "zh_TW": "伺服器",
  },
  Name: {
    cs: "Název", de: "Name", el: "Όνομα", es: "Nombre", fr: "Nom",
    hr: "Naziv", hu: "Név", it: "Nome", ja: "名前", ko: "이름",
    nl: "Naam", pl: "Nazwa", "pt_BR": "Nome", ru: "Имя", sv: "Namn",
    tr: "Ad", "zh_CN": "名称", "zh_TW": "名稱",
  },
  Enabled: {
    cs: "Povoleno", de: "Aktiviert", el: "Ενεργοποιημένο", es: "Activado",
    fr: "Activé", hr: "Omogućeno", hu: "Engedélyezve", it: "Abilitato",
    ja: "有効", ko: "사용", nl: "Ingeschakeld", pl: "Włączone",
    "pt_BR": "Ativado", ru: "Включено", sv: "Aktiverad", tr: "Etkin",
    "zh_CN": "启用", "zh_TW": "啟用",
  },
  "BMC host": {
    cs: "Hostitel BMC", de: "BMC-Host", el: "Κεντρικός υπολογιστής BMC",
    es: "Host BMC", fr: "Hôte BMC", hr: "BMC računalo", hu: "BMC-gazdagép",
    it: "Host BMC", ja: "BMC ホスト", ko: "BMC 호스트", nl: "BMC-host",
    pl: "Host BMC", "pt_BR": "Host BMC", ru: "Хост BMC", sv: "BMC-värd",
    tr: "BMC ana makinesi", "zh_CN": "BMC 主机", "zh_TW": "BMC 主機",
  },
  User: {
    cs: "Uživatel", de: "Benutzer", el: "Χρήστης", es: "Usuario",
    fr: "Utilisateur", hr: "Korisnik", hu: "Felhasználó", it: "Utente",
    ja: "ユーザー", ko: "사용자", nl: "Gebruiker", pl: "Użytkownik",
    "pt_BR": "Usuário", ru: "Пользователь", sv: "Användare", tr: "Kullanıcı",
    "zh_CN": "用户", "zh_TW": "使用者",
  },
  Password: {
    cs: "Heslo", de: "Passwort", el: "Κωδικός πρόσβασης", es: "Contraseña",
    fr: "Mot de passe", hr: "Lozinka", hu: "Jelszó", it: "Password",
    ja: "パスワード", ko: "비밀번호", nl: "Wachtwoord", pl: "Hasło",
    "pt_BR": "Senha", ru: "Пароль", sv: "Lösenord", tr: "Parola",
    "zh_CN": "密码", "zh_TW": "密碼",
  },
  "KVM port": {
    cs: "Port KVM", de: "KVM-Port", el: "Θύρα KVM", es: "Puerto KVM",
    fr: "Port KVM", hr: "KVM priključak", hu: "KVM-port", it: "Porta KVM",
    ja: "KVM ポート", ko: "KVM 포트", nl: "KVM-poort", pl: "Port KVM",
    "pt_BR": "Porta KVM", ru: "Порт KVM", sv: "KVM-port", tr: "KVM bağlantı noktası",
    "zh_CN": "KVM 端口", "zh_TW": "KVM 連接埠",
  },
  "Console port (HTTPS)": {
    cs: "Port konzole (HTTPS)", de: "Konsolen-Port (HTTPS)", el: "Θύρα κονσόλας (HTTPS)",
    es: "Puerto de consola (HTTPS)", fr: "Port de console (HTTPS)", hr: "Priključak konzole (HTTPS)",
    hu: "Konzolport (HTTPS)", it: "Porta console (HTTPS)", ja: "コンソールポート（HTTPS）",
    ko: "콘솔 포트(HTTPS)", nl: "Consolepoort (HTTPS)", pl: "Port konsoli (HTTPS)",
    "pt_BR": "Porta da console (HTTPS)", ru: "Порт консоли (HTTPS)", sv: "Konsolport (HTTPS)",
    tr: "Konsol bağlantı noktası (HTTPS)", "zh_CN": "控制台端口（HTTPS）", "zh_TW": "主控台連接埠（HTTPS）",
  },
  Console: {
    cs: "Konzole", de: "Konsole", el: "Κονσόλα", es: "Consola", fr: "Console",
    hr: "Konzola", hu: "Konzol", it: "Console", ja: "コンソール", ko: "콘솔",
    nl: "Console", pl: "Konsola", "pt_BR": "Console", ru: "Консоль",
    sv: "Konsol", tr: "Konsol", "zh_CN": "控制台", "zh_TW": "主控台",
  },
  Launch: {
    cs: "Spustit", de: "Starten", el: "Εκκίνηση", es: "Iniciar", fr: "Lancer",
    hr: "Pokreni", hu: "Indítás", it: "Avvia", ja: "起動", ko: "시작",
    nl: "Starten", pl: "Uruchom", "pt_BR": "Iniciar", ru: "Запустить",
    sv: "Starta", tr: "Başlat", "zh_CN": "启动", "zh_TW": "啟動",
  },
  "Assign a distinct console port to each enabled profile.": {
    cs: "Každému povolenému profilu přiřaďte samostatný port konzole.",
    de: "Weisen Sie jedem aktivierten Profil einen eigenen Konsolen-Port zu.",
    el: "Αναθέστε ξεχωριστή θύρα κονσόλας σε κάθε ενεργοποιημένο προφίλ.",
    es: "Asigne un puerto de consola distinto a cada perfil activado.",
    fr: "Attribuez un port de console distinct à chaque profil activé.",
    hr: "Dodijelite zaseban priključak konzole svakom omogućenom profilu.",
    hu: "Rendeljen külön konzolportot minden engedélyezett profilhoz.",
    it: "Assegna una porta console distinta a ciascun profilo abilitato.",
    ja: "有効な各プロファイルに別々のコンソールポートを割り当ててください。",
    ko: "활성화된 각 프로필에 별도의 콘솔 포트를 할당하세요.",
    nl: "Wijs aan elk ingeschakeld profiel een eigen consolepoort toe.",
    pl: "Przypisz osobny port konsoli do każdego włączonego profilu.",
    "pt_BR": "Atribua uma porta de console distinta a cada perfil ativado.",
    ru: "Назначьте каждому включённому профилю отдельный порт консоли.",
    sv: "Tilldela en separat konsolport till varje aktiverad profil.",
    tr: "Etkinleştirilen her profile ayrı bir konsol bağlantı noktası atayın.",
    "zh_CN": "请为每个启用的配置文件分配不同的控制台端口。",
    "zh_TW": "請為每個啟用的設定檔指派不同的主控台連接埠。",
  },
};

// --- SuperFastHash (Paul Hsieh), matching luci-base lmo.c sfh_hash ---
function get16(b, i) {
  return (b[i] | (b[i + 1] << 8)) & 0xffff;
}
function sfhHash(bytes) {
  const len = bytes.length;
  let hash = len >>> 0;
  if (len <= 0) return 0;
  let rem = len & 3;
  let n = len >> 2;
  let i = 0;
  for (; n > 0; n--) {
    hash = (hash + get16(bytes, i)) >>> 0;
    const tmp = ((get16(bytes, i + 2) << 11) ^ hash) >>> 0;
    hash = ((hash << 16) ^ tmp) >>> 0;
    i += 4;
    hash = (hash + (hash >>> 11)) >>> 0;
  }
  switch (rem) {
    case 3:
      hash = (hash + get16(bytes, i)) >>> 0;
      hash = (hash ^ (hash << 16)) >>> 0;
      hash = (hash ^ (((bytes[i + 2] << 24) >> 24) << 18)) >>> 0; // signed char
      hash = (hash + (hash >>> 11)) >>> 0;
      break;
    case 2:
      hash = (hash + get16(bytes, i)) >>> 0;
      hash = (hash ^ (hash << 11)) >>> 0;
      hash = (hash + (hash >>> 17)) >>> 0;
      break;
    case 1:
      hash = (hash + ((bytes[i] << 24) >> 24)) >>> 0; // signed char
      hash = (hash ^ (hash << 10)) >>> 0;
      hash = (hash + (hash >>> 1)) >>> 0;
  }
  hash = (hash ^ (hash << 3)) >>> 0;
  hash = (hash + (hash >>> 5)) >>> 0;
  hash = (hash ^ (hash << 4)) >>> 0;
  hash = (hash + (hash >>> 17)) >>> 0;
  hash = (hash ^ (hash << 25)) >>> 0;
  hash = (hash + (hash >>> 6)) >>> 0;
  return hash >>> 0;
}

function utf8(s) {
  return Buffer.from(s, "utf8");
}
function be32(v) {
  const o = Buffer.alloc(4);
  o.writeUInt32BE(v >>> 0, 0);
  return o;
}

// Build one .lmo: data (msgstr padded) + sorted index + trailing data offset.
function buildLmo(entries) {
  // entries: [{ id, val }] — id = English, val = translation (both strings)
  const index = [];
  const chunks = [];
  let offset = 0;
  for (const { id, val } of entries) {
    const keyId = sfhHash(utf8(id));
    const valIdHash = sfhHash(utf8(val));
    if (keyId === valIdHash) continue; // translation equals source — skip
    const vb = utf8(val);
    index.push({ keyId, valId: 1, offset, length: vb.length });
    chunks.push(vb);
    const pad = (4 - (vb.length % 4)) % 4;
    if (pad) chunks.push(Buffer.alloc(pad));
    offset += vb.length + pad;
  }
  index.sort((a, b) => a.keyId - b.keyId);
  const indexBytes = [];
  for (const e of index) {
    indexBytes.push(be32(e.keyId), be32(e.valId), be32(e.offset), be32(e.length));
  }
  const body = Buffer.concat([...chunks, ...indexBytes, be32(offset)]);
  return body;
}

function poEscape(s) {
  return s.replace(/\\/g, "\\\\").replace(/"/g, '\\"');
}

// Generate .po files (CI source).
for (const [trKey, poDir] of LOCALES) {
  const lines = [
    'msgid ""',
    'msgstr "Content-Type: text/plain; charset=UTF-8\\n"',
    "",
  ];
  for (const [id, byLang] of Object.entries(TR)) {
    lines.push(`msgid "${poEscape(id)}"`);
    lines.push(`msgstr "${poEscape(byLang[trKey])}"`);
    lines.push("");
  }
  const dir = join(PO_DIR, poDir);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "rd450x.po"), lines.join("\n"));
}

// Generate .lmo files (for the i18n packages).
mkdirSync(LMO_OUT, { recursive: true });
for (const [trKey, , alias] of LOCALES) {
  const entries = Object.entries(TR).map(([id, byLang]) => ({ id, val: byLang[trKey] }));
  writeFileSync(join(LMO_OUT, `rd450x.${alias}.lmo`), buildLmo(entries));
}

console.log(`wrote ${LOCALES.length} .po files under ${PO_DIR}`);
console.log(`wrote ${LOCALES.length} .lmo files under ${LMO_OUT}`);

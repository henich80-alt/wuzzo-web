// =====================================================================
// WUZZO – KI-Funktion (Supabase Edge Function "ai")
// Der Anthropic-Schlüssel liegt nur hier auf dem Server, nie in der App.
// Aktionen: translate, rewrite, summarize, assistant, suggest (Antwort-Vorschläge),
//           digest (Was habe ich verpasst?), transcribe (Sprachnachricht → Text),
//           tone (Ton-Check vor dem Senden), gif (GIF-Suche über GIPHY),
//           letter (📄 Brief-Erklärer, Foto → Erklärung), interpret (🗣️ Dolmetscher),
//           ui (🌍 fehlende App-Übersetzungen – einmal für alle, gespeichert in ui_translations)   ab 0.44
// Grenzen je Paket (ab 0.44): siehe LIMITS unten – Normal / Premium / VIP / Team (ab 0.48: Basis = keine KI)
// Geheimnisse (Edge Functions → Secrets):
//   ANTHROPIC_API_KEY        dein Schlüssel von console.anthropic.com
//   AI_DAILY_MAX             Obergrenze KI-Aktionen pro Tag für alle (Standard 200; ab 0.44 gelten die
//                            Paket-Grenzen in LIMITS – das alte AI_DAILY_LIMIT wird nicht mehr benutzt)
//   AI_TRANSLATE_DAILY_LIMIT Übersetzungen + Ton-Checks pro Nutzer und Tag (Standard 300,
//                            die sind sehr günstig und laufen in Familien-Gruppen automatisch)
//   AI_MONTHLY_BUDGET_USD    Kostenbremse pro Monat in US-Dollar (Standard 10)
//   DEEPGRAM_API_KEY         für „Sprachnachricht als Text“ (deepgram.com)
// =====================================================================
import { createClient } from "jsr:@supabase/supabase-js@2";

/** Server-Schlüssel: alter Name (SERVICE_ROLE) oder neuer (SECRET_KEYS). */
function serverKey(): string {
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (legacy) return legacy;
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}");
    return keys.default || Object.values(keys)[0] as string || "";
  } catch {
    return "";
  }
}

const MODEL = "claude-haiku-5-5";
const PRICE_IN = 0.10 / 1_000_000; // US-Dollar pro Eingabe-Token
const PRICE_OUT = 0.50 / 1_000_000; // US-Dollar pro Ausgabe-Token
const SAME = "<<GLEICH>>";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

function reply(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json" },
  });
}

const STYLES: Record<string, string> = {
  freundlicher: "Formuliere die Nachricht freundlicher und herzlicher.",
  kuerzer: "Formuliere die Nachricht kürzer und klarer.",
  professionell: "Formuliere die Nachricht professionell und höflich.",
  korrigieren: "Korrigiere nur Rechtschreibung, Grammatik und Zeichensetzung. Ändere sonst nichts.",
  ausfuehrlicher: "Formuliere die Nachricht etwas ausführlicher, aber natürlich.",
};

// deno-lint-ignore no-explicit-any
type Msg = { role: "user" | "assistant"; content: string | any[] };

// 📦 Grenzen je Paket (ab 0.44). Tester, Team und Programmierer = "team".
//   daily     KI-Aktionen pro Tag (Assistent, Zusammenfassen, Vorschläge, Sprachnachricht→Text …)
//   letters   Brief-Erklärer pro Monat
//   interpret Dolmetscher-Minuten pro Monat
const LIMITS: Record<string, { daily: number; letters: number; interpret: number }> = {
  normal: { daily: 5, letters: 2, interpret: 0 },
  premium: { daily: 30, letters: 10, interpret: 30 },
  vip: { daily: 50, letters: 30, interpret: 60 },
  basis: { daily: 0, letters: 0, interpret: 0 }, // 💤 Jahrespass abgelaufen (ab 0.48) – keine KI
  team: { daily: 200, letters: 200, interpret: 600 },
};

function clip(s: unknown, max: number): string {
  return String(s ?? "").slice(0, max);
}

/** Baut die Anfrage an Claude für die gewünschte Aktion. */
// =====================================================================
// 🧠 ab 29.11.2026: Skyline kennt Wuzzo
// Das Wissen kommt LIVE von der Hilfe-Seite (https://wuzzo.de/hilfe.html, 1 Std. zwischengespeichert)
// + die Pakete unten. Neue Hilfe-Abschnitte kennt Skyline damit automatisch – nichts doppelt pflegen.
// =====================================================================
const WUZZO_PAKETE = `PAKETE & PREISE (alles einmal zahlen, kein Abo, bezahlt über Google Play):
- 💤 Basis (ohne Pass): alle Chats lesen, Fotos empfangen, 20 Textnachrichten am Tag, Anrufe annehmen, SOS geht immer.
- 🎟️ Start-Pass 4,99 € im Jahr: unbegrenzt schreiben, Sticker, Übersetzen, Anrufe annehmen und bei Gruppenanrufen mitmachen, 50 MB Fotos/Sprachnachrichten im Monat, SOS.
- 🎟️ Mini-Pass (Jahrespass) 8,99 € im Jahr: unbegrenzt schreiben, Fotos, Videos, Sprachnachrichten, Sprachanrufe starten, Gruppen, Momente, Übersetzer, Sprachnachrichten als Text, KI-Assistent Skyline, SOS, Notfall-Pass, Familien-Kalender.
- ⭐ Premium 8,99 € für 6 Monate (Mini-Pass inklusive): Videoanrufe starten, eigene Farbwelt, Chatblasen-Stile, Premium-Hintergründe, ⭐-Abzeichen, KI 50 Anfragen im Monat, Dolmetscher 10 Min., FlowTalk 30 Min. im Monat, Aufgaben & Putzplan, Ausgaben teilen, Vertrags-Wächter, Dokumente-Tresor (20), unsichtbar für bestimmte Personen, Anrufschutz, Ruhemodus.
- 👑 VIP-Familie 24,99 € für 6 Monate: alles aus Premium für bis zu 5 Personen.
- Wer von Anfang an dabei ist (Familie/Tester), hat Wuzzo „für immer kostenlos“.
KOSTENLOS UND AUF DEM HANDY (ab 0.52): Foto-Text erkennen & übersetzen (📎 → „Foto-Text“ oder 🌍 im Foto), Dokumente scannen (📎 → „Scannen“), Anruf-Link für Gruppen (⋮ → „Anruf-Link“), Fotos zuschneiden/drehen/bemalen/Text & Emoji (✂️ und ✏️ in der Vorschau), Gruppenbild (Gruppen-Info → aufs runde Bild tippen), Momente (24 Std., in der eigenen Sprache übersetzt), Kamera wechseln während der Video-Nachricht (🔄).`;

let wissenCache = { text: "", at: 0 };
async function wuzzoWissen(): Promise<string> {
  if (wissenCache.text && Date.now() - wissenCache.at < 60 * 60 * 1000) return wissenCache.text;
  try {
    const ctl = new AbortController();
    const t = setTimeout(() => ctl.abort(), 2500);
    const r = await fetch("https://wuzzo.de/hilfe.html", { signal: ctl.signal });
    clearTimeout(t);
    if (r.ok) {
      let h = await r.text();
      h = h.replace(/<(script|style)[\s\S]*?<\/\1>/gi, "")
        .replace(/<summary>([\s\S]*?)<\/summary>/gi, "\n## $1\n")
        .replace(/<li>/gi, "\n- ").replace(/<br\s*\/?>/gi, "\n")
        .replace(/<[^>]+>/g, "")
        .replace(/&amp;/g, "&").replace(/&nbsp;/g, " ").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"')
        .replace(/[ \t]+/g, " ").replace(/\n\s*\n+/g, "\n").trim();
      const i = h.indexOf("##");
      if (i > 0) h = h.slice(i);
      wissenCache = { text: h.slice(0, 24000), at: Date.now() }; // ab 0.54: Hilfe ist länger geworden
    }
  } catch {
    // Seite gerade nicht erreichbar → letzter Stand (oder nur die Pakete)
  }
  return wissenCache.text;
}
let wissenJetzt = "";

function buildPrompt(action: string, body: Record<string, unknown>, lang: string):
  { system: string; messages: Msg[]; maxTokens: number } | null {
  const target = clip(body.target_lang || lang || "Deutsch", 40);

  if (action === "translate") {
    const text = clip(body.text, 4000).trim();
    if (!text) return null;
    return {
      system:
        `Du bist ein Übersetzer in einem Messenger. Übersetze die Nachricht des Nutzers natürlich und umgangssprachlich passend ins ${target}. ` +
        `Behalte Emojis, Namen und Ton bei. Antworte NUR mit der Übersetzung, ohne Anführungszeichen oder Erklärung. ` +
        `Wenn die Nachricht bereits auf ${target} ist, antworte exakt mit ${SAME}.`,
      messages: [{ role: "user", content: text }],
      maxTokens: 1000,
    };
  }

  if (action === "rewrite") {
    const text = clip(body.text, 4000).trim();
    const style = String(body.style || "");
    if (!text) return null;
    const how = style === "uebersetzen"
      ? `Übersetze die Nachricht natürlich ins ${target}.`
      : STYLES[style];
    if (!how) return null;
    return {
      system:
        `Du hilfst beim Schreiben von Chat-Nachrichten. ${how} Behalte die Bedeutung und Emojis bei. ` +
        `Antworte NUR mit der neuen Nachricht, ohne Anführungszeichen oder Erklärung.`,
      messages: [{ role: "user", content: text }],
      maxTokens: 800,
    };
  }

  if (action === "summarize") {
    const list = Array.isArray(body.messages) ? body.messages.slice(-200) : [];
    const transcript = list
      .map((m: Record<string, unknown>) => `${clip(m.name, 40)}: ${clip(m.text, 600)}`)
      .join("\n")
      .slice(-30000);
    if (!transcript.trim()) return null;
    return {
      system:
        `Du fasst Gruppenchats zusammen. Schreibe auf ${target}, kurz und übersichtlich, ohne Markdown-Überschriften. ` +
        `Gliedere mit diesen Zeilen, lass leere Punkte weg: "Worum es ging:", "Entscheidungen:", "Termine:", "Offene Fragen:", "Aufgaben:". ` +
        `Nutze "• " für Aufzählungen. Erfinde nichts.`,
      messages: [{ role: "user", content: transcript }],
      maxTokens: 700,
    };
  }

  if (action === "suggest") {
    const list = Array.isArray(body.messages) ? body.messages.slice(-12) : [];
    const chat = list
      .map((m: Record<string, unknown>) => `${clip(m.name, 40)}: ${clip(m.text, 500)}`)
      .join("\n");
    if (!chat.trim()) return null;
    return {
      system:
        `Du schlägst Antworten für einen Messenger vor. Unten steht der Verlauf; "Ich" ist der Nutzer. ` +
        `Schlage genau 3 kurze, natürliche, unterschiedliche Antworten vor, die "Ich" als Nächstes schicken könnte ` +
        `(eine zustimmende, eine nachfragende, eine lockere). Schreibe sie auf ${target}, passend zum Ton, gern mit einem Emoji. ` +
        `Antworte NUR mit einem JSON-Array aus 3 Texten, z. B. ["…","…","…"].`,
      messages: [{ role: "user", content: chat }],
      maxTokens: 300,
    };
  }

  if (action === "digest") {
    const chats = Array.isArray(body.chats) ? body.chats.slice(0, 20) : [];
    const text = chats.map((c: Record<string, unknown>) => {
      const msgs = Array.isArray(c.messages) ? c.messages.slice(-30) : [];
      return `### ${clip(c.title, 60)}\n` + msgs
        .map((m: Record<string, unknown>) => `${clip(m.name, 40)}: ${clip(m.text, 400)}`)
        .join("\n");
    }).join("\n\n").slice(-30000);
    if (!text.trim()) return null;
    return {
      system:
        `Du hilfst dem Nutzer, schnell aufzuholen, was er in seinem Messenger verpasst hat. ` +
        `Unten stehen ungelesene Nachrichten aus mehreren Chats (jeweils mit ### Chatname). ` +
        `Schreibe auf ${target} pro Chat eine Zeile im Format "• Chatname: kurze Zusammenfassung". ` +
        `Hebe Fragen an den Nutzer, Termine und Bitten hervor. Kein Markdown außer "• ". Erfinde nichts.`,
      messages: [{ role: "user", content: text }],
      maxTokens: 900,
    };
  }

  if (action === "tone") {
    const text = clip(body.text, 2000).trim();
    if (!text) return null;
    return {
      system:
        `Du prüfst vor dem Senden den Ton einer Chat-Nachricht. Ist sie verletzend, beleidigend, sehr schroff, ` +
        `vorwurfsvoll oder könnte leicht Streit auslösen? Normale, lockere, ironische oder kurze Nachrichten sind in Ordnung. ` +
        `Antworte NUR mit JSON: {"harsh": true/false, "hint": "…", "softer": "…"}. ` +
        `Wenn harsh=false, lass hint und softer leer. Wenn harsh=true: hint = ein kurzer, freundlicher Satz auf ${lang}, ` +
        `warum die Nachricht hart wirken könnte; softer = dieselbe Aussage freundlicher formuliert, in der Sprache der Nachricht, mit gleicher Bedeutung.`,
      messages: [{ role: "user", content: text }],
      maxTokens: 400,
    };
  }

  if (action === "assistant") {
    const raw = Array.isArray(body.messages) ? body.messages.slice(-20) : [];
    const history: Msg[] = raw
      .map((m: Record<string, unknown>) => ({
        role: m.role === "assistant" ? "assistant" as const : "user" as const,
        content: clip(m.content, 4000),
      }))
      .filter((m: Msg) => m.content.trim().length > 0);
    while (history.length && history[0].role !== "user") history.shift();
    if (!history.length || history[history.length - 1].role !== "user") return null;
    // 📷 ab 0.51.4: Foto zur letzten Frage (JPEG, Base64) – wird nur für diese Antwort benutzt, nicht gespeichert
    const img = String(body.image || "");
    const withPhoto = img.length > 100 && img.length < 2_500_000;
    if (withPhoto) {
      const last = history[history.length - 1];
      last.content = [
        { type: "image", source: { type: "base64", media_type: "image/jpeg", data: img } },
        { type: "text", text: String(last.content || "Was ist auf dem Foto?") },
      ];
    }
    return {
      system:
        `Du bist Skyline, die freundliche KI-Assistentin im Messenger Wuzzo (stell dich so vor, wenn jemand fragt). Antworte in der Sprache des Nutzers (meist ${lang}), ` +
        `freundlich, modern und auf den Punkt, meist in 1 bis 6 Sätzen. Du hilfst beim Schreiben von Nachrichten, ` +
        `Übersetzen, Erklären, Planen und bei Ideen. Du hast keinen Zugriff auf die Chats des Nutzers, ` +
        `außer er kopiert dir etwas hinein. Sei ehrlich, wenn du etwas nicht weißt.` +
        // 🧠 ab 29.11.2026: Wuzzo-Wissen
        ` Du kennst Wuzzo genau. Fragt der Nutzer, wie etwas in Wuzzo geht, was es kostet oder ob es eine Funktion gibt, ` +
        `antworte mit den Infos unten: nummerierte Schritte, genau welcher Knopf (z. B. „📎 → Scannen“), in der Sprache des Nutzers. ` +
        `Steht etwas nicht unten, sag ehrlich, dass du es nicht sicher weißt, und schlag „Profil → Hilfe & Neues → Feedback“ vor. ` +
        `Erfinde keine Funktionen und keine Preise.\n\n` + WUZZO_PAKETE +
        (wissenJetzt ? `\n\nWUZZO-HILFE (von wuzzo.de/hilfe.html):\n` + wissenJetzt : "") +
        (withPhoto
          ? ` Der Nutzer hat ein Foto geschickt. Schau es genau an und beantworte seine Frage dazu. ` +
            `Bei Aufgaben, Rechnungen, Mathe oder Ergebnissen: rechne Schritt für Schritt, zeige den Rechenweg kurz ` +
            `mit "• " und prüfe dein Ergebnis am Ende noch einmal nach. Schreib das Ergebnis klar in eine eigene Zeile ` +
            `("Ergebnis: …"). Lies Zahlen und Texte genau so ab, wie sie auf dem Foto stehen; ist etwas unscharf ` +
            `oder abgeschnitten, sag es ehrlich und rate nicht. Keine Markdown-Überschriften.`
          : ""),
      messages: history,
      maxTokens: withPhoto ? 1500 : 800,
    };
  }

  // 📄 Brief-Erklärer: bis zu 3 Fotos (JPEG, Base64) → Erklärung in einfacher Sprache
  if (action === "letter") {
    const imgs = (Array.isArray(body.images) ? body.images : []).slice(0, 3)
      .map((b) => String(b || "")).filter((b) => b.length > 100 && b.length < 2_500_000);
    if (!imgs.length) return null;
    const wantReply = body.reply === true;
    const content = [
      ...imgs.map((data) => ({ type: "image", source: { type: "base64", media_type: "image/jpeg", data } })),
      { type: "text", text: clip(body.question, 500) || "Bitte erkläre mir diesen Brief." },
    ];
    return {
      system:
        `Du hilfst Menschen in Deutschland, Briefe von Ämtern, Jobcenter, Krankenkasse, Vermieter, Versicherungen oder Firmen zu verstehen. ` +
        `Antworte auf ${target} in sehr einfacher Sprache, kurz, freundlich und ohne Markdown-Überschriften. ` +
        `Gliedere mit diesen Zeilen (leere weglassen): "Wer schreibt:", "Worum es geht:", "Was du tun musst:", "Frist:", "Wichtig:". ` +
        `Nutze "• " für Aufzählungen. Nenne Daten und Beträge genau so, wie sie im Brief stehen. Erfinde nichts; ` +
        `wenn etwas unleserlich ist, sag es. Du gibst keine Rechtsberatung – bei Streit, Geld-Forderungen oder Fristen ` +
        `empfiehl kurz eine Beratungsstelle (z. B. Verbraucherzentrale, Migrationsberatung).` +
        (wantReply
          ? ` Schreibe danach unter der Zeile "Antwortbrief (Deutsch):" einen kurzen, höflichen Antwortbrief auf Deutsch ` +
            `mit Platzhaltern wie [Dein Name], [Deine Adresse], [Aktenzeichen].`
          : ""),
      messages: [{ role: "user", content }],
      maxTokens: wantReply ? 2000 : 1200,
    };
  }

  return null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return reply({ error: "method" }, 405);

  const admin = createClient(
    Deno.env.get("SUPABASE_URL")!,
    serverKey(),
  );

  // Wer fragt? Nur angemeldete, nicht gesperrte Nutzer.
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: userData, error: userError } = await admin.auth.getUser(token);
  if (userError || !userData?.user) return reply({ error: "auth" }, 401);
  const userId = userData.user.id;

  const { data: profile } = await admin
    .from("profiles").select("banned, language").eq("id", userId).maybeSingle();
  if (!profile || profile.banned) return reply({ error: "banned" }, 403);

  // 📦 Welches Paket hat der Nutzer? (normal / premium / vip / team)
  let tier = "normal";
  try {
    const { data: t } = await admin.rpc("ai_tier", { p_user: userId });
    if (typeof t === "string" && LIMITS[t]) tier = t;
  } catch {
    // ai_tier fehlt (plus45.sql noch nicht ausgeführt) → normal
  }
  const lim = LIMITS[tier];
  const startOfMonthIso = new Date(Date.UTC(new Date().getUTCFullYear(), new Date().getUTCMonth(), 1)).toISOString();

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return reply({ error: "bad_request" }, 400);
  }
  const action = String(body.action || "");
  // 💤 ab 0.48: Basis (Jahrespass abgelaufen) – nur Übersetzen (30 am Tag) und GIFs bleiben, sonst keine KI
  if (tier === "basis" && action !== "translate" && action !== "gif") return reply({ error: "pass" }, 402);

  // GIF-Suche über GIPHY (kostenlos, zählt nicht zum KI-Limit).
  // Secret: GIPHY_API_KEY
  if (action === "gif") {
    const key = Deno.env.get("GIPHY_API_KEY");
    if (!key) return reply({ error: "not_configured" }, 503);
    const q = clip(body.q, 60).trim();
    const url = q
      ? `https://api.giphy.com/v1/gifs/search?api_key=${key}&q=${encodeURIComponent(q)}&limit=30&rating=pg-13&lang=de`
      : `https://api.giphy.com/v1/gifs/trending?api_key=${key}&limit=30&rating=pg-13`;
    try {
      const res = await fetch(url);
      if (!res.ok) return reply({ error: "failed" }, 502);
      const j = await res.json();
      // deno-lint-ignore no-explicit-any
      const gifs = (j.data || []).map((g: any) => {
        const small = g.images?.fixed_width || {};
        const big = g.images?.downsized_medium || g.images?.fixed_width || {};
        return {
          id: String(g.id || ""),
          preview: String(small.webp || small.url || ""),
          url: String(big.url || small.url || ""),
          w: Number(big.width || small.width || 200),
          h: Number(big.height || small.height || 200),
        };
      }).filter((g: { url: string }) => g.url);
      // Mitzählen (kostenlos) – fürs Admin-Panel: GIPHY-Testschlüssel erlaubt ca. 100 Suchen pro Stunde
      await admin.from("ai_usage").insert({
        user_id: userId, action: "gif", input_tokens: 0, output_tokens: 0, cost_usd: 0,
      });
      return reply({ gifs });
    } catch {
      return reply({ error: "failed" }, 502);
    }
  }

  // 🌍 App-Texte übersetzen (ab 0.44): fehlende Übersetzungen einmal für ALLE erzeugen und speichern.
  if (action === "ui") {
    const NAMES: Record<string, string> = {
      uk: "Ukrainisch", ru: "Russisch", en: "Englisch", pl: "Polnisch", tr: "Türkisch",
      es: "Spanisch", fr: "Französisch", it: "Italienisch", pt: "Portugiesisch (Portugal)",
      // 🌍 ab 0.54.58: 21 weitere Sprachen
      ro: "Rumänisch", nl: "Niederländisch", cs: "Tschechisch", sk: "Slowakisch", hu: "Ungarisch",
      bg: "Bulgarisch", sr: "Serbisch (kyrillische Schrift)", hr: "Kroatisch", el: "Griechisch",
      sv: "Schwedisch", da: "Dänisch", nb: "Norwegisch (Bokmål)", fi: "Finnisch", lt: "Litauisch",
      lv: "Lettisch", et: "Estnisch", kk: "Kasachisch (kyrillische Schrift)", uz: "Usbekisch (lateinische Schrift)",
      az: "Aserbaidschanisch", ka: "Georgisch", hy: "Armenisch",
    };
    // 🌍 ab 0.54.58: Vorab-Übersetzen aller App-Texte durch das Team (größere Pakete, keine Tagesgrenze)
    const prefill = body.prefill === true && tier === "team";
    const code = String(body.lang || "");
    if (!NAMES[code]) return reply({ error: "bad_request" }, 400);
    const texts = (Array.isArray(body.texts) ? body.texts : []).map((t) => String(t ?? ""))
      .filter((t) => t.trim().length > 0 && t.length <= 1500).slice(0, prefill ? 80 : 60); // ab 13.12.: auch lange Forum-Texte
    if (!texts.length) return reply({ map: {} });
    const { data: known } = await admin.rpc("ui_tr_get", { p_lang: code, p_texts: texts });
    const map: Record<string, string> = (known && typeof known === "object") ? known as Record<string, string> : {};
    const missing = texts.filter((t) => !map[t]);
    if (!missing.length) return reply({ map });
    // Schutz: höchstens 40 Übersetzungs-Pakete pro Nutzer und Tag
    const day = new Date();
    day.setUTCHours(0, 0, 0, 0);
    const { count: n } = await admin.from("ai_usage").select("id", { count: "exact", head: true })
      .eq("user_id", userId).eq("action", "ui").gte("created_at", day.toISOString());
    if (!prefill && (n ?? 0) >= 40) return reply({ map });
    const apiKey = Deno.env.get("ANTHROPIC_API_KEY");
    if (!apiKey) return reply({ map });
    const r = await fetch("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "x-api-key": apiKey, "anthropic-version": "2023-06-01", "content-type": "application/json" },
      body: JSON.stringify({
        model: MODEL,
        max_tokens: prefill ? 8000 : 4000,
        system: `Du übersetzt Bedien-Texte einer Messenger-App (Wuzzo) von Deutsch ins ${NAMES[code]}. ` +
          `Übersetze sorgfältig und grammatisch korrekt, so wie eine Muttersprachlerin es in einer App schreiben würde. ` +
          `Kurz, freundlich, natürlich, Du-Form wie im Original. Emojis, Zeilenumbrüche (\n) und Platzhalter wie {n}, {name}, {sum} ` +
          `bleiben genau so. Eigennamen wie Wuzzo, Premium, VIP, SOS, HeartBeat, FlowTalk nicht übersetzen. ` +
          `Antworte NUR mit einem JSON-Array mit genau ${missing.length} Übersetzungen in derselben Reihenfolge.`,
        messages: [{ role: "user", content: JSON.stringify(missing) }],
      }),
    });
    if (!r.ok) {
      console.error("Anthropic ui", r.status, await r.text());
      return reply({ map });
    }
    const j = await r.json();
    const out = (j.content || []).filter((c: { type: string }) => c.type === "text").map((c: { text: string }) => c.text).join("");
    let arr: unknown[] = [];
    try {
      arr = JSON.parse(out.slice(out.indexOf("["), out.lastIndexOf("]") + 1));
    } catch {
      arr = [];
    }
    const fresh: Record<string, string> = {};
    if (Array.isArray(arr) && arr.length === missing.length) {
      // ab 0.54.58: Platzhalter ({n}, {name} …) müssen genau gleich bleiben, sonst nicht speichern
      const ph = (x: string) => (x.match(/\{[A-Za-z_0-9]+\}/g) || []).sort().join(",");
      missing.forEach((t, i) => {
        const v = String(arr[i] ?? "").trim();
        if (v && ph(v) === ph(t)) fresh[t] = v.slice(0, 2000);
      });
      if (Object.keys(fresh).length) await admin.rpc("ui_tr_put", { p_lang: code, p_map: fresh });
    }
    await admin.from("ai_usage").insert({
      user_id: userId, action: "ui",
      input_tokens: Number(j.usage?.input_tokens || 0), output_tokens: Number(j.usage?.output_tokens || 0),
      cost_usd: Number(j.usage?.input_tokens || 0) * PRICE_IN + Number(j.usage?.output_tokens || 0) * PRICE_OUT,
    });
    return reply({ map: { ...map, ...fresh } });
  }

  // 📊 ab 0.50.0: Monats-Kontingent (Grenzen aus dem Panel, VIP = ganze Familie, Team = unbegrenzt)
  try {
    const { data: q } = await admin.rpc("quota_for", { p_user: userId });
    // deno-lint-ignore no-explicit-any
    const qq = q as any;
    if (qq && !qq.unlimited && qq.limits && qq.used) {
      const lim0 = (k: string) => (typeof qq.limits[k] === "number" ? qq.limits[k] as number : null);
      const used0 = (k: string) => Number(qq.used[k] || 0);
      const kiActions = !["translate", "gif", "ui", "transcribe", "interpret", "letter", "tone", "pc_agent"].includes(action);
      const key = action === "translate" ? "trans" : action === "transcribe" ? "flow_min"
        : action === "interpret" ? "dolm_min" : kiActions ? "ki" : null;
      if (key) {
        const l = lim0(key);
        if (l !== null && used0(key) >= l) {
          return reply({ error: l === 0 ? "upgrade" : "month_limit", need: "premium", limit: l }, l === 0 ? 403 : 429);
        }
      }
    }
  } catch {
    // plus50.sql noch nicht ausgeführt → wie früher
  }

  // Sprachnachricht → Text (Deepgram). Alles andere → Claude.
  let audio: Uint8Array | null = null;
  let prompt: { system: string; messages: Msg[]; maxTokens: number } | null = null;
  if (action === "transcribe" || action === "interpret") {
    if (!Deno.env.get("DEEPGRAM_API_KEY")) return reply({ error: "not_configured" }, 503);
    if (action === "interpret") {
      // 🗣️ Dolmetscher: Minuten pro Monat je Paket
      if (lim.interpret <= 0) return reply({ error: "upgrade", need: "premium" }, 403);
      const { data: used } = await admin.from("ai_usage").select("input_tokens")
        .eq("user_id", userId).eq("action", "interpret").gte("created_at", startOfMonthIso);
      const secs = (used || []).reduce((s: number, r: { input_tokens: number }) => s + Number(r.input_tokens || 0), 0);
      if (secs >= lim.interpret * 60) return reply({ error: "month_limit", limit: lim.interpret }, 429);
    }
    try {
      const b64 = String(body.audio || "");
      if (!b64 || b64.length > 6_000_000) return reply({ error: "bad_request" }, 400); // max ca. 4 MB
      audio = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
    } catch {
      return reply({ error: "bad_request" }, 400);
    }
  } else {
    if (action === "letter") {
      // 📄 Brief-Erklärer: Anzahl pro Monat je Paket
      const { count: n } = await admin.from("ai_usage").select("id", { count: "exact", head: true })
        .eq("user_id", userId).eq("action", "letter").gte("created_at", startOfMonthIso);
      if ((n ?? 0) >= lim.letters) {
        return reply({ error: tier === "normal" ? "upgrade" : "month_limit", need: "premium", limit: lim.letters }, 429);
      }
    }
    if (action === "assistant") wissenJetzt = await wuzzoWissen(); // 🧠 Skyline kennt Wuzzo
    if (action !== "pc_agent") {
      prompt = buildPrompt(action, body, profile.language || "Deutsch");
      if (!prompt) return reply({ error: "bad_request" }, 400);
    }
  }

  // Tageslimit pro Nutzer (Übersetzen + Ton-Check haben ein eigenes, größeres Limit).
  // Dolmetscher und Brief-Erklärer haben eigene Monats-Grenzen (oben) und zählen hier nicht mit.
  const cheap = ["translate", "tone", "interpret", "letter"];
  const isCheap = cheap.includes(action);
  const dailyLimit = tier === "basis" ? 30 : isCheap
    ? Number(Deno.env.get("AI_TRANSLATE_DAILY_LIMIT") || "300")
    : Math.min(Number(Deno.env.get("AI_DAILY_MAX") || "200"), lim.daily);
  const startOfDay = new Date();
  startOfDay.setUTCHours(0, 0, 0, 0);
  let usageQuery = admin
    .from("ai_usage").select("id", { count: "exact", head: true })
    .eq("user_id", userId).gte("created_at", startOfDay.toISOString());
  usageQuery = isCheap
    ? usageQuery.in("action", cheap)
    : usageQuery.not("action", "in", `(${cheap.join(",")})`);
  const { count } = await usageQuery;
  if (!["interpret", "letter"].includes(action) && (count ?? 0) >= dailyLimit) {
    return reply({ error: "limit", limit: dailyLimit, tier }, 429);
  }

  // Kostenbremse für den ganzen Monat.
  // 💶 Kostenbremse: im Panel einstellbar (ab 0.48, app_settings „ai_budget_usd“) – sonst Secret, sonst 10 $
  let budget = Number(Deno.env.get("AI_MONTHLY_BUDGET_USD") || "10");
  try {
    const { data: b } = await admin.from("app_settings").select("value").eq("key", "ai_budget_usd").maybeSingle();
    if (b && Number(b.value) > 0) budget = Number(b.value);
  } catch {
    // Einstellung fehlt → Standard
  }
  const { data: spent } = await admin
    .from("ai_usage").select("cost_usd").gte("created_at", startOfMonthIso);
  const total = (spent || []).reduce((sum: number, r: { cost_usd: number | string }) => sum + Number(r.cost_usd), 0);
  if (total >= budget) return reply({ error: "budget" }, 429);

  // ---------- 💻 Skyline am Laptop (ab 17.12.2026): schlaues Gehirn mit Werkzeugen ----------
  // Nur für den Programmierer. Eigene Obergrenze: 5,40 $ (≈ 5 €) im Monat – danach günstiges Gehirn.
  if (action === "pc_agent") {
    const { data: rp } = await admin.from("profiles").select("admin_role").eq("id", userId).maybeSingle();
    if (!rp || rp.admin_role !== "programmierer") return reply({ error: "forbidden" }, 403);
    const { data: pcSpent } = await admin.from("ai_usage").select("cost_usd")
      .eq("user_id", userId).like("action", "pc_%").gte("created_at", startOfMonthIso);
    const pcTotal = (pcSpent || []).reduce((a: number, r: { cost_usd: number | string }) => a + Number(r.cost_usd), 0);
    const PC_CAP = 5.4;
    const smart = pcTotal < PC_CAP;
    const model = smart ? "claude-sonnet-5-5" : MODEL;
    const pIn = smart ? 2 / 1_000_000 : PRICE_IN, pOut = smart ? 10 / 1_000_000 : PRICE_OUT;
    const msgs = Array.isArray(body.messages) ? (body.messages as unknown[]).slice(-40) : [];
    const tools = Array.isArray(body.tools) ? (body.tools as unknown[]).slice(0, 40) : [];
    if (smart) tools.push({ type: "web_search_20260209", name: "web_search", max_uses: 3 });
    const apiKeyPc = Deno.env.get("ANTHROPIC_API_KEY");
    if (!apiKeyPc) return reply({ error: "not_configured" }, 503);
    const r = await fetch("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "x-api-key": apiKeyPc, "anthropic-version": "2023-06-01", "content-type": "application/json" },
      body: JSON.stringify({
        model, max_tokens: 1500, system: clip(body.system || "", 8000), messages: msgs, tools,
      }),
    });
    const j = await r.json();
    if (!r.ok) {
      console.error("pc_agent", r.status, JSON.stringify(j).slice(0, 500));
      return reply({ error: "ai_unavailable" }, 502);
    }
    const inT = Number(j.usage?.input_tokens || 0), outT = Number(j.usage?.output_tokens || 0);
    const searches = Number(j.usage?.server_tool_use?.web_search_requests || 0);
    const cost = inT * pIn + outT * pOut + searches * 0.01;
    await admin.from("ai_usage").insert({ user_id: userId, action: smart ? "pc_smart" : "pc_basic",
      input_tokens: inT, output_tokens: outT, cost_usd: cost });
    return reply({ content: j.content, stop_reason: j.stop_reason, smart,
      month_usd: Math.round((pcTotal + cost) * 100) / 100, cap_usd: PC_CAP });
  }

  // ---------- Sprachnachricht → Text ----------
  if (audio) {
    const dgKey = Deno.env.get("DEEPGRAM_API_KEY")!;
    const mime = clip(body.mime || "audio/mp4", 40);
    const tries = [
      "model=nova-3&detect_language=true&smart_format=true&punctuate=true",
      "model=nova-2&detect_language=true&smart_format=true&punctuate=true",
    ];
    let result: Record<string, unknown> | null = null;
    for (const q of tries) {
      const r = await fetch(`https://api.deepgram.com/v1/listen?${q}`, {
        method: "POST",
        headers: { Authorization: `Token ${dgKey}`, "Content-Type": mime },
        body: audio,
      });
      if (r.ok) {
        result = await r.json();
        break;
      }
      console.error("Deepgram", q, r.status, await r.text());
    }
    if (!result) return reply({ error: "ai_unavailable" }, 502);
    // deno-lint-ignore no-explicit-any
    const res = result as any;
    const alt = res?.results?.channels?.[0]?.alternatives?.[0];
    const text = String(alt?.transcript || "").trim();
    const lang = String(res?.results?.channels?.[0]?.detected_language || "");
    const seconds = Number(res?.metadata?.duration || 0);
    let translated = "";
    let extraCost = 0;
    if (action === "interpret" && text) {
      // 🗣️ gleich in die Zielsprache übersetzen
      const apiKey = Deno.env.get("ANTHROPIC_API_KEY");
      const target = clip(body.target_lang || "Deutsch", 40);
      if (apiKey) {
        const tr = await fetch("https://api.anthropic.com/v1/messages", {
          method: "POST",
          headers: { "x-api-key": apiKey, "anthropic-version": "2023-06-01", "content-type": "application/json" },
          body: JSON.stringify({
            model: MODEL,
            max_tokens: 800,
            system: `Du bist ein Dolmetscher in einem persönlichen Gespräch (z. B. beim Arzt oder auf dem Amt). ` +
              `Übersetze das Gesagte natürlich und genau ins ${target}. Antworte NUR mit der Übersetzung.`,
            messages: [{ role: "user", content: text }],
          }),
        });
        if (tr.ok) {
          const j = await tr.json();
          translated = (j.content || []).filter((c: { type: string }) => c.type === "text")
            .map((c: { text: string }) => c.text).join("").trim();
          extraCost = Number(j.usage?.input_tokens || 0) * PRICE_IN + Number(j.usage?.output_tokens || 0) * PRICE_OUT;
        } else {
          console.error("Anthropic interpret", tr.status, await tr.text());
        }
      }
    }
    await admin.from("ai_usage").insert({
      user_id: userId,
      action,
      input_tokens: Math.round(seconds),
      output_tokens: 0,
      cost_usd: (seconds / 60) * 0.0043 + extraCost,
    });
    if (action === "interpret") return reply({ text, translated, language: lang, seconds: Math.round(seconds) });
    return reply({ text, language: lang, remaining: Math.max(0, dailyLimit - (count ?? 0) - 1) });
  }

  // ---------- Anfrage an Claude ----------
  const apiKey = Deno.env.get("ANTHROPIC_API_KEY");
  if (!apiKey) return reply({ error: "not_configured" }, 503);
  const res = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST",
    headers: {
      "x-api-key": apiKey,
      "anthropic-version": "2023-06-01",
      "content-type": "application/json",
    },
    body: JSON.stringify({
      model: MODEL,
      max_tokens: prompt!.maxTokens,
      system: prompt!.system,
      messages: prompt!.messages,
    }),
  });
  if (!res.ok) {
    console.error("Anthropic", res.status, await res.text());
    return reply({ error: "ai_unavailable" }, 502);
  }
  const data = await res.json();
  const text: string = (data.content || [])
    .filter((c: { type: string }) => c.type === "text")
    .map((c: { text: string }) => c.text)
    .join("")
    .trim();
  const inTok = Number(data.usage?.input_tokens || 0);
  const outTok = Number(data.usage?.output_tokens || 0);

  await admin.from("ai_usage").insert({
    user_id: userId,
    action,
    input_tokens: inTok,
    output_tokens: outTok,
    cost_usd: inTok * PRICE_IN + outTok * PRICE_OUT,
  });

  if (action === "translate" && text === SAME) return reply({ text: "", same: true });
  if (action === "tone") {
    let harsh = false, hint = "", softer = "";
    try {
      const j = JSON.parse(text.slice(text.indexOf("{"), text.lastIndexOf("}") + 1));
      harsh = j.harsh === true;
      hint = String(j.hint || "").trim();
      softer = String(j.softer || "").trim();
    } catch {
      harsh = false;
    }
    return reply({ harsh: harsh && softer.length > 0, hint, softer });
  }
  if (action === "suggest") {
    let suggestions: string[] = [];
    try {
      const start = text.indexOf("["), end = text.lastIndexOf("]");
      const arr = JSON.parse(text.slice(start, end + 1));
      if (Array.isArray(arr)) suggestions = arr.map((x) => String(x).trim()).filter(Boolean);
    } catch {
      suggestions = text.split("\n").map((l) => l.replace(/^[-•\d.)\s"]+|"$/g, "").trim()).filter(Boolean);
    }
    return reply({ suggestions: suggestions.slice(0, 3), remaining: Math.max(0, dailyLimit - (count ?? 0) - 1) });
  }
  return reply({ text, remaining: Math.max(0, dailyLimit - (count ?? 0) - 1) });
});

// Vatte Hospital OS — Phase 16: Voice (Hindi / English / Hinglish / Marathi)
// Uses the browser's own speech tools (free, no key): SpeechRecognition = bolkar likhna, speechSynthesis = bolkar sunana.
// Note: the phone's browser (Apple / Google) turns the voice into text on its servers — use only with dummy patients for now.
const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
export const canListen = !!SR;
export const canSpeak = "speechSynthesis" in window;

export const LANGS = [
  { id: "hinglish", name: "Hinglish", rec: "en-IN" },   // Roman letters me aata hai — AI sabse achha samajhta hai
  { id: "hi", name: "हिंदी", rec: "hi-IN" },
  { id: "en", name: "English", rec: "en-IN" },
  { id: "mr", name: "मराठी", rec: "mr-IN" }
];
const get = (k, d) => { try { return localStorage.getItem(k) ?? d; } catch { return d; } };
const put = (k, v) => { try { localStorage.setItem(k, v); } catch {} };
export const lang = () => LANGS.find(l => l.id === get("vh_lang", "hinglish")) || LANGS[0];
export const setLang = id => put("vh_lang", id);
export const autoSpeak = () => get("vh_speak", "0") === "1";
export const setAutoSpeak = on => put("vh_speak", on ? "1" : "0");

// Small language dropdown. onChange optional.
export function langPicker(onChange) {
  const s = document.createElement("select");
  s.title = "Bolne ki bhasha";
  s.style.cssText = "width:auto;padding:6px 8px;font-size:13px";
  s.innerHTML = LANGS.map(l => `<option value="${l.id}" ${l.id === lang().id ? "selected" : ""}>🗣️ ${l.name}</option>`).join("");
  s.onchange = () => { setLang(s.value); onChange && onChange(s.value); };
  return s;
}

// ---------- Listen (voice → text) ----------
let REC = null;
export const listening = () => !!REC;
export function stop() { if (REC) { try { REC.stop(); } catch {} } }

// onText(text, final) is called while speaking (live) and once at the end (final=true). onEnd(err) always called.
export function listen({ onText, onEnd } = {}) {
  if (!SR) { onEnd && onEnd("Is browser mein mic se likhna nahi chalta. Safari / Chrome naya version use karein."); return; }
  stop(); unlockSpeech(); hush();
  const r = new SR();
  r.lang = lang().rec; r.interimResults = true; r.continuous = false; r.maxAlternatives = 1;
  let text = "", err = null, quiet = null;
  const maxT = setTimeout(() => stop(), 30000);              // 30 sec se zyada nahi
  const idle = () => { clearTimeout(quiet); quiet = setTimeout(() => stop(), 2500); }; // 2.5 sec chup = khatam
  r.onresult = e => {
    text = Array.from(e.results).map(x => x[0].transcript).join(" ").replace(/\s+/g, " ").trim();
    onText && onText(text, false); idle();
  };
  r.onerror = e => {
    err = e.error === "not-allowed" || e.error === "service-not-allowed" ? "Mic ki permission nahi mili. Settings → Safari → Microphone → Allow karein."
      : e.error === "no-speech" ? "Kuch sunai nahi diya. Dobara 🎤 dabakar bolein."
      : e.error === "network" ? "Internet nahi hai — bolkar likhne ke liye internet chahiye."
      : e.error === "aborted" ? null : "Mic error: " + e.error;
  };
  r.onend = () => {
    clearTimeout(maxT); clearTimeout(quiet); REC = null;
    if (text) onText && onText(text, true);
    onEnd && onEnd(text ? null : err);
  };
  REC = r;
  try { r.start(); } catch (e) { REC = null; onEnd && onEnd("Mic shuru nahi hua: " + e.message); }
}

// ---------- Speak (text → voice) ----------
let unlocked = false;
// iPad / iPhone only allow speech after a tap — call this inside any tap.
export function unlockSpeech() {
  if (!canSpeak || unlocked) return;
  unlocked = true;
  try { const u = new SpeechSynthesisUtterance(" "); u.volume = 0; speechSynthesis.speak(u); } catch {}
}
export function hush() { if (canSpeak) try { speechSynthesis.cancel(); } catch {} }
export const speaking = () => canSpeak && speechSynthesis.speaking;

function pickVoice(code) {
  const vs = speechSynthesis.getVoices();
  const base = code.split("-")[0];
  return vs.find(v => v.lang.replace("_", "-") === code) || vs.find(v => v.lang.startsWith(base)) || null;
}
const clean = t => String(t || "")
  .replace(/\*\*/g, "").replace(/[#_`>]/g, " ")
  .replace(/\b([A-Z]{2})(\d{8})\b/g, (_, a, n) => a.split("").join(" ") + " " + n.split("").join(" ")) // UHID akshar-akshar
  .replace(/[\u{1F000}-\u{1FAFF}\u{2600}-\u{27BF}\u{FE0F}]/gu, " ")  // emoji hatao
  .replace(/₹\s?/g, "Rs ").replace(/\s+/g, " ").trim();

// Speaks text; Devanagari → Hindi / Marathi voice, Roman → Indian English voice. onDone called at the end.
export function speak(text, onDone) {
  if (!canSpeak) { onDone && onDone(); return; }
  hush();
  const t = clean(text);
  if (!t) { onDone && onDone(); return; }
  const deva = /[ऀ-ॿ]/.test(t);
  const code = deva ? (lang().id === "mr" ? "mr-IN" : "hi-IN") : "en-IN";
  // long answers: speak in pieces (iPad stops very long speech)
  const parts = t.match(/[^.!?।\n]{1,220}[.!?।]?/g) || [t];
  let i = 0;
  const next = () => {
    if (i >= parts.length) { onDone && onDone(); return; }
    const u = new SpeechSynthesisUtterance(parts[i++].trim());
    u.lang = code;
    const v = pickVoice(code) || (code === "mr-IN" ? pickVoice("hi-IN") : null);
    if (v) u.voice = v;
    u.rate = 1; u.onend = next; u.onerror = () => { onDone && onDone(); };
    speechSynthesis.speak(u);
  };
  next();
}
if (canSpeak) { try { speechSynthesis.getVoices(); speechSynthesis.onvoiceschanged = () => speechSynthesis.getVoices(); } catch {} }

// ---------- Mic button for any text box ----------
// Adds a 🎤 next to the box; spoken words are added to what is already written.
export function attachMic(box) {
  if (!canListen || !box || box.dataset.mic) return;
  box.dataset.mic = "1";
  const b = document.createElement("button");
  b.type = "button"; b.className = "small ghost vmic"; b.textContent = "🎤 Bolkar likho";
  b.style.cssText = "margin:4px 0 6px";
  b.onclick = () => {
    if (listening()) return stop();
    const before = box.value ? box.value.replace(/\s+$/, "") + " " : "";
    b.textContent = "⏺️ Sun raha hoon… (rokne ke liye dabao)"; b.style.background = "#fee2e2";
    listen({
      onText: t => { box.value = before + t; box.dispatchEvent(new Event("input", { bubbles: true })); },
      onEnd: err => { b.textContent = "🎤 Bolkar likho"; b.style.background = ""; if (err) alert(err); }
    });
  };
  box.insertAdjacentElement("afterend", b);
}

// Watches the whole app and gives every big text box (textarea) its own mic.
export function autoMics(root = document.getElementById("app")) {
  if (!canListen || !root) return;
  const scan = () => root.querySelectorAll("textarea:not([data-mic]):not([data-nomic])").forEach(attachMic);
  scan();
  new MutationObserver(scan).observe(root, { childList: true, subtree: true });
}

// ---------- Home voice command ----------
// "Pharmacy kholo" → opens module. Anything else → question to that person's main AI.
const OPEN = /\b(kholo|khol|kholna|open|chalo|dikhao|le chalo|jao)\b|उघड|खोलो|दाखव|दिखाओ|चलो/i;
const KEYS = [
  ["records", /record|follow ?up|discharge|prescription|पर्चा/i],
  ["boss", /boss|control/i], ["dashboard", /dashboard|डॅशबोर्ड|डैशबोर्ड/i],
  ["reception", /reception|registration|register|रिसेप्शन/i], ["nursing", /nursing|sister|vitals|सिस्टर|नर्स/i],
  ["nidan", /nidan|history|निदान/i], ["chat", /\bchat\b|ai se baat/i], ["agents", /agent/i],
  ["appointments", /appointment|token|अपॉइंटमेंट/i], ["accounts", /account|bill|बिल|hisaab|हिसाब/i],
  ["pharmacy", /pharmacy|medical|dawa|दवा|औषध|फार्मसी/i], ["lab", /\blab\b|laboratory|लॅब|लैब/i],
  ["hr", /\bhr\b|salary|staff/i], ["ops", /operation|repair|hazri|kharid/i],
  ["quality", /quality|checklist|safety/i],
  ["audit", /audit/i]
];
const MAIN_AI = { doctor: "boss", admin: "boss", nurse: "nurse", receptionist: "reception", pharmacist: "pharmacy", lab: "lab", accountant: "accountant" };

export function commandBar(el, { me, modules, openModule, ask }) {
  if (!canListen || !el) return;
  el.innerHTML = `<div class="card" style="padding:10px 12px;display:flex;gap:8px;align-items:center;flex-wrap:wrap">
    <button id="vcmd" style="flex:1;min-width:180px">🎤 Bolo — "Pharmacy kholo" ya kuch bhi poochho</button>
    <span id="vlang"></span><div id="vtxt" class="muted" style="width:100%;font-size:14px;display:none"></div></div>`;
  el.querySelector("#vlang").appendChild(langPicker());
  const btn = el.querySelector("#vcmd"), out = el.querySelector("#vtxt");
  btn.onclick = () => {
    if (listening()) return stop();
    btn.textContent = "⏺️ Sun raha hoon… bolo"; btn.style.background = "#dc2626";
    out.style.display = "block"; out.textContent = "";
    listen({
      onText: t => { out.textContent = "“" + t + "”"; },
      onEnd: err => {
        btn.textContent = "🎤 Bolo — \"Pharmacy kholo\" ya kuch bhi poochho"; btn.style.background = "";
        if (err) { out.textContent = "⚠️ " + err; return; }
        const t = out.textContent.replace(/[“”]/g, "");
        if (!t) return;
        const mine = modules.filter(m => m.roles.includes(me.role));
        if (OPEN.test(t)) {
          const hit = KEYS.find(([id, re]) => re.test(t) && mine.some(m => m.id === id));
          if (hit) { speak("Theek hai"); return openModule(hit[0]); }
        }
        const ai = MAIN_AI[me.role];
        if (ai && mine.some(m => m.id === "chat")) return ask(ai, t);
        out.textContent = "⚠️ Samajh nahi aaya. Jaise bolo: \"Pharmacy kholo\".";
      }
    });
  };
}

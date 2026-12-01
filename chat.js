// Vatte Hospital OS — Phase 8: AI Chat (Sister AI / Reception AI)
// Talks to the 'agent-chat' server function. The AI only sees hospital data through tools that use
// this user's own login; patient names are hidden from the AI as codes. Every chat is saved (ai_conversations / ai_messages).
let C, AG = null, CONV = null, BUSY = false, LIST = [], V = null, VIA_VOICE = false, HANDS = false;
const $ = id => document.getElementById(id);
const TOOL = { find_patient: "🔎 patient dhoonda", latest_vitals: "🩺 vitals dekhe", list_beds: "🛏️ bed list",
  "nurse__overdue_vitals": "⏰ baaki vitals", "operations__beds": "🛏️ bed sthiti", "followup__due": "📞 follow-up list",
  "followup__schedule": "✋ follow-up approval ko bheja", "operations__bed_status": "✋ bed badlav approval ko bheja",
  "reception__today": "🧾 aaj ka hisaab", "appointment__today": "📅 appointments", "lab__pending": "🧪 lab baaki", "lab__today": "🧪 aaj ka lab", "hr__today": "👥 aaj ki hazri", "records__pending": "🗂️ records baaki", "quality__today": "✅ aaj ki quality", "quality__numbers": "📈 quality numbers", "hr__salary_due": "💵 salary baaki", "hr__staff_list": "👥 staff list", "data__read": "🔎 data padha", "hr__mark_attendance": "✋ hazri card", "hr__salary_adjust": "✋ bonus / cut card",
  "hr__increment": "✋ increment card", "hr__staff_add": "✋ naya staff card", "hr__staff_update": "✋ staff badlav card", "hr__staff_resign": "✋ resign card",
  "operations__tickets": "🛠️ repair / service", "procurement__pending": "🛒 kharid baaki", "lab__patient_reports": "🧪 patient ki reports",
  "pharmacy__stock": "💊 stock / expiry", "pharmacy__find_medicine": "💊 dawa dhoondi", "pharmacy__sales_today": "💊 aaj ki bikri",
  "pharmacy__reorder": "📦 kya mangwana hai", "pharmacy__order_draft": "✋ order list approval ko bheji", "accountant__dues": "💰 baaki bill", "boss__daily_report": "🤖 poori report", "boss__priorities": "🎯 zaroori kaam", "ipd__admitted": "🛏️ admit patient list", "patients__list": "👥 saare patient", "opd__list": "🧑‍⚕️ OPD list", "ipd__movements": "🔁 admit / discharge list", "patient__summary": "📋 patient ki jhalak", "boss__numbers": "📊 aankde" };
const HINTS = {
  nurse: ["Kis patient ke vitals baaki hain?", "Kitne bed khali hain?", "Aaj ke follow-up batao", "Dummy Ramesh ke aakhri vitals"],
  reception: ["Aaj ka hisaab batao", "Kitne bed khali hain?", "Aaj ki appointments", "Aaj ke follow-up kaun se hain?"],
  boss: ["Aaj ki report do", "Kitne doctor hain?", "Kal ki total collection kitni thi?", "Aaj kaun kaun absent hai?", "Saare patient ki list do", "Abhi admit saare patient ki list do", "Aaj ke OPD patient kaun hain?", "Abhi kya zaroori hai?", "Aaj ke aankde kal se kaise hain?", "Aaj hospital ka haal batao", "Baaki bill kitne hain?"],
  appointment: ["Aaj ki appointments batao"],
  lab: ["Kaun se test baaki hain?", "Aaj lab mein kitna kaam hua?", "Koi critical report hai?"],
  pharmacy: ["Paracetamol kitni bachi hai?", "Kaunsi dawa expire hone wali hai?", "Kya mangwana hai?", "Aaj kitni bikri hui?"],
  accountant: ["Kitne bill baaki hain?"],
  followup: ["Aaj ke follow-up batao", "Kaun se follow-up late hain?"],
  operations: ["Kitne bed khali hain?", "Kaun se repair baaki hain?", "Kis machine ki service due hai?"],
  records: ["Kaun se note / discharge summary baaki hain?", "Aaj ke follow-up batao"],
  quality: ["Aaj ki checklist ka haal?", "Is mahine ke quality numbers batao"],
  hr: ["Poori staff list do", "Aaj kaun haazir hai?", "Pichhle mahine ki salary kitni baaki hai?"],
  procurement: ["Kaun si kharid manzoori ke liye baaki hai?", "Kaun si dawa mangwani hai?"]
};
let ICON = {};

export async function render(ctx, pick = null, opts = {}) {
  C = ctx; CONV = null; AG = null; HANDS = false;
  C.app.innerHTML = `<button class="ghost small back" id="bk">← Wapas</button>
    <h2 style="margin:0 0 4px">💬 AI se baat</h2><div id="body"><div class="card">Loading…</div></div>`;
  $("bk").onclick = () => { V && (V.stop(), V.hush()); C.goHome(); };
  if (!V) V = await import("./voice.js?v=" + (window.APP_VERSION || "")).catch(() => null);
  const [{ data, error }, { data: ag }] = await Promise.all([
    C.sb.from("ai_chat_agents").select("*"),
    C.sb.from("agents").select("id, icon, responsibilities, status")
  ]);
  if (error) { $("body").innerHTML = `<div class="card msg err">${C.esc(error.message)}</div>`; return; }
  ICON = Object.fromEntries((ag || []).map(x => [x.id, x]));
  const order = ["boss", "nurse", "reception", "appointment", "lab", "pharmacy", "accountant", "followup", "operations", "hr", "procurement", "records", "quality"];
  LIST = (data || []).filter(a => a.roles.includes(C.me.role)).sort((x, y) => order.indexOf(x.agent_id) - order.indexOf(y.agent_id));
  if (!LIST.length) { $("body").innerHTML = `<div class="card"><p class="muted">Aapke role ke liye abhi koi AI chat nahi hai.</p></div>`; return; }
  const chosen = pick && LIST.find(a => a.agent_id === pick);
  if (chosen) {
    open(chosen);
    if (opts.ask) { $("q").value = opts.ask; VIA_VOICE = !!opts.voice; send(); }
    return;
  }
  if (LIST.length === 1) return open(LIST[0]);
  $("body").innerHTML = `<p class="muted">Kis AI se baat karni hai? Har baat-cheet hamesha save rehti hai.</p><div class="grid">${LIST.map(a => `
    <button class="tile" data-a="${a.agent_id}"><span class="ico">${ICON[a.agent_id]?.icon || "🤖"}</span>${C.esc(a.title)}
    <small>${C.esc((ICON[a.agent_id]?.responsibilities || "").split(",").slice(0, 3).join(","))}</small></button>`).join("")}</div>`;
  $("body").querySelectorAll("[data-a]").forEach(b => b.onclick = () => open(LIST.find(a => a.agent_id === b.dataset.a)));
}

function open(a, conv = null) {
  AG = a; CONV = conv;
  $("body").innerHTML = `
    <div class="row" style="justify-content:space-between;margin-bottom:6px;gap:6px">
      <b>${ICON[a.agent_id]?.icon || "🤖"} ${C.esc(a.title)}</b>
      <span class="row" style="gap:6px">
        <button class="small ghost" id="old">🕘 Purani baatein</button>
        <button class="small ghost" id="new">＋ Nayi</button>
        ${V?.canSpeak ? `<button class="small ghost" id="spk" title="Jawab bolkar sunao">${V.autoSpeak() ? "🔊 Bolkar" : "🔇 Chup"}</button>` : ""}
        ${V?.canListen && V?.canSpeak ? `<button class="small ghost" id="hands" title="Haath-free: AI bolega, phir apne aap sunega">🎧 Haath-free</button>` : ""}
        <span id="vl"></span>
        ${LIST.length > 1 ? `<button class="small ghost" id="sw">Badlo</button>` : ""}
      </span>
    </div>
    <div id="oldlist"></div>
    <div class="card" style="background:#fffbeb;border-color:#fde68a;padding:8px 10px;font-size:13px">
      ⚠️ Ye AI hai — galti ho sakti hai. Diagnosis / dawa nahi deta, kuch approve nahi karta. Abhi sirf <b>dummy (nakli) patient</b> ke saath use karein. Saari baat-cheet hamesha save rehti hai (koi delete nahi kar sakta).</div>
    <div id="chat" style="display:flex;flex-direction:column;gap:8px;margin:10px 0;min-height:200px"></div>
    <div class="row" id="hints" style="gap:6px;flex-wrap:wrap;margin-bottom:8px">${(HINTS[a.agent_id] || []).map(h =>
      `<button class="small ghost" data-h="${C.esc(h)}">${C.esc(h)}</button>`).join("")}</div>
    <form id="f" class="row" style="gap:6px;position:sticky;bottom:0;background:var(--bg,#f6f8f8);padding:6px 0">
      ${V?.canListen ? `<button type="button" id="mic" title="Bolkar poochho" style="padding:12px 14px">🎤</button>` : ""}
      <input id="q" placeholder="${V?.canListen ? "Likho ya 🎤 dabakar bolo…" : "Poochiye… (Hinglish / मराठी / English)"}" maxlength="2000" autocomplete="off" style="flex:1">
      <button id="send">Bhejo</button>
    </form>`;
  if ($("sw")) $("sw").onclick = () => { V && (V.stop(), V.hush()); render(C); };
  if ($("vl") && V?.canListen) $("vl").appendChild(V.langPicker());
  if ($("mic")) $("mic").onclick = () => mic();
  if ($("spk")) $("spk").onclick = () => {
    const on = !V.autoSpeak(); V.setAutoSpeak(on); V.unlockSpeech();
    $("spk").textContent = on ? "🔊 Bolkar" : "🔇 Chup"; if (!on) V.hush();
  };
  if ($("hands")) $("hands").onclick = () => {
    HANDS = !HANDS;
    $("hands").style.background = HANDS ? "#0f766e" : ""; $("hands").style.color = HANDS ? "#fff" : "";
    $("hands").textContent = HANDS ? "🎧 Haath-free ON" : "🎧 Haath-free";
    if (HANDS) mic(); else { V.stop(); V.hush(); }
  };
  $("new").onclick = () => open(a, null);
  $("old").onclick = showOld;
  $("hints").querySelectorAll("[data-h]").forEach(b => b.onclick = () => { $("q").value = b.dataset.h; send(); });
  $("f").onsubmit = e => { e.preventDefault(); send(); };
  $("chat").addEventListener("click", e => {
    const sp = e.target.closest("[data-say]");
    if (sp) { e.preventDefault(); V.unlockSpeech(); V.speaking() ? V.hush() : V.speak(sp.closest(".bub").dataset.text); return; }
    const l = e.target.closest("[data-uhid]");
    if (!l) return;
    e.preventDefault();
    const agentNow = AG, convNow = CONV;
    import("./timeline.js?v=" + (window.APP_VERSION || "")).then(m => m.render(C, l.dataset.uhid, () => {
      C.app.innerHTML = `<button class="ghost small back" id="bk">← Wapas</button><h2 style="margin:0 0 4px">💬 AI se baat</h2><div id="body"></div>`;
      $("bk").onclick = () => render(C);
      open(agentNow, convNow);
    }));
  });
  if (conv) loadConv(conv); else
    bubble("model", `Namaste${C.me.full_name ? " " + C.me.full_name : ""} 🙏 Main ${a.title} hoon. Aap mujhse hospital ke kaam ke baare mein pooch sakte hain.`);
}

async function showOld() {
  const box = $("oldlist");
  if (box.innerHTML) { box.innerHTML = ""; return; }
  box.innerHTML = `<div class="card">Loading…</div>`;
  const { data, error } = await C.sb.from("ai_conversations").select("id, title, updated_at, user_id")
    .eq("agent_id", AG.agent_id).eq("user_id", C.me.id).order("updated_at", { ascending: false }).limit(30);
  if (error) { box.innerHTML = `<div class="card msg err">${C.esc(error.message)}</div>`; return; }
  box.innerHTML = `<div class="card" style="max-height:260px;overflow:auto">${data.length ? data.map(c => `
    <button class="ghost full" style="text-align:left;margin:3px 0" data-c="${c.id}">💬 ${C.esc(c.title)}
      <small class="muted"> · ${new Date(c.updated_at).toLocaleString("en-IN", { day: "2-digit", month: "short", hour: "2-digit", minute: "2-digit" })}</small></button>`).join("")
    : "<p class='muted' style='margin:0'>Abhi koi purani baat nahi.</p>"}</div>`;
  box.querySelectorAll("[data-c]").forEach(b => b.onclick = () => open(AG, b.dataset.c));
}

async function loadConv(id) {
  if ($("hints")) $("hints").style.display = "none";
  const { data, error } = await C.sb.from("ai_messages").select("role, content, provider, ms, tools, created_at")
    .eq("conversation_id", id).order("id");
  if (error) { bubble("model", "❌ " + error.message); return; }
  for (const m of data) bubble(m.role === "user" ? "user" : "model", m.content, m.role === "user" ? "" : meta(m.tools, m.provider, m.ms));
}

const meta = (tools, provider, ms) => {
  const chips = (tools || []).map(t => `<span class="badge" style="font-size:11px;margin:2px">${C.esc(TOOL[t] || t)}</span>`).join("");
  const who = provider ? `<span class="muted" style="font-size:11px;margin-left:4px">⚡ ${C.esc(provider)}${ms ? " · " + (ms / 1000).toFixed(1) + " sec" : ""}</span>` : "";
  return chips || who ? `<div style="margin-top:6px">${chips}${who}</div>` : "";
};

// patient names / UHIDs in AI answers become links that open the full patient timeline
function linkify(html, people = []) {
  const map = new Map();
  for (const p of people) { if (p.name) map.set(C.esc(p.name), p.uhid); if (p.uhid) map.set(C.esc(p.uhid), p.uhid); }
  const names = [...map.keys()].sort((x, y) => y.length - x.length).map(s => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
  const re = new RegExp([...names, "\\b[A-Z]{2}\\d{8}\\b"].join("|"), "g");
  return html.replace(re, m => `<a href="#" data-uhid="${map.get(m) || m}" style="color:#0f766e;font-weight:600;text-decoration:underline">${m}</a>`)
    .replace(/(^|[^\w>])([6-9]\d{9})\b/g, (_, pre, ph) => `${pre}<a class="callbtn" style="padding:2px 8px;font-size:13px" href="tel:+91${ph}">📞 ${ph}</a>`);
}

function bubble(role, text, extra = "", people = []) {
  const me = role === "user";
  const d = document.createElement("div");
  d.className = "bub"; d.dataset.text = text;
  d.style.cssText = `align-self:${me ? "flex-end" : "flex-start"};max-width:88%;padding:8px 12px;border-radius:14px;white-space:pre-wrap;line-height:1.4;` +
    (me ? "background:#0f766e;color:#fff;border-bottom-right-radius:4px" : "background:#fff;border:1px solid #e2e8f0;border-bottom-left-radius:4px");
  const body = C.esc(text).replace(/\*\*(.+?)\*\*/g, "<b>$1</b>");
  const say = !me && V?.canSpeak && extra !== null && !/^[⏳❌]/.test(text)
    ? ` <a href="#" data-say="1" title="Suno" style="text-decoration:none;font-size:15px">🔊</a>` : "";
  d.innerHTML = (me ? body : linkify(body, people)) + say + (extra || "");
  $("chat").appendChild(d);
  d.scrollIntoView({ behavior: "smooth", block: "end" });
  return d;
}

async function send() {
  const q = $("q").value.trim();
  if (!q || BUSY) return;
  BUSY = true; $("send").disabled = true; $("q").value = "";
  if ($("hints")) $("hints").style.display = "none";
  bubble("user", q);
  const wait = bubble("model", "⏳ Soch raha hoon…", null);
  const voiced = VIA_VOICE; VIA_VOICE = false;
  if (V) { V.unlockSpeech(); V.hush(); }
  const t0 = Date.now();
  const tick = setInterval(() => { wait.textContent = "⏳ Soch raha hoon… " + Math.round((Date.now() - t0) / 1000) + " sec"; }, 1000);
  try {
    const { data, error } = await C.sb.functions.invoke("agent-chat", { body: { agent: AG.agent_id, text: q, conversation_id: CONV } });
    let msg = error ? null : data;
    if (error) {
      try { msg = await error.context.json(); } catch { msg = { error: error.message }; }
    }
    clearInterval(tick); wait.remove();
    if (!msg || msg.error) {
      bubble("model", "❌ " + (msg?.error || "Kuch gadbad hui"));
      if (msg?.setup) bubble("model", "Doctor sahab: AI chalu karne ke liye Supabase mein AI key lagani hai.");
    } else {
      CONV = msg.conversation_id || CONV;
      bubble("model", msg.reply, meta(msg.tools, msg.provider, msg.ms), msg.patients || []);
      (msg.pending || []).forEach(card);
      if (V?.canSpeak && (voiced || HANDS || V.autoSpeak())) {
        BUSY = false; $("send").disabled = false;
        V.speak(msg.reply, () => { if (HANDS && $("mic")) setTimeout(mic, 400); });
        return;
      }
    }
  } catch (e) {
    clearInterval(tick); wait.remove();
    bubble("model", "❌ Internet / server se baat nahi hui: " + e.message);
  }
  BUSY = false; if ($("send")) $("send").disabled = false;
  if (HANDS && $("mic")) setTimeout(mic, 400); else if ($("q")) $("q").focus();
}

// 🎤: speak → text appears in the box → sent automatically when you stop speaking
function mic() {
  if (!V || !$("mic") || BUSY) return;
  if (V.listening()) return V.stop();
  const b = $("mic");
  b.textContent = "⏺️"; b.style.background = "#dc2626";
  $("q").value = ""; $("q").placeholder = "Sun raha hoon… bolo";
  V.listen({
    onText: t => { if ($("q")) $("q").value = t; },
    onEnd: err => {
      if (!$("mic")) return;
      b.textContent = "🎤"; b.style.background = ""; $("q").placeholder = "Likho ya 🎤 dabakar bolo…";
      if (err) {
        if (HANDS && /sunai nahi/.test(err)) { HANDS = false; const h = $("hands"); if (h) { h.textContent = "🎧 Haath-free"; h.style.background = ""; h.style.color = ""; } }
        bubble("model", "🎤 " + err, null); return;
      }
      if ($("q").value.trim()) { VIA_VOICE = true; send(); }
    }
  });
}

// ✋ Confirm card: nothing changes until the doctor taps "Haan, karo". After it is done → Undo (last action only).
function card(p) {
  const d = document.createElement("div");
  d.className = "card";
  d.style.cssText = "align-self:stretch;background:#fffbeb;border-color:#f59e0b;padding:12px;margin:0";
  d.innerHTML = `<b>✋ Confirm karein: ${C.esc(p.title)}</b><div style="margin:6px 0;line-height:1.4">${C.esc(p.preview)}</div>
    <div class="row"><button class="small" data-ok>✅ Haan, karo</button><button class="small ghost" data-no>✖ Cancel</button></div><p class="msg" style="margin:6px 0 0"></p>`;
  const m = d.querySelector(".msg"), btns = d.querySelectorAll("button");
  const go = async ok => {
    btns.forEach(b => b.disabled = true);
    m.className = "msg"; m.textContent = "Ruko…";
    const { data, error } = await C.sb.rpc("agent_decide", { p_task: p.task_id, p_approve: ok, p_note: ok ? null : "Doctor ne cancel kiya" });
    if (error) { m.className = "msg err"; m.textContent = "❌ " + error.message; return; }
    if (!ok) { m.textContent = "✖ Cancel kar diya — kuch nahi badla."; d.style.opacity = ".6"; return; }
    if (data.status !== "done") { m.className = "msg err"; m.textContent = "❌ Nahi hua: " + (data.error || data.status); return; }
    m.className = "msg ok"; m.innerHTML = "✓ " + C.esc(data.summary || "Ho gaya") + ` <button class="small ghost" data-undo style="margin-left:6px">↩️ Undo</button>`;
    d.style.background = "#f0fdf4"; d.style.borderColor = "#86efac";
    if (V?.canSpeak && (HANDS || V.autoSpeak())) V.speak("Ho gaya. " + (data.summary || ""));
    m.querySelector("[data-undo]").onclick = async e => {
      e.target.disabled = true;
      const r = await C.sb.rpc("boss_undo", { p_task: p.task_id });
      m.className = "msg " + (r.error ? "err" : "ok");
      m.textContent = r.error ? "❌ " + r.error.message : "↩️ Wapas le liya: " + r.data;
    };
  };
  btns[0].onclick = () => go(true);
  btns[1].onclick = () => go(false);
  $("chat").appendChild(d);
  d.scrollIntoView({ behavior: "smooth", block: "end" });
}

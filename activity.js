// Vatte Hospital OS — Phase 16c: Boss AI Activity
// Every change Boss AI made (from audit_logs 'ai:*'): who asked, exact chat words, old → new, time.
// Top: cards still waiting for "Haan, karo", and Undo for the LAST action.
let C;
const $ = id => document.getElementById(id);
const NAME = {
  "ai:hr.mark_attendance": "🕘 Hazri", "ai:hr.salary_adjust": "💰 Bonus / cut", "ai:hr.increment": "📈 Increment",
  "ai:hr.staff_add": "🆕 Naya staff", "ai:hr.staff_update": "🔁 Staff badla", "ai:hr.staff_resign": "👋 Resigned", "ai:undo": "↩️ Undo"
};
const val = v => v == null || v === "" ? "—" : typeof v === "object" ? Object.entries(v).filter(([, x]) => x != null && x !== "").map(([k, x]) => `${k}: ${x}`).join(", ") : String(v);

export async function render(ctx, back) {
  C = ctx;
  C.app.innerHTML = `<button class="ghost small back" id="bk">← Wapas</button>
    <h2 style="margin:0 0 4px">📜 Boss AI ke kaam</h2>
    <p class="muted" style="margin:0 0 10px">AI ne jo bhi badla — kisne kaha, kya kaha, pehle kya tha, ab kya hai. Ye record koi mita nahi sakta.</p>
    <div id="wait"></div><div id="last"></div><div id="list"><div class="card">Loading…</div></div>`;
  $("bk").onclick = back || C.goHome;
  load();
}

async function load() {
  const acts = (await C.sb.from("agent_actions").select("id, title").eq("kind", "act")).data || [];
  const title = Object.fromEntries(acts.map(a => [a.id, a.title]));
  const [{ data: wait }, { data: last }, { data: logs, error }] = await Promise.all([
    C.sb.from("agent_tasks").select("id, action, preview, summary, created_at").eq("status", "waiting_approval")
      .in("action", acts.map(a => a.id)).order("created_at", { ascending: false }).limit(20),
    C.sb.rpc("boss_last_action"),
    C.sb.from("audit_logs").select("id, action, details, created_at").like("action", "ai:%").order("created_at", { ascending: false }).limit(100)
  ]);
  $("wait").innerHTML = (wait || []).length ? `<h3 style="margin:8px 0 6px">✋ Aapke "Haan" ka intezaar</h3>` + wait.map(t => `
    <div class="card" style="background:#fffbeb;border-color:#fde68a;padding:12px">
      <b>${C.esc(title[t.action] || t.action)}</b><br>${C.esc(t.preview || t.summary || "")}
      <div class="row" style="margin-top:8px"><button class="small" data-ok="${t.id}">✅ Haan, karo</button>
      <button class="small ghost" data-no="${t.id}">✖ Cancel</button></div><p class="msg" id="m${t.id}"></p></div>`).join("") : "";
  $("wait").querySelectorAll("[data-ok],[data-no]").forEach(b => b.onclick = () => decide(b.dataset.ok || b.dataset.no, !!b.dataset.ok, b));
  const L = last && last.id ? last : null;
  $("last").innerHTML = L ? `<div class="card" style="padding:12px">
      <small class="muted">Aakhri AI kaam</small><br><b>${C.esc(L.summary || "")}</b>
      <div class="row" style="margin-top:8px"><button class="small ghost" id="undo">↩️ Undo (wapas lo)</button></div><p class="msg" id="um"></p></div>` : "";
  if ($("undo")) $("undo").onclick = () => undo(L.id);
  if (error) { $("list").innerHTML = `<div class="card msg err">${C.esc(error.message)}</div>`; return; }
  $("list").innerHTML = `<h3 style="margin:8px 0 6px">🗂️ Sab kaam (${logs.length})</h3>` + (logs.length ? logs.map(l => {
    const d = l.details || {};
    return `<div class="card" style="padding:10px 12px">
      <div class="row" style="justify-content:space-between"><b>${C.esc(NAME[l.action] || l.action)} ${C.esc(d.staff || "")}</b>
        <small class="muted">${new Date(l.created_at).toLocaleString("en-IN", { day: "2-digit", month: "short", hour: "2-digit", minute: "2-digit" })}</small></div>
      ${l.action === "ai:undo" ? `<div>${C.esc(d.what || "")} → <b>${C.esc(d.result || "")}</b></div>` :
        `<div>Pehle: <b>${C.esc(val(d.old))}</b> → Ab: <b>${C.esc(val(d.new ?? d.amount))}</b>${d.day ? " · " + C.esc(d.day) : ""}${d.month ? " · " + C.esc(d.month) : ""}${d.from ? " · " + C.esc(d.from) + " se" : ""}${d.reason ? " · kaaran: " + C.esc(d.reason) : ""}</div>`}
      <small class="muted">👤 ${C.esc(d.by || "—")}${d.chat ? ` · 💬 “${C.esc(d.chat)}”` : ""}</small></div>`;
  }).join("") : `<div class="card"><p class="muted" style="margin:0">Abhi tak AI ne koi kaam nahi kiya.</p></div>`);
}

export async function decide(id, ok, btn) {
  if (btn) btn.disabled = true;
  const { data, error } = await C.sb.rpc("agent_decide", { p_task: id, p_approve: ok, p_note: ok ? null : "Doctor ne cancel kiya" });
  const m = $("m" + id);
  if (m) { m.className = "msg " + (error || data?.status === "failed" ? "err" : "ok"); m.textContent = error ? "❌ " + error.message : data.status === "done" ? "✓ " + (data.summary || "Ho gaya") : data.status === "failed" ? "❌ " + data.error : "✖ Cancel kiya"; }
  setTimeout(load, 900);
}

async function undo(id) {
  if (!confirm("Aakhri AI kaam wapas lena hai?")) return;
  const { data, error } = await C.sb.rpc("boss_undo", { p_task: id });
  $("um").className = "msg " + (error ? "err" : "ok");
  $("um").textContent = error ? "❌ " + error.message : "↩️ " + data;
  setTimeout(load, 900);
}

// Dashboard front-end. Renders the live engine state and sends actions.
const canvas = document.getElementById("map");
const ctx = canvas.getContext("2d");
const W = canvas.width, H = canvas.height;
let state = null;
let selected = 1; // 1-based peer index (host = 1)

const $ = (id) => document.getElementById(id);
function post(cmd) { fetch("/cmd", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(cmd) }); }

// --- SSE stream ---
const es = new EventSource("/events");
es.onopen = () => { $("conn").textContent = "● live"; $("conn").classList.add("live"); };
es.onerror = () => { $("conn").textContent = "reconnecting…"; $("conn").classList.remove("live"); };
es.onmessage = (e) => { state = JSON.parse(e.data); render(); };

// --- rendering ---
function drawGrid() {
  ctx.strokeStyle = "#141b24"; ctx.lineWidth = 1;
  for (let x = 0; x <= W; x += 40) { ctx.beginPath(); ctx.moveTo(x, 0); ctx.lineTo(x, H); ctx.stroke(); }
  for (let y = 0; y <= H; y += 40) { ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(W, y); ctx.stroke(); }
}
function label(text, x, y, color) {
  ctx.font = "11px sans-serif"; ctx.fillStyle = color || "#9aa7b4"; ctx.textAlign = "center";
  ctx.fillText(text, x, y);
}
function drawObject(o) {
  const p = o.props || {};
  if (o.type === "door") {
    const open = !!p.open;
    ctx.fillStyle = open ? "#06d6a0" : "#ef476f";
    ctx.globalAlpha = open ? 0.45 : 1;
    ctx.fillRect(o.x - 16, o.y - 8, 32, 16);
    ctx.globalAlpha = 1;
    label(open ? "open" : "closed", o.x, o.y + 24);
  } else if (o.type === "coin") {
    if (!o.present || p.collected) return;
    ctx.beginPath(); ctx.arc(o.x, o.y, 7, 0, 7); ctx.fillStyle = "#ffd166";
    ctx.shadowColor = "#ffd166"; ctx.shadowBlur = 12; ctx.fill(); ctx.shadowBlur = 0;
    ctx.fillStyle = "#7a5b00"; ctx.font = "bold 9px sans-serif"; ctx.textAlign = "center"; ctx.fillText("$", o.x, o.y + 3);
  } else if (o.type === "chest") {
    ctx.fillStyle = p.looted ? "#5a3a16" : "#b5651d";
    ctx.fillRect(o.x - 14, o.y - 10, 28, 20);
    ctx.fillStyle = p.looted ? "#3a2610" : "#e0a050";
    ctx.fillRect(o.x - 14, o.y - 10, 28, p.looted ? 4 : 8);
    label(p.looted ? "looted" : "chest", o.x, o.y + 26);
  } else if (o.type === "switch") {
    ctx.fillStyle = p.on ? "#06d6a0" : "#118ab2";
    ctx.fillRect(o.x - 9, o.y - 9, 18, 18);
    label(p.on ? "ON" : "off", o.x, o.y + 26);
  }
}
function drawPlayer(pl, idx) {
  ctx.beginPath(); ctx.arc(pl.x, pl.y, 11, 0, 7);
  ctx.fillStyle = pl.color; ctx.shadowColor = pl.color; ctx.shadowBlur = 14; ctx.fill(); ctx.shadowBlur = 0;
  if (idx === selected) { ctx.strokeStyle = "#fff"; ctx.lineWidth = 2; ctx.beginPath(); ctx.arc(pl.x, pl.y, 15, 0, 7); ctx.stroke(); }
  ctx.fillStyle = "#0e1116"; ctx.font = "bold 10px sans-serif"; ctx.textAlign = "center";
  ctx.fillText(pl.host ? "★" : idx, pl.x, pl.y + 3.5);
  label(pl.name + (pl.host ? " (host)" : ""), pl.x, pl.y - 24, "#e6edf3");
  // Health bar (vitals synced over the avatar channel).
  const hp = pl.hp == null ? 100 : pl.hp, maxhp = pl.maxhp || 100;
  const bw = 30, bx = pl.x - bw / 2, by = pl.y - 20;
  ctx.fillStyle = "#2a323d"; ctx.fillRect(bx, by, bw, 4);
  ctx.fillStyle = hp > 50 ? "#06d6a0" : hp > 25 ? "#ffd166" : "#ef476f";
  ctx.fillRect(bx, by, bw * Math.max(0, Math.min(1, hp / maxhp)), 4);
}
function drawEnemy(e) {
  // Host-simulated enemy; green ring when every client's puppet has converged.
  ctx.beginPath(); ctx.moveTo(e.x, e.y - 9); ctx.lineTo(e.x + 8, e.y + 7); ctx.lineTo(e.x - 8, e.y + 7); ctx.closePath();
  ctx.fillStyle = "#ef476f"; ctx.shadowColor = "#ef476f"; ctx.shadowBlur = 10; ctx.fill(); ctx.shadowBlur = 0;
  ctx.strokeStyle = e.synced ? "#06d6a0" : "#ffd166"; ctx.lineWidth = 2;
  ctx.beginPath(); ctx.arc(e.x, e.y, 13, 0, 7); ctx.stroke();
  label("enemy", e.x, e.y + 24, "#9aa7b4");
}
function render() {
  if (!state) return;
  ctx.clearRect(0, 0, W, H); drawGrid();
  (state.world || []).forEach(drawObject);
  (state.enemies || []).forEach(drawEnemy);
  (state.players || []).forEach((pl, i) => drawPlayer(pl, i + 1));
  // panels
  $("coins").textContent = state.coins || 0;
  $("wcount").textContent = state.world_count || 0;
  $("abilities").innerHTML = (state.abilities || []).map((a) => `<span class="chip">✦ ${a.replace("ability_", "")}</span>`).join("");
  $("secrets").innerHTML = (state.secrets || []).map((s) => `<span class="chip secret">🔑 ${s}</span>`).join("");
  // peers
  const host = state.players[0];
  let html = `<li class="peer"><span class="dot" style="background:${host.color}"></span><span class="name">${host.name}</span><span class="sync host">host</span></li>`;
  (state.clients || []).forEach((c) => {
    const badge = !c.joined ? `<span class="sync wait">joining…</span>` : c.converged ? `<span class="sync ok">✓ synced</span>` : `<span class="sync wait">syncing…</span>`;
    html += `<li class="peer"><span class="dot" style="background:${c.color}"></span><span class="name">${c.name}</span>${badge}</li>`;
  });
  $("peers").innerHTML = html;
  // actor select (keep selection)
  const sel = $("actor");
  const cur = selected;
  sel.innerHTML = (state.players || []).map((pl, i) => `<option value="${i + 1}">${pl.name}${pl.host ? " (host)" : ""}</option>`).join("");
  sel.value = String(Math.min(cur, state.players.length));
  selected = parseInt(sel.value, 10) || 1;
}

// --- interactions ---
$("actor").addEventListener("change", (e) => { selected = parseInt(e.target.value, 10); render(); });
$("addFriend").addEventListener("click", () => {
  const names = ["Alice", "Bob", "Cara", "Dan", "Eve"];
  const n = names[(state ? state.players.length - 1 : 0) % names.length];
  post({ cmd: "add_peer", name: n });
});
canvas.addEventListener("click", (e) => {
  const r = canvas.getBoundingClientRect();
  const x = (e.clientX - r.left) * (W / r.width);
  const y = (e.clientY - r.top) * (H / r.height);
  post({ cmd: "move", peer: selected, x, y });
});

function obj(id) { return (state.world || []).find((o) => o.id === id); }
function nearestCoin() {
  const pl = state.players[selected - 1]; if (!pl) return null;
  let best = null, bd = 1e9;
  (state.world || []).forEach((o) => {
    if (o.type === "coin" && o.present && !o.props.collected) {
      const d = (o.x - pl.x) ** 2 + (o.y - pl.y) ** 2;
      if (d < bd) { bd = d; best = o; }
    }
  });
  return best;
}
const actions = {
  door: () => { const o = obj("door_red"); post({ cmd: "intent", peer: selected, intent: { kind: "patch_entity", id: "door_red", type: "door", props: { open: !(o && o.props.open) } } }); },
  door2: () => { const o = obj("door_blue"); post({ cmd: "intent", peer: selected, intent: { kind: "patch_entity", id: "door_blue", type: "door", props: { open: !(o && o.props.open) } } }); },
  chest: () => post({ cmd: "intent", peer: selected, intent: { kind: "patch_entity", id: "chest_1", type: "chest", props: { looted: true } } }),
  switch: () => { const o = obj("switch_1"); post({ cmd: "intent", peer: selected, intent: { kind: "patch_entity", id: "switch_1", type: "switch", props: { on: !(o && o.props.on) } } }); },
  coin: () => { const c = nearestCoin(); if (c) post({ cmd: "intent", peer: selected, intent: { kind: "remove_entity", id: c.id } }); },
  earn: () => post({ cmd: "earn", peer: selected, amount: 10 }),
  ability: () => post({ cmd: "ability", peer: selected, key: "ability_doublejump" }),
  secret: () => post({ cmd: "secret", peer: selected, member: "secret_" + Math.floor(Math.random() * 900 + 100) }),
};
document.querySelectorAll("[data-act]").forEach((b) => b.addEventListener("click", () => { const fn = actions[b.dataset.act]; if (fn) fn(); }));
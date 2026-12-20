(() => {
  "use strict";
  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => [...r.querySelectorAll(s)];
  const reduce = matchMedia("(prefers-reduced-motion: reduce)").matches;
  const fine = matchMedia("(pointer: fine)").matches;
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

  /* ---------- icons (SF Symbol look-alikes) ---------- */
  const ICONS = {
    terminal: '<rect x="3" y="4" width="18" height="16" rx="3"/><path d="M7 9l3 3-3 3M12 15h5"/>',
    "arrow.triangle.pull": '<circle cx="6" cy="6" r="2.2"/><circle cx="6" cy="18" r="2.2"/><circle cx="18" cy="18" r="2.2"/><path d="M6 8.2v7.6M18 15.8V10a3 3 0 00-3-3h-4M13 4.5L10.5 7 13 9.5"/>',
    magnifyingglass: '<circle cx="10.5" cy="10.5" r="6"/><path d="M15 15l5 5"/>',
    "speaker.wave.2": '<path d="M4 9.5h3l4.5-4v13L7 14.5H4z"/><path d="M15 9a4 4 0 010 6M17.5 6.5a7.5 7.5 0 010 11"/>',
    hammer: '<path d="M13 6l5 5M4 20l9-9M10 4.5l3-1.5 5.5 5.5-1.5 3"/>',
    "lock.fill": '<rect x="5" y="11" width="14" height="10" rx="2.5"/><path d="M8 11V8a4 4 0 018 0v3"/>',
    "play.fill": '<path d="M8 5l11 7-11 7z"/>',
    globe: '<circle cx="12" cy="12" r="8.5"/><path d="M3.5 12h17M12 3.5c2.5 3 2.5 14 0 17M12 3.5c-2.5 3-2.5 14 0 17"/>',
    default: '<rect x="5" y="5" width="14" height="14" rx="4"/>',
  };
  const icon = (name) => `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">${ICONS[name] || ICONS.default}</svg>`;

  /* ---------- status meta ---------- */
  const ST = {
    idle: "입력 대기", working: "작업 중", waitingPermission: "승인 요청",
    waitingQuestion: "질문", compacting: "압축 중", ended: "종료",
  };
  const ago = (ms) => { const s = Math.max(0, Math.round(ms / 1000)); return s < 60 ? `${s}초 전` : `${Math.floor(s / 60)}분 전`; };

  function cardHTML(s, now = Date.now()) {
    const pend = s.pending
      ? `<p class="sc-pend">${s.pending.kind === "question" ? "질문 대기" : "승인 요청 · " + esc(s.pending.tool)}: ${esc(s.pending.summary)}</p>` : "";
    const prompt = s.lastPrompt ? `<p class="sc-prompt">› ${esc(s.lastPrompt)}</p>` : "";
    const anim = s.status === "working" || s.status === "compacting" ? " anim" : "";
    return `<div class="sc-top"><span class="sc-proj">${esc(s.project)}</span><span class="st${anim}"><i></i>${ST[s.status]}</span></div>
      ${prompt}${pend}
      <div class="sc-meta"><span>${esc(s.title || "")}</span><span>${ago(now - s.updatedAt)}</span></div><span class="sc-bar"></span>`;
  }
  function paint(el, s, pulse) {
    el.dataset.s = s.status;
    el.innerHTML = cardHTML(s);
    if (pulse && !reduce) { el.classList.remove("pulse"); void el.offsetWidth; el.classList.add("pulse"); }
  }

  /* ---------- reveal ---------- */
  const io = new IntersectionObserver((es) => es.forEach((e) => {
    if (e.isIntersecting) { e.target.classList.add("in"); io.unobserve(e.target); }
  }), { threshold: 0.12, rootMargin: "0px 0px -40px 0px" });
  $$(".reveal").forEach((el, i) => { el.style.transitionDelay = `${(i % 4) * 70}ms`; io.observe(el); });

  /* ---------- nav, progress ---------- */
  const nav = $("#nav"), bar = $("#progress");
  const links = $$(".nav nav a");
  const secs = links.map((a) => $(a.getAttribute("href")));
  function onScroll() {
    const y = scrollY, h = document.documentElement.scrollHeight - innerHeight;
    bar.style.width = `${h > 0 ? (y / h) * 100 : 0}%`;
    nav.classList.toggle("scrolled", y > 30);
    let cur = -1;
    secs.forEach((s, i) => { if (s && s.getBoundingClientRect().top < innerHeight * 0.35) cur = i; });
    links.forEach((a, i) => a.classList.toggle("active", i === cur));
    stepperFill();
  }
  addEventListener("scroll", onScroll, { passive: true });

  /* ---------- background canvas: a field of deck keys ---------- */
  const cv = $("#bg"), cx = cv.getContext("2d");
  let W, H, cells = [], mouse = { x: -999, y: -999 }, bgRun = true;
  const GAP = 46, SZ = 30;
  function sizeBg() {
    const dpr = Math.min(devicePixelRatio || 1, 2);
    W = innerWidth; H = innerHeight;
    cv.width = W * dpr; cv.height = H * dpr; cx.setTransform(dpr, 0, 0, dpr, 0, 0);
    cells = [];
    for (let y = 10; y < H + GAP; y += GAP) for (let x = 10; x < W + GAP; x += GAP)
      cells.push({ x, y, t: Math.random() * 1000, lit: 0, hue: Math.random() < 0.5 ? 0 : 1 });
  }
  function rr(x, y, w, h, r) { cx.beginPath(); cx.roundRect ? cx.roundRect(x, y, w, h, r) : cx.rect(x, y, w, h); }
  function drawBg(t) {
    cx.clearRect(0, 0, W, H);
    for (const c of cells) {
      if (!reduce && Math.random() < 0.0009) c.lit = 1;
      const d = Math.hypot(c.x + SZ / 2 - mouse.x, c.y + SZ / 2 - mouse.y);
      const near = Math.max(0, 1 - d / 190);
      c.lit *= 0.965;
      const a = Math.max(near * 0.9, c.lit);
      rr(c.x, c.y, SZ, SZ, 8);
      cx.fillStyle = `rgba(255,255,255,${0.018 + a * 0.02})`;
      cx.fill();
      if (a > 0.02) {
        cx.fillStyle = c.hue ? `rgba(168,121,255,${a * 0.35})` : `rgba(255,138,91,${a * 0.35})`;
        cx.fill();
      }
    }
    if (bgRun && !reduce) requestAnimationFrame(drawBg);
  }
  sizeBg(); requestAnimationFrame(drawBg);
  addEventListener("resize", () => { sizeBg(); if (reduce) drawBg(); });
  addEventListener("pointermove", (e) => { mouse.x = e.clientX; mouse.y = e.clientY; }, { passive: true });
  document.addEventListener("visibilitychange", () => {
    bgRun = !document.hidden; if (bgRun && !reduce) requestAnimationFrame(drawBg);
  });

  /* ---------- magnetic buttons, glow tiles, phone tilt ---------- */
  if (fine && !reduce) {
    $$(".magnetic").forEach((b) => {
      b.addEventListener("pointermove", (e) => {
        const r = b.getBoundingClientRect();
        b.style.transform = `translate(${(e.clientX - r.left - r.width / 2) * 0.22}px,${(e.clientY - r.top - r.height / 2) * 0.3}px)`;
      });
      b.addEventListener("pointerleave", () => { b.style.transform = ""; });
    });
    const phone = $("#phone"), stage = $(".hero-stage");
    stage.addEventListener("pointermove", (e) => {
      const r = stage.getBoundingClientRect();
      const px = (e.clientX - r.left) / r.width - 0.5, py = (e.clientY - r.top) / r.height - 0.5;
      phone.style.transform = `rotateY(${px * 16}deg) rotateX(${-py * 12}deg)`;
    });
    stage.addEventListener("pointerleave", () => { phone.style.transform = ""; });
  }
  $$(".glow").forEach((t) => t.addEventListener("pointermove", (e) => {
    const r = t.getBoundingClientRect();
    t.style.setProperty("--mx", `${e.clientX - r.left}px`); t.style.setProperty("--my", `${e.clientY - r.top}px`);
  }));

  /* ---------- scramble the gradient headline once ---------- */
  const scr = $("[data-scramble]");
  if (scr && !reduce) {
    const final = scr.textContent, chars = "ABCDEFGHKMNOPRSUVXZ";
    let f = 0;
    const tick = () => {
      f++;
      scr.textContent = final.split("").map((ch, i) => (ch === " " || i < f / 2.2 ? ch : chars[(Math.random() * chars.length) | 0])).join("");
      if (f / 2.2 < final.length) requestAnimationFrame(tick); else scr.textContent = final;
    };
    setTimeout(tick, 350);
  }

  /* ---------- hero phone: live session simulation ---------- */
  const now0 = Date.now();
  const sims = [
    { el: null, host: 1, project: "web-app", title: "로그인 화면 개선", status: "working", lastPrompt: "로그인 폼 유효성 검사를 추가해 줘", updatedAt: now0 - 8000,
      seq: [
        { status: "waitingPermission", pending: { kind: "permission", tool: "Bash", summary: "npm test" } },
        { status: "working", pending: null },
        { status: "idle", pending: null },
        { status: "working", lastPrompt: "테스트도 같이 고쳐 줘" },
      ] },
    { el: null, host: 1, project: "api-server", title: "캐시 계층", status: "idle", lastPrompt: "레디스 캐시 만료 시간을 정리해 줘", updatedAt: now0 - 64000,
      seq: [
        { status: "working", lastPrompt: "만료 시간을 설정 파일로 옮겨 줘" },
        { status: "compacting" },
        { status: "working" },
        { status: "waitingQuestion", pending: { kind: "question", summary: "어느 브랜치에 올릴까요?" } },
        { status: "idle", pending: null },
      ] },
    { el: null, host: 2, project: "docs-site", title: "문서 정리", status: "working", lastPrompt: "설치 문서를 다시 읽고 빠진 단계를 채워 줘", updatedAt: now0 - 20000,
      seq: [{ status: "idle" }, { status: "working", lastPrompt: "목차를 추가해 줘" }] },
  ];
  const box1 = $("#sessionCards"), box2 = $("#sessionCards2");
  sims.forEach((s) => {
    s.el = document.createElement("div"); s.el.className = "scard"; s.i = 0;
    (s.host === 1 ? box1 : box2).appendChild(s.el); paint(s.el, s);
  });
  let simTurn = 0;
  function simStep() {
    const s = sims[simTurn % sims.length]; simTurn++;
    Object.assign(s, s.seq[s.i % s.seq.length], { updatedAt: Date.now() }); s.i++;
    paint(s.el, s, true);
  }
  if (!reduce) setInterval(simStep, 2600);
  setInterval(() => sims.forEach((s) => { const m = s.el.querySelector(".sc-meta span:last-child"); if (m) m.textContent = ago(Date.now() - s.updatedAt); }), 1000);
  const clock = $("#clock");
  const setClock = () => { const d = new Date(); clock.textContent = `${d.getHours() % 12 || 12}:${String(d.getMinutes()).padStart(2, "0")}`; };
  setClock(); setInterval(setClock, 30000);

  // tabs
  const seg = $(".seg"), title = $(".app-title");
  $$(".seg button").forEach((b) => b.addEventListener("click", () => {
    const t = b.dataset.tab;
    $$(".seg button").forEach((x) => { x.classList.toggle("on", x === b); x.setAttribute("aria-selected", x === b); });
    seg.classList.toggle("right", t === "buttons");
    $("#tab-sessions").classList.toggle("hidden", t !== "sessions");
    $("#tab-buttons").classList.toggle("hidden", t !== "buttons");
    title.textContent = t === "buttons" ? "버튼" : "세션";
  }));

  // phone buttons
  const DEMO_BTNS = [
    { id: "terminal", title: "터미널", symbol: "terminal", color: "#2D2D2D" },
    { id: "pr-list", title: "PR 목록", symbol: "arrow.triangle.pull", color: "#6e56cf" },
    { id: "spotlight", title: "Spotlight", symbol: "magnifyingglass", color: "#2563eb" },
    { id: "say-done", title: "알림음", symbol: "speaker.wave.2", color: "#0f9d8a" },
    { id: "build", title: "빌드", symbol: "hammer", color: "#c2410c" },
    { id: "lock", title: "화면 잠금", symbol: "lock.fill", color: "#9d174d" },
  ];
  const toast = $("#toast"); let toastT;
  function showToast(msg, ok = true) {
    toast.textContent = msg; toast.classList.toggle("err", !ok); toast.classList.add("show");
    clearTimeout(toastT); toastT = setTimeout(() => toast.classList.remove("show"), 1600);
  }
  function ripple(btn, e) {
    if (reduce) return;
    const r = btn.getBoundingClientRect(), s = Math.max(r.width, r.height);
    const sp = document.createElement("span"); sp.className = "ripple";
    sp.style.width = sp.style.height = `${s}px`;
    sp.style.left = `${(e?.clientX ?? r.left + r.width / 2) - r.left - s / 2}px`;
    sp.style.top = `${(e?.clientY ?? r.top + r.height / 2) - r.top - s / 2}px`;
    btn.appendChild(sp); setTimeout(() => sp.remove(), 650);
  }
  const grid = $("#phoneGrid");
  DEMO_BTNS.forEach((b) => {
    const k = document.createElement("button");
    k.className = "key"; k.style.setProperty("--kc", b.color);
    k.innerHTML = `<span class="k-ico">${icon(b.symbol)}</span>${esc(b.title)}`;
    k.setAttribute("aria-label", `${b.title} 버튼 (데모)`);
    k.addEventListener("click", (e) => {
      if (k.classList.contains("busy")) return;
      ripple(k, e); k.classList.add("busy");
      setTimeout(() => { k.classList.remove("busy"); showToast(`${b.title} 완료`); }, 750);
    });
    grid.appendChild(k);
  });

  /* ---------- flow diagram ---------- */
  const flow = $(".flow"), rt = $(".route-toggle"), badge = $("#phoneRoute");
  let route = "tailscale";
  $$(".route-toggle button").forEach((b) => b.addEventListener("click", () => {
    route = b.dataset.route;
    $$(".route-toggle button").forEach((x) => { x.classList.toggle("on", x === b); x.setAttribute("aria-checked", x === b); });
    rt.classList.toggle("cf", route === "cloudflare");
    flow.classList.toggle("cf", route === "cloudflare");
    badge.classList.toggle("cf", route === "cloudflare");
    badge.innerHTML = `<i></i>${route === "cloudflare" ? "Cloudflare" : "Tailscale"}`;
    log(route === "cloudflare" ? "<b>route</b> Tailscale 실패 → wss:// 터널로 연결" : "<b>route</b> ws:// tailnet 주소로 연결");
  }));
  const pk = $("#packets"), logEl = $("#flowLog");
  const nodes = $$(".diagram .node");
  function log(html) {
    const li = document.createElement("li"); li.innerHTML = html; logEl.prepend(li);
    while (logEl.children.length > 3) logEl.lastChild.remove();
  }
  function hit(i) { nodes[i].classList.add("hit"); setTimeout(() => nodes[i].classList.remove("hit"), 500); }
  function travel(pathId, color, reverse, dur = 900) {
    return new Promise((res) => {
      const p = $(`#${pathId}`), L = p.getTotalLength();
      const c = document.createElementNS("http://www.w3.org/2000/svg", "circle");
      c.setAttribute("r", 7); c.setAttribute("fill", color); c.setAttribute("class", "pkt"); pk.appendChild(c);
      if (reduce) { const pt = p.getPointAtLength(reverse ? 0 : L); c.setAttribute("cx", pt.x); c.setAttribute("cy", pt.y); setTimeout(() => { c.remove(); res(); }, 200); return; }
      const t0 = performance.now();
      const step = (t) => {
        const k = Math.min(1, (t - t0) / dur), e = k < 0.5 ? 2 * k * k : 1 - Math.pow(-2 * k + 2, 2) / 2;
        const pt = p.getPointAtLength((reverse ? 1 - e : e) * L);
        c.setAttribute("cx", pt.x); c.setAttribute("cy", pt.y);
        if (k < 1) requestAnimationFrame(step); else { c.remove(); res(); }
      };
      requestAnimationFrame(step);
    });
  }
  const leg = () => (route === "cloudflare" ? "p3" : "p2");
  let busyFlow = false, userTouched = false;
  const HOOK_EVENTS = [
    ["UserPromptSubmit", "working", "작업 중"], ["PermissionRequest", "waitingPermission", "승인 요청"],
    ["Stop", "idle", "입력 대기"], ["PreCompact", "compacting", "압축 중"],
  ];
  let hk = 0;
  async function fireHook() {
    if (busyFlow) return; busyFlow = true;
    const [ev, , label] = HOOK_EVENTS[hk++ % HOOK_EVENTS.length];
    hit(0); log(`<b>POST</b> /hook/&lt;token&gt; ${ev} → 204`);
    await travel("p1", "#ff8a5b"); hit(1);
    log(`<b>session.update</b> 상태: ${label}`);
    await travel(leg(), "#a879ff"); hit(2); busyFlow = false;
  }
  async function firePress() {
    if (busyFlow) return; busyFlow = true;
    hit(2); log("<b>button.press</b> buttonId: pr-list");
    await travel(leg(), "#4fd1c5", true); hit(1);
    log("<b>실행</b> openURL https://github.com/pulls");
    await travel(leg(), "#4fd1c5"); hit(2);
    log("<b>button.result</b> ok: true"); busyFlow = false;
  }
  $$("[data-fire]").forEach((b) => b.addEventListener("click", () => {
    userTouched = true; b.dataset.fire === "hook" ? fireHook() : firePress();
  }));
  let flowVisible = false;
  new IntersectionObserver(([e]) => { flowVisible = e.isIntersecting; }, { threshold: 0.4 }).observe(flow);
  if (!reduce) setInterval(() => { if (flowVisible && !userTouched) fireHook(); }, 3600);

  /* ---------- state playground ---------- */
  const pc = $("#playCard"), note = $("#playNote");
  let ps = null, prev = null;
  const NOTES = {
    SessionStart: "세션이 만들어지고 입력 대기 상태가 돼요.",
    UserPromptSubmit: "마지막 프롬프트가 카드에 들어가고 작업 중이 돼요. 대기 정보는 지워져요.",
    PermissionRequest: "도구 이름과 요약(명령·파일 경로·URL 중 첫 값)이 보여요. 웹훅은 자동 승인 판단보다 먼저 나가서, 사람이 꼭 기다리는 건 아니에요.",
    AskUserQuestion: "AskUserQuestion은 승인과 따로 ‘질문’ 상태로 보여요.",
    PreCompact: "대화를 압축하는 동안 압축 중이 되고, 이전 상태를 기억해 둬요.",
    PostCompact: "압축이 끝나면 기억해 둔 이전 상태로 돌아가요.",
    Stop: "응답이 끝나면 입력 대기로 돌아가고 대기 정보가 지워져요.",
    SessionEnd: "종료된 세션은 10분 뒤 목록에서 사라져요.",
  };
  function renderPlay(pulse) {
    if (!ps) { pc.dataset.s = "idle"; pc.innerHTML = '<p class="sc-prompt" style="white-space:normal">아직 세션이 없어요.</p>'; return; }
    paint(pc, ps, pulse);
  }
  $$("#events button").forEach((b) => b.addEventListener("click", () => {
    const ev = b.dataset.ev;
    if (!ps || ev === "SessionStart") ps = { project: "my-project", title: "새 세션", status: "idle", lastPrompt: "", pending: null, updatedAt: Date.now() };
    switch (ev) {
      case "UserPromptSubmit": Object.assign(ps, { status: "working", lastPrompt: "README에 설치 방법을 정리해 줘", pending: null }); break;
      case "PermissionRequest": Object.assign(ps, { status: "waitingPermission", pending: { kind: "permission", tool: "Bash", summary: "npm run build" } }); break;
      case "AskUserQuestion": Object.assign(ps, { status: "waitingQuestion", pending: { kind: "question", summary: "영어 버전도 만들까요?" } }); break;
      case "PreCompact": if (ps.status !== "compacting") prev = ps.status; ps.status = "compacting"; break;
      case "PostCompact": if (ps.status === "compacting") ps.status = prev || "idle"; break;
      case "Stop": Object.assign(ps, { status: "idle", pending: null }); break;
      case "SessionEnd": ps.status = "ended"; break;
    }
    ps.updatedAt = Date.now();
    note.textContent = NOTES[ev]; renderPlay(true);
  }));
  renderPlay();

  /* ---------- stepper ---------- */
  const stepper = $("#stepper"), steps = $$(".step");
  function stepperFill() {
    if (!stepper) return;
    const r = stepper.getBoundingClientRect(), mid = innerHeight * 0.6;
    const pct = Math.max(0, Math.min(1, (mid - r.top) / r.height));
    stepper.style.setProperty("--fill", `${pct * 100}%`);
    steps.forEach((s) => s.classList.toggle("lit", s.getBoundingClientRect().top < mid));
  }

  /* ---------- decorative QR ---------- */
  const qr = $("#qr"), N = 21;
  const finder = (x, y) => [[0, 0], [N - 7, 0], [0, N - 7]].some(([fx, fy]) => {
    const dx = x - fx, dy = y - fy;
    if (dx < 0 || dy < 0 || dx > 6 || dy > 6) return false;
    return dx === 0 || dy === 0 || dx === 6 || dy === 6 || (dx >= 2 && dx <= 4 && dy >= 2 && dy <= 4);
  });
  const inFinderZone = (x, y) => [[0, 0], [N - 8, 0], [0, N - 8]].some(([fx, fy]) => x >= fx && x < fx + 8 && y >= fy && y < fy + 8);
  for (let y = 0; y < N; y++) for (let x = 0; x < N; x++) {
    const i = document.createElement("i");
    const on = inFinderZone(x, y) ? finder(x, y) : Math.random() < 0.48;
    if (!on) i.style.background = "transparent";
    i.style.transitionDelay = `${(x + y) * 18}ms`;
    qr.appendChild(i);
  }
  new IntersectionObserver(([e], o) => { if (e.isIntersecting) { qr.classList.add("on"); o.disconnect(); } }, { threshold: 0.5 }).observe(qr);

  /* ---------- guide ---------- */
  const G = [
    { h: "Mac 목록", p: "페어링한 Mac이 쌓이는 첫 화면이에요.", li: ["이름 옆에 지금 연결 경로 배지가 붙어요.", "진행 중인 세션 수와 승인·질문 대기 건수가 보여요.", "오른쪽 위 + 로 새 Mac을 추가해요."],
      v: '<div class="row">MacBook Pro<span class="badge" style="color:var(--working);background:#4fd1c522">Tailscale</span></div><div class="row">Mac mini<span class="badge" style="color:var(--perm);background:#ffb54722">대기 1</span></div><div class="row">iMac<span class="badge" style="color:var(--dim);background:#ffffff10">오프라인</span></div>' },
    { h: "세션 탭", p: "Mac을 누르면 세션 탭이 열려요. 원격 호스트의 세션은 호스트별로 묶여요.", li: ["카드에 프로젝트, 상태, 제목, 마지막 프롬프트, 경과 시간이 보여요.", "승인 요청은 도구 이름과 명령 요약을 같이 보여 줘요.", "10분 넘은 승인 요청은 흐리게 표시돼요(터미널에서 이미 처리했을 수 있어요)."],
      v: '<div class="row">web-app<span class="badge" style="color:var(--working);background:#4fd1c522">작업 중</span></div><div class="row">api-server<span class="badge" style="color:var(--perm);background:#ffb54722">승인 요청</span></div><div class="row">docs-site<span class="badge" style="color:var(--idle);background:#7d859722">입력 대기</span></div>' },
    { h: "버튼 탭", p: "Mac의 buttons.json에 등록한 버튼이 그리드로 보여요.", li: ["누르면 진행 표시가 돌고, 끝나면 결과 알림이 떠요.", "같은 버튼은 실행 중에 다시 눌리지 않아요.", "폰은 버튼 ID만 보내고, 동작 내용은 Mac에만 있어요."],
      v: '<div class="row">터미널<span class="badge" style="background:#ffffff10">openApp</span></div><div class="row">PR 목록<span class="badge" style="background:#ffffff10">openURL</span></div><div class="row">Spotlight<span class="badge" style="background:#ffffff10">shortcut</span></div><div class="row">알림음<span class="badge" style="background:#ffffff10">command</span></div>' },
    { h: "경로 배지", p: "지금 어느 길로 붙어 있는지 Mac 카드와 세션 화면 머리에 보여요.", li: ["Tailscale: 같은 tailnet으로 바로 연결 (WireGuard 암호화).", "Cloudflare: Tailscale이 안 될 때 터널로 연결. 60초마다 Tailscale 복귀를 시도해요.", "오프라인: 둘 다 실패. 1·2·4·8초… 최대 30초 간격으로 다시 시도해요."],
      v: '<div class="row">Tailscale<span class="badge" style="color:var(--working);background:#4fd1c522">ws://</span></div><div class="row">Cloudflare<span class="badge" style="color:var(--perm);background:#ffb54722">wss://</span></div><div class="row">오프라인<span class="badge" style="color:var(--dim);background:#ffffff10">재시도</span></div>' },
    { h: "해제와 다시 페어링", p: "기기 키는 Mac마다 따로 만들어지고, 기기 백업으로 옮겨지지 않아요.", li: ["Mac에서 해제: 메뉴 막대의 기기 목록에서 −", "iPhone에서 삭제: Mac 화면 → 톱니 → 이 Mac 삭제", "폰을 바꾸면 Mac마다 다시 페어링해요."],
      v: '<div class="row">iPhone<span class="badge" style="color:var(--question);background:#ff7ab622">다시 페어링 필요</span></div><div class="row">QR 코드<span class="badge" style="background:#ffffff10">5분 · 1회용</span></div>' },
  ];
  const gPanel = $("#guidePanel"), gTabs = $$("#guideTabs button");
  let gi = 0, gTimer, gUser = false;
  function showG(i) {
    gi = i; const g = G[i];
    gTabs.forEach((b, j) => { b.classList.toggle("on", j === i); b.setAttribute("aria-selected", j === i); });
    gPanel.innerHTML = `<div class="g-anim"><h3>${g.h}</h3><p>${g.p}</p><ul>${g.li.map((x) => `<li>${x}</li>`).join("")}</ul></div><div class="g-vis g-anim">${g.v}</div>`;
  }
  gTabs.forEach((b, i) => b.addEventListener("click", () => { gUser = true; clearInterval(gTimer); showG(i); }));
  showG(0);
  let gVis = false;
  new IntersectionObserver(([e]) => { gVis = e.isIntersecting; }, { threshold: 0.3 }).observe(gPanel);
  if (!reduce) gTimer = setInterval(() => { if (gVis && !gUser) showG((gi + 1) % G.length); }, 6000);

  /* ---------- button builder ---------- */
  const form = $("#bForm"), out = $("#bJson"), bKey = $("#bKey");
  function buildJSON() {
    const f = new FormData(form), type = f.get("type");
    $$(".t-fields", form).forEach((d) => d.classList.toggle("on", d.dataset.for === type));
    const action = { type };
    if (type === "openApp") action.bundleId = f.get("bundleId");
    if (type === "openURL") action.url = f.get("url");
    if (type === "shortcut") { action.key = f.get("key"); action.modifiers = f.getAll("mod"); }
    if (type === "command") {
      action.executable = f.get("executable");
      action.arguments = String(f.get("arguments") || "").split(",").map((s) => s.trim()).filter(Boolean);
      const t = Math.min(300, Math.max(1, parseInt(f.get("timeout"), 10) || 30)); action.timeoutSeconds = t;
    }
    const obj = { id: f.get("id") || "my-button", title: f.get("title") || "버튼", symbol: f.get("symbol") || "square", color: f.get("color").toUpperCase(), action };
    out.textContent = JSON.stringify(obj, null, 2);
    bKey.style.setProperty("--kc", obj.color);
    $("#bTitle").textContent = obj.title;
    $("#bIco").innerHTML = icon(obj.symbol);
  }
  form.addEventListener("input", buildJSON);
  form.addEventListener("submit", (e) => e.preventDefault());
  bKey.addEventListener("click", (e) => {
    ripple(bKey, e); bKey.classList.add("busy");
    setTimeout(() => bKey.classList.remove("busy"), 600);
  });
  buildJSON();

  /* ---------- copy buttons ---------- */
  $$(".copy").forEach((b) => b.addEventListener("click", async () => {
    const text = b.parentElement.querySelector("pre").innerText;
    try { await navigator.clipboard.writeText(text); b.textContent = "복사됨"; }
    catch { b.textContent = "복사 실패"; }
    b.classList.add("done"); setTimeout(() => { b.textContent = "복사"; b.classList.remove("done"); }, 1400);
  }));

  onScroll();
})();

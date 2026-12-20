/* GK Beauty Salon · Online booking (website)
 * Talks to Supabase only through public functions (no customer data is readable).
 * Works with the new functions (SQL 002) and falls back to the old ones if they are missing.
 */
(() => {
  'use strict';

  const SB = 'https://bxysrhterzbkrkkeoqgn.supabase.co';
  const KEY = 'sb_publishable_CmpDYzf1_eovA5OviFqejQ_-H1u1Mfh'; // public key
  const TZ = 'Europe/Athens';
  const PHONE = '2241132997';
  const MAX_ITEMS = 4;
  const REFRESH_MS = 60000;

  /* ---------------- helpers ---------------- */
  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => [...r.querySelectorAll(s)];
  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const pad = (n) => String(n).padStart(2, '0');
  const fmt = new Intl.DateTimeFormat('en-CA', { timeZone: TZ, year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });
  const parts = (t) => { const o = {}; for (const p of fmt.formatToParts(new Date(t))) o[p.type] = p.value; return { y: +o.year, m: +o.month, d: +o.day, H: +o.hour % 24, M: +o.minute }; };
  const ymd = (t) => { const p = parts(t); return `${p.y}-${pad(p.m)}-${pad(p.d)}`; };
  const hm = (t) => { const p = parts(t); return `${pad(p.H)}:${pad(p.M)}`; };
  const addDays = (day, n) => { const [y, m, d] = day.split('-').map(Number); return new Date(Date.UTC(y, m - 1, d + n)).toISOString().slice(0, 10); };
  const addMonths = (day, n) => { const [y, m] = day.split('-').map(Number); return new Date(Date.UTC(y, m - 1 + n, 1)).toISOString().slice(0, 10); };
  const isoDow = (day) => { const [y, m, d] = day.split('-').map(Number); return new Date(Date.UTC(y, m - 1, d)).getUTCDay() || 7; };
  const daysIn = (day) => { const [y, m] = day.split('-').map(Number); return new Date(Date.UTC(y, m, 0)).getUTCDate(); };
  const today = () => ymd(Date.now());
  const DAYS = ['Δευτέρα', 'Τρίτη', 'Τετάρτη', 'Πέμπτη', 'Παρασκευή', 'Σάββατο', 'Κυριακή'];
  const DAYS1 = ['Δ', 'Τ', 'Τ', 'Π', 'Π', 'Σ', 'Κ'];
  const MONTHS = ['Ιανουάριος', 'Φεβρουάριος', 'Μάρτιος', 'Απρίλιος', 'Μάιος', 'Ιούνιος', 'Ιούλιος', 'Αύγουστος', 'Σεπτέμβριος', 'Οκτώβριος', 'Νοέμβριος', 'Δεκέμβριος'];
  const MONTHS_GEN = ['Ιανουαρίου', 'Φεβρουαρίου', 'Μαρτίου', 'Απριλίου', 'Μαΐου', 'Ιουνίου', 'Ιουλίου', 'Αυγούστου', 'Σεπτεμβρίου', 'Οκτωβρίου', 'Νοεμβρίου', 'Δεκεμβρίου'];
  const dayLabel = (day) => `${DAYS[isoDow(day) - 1]} ${+day.slice(8)} ${MONTHS_GEN[+day.slice(5, 7) - 1]}`;
  const fmtDur = (min) => { const h = Math.floor(min / 60), m = min % 60; return h ? (m ? `${h} ώ. ${m} λ.` : `${h} ώ.`) : `${m} λ.`; };
  const money = (v) => (v === null || v === undefined ? '' : `${Number(v).toLocaleString('el-GR', { maximumFractionDigits: 2 })}€`);
  const firstName = (n) => String(n || '').trim().split(/\s+/)[0] || '';

  async function apiErr(r) {
    let msg = `Σφάλμα (${r.status})`;
    try { const j = await r.json(); msg = j.message || j.msg || msg; } catch { /* ignore */ }
    return new Error(msg);
  }
  async function rest(path) {
    const r = await fetch(`${SB}/rest/v1/${path}`, { headers: { apikey: KEY }, cache: 'no-store' });
    if (!r.ok) throw await apiErr(r);
    return r.json();
  }
  // POST + no-store: availability is always live, never cached.
  async function rpc(fn, args) {
    const r = await fetch(`${SB}/rest/v1/rpc/${fn}`, {
      method: 'POST', cache: 'no-store',
      headers: { apikey: KEY, 'Content-Type': 'application/json' },
      body: JSON.stringify(args || {}),
    });
    if (r.status === 404) { const e = new Error('missing'); e.missing = true; throw e; }
    if (!r.ok) throw await apiErr(r);
    return r.json();
  }

  /* ---------------- state ---------------- */
  const S = {
    loaded: false, v2: false, settings: null,
    services: [], options: [], staff: [], links: [],
    items: [{ service_id: '', variant_id: '' }],
    staffId: '',
    month: null, days: null, daysKey: '', daysLoading: false,
    day: null, grid: null, gridLoading: false,
    time: null, lost: false,
    timer: null, seq: 0,
  };
  const svcById = (id) => S.services.find((s) => s.id === +id);
  const optsOf = (sid) => S.options.filter((o) => o.service_id === +sid);
  const itemOk = (it) => it.service_id && (optsOf(it.service_id).length === 0 || it.variant_id);
  const validItems = () => S.items.length > 0 && S.items.every(itemOk);
  const payload = () => S.items.map((it) => ({ service_id: +it.service_id, variant_id: it.variant_id ? +it.variant_id : null }));
  const visitKey = () => JSON.stringify([payload(), S.staffId]);
  function itemInfo(it) {
    const s = svcById(it.service_id);
    const o = it.variant_id ? S.options.find((x) => x.id === +it.variant_id) : null;
    return { s, o, dur: o ? o.duration_min : s ? s.duration_min : 0, price: o ? o.price : s ? s.price : null };
  }
  function staffDoesAll(staffId) {
    return S.items.filter((it) => it.service_id).every((it) => {
      const forSvc = S.links.filter((l) => l.service_id === +it.service_id);
      return forSvc.length === 0 || forSvc.some((l) => l.staff_id === staffId);
    });
  }

  /* ---------------- dialog shell ---------------- */
  let root = null;
  function build() {
    root = document.createElement('div');
    root.className = 'bk';
    root.hidden = true;
    root.innerHTML = `
      <div class="bk__backdrop" data-bk="close"></div>
      <div class="bk__panel" role="dialog" aria-modal="true" aria-labelledby="bkTitle">
        <div class="bk__head">
          <img src="images/logo.png" alt="" />
          <h2 id="bkTitle">Κλείσε ραντεβού</h2>
          <button class="bk__x" data-bk="close" aria-label="Κλείσιμο">✕</button>
        </div>
        <div class="bk__body" id="bkBody"><div class="bk__loading">Φόρτωση…</div></div>
      </div>`;
    document.body.appendChild(root);
    root.addEventListener('click', onClick);
    root.addEventListener('change', onChange);
    document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !root.hidden) close(); });
  }

  function open() {
    if (!root) build();
    root.hidden = false;
    document.documentElement.classList.add('bk-open');
    requestAnimationFrame(() => root.classList.add('on'));
    if (!S.loaded) load(); else { refreshAll(); startTimer(); }
  }
  function close() {
    if (!root) return;
    root.classList.remove('on');
    document.documentElement.classList.remove('bk-open');
    stopTimer();
    setTimeout(() => { root.hidden = true; }, 250);
    if (location.hash === '#book') history.replaceState(null, '', location.pathname + location.search);
  }
  function startTimer() {
    stopTimer();
    S.timer = setInterval(() => { if (S.day && !document.hidden) loadGrid(true); }, REFRESH_MS);
  }
  function stopTimer() { if (S.timer) clearInterval(S.timer); S.timer = null; }
  document.addEventListener('visibilitychange', () => { if (!document.hidden && root && !root.hidden && S.day) loadGrid(true); });

  /* ---------------- load ---------------- */
  async function load() {
    const body = $('#bkBody');
    try {
      const [settings, services, options, staff, links] = await Promise.all([
        rpc('get_public_settings'),
        rest('services?select=id,name,description,duration_min,price,sort_order&active=eq.true&order=sort_order,id'),
        rest('service_options?select=id,service_id,name,duration_min,price,sort_order&active=eq.true&order=sort_order,id'),
        rest('staff?select=id,name,role,photo_url,sort_order&active=eq.true&order=sort_order,id'),
        rest('staff_services?select=staff_id,service_id'),
      ]);
      Object.assign(S, { settings: settings || {}, services, options, staff, links });
      try { await rpc('visit_length', { p_items: [] }); S.v2 = true; } catch (e) { S.v2 = false; }
      S.loaded = true;
      S.month = today().slice(0, 8) + '01';
      if (!S.settings.online_booking_open) {
        body.innerHTML = `<div class="bk__msg"><p class="bk__big">Οι online κρατήσεις είναι προσωρινά κλειστές.</p><p>Καλέστε μας και θα σας βρούμε ώρα.</p>
          <a class="bk__btn" href="tel:+30${PHONE}">📞 Κλήση ${PHONE}</a></div>`;
        return;
      }
      if (!services.length) {
        body.innerHTML = `<div class="bk__msg"><p>Δεν υπάρχουν διαθέσιμες υπηρεσίες online αυτή τη στιγμή.</p><a class="bk__btn" href="tel:+30${PHONE}">📞 Κλήση ${PHONE}</a></div>`;
        return;
      }
      body.innerHTML = skeleton();
      renderAll();
      startTimer();
    } catch (e) {
      console.error(e);
      body.innerHTML = `<div class="bk__msg"><p>Δεν μπορέσαμε να φορτώσουμε τις διαθέσιμες ώρες.</p><p>Ελέγξτε τη σύνδεση ή καλέστε μας.</p>
        <button class="bk__btn bk__btn--ghost" data-bk="retry">↻ Δοκιμάστε ξανά</button>
        <a class="bk__btn" href="tel:+30${PHONE}">📞 Κλήση ${PHONE}</a></div>`;
    }
  }

  function skeleton() {
    return `
      <section class="bk__step" id="bkSvcSec">
        <h3><span>1</span>Υπηρεσία</h3>
        <div id="bkItems"></div>
        <button type="button" class="bk__add" id="bkAdd" data-bk="add">+ Πρόσθεσε κι άλλη υπηρεσία (π.χ. πόδια)</button>
        <p class="bk__sum" id="bkSum"></p>
      </section>
      <section class="bk__step" id="bkStaffSec" hidden>
        <h3><span>2</span>Τεχνίτρια</h3>
        <div class="bk__chips" id="bkStaff"></div>
      </section>
      <section class="bk__step" id="bkDaySec" hidden>
        <h3><span>3</span>Ημέρα</h3>
        <div id="bkCal"></div>
      </section>
      <section class="bk__step" id="bkTimeSec" hidden>
        <h3><span>4</span>Ώρα</h3>
        <p class="bk__note" id="bkDayTxt"></p>
        <div id="bkTimes"></div>
      </section>
      <section class="bk__step" id="bkFormSec" hidden>
        <h3><span>5</span>Τα στοιχεία σας</h3>
        <div class="bk__chosen" id="bkChosen"></div>
        <form id="bkForm" novalidate>
          <label>Ονοματεπώνυμο<input name="name" autocomplete="name" required maxlength="80" /></label>
          <label>Κινητό τηλέφωνο<input name="phone" type="tel" inputmode="tel" autocomplete="tel" required maxlength="20" placeholder="69…" /></label>
          <label>Email (προαιρετικό)<input name="email" type="email" inputmode="email" autocomplete="email" maxlength="120" /></label>
          <label>Σημειώσεις (προαιρετικό)<textarea name="notes" rows="2" maxlength="500" placeholder="π.χ. σχέδιο που θέλετε"></textarea></label>
          <label class="bk__hp" aria-hidden="true">Website<input name="website" tabindex="-1" autocomplete="off" /></label>
          <p class="bk__err" id="bkErr" hidden></p>
          <button class="bk__btn bk__submit" type="submit">Κλείσε το ραντεβού</button>
          <p class="bk__fine">Πατώντας «Κλείσε το ραντεβού» μας δίνετε το τηλέφωνό σας μόνο για το ραντεβού.</p>
        </form>
      </section>`;
  }

  /* ---------------- render ---------------- */
  function renderAll() {
    renderItems();
    renderStaff();
    const ok = validItems();
    $('#bkStaffSec').hidden = !ok;
    $('#bkDaySec').hidden = !ok;
    if (ok) ensureDays(); else { S.day = null; S.time = null; }
    renderCal();
    renderTimes();
    renderForm();
  }

  function renderItems() {
    const box = $('#bkItems');
    box.innerHTML = S.items.map((it, i) => {
      const opts = it.service_id ? optsOf(it.service_id) : [];
      return `<div class="bk__item">
        ${S.items.length > 1 ? `<div class="bk__itemh"><b>Υπηρεσία ${i + 1}</b><button type="button" class="bk__rm" data-bk="rm" data-i="${i}" aria-label="Αφαίρεση">✕ Αφαίρεση</button></div>` : ''}
        <select data-f="svc" data-i="${i}" aria-label="Υπηρεσία ${i + 1}">
          <option value="">— Διαλέξτε υπηρεσία —</option>
          ${S.services.map((s) => {
            const so = optsOf(s.id);
            const extra = so.length ? '' : ` · ${fmtDur(s.duration_min)}${s.price != null ? ' · ' + money(s.price) : ''}`;
            return `<option value="${s.id}"${+it.service_id === s.id ? ' selected' : ''}>${esc(s.name)}${extra}</option>`;
          }).join('')}
        </select>
        ${opts.length ? `<select data-f="opt" data-i="${i}" aria-label="Επιλογή">
          <option value="">— Διαλέξτε επιλογή —</option>
          ${opts.map((o) => `<option value="${o.id}"${+it.variant_id === o.id ? ' selected' : ''}>${esc(o.name)} · ${fmtDur(o.duration_min)}${o.price != null ? ' · ' + money(o.price) : ''}</option>`).join('')}
        </select>` : ''}
        ${it.service_id && svcById(it.service_id)?.description ? `<p class="bk__note">${esc(svcById(it.service_id).description)}</p>` : ''}
      </div>`;
    }).join('');
    const add = $('#bkAdd');
    add.hidden = !S.v2 || S.items.length >= MAX_ITEMS || !validItems();
    const valid = S.items.filter(itemOk).map(itemInfo);
    const total = valid.reduce((a, x) => a + x.dur, 0);
    const price = valid.every((x) => x.price != null) ? valid.reduce((a, x) => a + Number(x.price), 0) : null;
    $('#bkSum').textContent = valid.length ? `Συνολική διάρκεια ${fmtDur(total)}${price != null ? ' · ' + money(price) : ''}` : '';
  }

  function renderStaff() {
    const list = S.staff.filter((s) => staffDoesAll(s.id));
    if (S.staffId && !list.some((s) => s.id === +S.staffId)) S.staffId = '';
    const av = (s) => (s.photo_url ? `<img src="${esc(s.photo_url)}" alt="" loading="lazy" />` : `<i>${esc(s.name.trim()[0] || '?')}</i>`);
    $('#bkStaff').innerHTML = `<button type="button" class="${S.staffId ? '' : 'on'}" data-bk="staff" data-id=""><i>✿</i>Όποια είναι διαθέσιμη</button>`
      + list.map((s) => `<button type="button" class="${+S.staffId === s.id ? 'on' : ''}" data-bk="staff" data-id="${s.id}">${av(s)}${esc(s.name)}</button>`).join('');
    if (!list.length && validItems()) $('#bkStaff').innerHTML = '<p class="bk__note">Καμία τεχνίτρια δεν κάνει όλες αυτές τις υπηρεσίες μαζί. Αφαιρέστε μία ή καλέστε μας.</p>';
  }

  function maxDay() { return addDays(today(), S.settings.max_days_ahead || 60); }

  async function ensureDays() {
    const key = visitKey() + S.month;
    if (S.daysKey === key) return;
    S.daysKey = key;
    S.days = null;
    S.daysLoading = true;
    renderCal();
    const seq = ++S.seq;
    const from = S.month < today() ? today() : S.month;
    const to = addDays(S.month, daysIn(S.month) - 1);
    let days;
    try {
      if (S.v2) {
        const rows = await rpc('get_available_days_multi', { p_items: payload(), p_from: from, p_to: to, p_staff_id: S.staffId ? +S.staffId : null });
        days = new Set(rows.map((r) => (typeof r === 'string' ? r : r.day)));
      } else {
        // old database: we cannot check whole days, so every day up to the limit can be tapped
        days = new Set();
        for (let d = from; d <= to && d <= maxDay(); d = addDays(d, 1)) days.add(d);
      }
    } catch (e) {
      console.error(e);
      if (seq !== S.seq) return;
      S.daysKey = '';
      S.daysLoading = false;
      $('#bkCal').innerHTML = `<p class="bk__err">Δεν φόρτωσαν οι ημέρες. <button type="button" class="bk__link" data-bk="retry-days">Δοκιμάστε ξανά</button></p>`;
      return;
    }
    if (seq !== S.seq) return;
    S.days = days;
    S.daysLoading = false;
    if (S.day && !days.has(S.day) && S.day.slice(0, 7) === S.month.slice(0, 7)) { S.day = null; S.time = null; }
    renderCal();
    renderTimes();
    renderForm();
  }

  function renderCal() {
    const box = $('#bkCal');
    if (!box || $('#bkDaySec').hidden) return;
    const first = S.month;
    const t = today();
    const canPrev = first > t.slice(0, 8) + '01';
    const canNext = addMonths(first, 1) <= maxDay();
    let cells = DAYS1.map((d) => `<span class="h">${d}</span>`).join('');
    for (let i = 1; i < isoDow(first); i++) cells += '<span></span>';
    const n = daysIn(first);
    for (let i = 0; i < n; i++) {
      const d = addDays(first, i);
      const ok = S.days && S.days.has(d);
      cells += `<button type="button" class="${ok ? 'ok' : ''}${d === S.day ? ' on' : ''}${d === t ? ' today' : ''}" data-bk="day" data-day="${d}" ${ok ? '' : 'disabled'}>${i + 1}</button>`;
    }
    const anyFree = S.days && S.days.size > 0;
    box.innerHTML = `
      <div class="bk__mnav">
        <button type="button" data-bk="month" data-n="-1" ${canPrev ? '' : 'disabled'} aria-label="Προηγούμενος μήνας">‹</button>
        <b>${MONTHS[+first.slice(5, 7) - 1]} ${first.slice(0, 4)}</b>
        <button type="button" data-bk="month" data-n="1" ${canNext ? '' : 'disabled'} aria-label="Επόμενος μήνας">›</button>
      </div>
      <div class="bk__cal${S.daysLoading ? ' loading' : ''}">${cells}</div>
      <p class="bk__note">${S.daysLoading ? 'Ψάχνουμε ελεύθερες ημέρες…' : anyFree ? 'Πατήστε μια ημέρα με μαύρα γράμματα.' : `Δεν υπάρχει ελεύθερη ημέρα αυτόν τον μήνα.${canNext ? ' Δείτε τον επόμενο ›' : ''}`}</p>`;
  }

  async function loadGrid(silent = false) {
    if (!S.day || !validItems()) return;
    const key = visitKey() + S.day;
    if (!silent) { S.grid = null; S.gridLoading = true; renderTimes(); }
    let grid;
    try {
      if (S.v2) {
        const rows = await rpc('get_slot_grid_multi', { p_items: payload(), p_date: S.day, p_staff_id: S.staffId ? +S.staffId : null });
        grid = rows.map((r) => ({ t: r.slot_start, free: !!r.available }));
      } else {
        const it = payload()[0];
        const rows = await rpc('get_available_slots', { p_service_id: it.service_id, p_date: S.day, p_staff_id: S.staffId ? +S.staffId : null, p_option_id: it.variant_id });
        const seen = new Set();
        grid = [];
        for (const r of rows) if (!seen.has(r.slot_start)) { seen.add(r.slot_start); grid.push({ t: r.slot_start, free: true }); }
      }
    } catch (e) {
      console.error(e);
      if (key !== visitKey() + S.day) return;
      S.gridLoading = false;
      if (!silent) $('#bkTimes').innerHTML = `<p class="bk__err">Δεν φόρτωσαν οι ώρες. <button type="button" class="bk__link" data-bk="retry-grid">Δοκιμάστε ξανά</button></p>`;
      return;
    }
    if (key !== visitKey() + S.day) return;
    grid.sort((a, b) => new Date(a.t) - new Date(b.t));
    S.grid = grid;
    S.gridLoading = false;
    if (S.time && !grid.some((g) => g.free && new Date(g.t).getTime() === new Date(S.time).getTime())) {
      S.time = null;
      S.lost = true;
    }
    renderTimes();
    renderForm();
  }

  function renderTimes() {
    const sec = $('#bkTimeSec');
    if (!sec) return;
    sec.hidden = !S.day || !validItems();
    if (sec.hidden) return;
    $('#bkDayTxt').textContent = dayLabel(S.day);
    const box = $('#bkTimes');
    if (S.gridLoading || !S.grid) { box.innerHTML = '<div class="bk__loading">Φόρτωση ωρών…</div>'; return; }
    const free = S.grid.filter((g) => g.free).length;
    box.innerHTML = `
      ${S.lost ? '<p class="bk__err">Η ώρα που είχατε διαλέξει μόλις κλείστηκε. Διαλέξτε άλλη.</p>' : ''}
      ${S.grid.length ? `<div class="bk__times">${S.grid.map((g) => {
        const on = S.time && new Date(S.time).getTime() === new Date(g.t).getTime();
        return `<button type="button" class="${g.free ? 'free' : 'taken'}${on ? ' on' : ''}" data-bk="time" data-t="${esc(g.t)}" ${g.free ? '' : 'disabled aria-disabled="true"'}>${hm(g.t)}</button>`;
      }).join('')}</div>` : ''}
      <p class="bk__note">${free ? `${free} ελεύθερες ώρες · οι γκρι είναι κλεισμένες. Ανανεώνεται κάθε λεπτό.` : 'Δεν υπάρχουν ελεύθερες ώρες αυτή την ημέρα. Διαλέξτε άλλη ημέρα.'}</p>`;
  }

  function renderForm() {
    const sec = $('#bkFormSec');
    if (!sec) return;
    sec.hidden = !S.time || !S.day || !validItems();
    if (sec.hidden) return;
    const infos = S.items.map(itemInfo);
    const total = infos.reduce((a, x) => a + x.dur, 0);
    const st = S.staffId ? S.staff.find((s) => s.id === +S.staffId) : null;
    $('#bkChosen').innerHTML = `
      <div><span>Ημέρα</span><b>${dayLabel(S.day)}</b></div>
      <div><span>Ώρα</span><b>${hm(S.time)} – ${hm(new Date(new Date(S.time).getTime() + total * 60000))}</b></div>
      <div><span>Υπηρεσία</span><b>${infos.map((x) => esc([x.s?.name, x.o?.name].filter(Boolean).join(' · '))).join(' + ')}</b></div>
      <div><span>Τεχνίτρια</span><b>${st ? esc(st.name) : 'Όποια είναι διαθέσιμη'}</b></div>`;
  }

  function refreshAll() {
    if (!S.loaded || !$('#bkItems')) return;
    S.daysKey = '';
    renderAll();
    if (S.day) loadGrid(true);
  }

  /* ---------------- events ---------------- */
  function resetFrom(level) {
    // level: 'visit' → day/time reset; 'day' → time reset
    if (level === 'visit') { S.daysKey = ''; }
    S.time = null;
    S.lost = false;
  }

  function onChange(e) {
    const el = e.target;
    if (el.dataset.f === 'svc') {
      const it = S.items[+el.dataset.i];
      it.service_id = el.value;
      it.variant_id = '';
      resetFrom('visit');
      renderAll();
      if (S.day) loadGrid();
      if (validItems() && S.items.length === 1) scrollTo('#bkStaffSec');
    }
    if (el.dataset.f === 'opt') {
      S.items[+el.dataset.i].variant_id = el.value;
      resetFrom('visit');
      renderAll();
      if (S.day) loadGrid();
      if (validItems()) scrollTo('#bkStaffSec');
    }
  }

  function scrollTo(sel) {
    const el = $(sel);
    if (!el || el.hidden) return;
    setTimeout(() => el.scrollIntoView({ behavior: 'smooth', block: 'start' }), 60);
  }

  async function onClick(e) {
    const el = e.target.closest('[data-bk]');
    if (!el) return;
    const act = el.dataset.bk;
    if (act === 'close') return close();
    if (act === 'retry') { $('#bkBody').innerHTML = '<div class="bk__loading">Φόρτωση…</div>'; return load(); }
    if (act === 'retry-days') { S.daysKey = ''; return ensureDays(); }
    if (act === 'retry-grid') return loadGrid();
    if (act === 'add') {
      if (S.items.length < MAX_ITEMS) S.items.push({ service_id: '', variant_id: '' });
      resetFrom('visit');
      renderAll();
      return;
    }
    if (act === 'rm') {
      S.items.splice(+el.dataset.i, 1);
      if (!S.items.length) S.items.push({ service_id: '', variant_id: '' });
      resetFrom('visit');
      renderAll();
      if (S.day) loadGrid();
      return;
    }
    if (act === 'staff') {
      S.staffId = el.dataset.id;
      resetFrom('visit');
      renderAll();
      if (S.day) loadGrid();
      scrollTo('#bkDaySec');
      return;
    }
    if (act === 'month') {
      S.month = addMonths(S.month, +el.dataset.n);
      ensureDays();
      return;
    }
    if (act === 'day') {
      S.day = el.dataset.day;
      resetFrom('day');
      renderCal();
      renderForm();
      loadGrid();
      scrollTo('#bkTimeSec');
      return;
    }
    if (act === 'time') {
      if (el.disabled) return;
      S.time = el.dataset.t;
      S.lost = false;
      renderTimes();
      renderForm();
      scrollTo('#bkFormSec');
      return;
    }
    if (act === 'again') {
      S.items = [{ service_id: '', variant_id: '' }];
      S.staffId = ''; S.day = null; S.time = null; S.daysKey = '';
      $('#bkBody').innerHTML = skeleton();
      renderAll();
    }
  }

  document.addEventListener('submit', async (e) => {
    if (e.target.id !== 'bkForm') return;
    e.preventDefault();
    const f = e.target;
    const err = $('#bkErr');
    const btn = $('.bk__submit', f);
    const show = (m) => { err.textContent = m; err.hidden = false; err.scrollIntoView({ behavior: 'smooth', block: 'center' }); };
    err.hidden = true;
    const name = f.name.value.trim();
    const phone = f.phone.value.trim();
    const email = f.email.value.trim();
    if (name.length < 2) return show('Γράψτε το ονοματεπώνυμό σας.');
    if (phone.replace(/\D/g, '').length < 10) return show('Γράψτε ένα σωστό κινητό τηλέφωνο (10 ψηφία).');
    if (email && !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) return show('Το email δεν είναι σωστό.');
    if (!S.time) return show('Διαλέξτε ώρα.');
    btn.disabled = true;
    btn.textContent = 'Κλείνουμε το ραντεβού…';
    try {
      let res;
      const common = {
        p_start: S.time, p_name: name, p_phone: phone,
        p_email: email || null, p_notes: f.notes.value.trim() || null,
        p_staff_id: S.staffId ? +S.staffId : null, p_honeypot: f.website.value || null,
      };
      if (S.v2) res = await rpc('request_appointments', { p_items: payload(), ...common });
      else {
        const it = payload()[0];
        res = await rpc('request_appointment', { p_service_id: it.service_id, p_option_id: it.variant_id, ...common });
      }
      done(res || {}, name);
    } catch (ex) {
      btn.disabled = false;
      btn.textContent = 'Κλείσε το ραντεβού';
      const m = ex.missing ? 'Η κράτηση δεν είναι διαθέσιμη αυτή τη στιγμή. Καλέστε μας.' : ex.message || 'Κάτι πήγε στραβά.';
      show(/Failed to fetch|NetworkError|Load failed/.test(m) ? 'Δεν υπάρχει σύνδεση στο internet. Δοκιμάστε ξανά.' : m);
      if (/διαθέσιμη|κλείστηκε/.test(m)) { S.time = null; loadGrid(); }
    }
  });

  function done(res, name) {
    stopTimer();
    const infos = S.items.map(itemInfo);
    const pending = res.status === 'pending';
    const staffName = res.staff_name || (S.staffId ? S.staff.find((s) => s.id === +S.staffId)?.name : '');
    $('#bkBody').innerHTML = `
      <div class="bk__done">
        <div class="bk__tick">${pending ? '⏳' : '✓'}</div>
        <h3>${pending ? 'Λάβαμε το αίτημά σας!' : 'Το ραντεβού σας κλείστηκε!'}</h3>
        <p>${pending ? `Ευχαριστούμε, ${esc(firstName(name))}. Θα σας επιβεβαιώσουμε σύντομα στο τηλέφωνο.` : `Ευχαριστούμε, ${esc(firstName(name))}. Σας περιμένουμε!`}</p>
        <div class="bk__chosen">
          <div><span>Ημέρα</span><b>${dayLabel(S.day)}</b></div>
          <div><span>Ώρα</span><b>${hm(S.time)}</b></div>
          <div><span>Υπηρεσία</span><b>${infos.map((x) => esc([x.s?.name, x.o?.name].filter(Boolean).join(' · '))).join(' + ')}</b></div>
          ${staffName ? `<div><span>Τεχνίτρια</span><b>${esc(staffName)}</b></div>` : ''}
          <div><span>Πού</span><b>Ialisou 2, Ialisos</b></div>
        </div>
        <p class="bk__note">Αν χρειαστεί αλλαγή ή ακύρωση, καλέστε μας στο <a href="tel:+30${PHONE}">${PHONE}</a>.</p>
        <a class="bk__btn bk__btn--ghost" href="https://www.google.com/maps/dir/?api=1&amp;destination=Ialisou+2,+Ialisos+851+01,+Greece" target="_blank" rel="noopener">📍 Οδηγίες για το σαλόνι</a>
        <button type="button" class="bk__btn" data-bk="close">Τέλος</button>
        <button type="button" class="bk__link" data-bk="again">Κλείσε κι άλλο ραντεβού</button>
      </div>`;
  }

  /* ---------------- entry points ---------------- */
  document.addEventListener('click', (e) => {
    const a = e.target.closest('[data-book], a[href="#book"]');
    if (!a) return;
    e.preventDefault();
    open();
  });
  if (location.hash === '#book') window.addEventListener('load', () => setTimeout(open, 600));
  window.GKBooking = { open, close };
})();

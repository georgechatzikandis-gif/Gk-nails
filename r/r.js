/* GK Beauty Salon · customer reply page /r/<code>
 * Shows only: first name, services of that visit, day/time, technician first name.
 */
(() => {
  'use strict';
  const SB = 'https://bxysrhterzbkrkkeoqgn.supabase.co';
  const KEY = 'sb_publishable_CmpDYzf1_eovA5OviFqejQ_-H1u1Mfh'; // public key
  const PHONE = '2241132997';
  const TZ = 'Europe/Athens';
  const MAPS = 'https://www.google.com/maps/dir/?api=1&destination=Ialisou+2,+Ialisos+851+01,+Greece';
  const app = document.getElementById('app');

  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const dayFmt = new Intl.DateTimeFormat('el-GR', { timeZone: TZ, weekday: 'long', day: 'numeric', month: 'long' });
  const timeFmt = new Intl.DateTimeFormat('el-GR', { timeZone: TZ, hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });
  const cap = (s) => s.charAt(0).toUpperCase() + s.slice(1);

  const fromPath = location.pathname.split('/').filter(Boolean)[1] || '';
  const code = (fromPath || new URLSearchParams(location.search).get('c') || '').toLowerCase();

  async function rpc(fn, args) {
    const r = await fetch(`${SB}/rest/v1/rpc/${fn}`, {
      method: 'POST', cache: 'no-store',
      headers: { apikey: KEY, 'Content-Type': 'application/json' },
      body: JSON.stringify(args),
    });
    if (r.status === 404) { const e = new Error('missing'); e.missing = true; throw e; }
    let j = null;
    try { j = await r.json(); } catch { /* empty */ }
    if (!r.ok) throw new Error((j && j.message) || `Σφάλμα (${r.status})`);
    return j;
  }

  const callBtn = (label = `📞 Κλήση ${PHONE}`) => `<a class="btn call" href="tel:+30${PHONE}">${label}</a>`;

  function details(a) {
    const s = new Date(a.starts_at);
    return `<div class="card">
      <div class="row"><span>Ημέρα</span><b>${esc(cap(dayFmt.format(s)))}</b></div>
      <div class="row"><span>Ώρα</span><b>${esc(timeFmt.format(s))}</b></div>
      <div class="row"><span>Υπηρεσία</span><b>${(a.services || []).map(esc).join(' + ')}</b></div>
      ${a.technician ? `<div class="row"><span>Τεχνίτρια</span><b>${esc(a.technician)}</b></div>` : ''}
      <div class="row"><span>Διεύθυνση</span><b>Ialisou 2, Ialisos · <a href="${MAPS}" target="_blank" rel="noopener">Οδηγίες</a></b></div>
    </div>`;
  }

  function message(ico, title, text, extra = '') {
    app.innerHTML = `<div class="state"><div class="ico">${ico}</div><h2>${title}</h2><p>${text}</p></div>${extra}`;
  }

  let A = null;
  function render(err = '') {
    const a = A;
    const name = esc(a.first_name || '');
    if (a.status === 'cancelled') {
      app.innerHTML = `<div class="state"><div class="ico">❌</div><h2>Το ραντεβού ακυρώθηκε</h2>
        <p>${a.reply === 'no' ? `Ευχαριστούμε που μας ενημερώσατε, ${name}. Η ώρα σας ελευθερώθηκε.` : 'Το ραντεβού αυτό δεν είναι πια ενεργό.'}</p></div>
        ${details(a)}
        ${callBtn('📞 Καλέστε μας για νέο ραντεβού')}
        <a class="btn ghost" href="/#book">📅 Κλείστε νέο ραντεβού online</a>`;
      return;
    }
    if (a.is_past || !['pending', 'confirmed'].includes(a.status)) {
      app.innerHTML = `<div class="state"><div class="ico">🗓️</div><h2>Το ραντεβού έχει περάσει</h2><p>Ευχαριστούμε, ${name}!</p></div>${details(a)}
        <a class="btn ghost" href="/#book">📅 Κλείστε νέο ραντεβού</a>`;
      return;
    }
    if (a.reply === 'yes') {
      app.innerHTML = `<h1>Τέλεια, ${name}! 💅</h1>${details(a)}
        <div class="banner ok">✅ Επιβεβαιώσατε ότι θα έρθετε. Σας περιμένουμε!</div>
        ${err ? `<p class="err">${esc(err)}</p>` : ''}
        <button class="link" data-a="ask-no">Δεν μπορώ τελικά να έρθω</button>`;
      return;
    }
    app.innerHTML = `<h1>Γεια σας, ${name}!<br/>Θα έρθετε στο ραντεβού σας;</h1>${details(a)}
      ${err ? `<p class="err">${esc(err)}</p>` : ''}
      <button class="btn yes" data-a="yes">✅ Ναι, θα έρθω</button>
      <button class="btn no" data-a="ask-no">❌ Δεν μπορώ, ακύρωση</button>`;
  }

  function askNo() {
    const box = document.createElement('div');
    box.className = 'confirm';
    box.innerHTML = `<p>Σίγουρα;</p><small>Το ραντεβού θα ακυρωθεί και η ώρα θα ελευθερωθεί.</small>
      <button class="btn no-strong" data-a="no">Ναι, ακύρωση</button>
      <button class="link" data-a="back">Όχι, πίσω</button>`;
    app.querySelector('.confirm')?.remove();
    app.appendChild(box);
    app.querySelectorAll('[data-a="yes"],[data-a="ask-no"]').forEach((b) => { b.hidden = true; });
    box.scrollIntoView({ behavior: 'smooth', block: 'center' });
  }

  async function answer(ans, btn) {
    if (btn) { btn.disabled = true; btn.textContent = 'Μισό λεπτό…'; }
    try {
      const res = await rpc('reply_to_appointment', { p_code: code, p_answer: ans });
      if (res) A = res;
      render();
      window.scrollTo({ top: 0, behavior: 'smooth' });
    } catch (e) {
      const m = /Failed to fetch|NetworkError|Load failed/.test(e.message) ? 'Δεν υπάρχει σύνδεση στο internet. Δοκιμάστε ξανά.' : e.message;
      try { const fresh = await rpc('get_reply_appointment', { p_code: code }); if (fresh) A = fresh; } catch { /* ignore */ }
      render(m);
    }
  }

  app.addEventListener('click', (e) => {
    const b = e.target.closest('[data-a]');
    if (!b) return;
    const a = b.dataset.a;
    if (a === 'yes') answer('yes', b);
    if (a === 'ask-no') askNo();
    if (a === 'back') render();
    if (a === 'no') answer('no', b);
  });

  async function start() {
    if (!/^[0-9a-f]{16}$/.test(code)) {
      message('🔗', 'Ο σύνδεσμος δεν είναι σωστός', 'Ελέγξτε ότι ανοίξατε ολόκληρο τον σύνδεσμο από το μήνυμα, ή καλέστε μας.', callBtn());
      return;
    }
    try {
      A = await rpc('get_reply_appointment', { p_code: code });
      if (!A) {
        message('🔗', 'Δεν βρέθηκε ραντεβού', 'Ο σύνδεσμος δεν αντιστοιχεί σε ραντεβού. Καλέστε μας για βοήθεια.', callBtn());
        return;
      }
      render();
    } catch (e) {
      if (e.missing) message('📞', 'Καλέστε μας', 'Η επιβεβαίωση online δεν είναι διαθέσιμη αυτή τη στιγμή.', callBtn());
      else message('⚠️', 'Κάτι πήγε στραβά', 'Ελέγξτε τη σύνδεση στο internet και ξαναδοκιμάστε.', `<button class="btn ghost" onclick="location.reload()">↻ Δοκιμάστε ξανά</button>${callBtn()}`);
    }
  }
  start();
})();

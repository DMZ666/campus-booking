/* CampusBook presentation layer: hash routing + vanilla DOM rendering.
   Business rules are enforced by database triggers and FastAPI;
   this file only submits parameters and displays states / error codes. */

const App = (() => {
  const USERS = [
    ['20230001', 'Chen Yi'], ['20230002', 'Li Er'], ['20230003', 'Zhang San'],
    ['20230004', 'Wang Si'], ['20230005', 'Zhao Wu'], ['20230006', 'Sun Liu'],
    ['20230007', 'Zhou Qi'], ['20230008', 'Wu Ba'], ['20230009', 'New Student'],
    ['00000001', 'Admin'],
  ];

  const state = {
    user: '20230007',
    venues: [],
    route: 'home',
    venueFilter: 'All',
    bookVenue: null,
    bookDate: null,
    bookSlots: [],
    bookStart: '',
    bookEnd: '',
    insightTab: 'live',
    counts: { bookings: 0, waitlist: 0, notifications: 0 },
  };

  const NAV = [
    ['home', 'Overview'], ['venues', 'Browse'], ['book', 'New booking'],
    ['mine', 'My bookings'], ['waitlist', 'My waitlist'], ['notifications', 'Alerts'],
    ['insights', 'Analytics'],
  ];

  const STATUS = {
    Confirmed: ['Confirmed', 'ok'], Waitlisted: ['Waitlisted', 'warn'],
    Cancelled: ['Cancelled', ''], Completed: ['Completed', 'brand'], Promoted: ['Promoted', 'ok'],
  };

  // The backend returns Chinese messages; translate them so the UI stays fully English.
  const MSG_MAP = {
    '预约成功': 'Booking confirmed',
    '已加入候补队列': 'Added to the waitlist',
    '已取消预约': 'Booking cancelled',
    '并发冲突，请重试该操作': 'Concurrency conflict, please retry',
    '该用户已有 3 个进行中的预约': 'This user already has 3 active bookings',
    '与其已有预约时间冲突': 'Overlaps with an existing booking',
    '该资源类型单次预约最多 3 小时': 'This resource type is limited to 3 hours per booking',
    '该时段有课程占用': 'This slot is occupied by a scheduled course',
    '该时段被团体预约占用': 'This slot is occupied by a group booking',
    '所选时段已约满，可加入候补': 'The selected slot is full; you may join the waitlist',
    '所选时段部分已满，请缩短时段或改约': 'Part of the range is full; shorten the span or pick another slot',
    '候补队列已满': 'The waitlist queue is full',
    '仍有空位，请直接预约': 'Seats are still available, please book directly',
    '容量不足，预约失败': 'Not enough capacity, booking failed',
    '所选时段不可预约': 'The selected slot is not bookable',
    '单次预约不能跨天': 'A booking cannot span two days',
    '起止时间必须对齐到整点或半点': 'Start and end times must align to the hour or half hour',
    '团体预约未获批准': 'Group booking is not approved',
    '团体预约需至少提前 3 天': 'Group bookings require at least 3 days notice',
    '违反数据库约束，请检查输入': 'A database constraint was violated, please check your input',
    '引用的场地或用户不存在': 'The referenced venue or user does not exist',
    '服务器内部错误，请稍后重试': 'Internal server error, please try again later',
    '预约不存在或无权限取消': 'Booking not found or not authorised to cancel',
  };
  const tr = (msg) => MSG_MAP[msg] || msg || '';

  const ERROR_HINT = {
    QUOTA_EXCEEDED: 'Database constraint: at most 3 active bookings per user',
    OVERLAP: 'Database constraint: overlaps with one of your active bookings',
    DURATION_LIMIT: 'Database constraint: this resource type is limited to 3 hours',
    COURSE_CONFLICT: 'Database constraint: this slot is taken by a scheduled course',
    GROUP_OCCUPIED: 'Database constraint: this slot is fully occupied by a group booking',
    FULLY_BOOKED: 'This slot is full. Tick "Join waitlist" and submit again',
    PARTIAL_FULL: 'Some slots in the range are full. Please shorten the time span',
    WAITLIST_FULL: 'Database constraint: waitlist is full (capacity x 20%)',
    NO_NEED_WAITLIST: 'Seats are still available, please book directly',
    NOT_BOOKABLE: 'This slot is not bookable (07:00-23:00 only)',
    CROSS_DAY: 'A single booking cannot span two days',
    BAD_ALIGNMENT: 'Start and end times must align to the hour or half hour',
    NOT_APPROVED: 'Group bookings require department approval first',
    LEAD_TIME: 'Group bookings must be made at least 3 days in advance',
    RETRY_TRANSACTION: 'Concurrency conflict (serialization failure). Please retry',
    CHECK_FAILED: 'A database CHECK constraint was violated',
    FK_FAILED: 'The referenced venue or user does not exist',
    NOT_FOUND: 'Booking not found or not authorised to cancel',
  };

  const $view = () => document.getElementById('view');

  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) =>
    ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  const todayISO = () => new Date().toISOString().slice(0, 10);
  const addDaysISO = (n) => {
    const d = new Date();
    d.setDate(d.getDate() + n);
    return d.toISOString().slice(0, 10);
  };
  const fmtDate = (iso) => {
    if (!iso) return '';
    const d = new Date(iso + 'T00:00:00');
    return `${d.getMonth() + 1}/${d.getDate()} (${['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'][d.getDay()]})`;
  };
  const fmtRange = (s) => {
    const str = s || '';
    // Postgres tsrange: ["2026-12-07 14:00:00","2026-12-07 16:00:00")
    const m = str.match(/^\["([^"]+)","([^"]+)"\)$/);
    if (m) {
      const a = m[1].replace('T', ' ');
      const b = m[2].replace('T', ' ');
      return a.slice(0, 10) + ' ' + a.slice(11, 16) + ' - ' + b.slice(11, 16);
    }
    return str.replace('T', ' ').replace(/\+.*$/, '');
  };

  function toast(msg, kind = '') {
    const el = document.getElementById('toast');
    el.textContent = tr(msg);
    el.className = 'toast show ' + kind;
    clearTimeout(toast._t);
    toast._t = setTimeout(() => { el.className = 'toast'; }, 4200);
  }

  function modal(title, body, onConfirm, confirmLabel = 'Confirm') {
    const el = document.getElementById('modal');
    el.hidden = false;
    el.innerHTML = `<div class="modal">
      <h3>${esc(title)}</h3><div style="color:var(--ink-2);font-size:13px">${body}</div>
      <div class="modal-actions">
        <button class="btn" id="modal-cancel">Cancel</button>
        <button class="btn primary" id="modal-ok">${esc(confirmLabel)}</button>
      </div></div>`;
    document.getElementById('modal-cancel').onclick = () => { el.hidden = true; };
    document.getElementById('modal-ok').onclick = () => { el.hidden = true; onConfirm(); };
    el.onclick = (e) => { if (e.target === el) el.hidden = true; };
  }

  function renderNav() {
    document.getElementById('nav').innerHTML = NAV.map(([key, label]) => {
      const badge = key === 'notifications' && state.counts.notifications
        ? `<span class="badge">${state.counts.notifications}</span>` : '';
      return `<a href="#/${key}" class="${state.route === key ? 'active' : ''}">${label}${badge}</a>`;
    }).join('');
  }

  function renderUserSelect() {
    document.getElementById('user-select').innerHTML = USERS.map(([id, name]) =>
      `<option value="${id}" ${id === state.user ? 'selected' : ''}>${name} (${id})</option>`
    ).join('');
  }

  function head(title, desc) {
    return `<div class="page-head"><h1>${esc(title)}</h1><p>${esc(desc)}</p></div>`;
  }

  function empty(text) {
    return `<div class="empty"><div class="icon">◇</div>${esc(text)}</div>`;
  }

  function loading(text = 'Loading…') {
    return `<div class="loading">${esc(text)}</div>`;
  }

  async function refreshCounts() {
    try {
      const [b, w, n] = await Promise.all([
        API.myBookings(state.user), API.myWaitlist(state.user), API.notifications(state.user),
      ]);
      state.counts = { bookings: b.length, waitlist: w.length, notifications: n.length };
    } catch (e) {
      state.counts = { bookings: 0, waitlist: 0, notifications: 0 };
    }
    renderNav();
  }

  async function checkHealth() {
    const el = document.getElementById('api-status');
    try {
      const h = await API.health();
      state.demo = !!(h && h.mode === 'demo');
      el.textContent = state.demo
        ? 'Demo mode · built-in data (FastAPI offline)'
        : 'API connected · localhost:8000';
      el.className = 'status-dot online';
      return true;
    } catch (e) {
      el.textContent = 'API offline · restart server.py';
      el.className = 'status-dot offline';
      return false;
    }
  }

  function go(route) { location.hash = '#/' + route; }

  function setUser(id) {
    state.user = id;
    refreshCounts().then(() => render());
  }

  async function ensureVenues() {
    if (!state.venues.length) state.venues = await API.venues();
    return state.venues;
  }

  // ---------- Overview ----------
  async function pageHome() {
    const html = head('Overview', 'Booking status and resource usage for the current demo identity') + `
      <div class="grid cols-4" style="margin-bottom:18px">
        <div class="card stat accent"><div class="label">Total venues</div><div class="value" id="s-venue">—</div><div class="hint">7 resource types</div></div>
        <div class="card stat"><div class="label">My bookings</div><div class="value" id="s-book">—</div><div class="hint">including completed / cancelled</div></div>
        <div class="card stat"><div class="label">My waitlist</div><div class="value" id="s-wait">—</div><div class="hint">FIFO queue</div></div>
        <div class="card stat"><div class="label">My alerts</div><div class="value" id="s-note">—</div><div class="hint">promotion / displacement</div></div>
      </div>
      <div class="grid cols-2">
        <div class="card">
          <h3>Quick start</h3>
          <p class="sub">Main flow: pick a resource → choose a slot → submit → view the result</p>
          <div style="display:flex;gap:10px;flex-wrap:wrap">
            <button class="btn primary" onclick="App.go('book')">New booking</button>
            <button class="btn" onclick="App.go('venues')">Browse venues</button>
          </div>
          <div class="note" style="margin:18px 0 0">
            Switch student IDs with the "Demo identity" selector. Conflicts are decided by database triggers;
            the UI only renders the returned error codes.
          </div>
        </div>
        <div class="card"><h3>Bookable venues today</h3><div id="home-slots">${loading()}</div></div>
      </div>`;
    $view().innerHTML = html;

    try {
      const venues = await ensureVenues();
      document.getElementById('s-venue').textContent = venues.length;
      document.getElementById('s-book').textContent = state.counts.bookings;
      document.getElementById('s-wait').textContent = state.counts.waitlist;
      document.getElementById('s-note').textContent = state.counts.notifications;

      const slots = await API.slots({ date_from: todayISO(), date_to: todayISO(), only_available: true });
      const firstByVenue = new Map();
      slots.forEach((s) => { if (!firstByVenue.has(s.venue_id)) firstByVenue.set(s.venue_id, s); });
      const byVenue = [...firstByVenue.values()].slice(0, 6);
      document.getElementById('home-slots').innerHTML = byVenue.length
        ? `<table><thead><tr><th>Venue</th><th>Slot</th><th>Seats left</th></tr></thead><tbody>` +
          byVenue.map((s) => `<tr><td>${esc(s.venue_name)}</td><td>${esc(s.start_time)}–${esc(s.end_time)}</td>
            <td><span class="tag ${s.remaining > 2 ? 'ok' : 'warn'}">${s.remaining}</span></td></tr>`).join('') +
          `</tbody></table>`
        : empty('No bookable slots today');
    } catch (e) {
      document.getElementById('home-slots').innerHTML = empty(e.message);
    }
  }

  // ---------- Browse venues ----------
  async function pageVenues() {
    $view().innerHTML = head('Browse venues', 'Seven resource types — pick a type, then a specific venue') + `
      <div class="chips" id="venue-chips">${loading('Loading resource types…')}</div>
      <div class="grid cols-3" id="venue-list">${loading()}</div>`;
    try {
      const venues = await ensureVenues();
      const types = ['All', ...new Set(venues.map((v) => v.type_name))];
      document.getElementById('venue-chips').innerHTML = types.map((t) =>
        `<span class="chip ${state.venueFilter === t ? 'active' : ''}" data-type="${esc(t)}">${esc(t)}</span>`).join('');
      document.querySelectorAll('.chip').forEach((el) => {
        el.onclick = () => { state.venueFilter = el.dataset.type; pageVenues(); };
      });

      const list = state.venueFilter === 'All'
        ? venues : venues.filter((v) => v.type_name === state.venueFilter);
      document.getElementById('venue-list').innerHTML = list.map((v) => `
        <div class="card venue-card" data-id="${v.venue_id}">
          <div class="type">${esc(v.type_name)}</div>
          <div class="name">${esc(v.venue_name)}</div>
          <div class="meta"><span>Capacity ${v.capacity}</span><span>ID ${v.venue_id}</span></div>
          <div class="tags">
            <span class="tag brand">30-minute slots</span>
            <span class="tag">${v.type_name === 'Multimedia Classroom' || v.type_name === 'Computer Classroom' ? 'Course conflict check' : 'Standard conflict check'}</span>
          </div>
        </div>`).join('');
      document.querySelectorAll('.venue-card').forEach((el) => {
        el.onclick = () => {
          state.bookVenue = Number(el.dataset.id);
          state.bookDate = addDaysISO(3);
          go('book');
        };
      });
    } catch (e) {
      document.getElementById('venue-list').innerHTML = empty(e.message);
    }
  }

  // ---------- New booking ----------
  async function pageBook() {
    $view().innerHTML = head('New booking', 'Choose a venue and date, then review seats left in each 30-minute slot') + `
      <div class="card" style="margin-bottom:18px">
        <div class="toolbar" style="margin:0">
          <label class="field">Venue
            <select id="bk-venue" style="min-width:200px" onchange="App.onBookVenue(this.value)"></select>
          </label>
          <label class="field">Date
            <input type="date" id="bk-date" min="${todayISO()}" max="${addDaysISO(14)}" value="${state.bookDate || addDaysISO(3)}" onchange="App.onBookDate(this.value)">
          </label>
          <div class="spacer"></div>
          <label class="field">Start
            <select id="bk-start" onchange="App.onBookTime()"></select>
          </label>
          <label class="field">End
            <select id="bk-end" onchange="App.onBookTime()"></select>
          </label>
        </div>
      </div>
      <div class="card" style="margin-bottom:18px">
        <h3>Slot availability</h3>
        <p class="sub">Grey = unavailable (course or group booking); number = seats left in that 30-minute slot</p>
        <div id="bk-slots">${loading()}</div>
      </div>
      <div class="card">
        <h3>Submit booking</h3>
        <div class="summary-strip" id="bk-summary">Select a venue and a time range first</div>
        <label style="display:flex;align-items:center;gap:8px;font-size:13px;margin-bottom:16px">
          <input type="checkbox" id="bk-waitlist"> Join the waitlist when the slot is full (FIFO; auto-promotion when a seat is released)
        </label>
        <button class="btn primary" id="bk-submit" onclick="App.submitBooking()" disabled>Submit booking</button>
      </div>`;
    try {
      const venues = await ensureVenues();
      const sel = document.getElementById('bk-venue');
      sel.innerHTML = `<option value="">— Select a venue —</option>` + venues.map((v) =>
        `<option value="${v.venue_id}" ${state.bookVenue === v.venue_id ? 'selected' : ''}>${esc(v.venue_name)} · ${esc(v.type_name)} (${v.capacity} seats)</option>`).join('');
      if (state.bookVenue) await loadBookSlots();
      else document.getElementById('bk-slots').innerHTML = empty('Select a venue first');
    } catch (e) {
      document.getElementById('bk-slots').innerHTML = empty(e.message);
    }
  }

  async function loadBookSlots() {
    const venueId = Number(document.getElementById('bk-venue').value);
    const date = document.getElementById('bk-date').value;
    if (!venueId || !date) return;
    state.bookSlots = await API.slots({ venue_id: venueId, date_from: date, date_to: date, only_available: false });
    renderSlotGrid();
  }

  function renderSlotGrid() {
    const list = state.bookSlots;
    const el = document.getElementById('bk-slots');
    if (!list.length) { el.innerHTML = empty('No slot data for this date'); return; }
    const groups = new Map();
    list.forEach((s) => {
      if (!groups.has(s.slot_date)) groups.set(s.slot_date, []);
      groups.get(s.slot_date).push(s);
    });
    el.innerHTML = [...groups.entries()].map(([date, slots]) => `
      <div class="day-group">
        <h4>${fmtDate(date)}</h4>
        <div class="slot-grid">${slots.map((s) => {
          const blocked = s.remaining <= 0 || s.has_course || s.group_occupied;
          const cls = blocked ? 'disabled ' + (s.has_course || s.group_occupied ? 'blocked' : '') : '';
          const label = s.has_course ? 'Class' : s.group_occupied ? 'Group' : blocked ? 'Full' : 'Left ' + s.remaining;
          return `<div class="slot ${cls}" data-start="${esc(s.start_time)}" data-end="${esc(s.end_time)}"
            title="${esc(s.venue_name)} ${esc(s.start_time)}-${esc(s.end_time)}: ${label}">
            <div class="time">${esc(s.start_time.slice(0, 5))}</div><div class="slot-meta">${label}</div></div>`;
        }).join('')}</div>
      </div>`).join('');

    const times = [...new Set(list.map((s) => s.start_time.slice(0, 5)))].sort();
    const endTimes = [...new Set(list.map((s) => s.end_time.slice(0, 5)))].sort();
    const fill = (id, arr, selected) => {
      const node = document.getElementById(id);
      node.innerHTML = `<option value="">—</option>` + arr.map((t) =>
        `<option value="${t}" ${t === selected ? 'selected' : ''}>${t}</option>`).join('');
    };
    fill('bk-start', times, state.bookStart);
    fill('bk-end', endTimes, state.bookEnd);
  }

  function onBookVenue(v) { state.bookVenue = Number(v); loadBookSlots().then(updateBookSummary).catch((e) => toast(e.message, 'err')); }
  function onBookDate(v) { state.bookDate = v; loadBookSlots().then(updateBookSummary).catch((e) => toast(e.message, 'err')); }
  function onBookTime() {
    state.bookStart = document.getElementById('bk-start').value;
    state.bookEnd = document.getElementById('bk-end').value;
    updateBookSummary();
  }

  function updateBookSummary() {
    const el = document.getElementById('bk-summary');
    const btn = document.getElementById('bk-submit');
    if (!state.bookVenue || !state.bookDate || !state.bookStart || !state.bookEnd) {
      el.textContent = 'Select a venue and a time range first';
      btn.disabled = true;
      return;
    }
    const inRange = state.bookSlots.filter((s) =>
      s.start_time.slice(0, 5) >= state.bookStart && s.end_time.slice(0, 5) <= state.bookEnd);
    const full = inRange.filter((s) => s.remaining <= 0 || s.has_course || s.group_occupied);
    const minRemain = inRange.length ? Math.min(...inRange.map((s) => s.remaining)) : 0;
    el.innerHTML = `${fmtDate(state.bookDate)} · ${esc(state.bookStart)}–${esc(state.bookEnd)} ·
      <b>${inRange.length}</b> half-hour slots covered · minimum <b>${minRemain}</b> seats left
      ${full.length ? ` · <b style="color:var(--danger)">${full.length} slots unavailable</b>` : ' · <b>all slots available</b>'}`;
    btn.disabled = false;
  }

  async function submitBooking() {
    const body = {
      user_id: state.user,
      venue_id: Number(document.getElementById('bk-venue').value),
      slot_date: document.getElementById('bk-date').value,
      start_time: state.bookStart + ':00',
      end_time: state.bookEnd + ':00',
      want_waitlist: document.getElementById('bk-waitlist').checked,
    };
    const btn = document.getElementById('bk-submit');
    btn.disabled = true;
    btn.textContent = 'Submitting…';
    try {
      const r = await API.createBooking(body);
      const tag = STATUS[r.status] || [r.status, 'brand'];
      toast(`${tr(r.message)} (status: ${tag[0]}, booking #${r.booking_id})`, 'ok');
      await refreshCounts();
      state.bookSlots = [];
      await loadBookSlots();
      updateBookSummary();
      go('mine');
    } catch (e) {
      const hint = ERROR_HINT[e.code] || '';
      toast(`${tr(e.message)}${hint ? ' — ' + hint : ''} [${e.code || ''}]`, 'err');
    } finally {
      btn.disabled = false;
      btn.textContent = 'Submit booking';
    }
  }

  // ---------- My bookings ----------
  async function pageMine() {
    $view().innerHTML = head('My bookings', `Current identity: ${state.user}`) + `<div class="card" id="mine-list">${loading()}</div>`;
    try {
      const rows = await API.myBookings(state.user);
      document.getElementById('mine-list').innerHTML = rows.length ? `
        <table><thead><tr><th>ID</th><th>Venue</th><th>Type</th><th>Time range</th><th>Status</th><th>Waitlist pos.</th><th>Action</th></tr></thead>
        <tbody>${rows.map((b) => {
          const st = STATUS[b.status] || [b.status, ''];
          const canCancel = ['Confirmed', 'Waitlisted', 'Promoted'].includes(b.status);
          return `<tr><td>#${b.booking_id}</td><td>${esc(b.venue_name)}<div class="muted">${esc(b.name)}</div></td>
            <td>${esc(b.booking_type)}</td><td>${esc(fmtRange(b.slot_range))}</td>
            <td><span class="tag ${st[1]}">${st[0]}</span></td>
            <td>${b.waitlist_position ?? '—'}</td>
            <td>${canCancel ? `<button class="btn sm danger" data-id="${b.booking_id}">Cancel</button>` : '<span class="muted">—</span>'}</td></tr>`;
        }).join('')}</tbody></table>` : empty('No bookings for the current identity');

      document.querySelectorAll('#mine-list .danger').forEach((btn) => {
        btn.onclick = () => modal('Cancel booking',
          `Cancel booking #${btn.dataset.id}?<br>This releases the seat and auto-promotes the first user in the waitlist.`,
          async () => {
            try {
              const r = await API.cancelBooking(Number(btn.dataset.id), state.user);
              toast(`${tr(r.message)} — trigger released capacity and promoted the waitlist head`, 'ok');
              await refreshCounts();
              pageMine();
            } catch (e) { toast(`${tr(e.message)} [${e.code || ''}]`, 'err'); }
          }, 'Confirm cancel');
      });
    } catch (e) {
      document.getElementById('mine-list').innerHTML = empty(e.message);
    }
  }

  // ---------- My waitlist ----------
  async function pageWaitlist() {
    $view().innerHTML = head('My waitlist', 'Ordered FIFO by join time; auto-promotion when a seat is released') + `<div class="card" id="wait-list">${loading()}</div>`;
    try {
      const rows = await API.myWaitlist(state.user);
      document.getElementById('wait-list').innerHTML = rows.length ? `
        <div class="note">The person at position 1 is promoted automatically on the next release — no confirmation needed.</div>
        <table><thead><tr><th>ID</th><th>Venue</th><th>Date</th><th>Start</th><th>Position</th><th>Ahead of me</th></tr></thead>
        <tbody>${rows.map((w) => `<tr><td>#${w.waitlist_id}</td><td>${esc(w.venue_name)}</td>
          <td>${esc(w.slot_date)}</td><td>${esc(w.start_time)}</td>
          <td><span class="tag ${w.position === 1 ? 'ok' : 'warn'}">${w.position}</span></td>
          <td>${w.ahead_of_me}</td></tr>`).join('')}</tbody></table>` : empty('No waitlist records for the current identity');
    } catch (e) {
      document.getElementById('wait-list').innerHTML = empty(e.message);
    }
  }

  // ---------- Notifications ----------
  async function pageNotifications() {
    $view().innerHTML = head('Notifications', 'The system records notifications only; no actual message push') + `<div class="card" id="note-list">${loading()}</div>`;
    try {
      const rows = await API.notifications(state.user);
      const reasonEN = { WAITLIST_PROMOTED: 'Waitlist promotion', GROUP_DISPLACE: 'Group displacement', WAITLIST_CLEARED: 'Waitlist cleared' };
      document.getElementById('note-list').innerHTML = rows.length ? `
        <table><thead><tr><th>ID</th><th>Venue</th><th>Booking time</th><th>Reason</th><th>Recorded at</th></tr></thead>
        <tbody>${rows.map((n) => `<tr><td>#${n.notification_id}</td><td>${esc(n.venue_name)}</td>
          <td>${esc(fmtRange(n.booking_time))}</td><td><span class="tag brand">${esc(reasonEN[n.reason] || n.reason)}</span></td>
          <td>${esc(String(n.created_at).slice(0, 16).replace('T', ' '))}</td></tr>`).join('')}</tbody></table>`
        : empty('No notifications for the current identity');
    } catch (e) {
      document.getElementById('note-list').innerHTML = empty(e.message);
    }
  }

  const ANALYTICS = {
    live: {
      title: 'Live seat availability',
      desc: 'Visualised from real /api/slots responses — the presentation layer consuming business-layer data directly.',
    },
    q1: {
      title: 'Q1 Peak demand',
      desc: 'Seat utilisation by date x hour to find the busiest slots. Window: last 30 days.',
      sql: 'SELECT sc.slot_date, sc.hour_of_day,\n       COUNT(DISTINCT sd.booking_id) AS active_bookings,\n       ROUND(100.0 * SUM(COALESCE(sd.seat_units,0))\n             / NULLIF(SUM(sc.seat_half_hours_available),0), 2)\n           AS seat_utilization_pct\nFROM slot_capacity sc\nLEFT JOIN slot_demand sd ON sd.slot_id = sc.slot_id\nGROUP BY sc.slot_date, sc.hour_of_day\nORDER BY seat_utilization_pct DESC\nLIMIT 50;',
      note: 'Group bookings consume the venue full capacity; Cancelled and Waitlisted rows do not count as occupied.',
      perf: ['74.74 ms', '86.13 ms', '98.82 ms'],
    },
    q2: {
      title: 'Q2 Venue utilisation',
      desc: 'Time fill rate and seat utilisation together reveal venues that are booked but under-used. Window: last 90 days.',
      sql: 'SELECT a.venue_name, a.type_name, a.capacity,\n       COALESCE(d.occupied_half_hours,0) AS occupied_half_hours,\n       ROUND(100.0 * COALESCE(d.occupied_half_hours,0)\n             / NULLIF(a.bookable_half_hours,0),2) AS time_fill_rate_pct,\n       ROUND(100.0 * COALESCE(d.seat_half_hours_claimed,0)\n             / NULLIF(a.seat_half_hours_available,0),2) AS seat_utilization_pct\nFROM availability a LEFT JOIN demand d ON d.venue_id = a.venue_id\nORDER BY seat_utilization_pct DESC NULLS LAST;',
      note: 'After indexing, median time fell from 184.01 ms to 140.89 ms (-23.4%) — the most consistent gain of the four queries.',
      perf: ['184.01 ms', '140.89 ms', '190.74 ms'],
    },
    q3: {
      title: 'Q3 Waitlist health',
      desc: 'Queue length, longest position, average wait and promotion rate by venue. Window: last 180 days.',
      sql: 'SELECT venue_name, type_name,\n       CEIL(capacity * 0.20)::int AS waitlist_capacity_per_slot,\n       COUNT(*) FILTER (WHERE position IS NOT NULL) AS current_queue_length,\n       ROUND(AVG(EXTRACT(EPOCH FROM (now()-joined_at))/3600.0)\n             FILTER (WHERE position IS NOT NULL),2) AS avg_current_wait_hours,\n       COUNT(*) FILTER (WHERE promoted_at IS NOT NULL) AS promoted_count,\n       ROUND(100.0 * COUNT(*) FILTER (WHERE promoted_at IS NOT NULL)\n             / NULLIF(COUNT(*),0),2) AS promotion_rate_pct\nFROM queue_records\nGROUP BY venue_name, type_name, capacity\nORDER BY current_queue_length DESC;',
      note: 'Two candidate indexes were tested but the plan did not change, so none were added — avoiding write cost with no benefit.',
      perf: ['24.73 ms', '27.79 ms', '31.47 ms'],
    },
    q4: {
      title: 'Q4 Booking lifecycle',
      desc: 'Booking counts, average duration, lead time and status mix by resource type. Window: last 90 days.',
      sql: 'SELECT rt.type_name, COUNT(*) AS booking_count,\n       ROUND(AVG(EXTRACT(EPOCH FROM upper(b.slot_range)\n             - lower(b.slot_range))/3600.0),2) AS avg_duration_hours,\n       ROUND(AVG(EXTRACT(EPOCH FROM lower(b.slot_range)\n             - b.created_at)/3600.0),2) AS avg_lead_time_hours,\n       ROUND(100.0*COUNT(*) FILTER (WHERE b.status=\'Cancelled\')/COUNT(*),2)\n           AS cancellation_rate_pct\nFROM "Booking" b\nJOIN "Venue" v ON v.venue_id = b.venue_id\nJOIN "ResourceType" rt ON rt.type_id = v.type_id\nGROUP BY rt.type_id, rt.type_name\nORDER BY booking_count DESC;',
      note: 'Cancelled rows are intentionally kept in the denominator: the unit is every booking created in the window.',
      perf: ['89.03 ms', '73.64 ms', '83.25 ms'],
    },
  };

  async function pageInsights() {
    const keys = ['live', 'q1', 'q2', 'q3', 'q4'];
    const header = head('Analytics', 'Four analytical queries and index before/after comparison');
    const chips = `<div class="chips">${keys.map((k) =>
      `<span class="chip ${state.insightTab === k ? 'active' : ''}" data-tab="${k}">${ANALYTICS[k].title}</span>`).join('')}</div>`;
    $view().innerHTML = header + chips + `<div id="insight-body">${loading()}</div>`;
    document.querySelectorAll('#view .chip').forEach((el) => {
      el.onclick = () => { state.insightTab = el.dataset.tab; pageInsights(); };
    });

    const a = ANALYTICS[state.insightTab];
    let body = '';
    if (state.insightTab === 'live') {
      try {
        const slots = await API.slots({ date_from: addDaysISO(3), date_to: addDaysISO(3), only_available: false });
        const byVenue = new Map();
        slots.forEach((s) => {
          if (!byVenue.has(s.venue_name)) byVenue.set(s.venue_name, []);
          byVenue.get(s.venue_name).push(s);
        });
        body = `
          <div class="card" style="margin-bottom:16px">
            <h3>${a.title}</h3><p class="sub">${a.desc}</p>
            <div class="note">In the seed data, all 6 seats of <b>Seminar Room A</b> at 14:00 on day 3 are taken, while 14:30 onwards has availability — a scenario deliberately designed for the demo.</div>
          </div>
          <div class="card">
            <h3>${fmtDate(addDaysISO(3))} — average seats left by venue</h3>
            ${[...byVenue.entries()].map(([name, ss]) => {
              const avg = ss.reduce((x, s) => x + s.remaining, 0) / ss.length;
              const pct = Math.min(100, Math.round(avg / 6 * 100));
              return `<div class="bar-row"><span>${esc(name)}</span>
                <div class="bar-track"><div class="bar-fill ${avg > 3 ? 'alt' : ''}" style="width:${pct}%"></div></div>
                <span class="bar-val">${avg.toFixed(1)} seats</span></div>`;
            }).join('')}
          </div>`;
      } catch (e) { body = `<div class="card">${empty(e.message)}</div>`; }
    } else {
      body = `
        <div class="card" style="margin-bottom:16px">
          <h3>${a.title}</h3><p class="sub">${a.desc}</p>
          <div class="note">${a.note}</div>
          <div class="sql-box">${esc(a.sql)}</div>
        </div>
        <div class="grid cols-2">
          <div class="card">
            <h3>Benchmark results (90,000 bookings)</h3>
            <table><thead><tr><th>Stage</th><th>Median time</th></tr></thead><tbody>
              <tr><td>No index</td><td>${a.perf[0]}</td></tr>
              <tr><td>Indexes retained</td><td><span class="tag ok">${a.perf[1]}</span></td></tr>
              <tr><td>After SQL rewrite</td><td>${a.perf[2]}</td></tr>
            </tbody></table>
            <p class="sub" style="margin:12px 0 0">Data from Role 4 <code>REPORT_CN.md</code>; isolated schema <code>role4_bench</code>.</p>
          </div>
          <div class="card">
            <h3>How the UI would integrate</h3>
            <p class="sub">The API does not expose analytical endpoints yet. Role 4 recommends parametric queries in the repository layer:</p>
            <div class="sql-box">GET /api/analytics/${state.insightTab.toLowerCase()}?from=...&to=...\n\n-- Date bounds must be passed with %s parameters\n-- Never concatenate them into the SQL string</div>
            <p class="sub" style="margin:12px 0 0">This reuses the existing SQL-injection defences and read-only transaction boundary.</p>
          </div>
        </div>`;
    }
    document.getElementById('insight-body').innerHTML = body;
  }

  function render() {
    renderNav();
    const pages = {
      home: pageHome, venues: pageVenues, book: pageBook, mine: pageMine,
      waitlist: pageWaitlist, notifications: pageNotifications, insights: pageInsights,
    };
    document.getElementById('user-select').value = state.user;
    (pages[state.route] || pageHome)().catch((e) => {
      $view().innerHTML = head('Error', '') + `<div class="card">${empty(e.message)}</div>`;
    });
  }

  function onHashChange() {
    const route = (location.hash || '#/home').replace('#/', '');
    state.route = NAV.some(([k]) => k === route) ? route : 'home';
    render();
  }

  async function init() {
    renderUserSelect();
    window.addEventListener('hashchange', onHashChange);
    const ok = await checkHealth();
    if (ok) {
      await ensureVenues().catch(() => {});
      await refreshCounts();
    }
    onHashChange();
    if (!ok) toast('Backend is offline: start FastAPI and reload the page', 'err');
  }

  return {
    init, go, setUser, onBookVenue, onBookDate, onBookTime, submitBooking,
  };
})();

App.init();

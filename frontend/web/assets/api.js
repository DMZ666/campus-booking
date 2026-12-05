/* API wrapper. All requests use same-origin relative paths and are proxied by
   server.py to FastAPI(:8000). This avoids CORS issues without modifying the
   backend code written by the previous teammate. */
const API = (() => {
  const BASE = '';

  async function request(path, options = {}) {
    const config = { ...options };
    if (config.body && typeof config.body !== 'string') {
      config.headers = { 'Content-Type': 'application/json', ...(config.headers || {}) };
      config.body = JSON.stringify(config.body);
    }
    let res;
    try {
      res = await fetch(BASE + path, config);
    } catch (e) {
      var hint = location.protocol === 'file:'
        ? 'You opened index.html directly. Double-click start_demo.bat or run python server.py, then open the printed URL.'
        : 'Open the address printed by server.py (for example http://127.0.0.1:8081).';
      throw new Error('Cannot reach the API layer at ' + location.origin + '. ' + hint);
    }
    let data;
    try {
      data = await res.json();
    } catch (e) {
      throw new Error('This page (' + location.origin + ') is not the Part 5 server (HTTP ' + res.status + '). Open the address printed by server.py.');
    }
    if (!res.ok) {
      const err = new Error(data.message || data.detail || 'Request failed');
      err.code = data.code || ('HTTP_' + res.status);
      err.status = res.status;
      throw err;
    }
    return data;
  }

  return {
    health: () => request('/health'),
    venues: () => request('/api/venues'),
    slots: (params = {}) => {
      const q = new URLSearchParams();
      Object.entries(params).forEach(([k, v]) => {
        if (v !== undefined && v !== null && v !== '') q.set(k, String(v));
      });
      return request('/api/slots' + (q.toString() ? '?' + q : ''));
    },
    createBooking: (body) => request('/api/bookings', { method: 'POST', body }),
    cancelBooking: (id, userId) =>
      request(`/api/bookings/${id}/cancel`, { method: 'POST', body: { user_id: userId } }),
    myBookings: (userId) => request('/api/bookings/mine?user_id=' + encodeURIComponent(userId)),
    myWaitlist: (userId) => request('/api/bookings/waitlist?user_id=' + encodeURIComponent(userId)),
    notifications: (userId) => request('/api/notifications?user_id=' + encodeURIComponent(userId)),
  };
})();

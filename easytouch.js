// Minimal Micro-Air EasyTouch client for the battery page's furnace helper.
// Same protocol, saved thermostat (et_dev) and login (et_pw, et_email) as thermostat.html.
// It connects only for one read or change and then disconnects, because the thermostat accepts
// one Bluetooth connection at a time and the thermostat page needs to be able to connect too.
(function (global) {
  'use strict';
  const SERVICE = '000000ff-0000-1000-8000-00805f9b34fb';
  const CH_PASS = '0000dd01-0000-1000-8000-00805f9b34fb'; // write login password
  const CH_CMD = '0000ee01-0000-1000-8000-00805f9b34fb';  // write JSON command
  const CH_RET = '0000ff01-0000-1000-8000-00805f9b34fb';  // read JSON reply
  const ZONE = 0;
  const enc = new TextEncoder(), dec = new TextDecoder();
  const sleep = ms => new Promise(r => setTimeout(r, ms));
  const write = (ch, b) => ch.writeValueWithResponse ? ch.writeValueWithResponse(b) : ch.writeValue(b);
  const withTimeout = (p, ms, what) => Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error(what + ' timed out')), ms))]);
  const load = k => { try { return localStorage.getItem(k) || ''; } catch (e) { return ''; } };
  const store = (k, v) => { try { localStorage.setItem(k, v); } catch (e) {} };

  function parseStatus(text) {
    const s = JSON.parse(text);
    const z = s.Z_sts && (s.Z_sts[String(ZONE)] || s.Z_sts[Object.keys(s.Z_sts)[0]]);
    if (!z || z.length < 16) throw new Error('Unexpected thermostat status');
    return { autoHeat: z[0], autoCool: z[1], cool: z[2], heat: z[3], dry: z[4], mode: z[10], inside: z[12], running: z[15] };
  }

  class Thermostat {
    constructor(log = () => {}) { this.log = log; this.q = Promise.resolve(); this.device = null; }
    static setUp() { return !!(load('et_pw') && load('et_dev')); }
    run(fn) { const p = this.q.then(fn, fn); this.q = p.catch(() => {}); return p; }
    // Find the saved thermostat without a tap. Returns false if this browser needs a tap first.
    async find() {
      if (this.device) return true;
      if (!navigator.bluetooth || !navigator.bluetooth.getDevices) return false;
      const id = load('et_dev');
      const all = await navigator.bluetooth.getDevices();
      this.device = all.find(x => x.id === id) || all.find(x => (x.name || '').replace(/\s/g, '').startsWith('EasyTouch')) || null;
      return !!this.device;
    }
    // From a tap: pick the thermostat in the browser's list (kept for this visit).
    async pick() {
      this.device = await navigator.bluetooth.requestDevice({ filters: [{ namePrefix: 'Easy Touch' }, { namePrefix: 'EasyTouch' }], optionalServices: [SERVICE] });
      store('et_dev', this.device.id);
    }
    async session(fn) {
      if (!(await this.find())) throw new Error('needs-tap');
      const server = await withTimeout(this.device.gatt.connect(), 10000, 'Thermostat connect');
      try {
        const svc = await withTimeout(server.getPrimaryService(SERVICE), 8000, 'Thermostat service');
        const ch = { pass: await svc.getCharacteristic(CH_PASS), cmd: await svc.getCharacteristic(CH_CMD), ret: await svc.getCharacteristic(CH_RET) };
        await write(ch.pass, enc.encode(load('et_pw')));
        return await fn(ch);
      } finally {
        try { this.device.gatt.disconnect(); } catch (e) {}
      }
    }
    async readWith(ch) {
      const email = load('et_email');
      await write(ch.cmd, enc.encode(JSON.stringify({ Type: 'Get Status', Zone: ZONE, ...(email ? { EM: email } : {}), TM: Math.floor(Date.now() / 1000) })));
      await sleep(250);
      const s = parseStatus(dec.decode(await withTimeout(ch.ret.readValue(), 8000, 'Thermostat status')));
      s.at = Date.now();
      store('et_last', JSON.stringify(s)); // keeps the home page and thermostat page current
      return s;
    }
    status() { return this.run(() => this.session(ch => this.readWith(ch))); }
    // Set the heat setpoint, then read back what the thermostat kept.
    setHeat(temp) {
      return this.run(() => this.session(async ch => {
        this.log('Thermostat → heat to ' + temp + '°F');
        await write(ch.cmd, enc.encode(JSON.stringify({ Type: 'Change', Changes: { zone: ZONE, power: 1, heat_sp: temp } })));
        await sleep(500);
        return this.readWith(ch);
      }));
    }
  }

  // Stand-in thermostat for the battery page's demo mode.
  class DemoThermostat {
    constructor() { this.s = { heat: 66, mode: 4, inside: 64, running: 5 }; }
    static setUp() { return true; }
    async find() { return true; }
    async status() { return { ...this.s, at: Date.now() }; }
    async setHeat(t) { await sleep(300); this.s.heat = Math.max(40, t); return this.status(); }
  }

  global.EasyTouch = { Thermostat, DemoThermostat, parseStatus };
  if (typeof module !== 'undefined') module.exports = global.EasyTouch;
})(typeof window !== 'undefined' ? window : globalThis);

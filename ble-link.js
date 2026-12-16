// Shared Bluetooth connection helpers for the battery and thermostat pages.
// Goals: connect fast when the device is right there, recover cleanly from a hung or dead link
// (common on iPhone after switching apps), and retry on a quick schedule instead of giving up.
(function (g) {
  'use strict';
  const withTimeout = (p, ms, what) => Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error(what + ' timed out')), ms))]);

  // Drop the link so the next attempt starts clean. A connect that hung, or a link iOS killed while
  // the app was in the background, can otherwise still look "connected" and swallow every request.
  function reset(device) { try { device && device.gatt && device.gatt.disconnect(); } catch (e) {} }

  // Connect straight away. If the device doesn't answer and the browser can listen for it, wait
  // until it advertises (it may have just come into range) and try once more.
  async function connectGatt(device, { timeout = 10000, waitMs = 10000, log = () => {} } = {}) {
    try { return await withTimeout(device.gatt.connect(), timeout, 'Bluetooth connect'); }
    catch (e) {
      reset(device);
      if (typeof device.watchAdvertisements !== 'function') throw e;
      log('Not answering yet; waiting for it to advertise');
      const ac = new AbortController();
      try {
        await withTimeout(new Promise(res => {
          device.addEventListener('advertisementreceived', res, { once: true, signal: ac.signal });
          device.watchAdvertisements({ signal: ac.signal }).catch(() => {});
        }), waitMs, 'Waiting for the device');
      } catch (w) { throw e; } finally { ac.abort(); }
      try { return await withTimeout(device.gatt.connect(), timeout, 'Bluetooth connect'); }
      catch (e2) { reset(device); throw e2; }
    }
  }

  // Retry schedule after failures: 3 s, 10 s, 20 s, then every 30 s.
  const backoff = fails => [3000, 10000, 20000][fails] ?? 30000;

  // What this browser can do, for the Diagnostics log.
  function support() {
    const bt = navigator.bluetooth;
    const s = {
      bluetooth: !!bt,
      getDevices: !!(bt && bt.getDevices),
      watch: !!(g.BluetoothDevice && 'watchAdvertisements' in g.BluetoothDevice.prototype),
    };
    s.text = `Browser: Web Bluetooth ${s.bluetooth ? 'yes' : 'no'}, remembers devices (getDevices) ${s.getDevices ? 'yes' : 'no'}, watchAdvertisements ${s.watch ? 'yes' : 'not global'}`;
    return s;
  }

  // Run fn when the person comes back to the page: tab shown again, or restored from the back/forward cache.
  function onReturn(fn) {
    document.addEventListener('visibilitychange', () => { if (!document.hidden) fn(); });
    g.addEventListener('pageshow', e => { if (e.persisted) fn(); });
  }

  // A reading older than this when coming back means the link is probably dead; start fresh.
  const STALE_MS = 30e3;

  g.BleLink = { withTimeout, reset, connectGatt, backoff, support, onReturn, STALE_MS };
})(window);

import { getNavStateIfFresh } from './nav-state.js';

const NUS_SERVICE = '6e400001-b5a3-f393-e0a9-e50e24dcca9e';
// NUS: TX (0x6e400002) = WriteReq (phone writes to display)
//      RX (0x6e400003) = Notify (display notifies phone)
// BTSNOOP confirms EKD01 firmware REVERSES standard NUS roles.
const NUS_TX = '6e400002-b5a3-f393-e0a9-e50e24dcca9e';
const NUS_RX = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';
const DEVICE_PREFIX = 'EKD01';

function bleLog(type, msg, data) {
  const entry = { t: Date.now(), type, msg, hex: '' };
  if (data) {
    const bytes = data.buffer ? new Uint8Array(data.buffer) : new Uint8Array(data);
    entry.hex = Array.from(bytes).map(b => b.toString(16).padStart(2, '0')).join(' ');
  }
  if (typeof window !== 'undefined') {
    (window.__ekdnavLogs ||= []).push(entry);
    if (window.__ekdnavLogs.length > 500) window.__ekdnavLogs.shift();
  }
}

export const ConnectionStatus = {
  DISCONNECTED: 'disconnected',
  CONNECTING: 'connecting',
  CONNECTED: 'connected',
  RECONNECTING: 'reconnecting',
};

export class BluetoothManager extends EventTarget {
  constructor() {
    super();
    this.device = null;
    this.server = null;
    this.service = null;
    this.txChar = null;
    this.rxChar = null;
    this.writeQueue = Promise.resolve();
    this._connected = false;
    this.listeners = {};
    this.reconnectAttempts = 0;
    this.reconnectTimer = null;
    this._heartbeatTimer = null;
    this._disconnectHandler = null;
    this._manualDisconnect = false;
    this._reconnecting = false;
    this._rxHandler = null;
    this.protocol = null;
    this._status = ConnectionStatus.DISCONNECTED;

    if (typeof window !== 'undefined' && window.__MOCK_BLUETOOTH__) {
      const listeners = {};
      this.device = {
        name: 'EKD01-TEST',
        addEventListener: (event, fn) => {
          (listeners[event] ||= []).push(fn);
        },
        removeEventListener: (event, fn) => {
          const arr = listeners[event];
          if (arr) {
            const i = arr.indexOf(fn);
            if (i !== -1) arr.splice(i, 1);
          }
        },
        gatt: {
          connected: true,
          connect: async () => ({
            getPrimaryService: async () => ({
              getCharacteristic: async () => ({
                writeValueWithResponse: async () => {},
                startNotifications: async () => {},
                addEventListener: () => {},
              }),
            }),
          }),
          disconnect: () => {
            (listeners['gattserverdisconnected'] || []).forEach(fn => fn());
          },
        },
      };
    }
  }

  get connected() {
    const mock = typeof window !== 'undefined' && window.__MOCK_BLUETOOTH__;
    return mock || this._connected;
  }
  set connected(v) { this._connected = v; }

  get status() { return this._status; }

  _setStatus(status) {
    if (this._status === status) return;
    this._status = status;
    this.dispatchEvent(new CustomEvent('statuschange', { detail: { status } }));
  }

  on(event, fn) { (this.listeners[event] ||= []).push(fn); }
  off(event, fn) { const arr = this.listeners[event]; if (arr) { const i = arr.indexOf(fn); if (i !== -1) arr.splice(i, 1); } }
  emit(event, ...args) { (this.listeners[event] || []).forEach(fn => { try { fn(...args); } catch (e) { bleLog('error', `listener error: ${e.message}`); } }); }

  _buildMockAck(cmd, param) {
    const buf = new Uint8Array(10);
    buf[0] = 0x55; buf[1] = 0xAA; buf[2] = 0x01;
    buf[3] = cmd; buf[4] = 0x11; buf[5] = 0x04; buf[6] = param;
    buf[7] = 0x00;
    let sum = 0; for (let i = 0; i < 8; i++) sum += buf[i];
    buf[8] = (0xFE - (sum & 0xFF)) & 0xFF;
    buf[9] = ((0x100 - ((sum >> 8) & 0xFF)) & 0xFF);
    return buf;
  }

  _buildMockResponse(cmd, param, expectedSize) {
    const total = 9 + expectedSize;
    const buf = new Uint8Array(total);
    buf[0] = 0x55; buf[1] = 0xAA; buf[2] = expectedSize;
    buf[3] = cmd; buf[4] = 0x11; buf[5] = 0x04; buf[6] = param;
    for (let i = 0; i < expectedSize; i++) buf[7 + i] = i;
    let sum = 0; for (let i = 0; i < 7 + expectedSize; i++) sum += buf[i];
    buf[7 + expectedSize] = (0xFE - (sum & 0xFF)) & 0xFF;
    buf[8 + expectedSize] = ((0x100 - ((sum >> 8) & 0xFF)) & 0xFF);
    return buf;
  }

  async requestDevice() {
    if (!navigator.bluetooth) throw new Error('Web Bluetooth not available');
    this.device = await navigator.bluetooth.requestDevice({
      filters: [{ namePrefix: DEVICE_PREFIX }],
      optionalServices: [NUS_SERVICE],
    });
    return this.device;
  }

  async connect() {
    bleLog('info', 'Connecting...');
    this._setStatus(ConnectionStatus.CONNECTING);
    if (!this.device) throw new Error('No device selected');
    this.server = await this.device.gatt.connect();
    bleLog('info', 'GATT connected, getting services...');
    this.service = await this.server.getPrimaryService(NUS_SERVICE);
    // BTSNOOP confirms this display has NON-STANDARD NUS:
    // TX (0x6e400002) = WriteReq (phone writes to display)
    // RX (0x6e400003) = Notify (display sends to phone)
    // Standard NUS swaps these, but the EKD01 firmware reverses them.
    this.txChar = await this.service.getCharacteristic(NUS_TX);
    this.rxChar = await this.service.getCharacteristic(NUS_RX);

    bleLog('info', 'TX char properties: write=' + this.txChar.properties?.write + ', writeWithoutResponse=' + this.txChar.properties?.writeWithoutResponse);

    // Subscribe to RX notifications (display → phone)
    try {
      await this.rxChar.startNotifications();
      if (this._rxHandler) {
        this.rxChar.removeEventListener('characteristicvaluechanged', this._rxHandler);
      }
      this._rxHandler = (e) => {
        const val = e.target.value;
        const bytes = new Uint8Array(val.buffer);
        bleLog('rx', 'Received from display', bytes);
        this.emit('display-data', bytes);
      };
      this.rxChar.addEventListener('characteristicvaluechanged', this._rxHandler);
      bleLog('info', 'Subscribed to RX notifications');
    } catch (err) {
      bleLog('error', 'Could not subscribe to RX: ' + err.message);
      this.connected = false;
      throw err;
    }


    this.stopReconnectBackoff();
    bleLog('info', 'Connected to ' + (this.device.name || 'unknown'));

    localStorage.setItem('ekdnav_device_name', this.device.name || '');
    if (this.device.id) localStorage.setItem('ekdnav_device_id', this.device.id);

    if (this._disconnectHandler) {
      this.device.removeEventListener('gattserverdisconnected', this._disconnectHandler);
    }
    this._disconnectHandler = () => {
      this.connected = false;
      this._setStatus(ConnectionStatus.DISCONNECTED);
      bleLog('warn', 'Disconnected');
      this.emit('disconnected');
      this.stopHeartbeat();
      if (this._manualDisconnect) {
        this._manualDisconnect = false;
        return;
      }
      this.startReconnectBackoff();
    };
    this.device.addEventListener('gattserverdisconnected', this._disconnectHandler);

    // Small delay to let display initialize before first write
    await new Promise(r => setTimeout(r, 500));

    this.connected = true;
    this.reconnectAttempts = 0;
    this._setStatus(ConnectionStatus.CONNECTED);
    this.emit('connected');

    const lastState = getNavStateIfFresh();
    if (lastState && this.protocol) {
      const frame = this.protocol.encodeNav(
        lastState.currentDist, lastState.currentManeuver,
        lastState.nextDist, lastState.nextManeuver,
        0, 0,
        lastState.totalDist,
      );
      this.write(frame).catch(e => { (window.__ekdnavLogs ||= []).push({ t: Date.now(), type: 'error', msg: e?.message || 'Unknown error' }); });
    }

    return this;
  }

  async reconnect(name) {
    this._setStatus(ConnectionStatus.RECONNECTING);
    if (!navigator.bluetooth.getDevices) throw new Error('Reconnect not supported');
    const devices = await navigator.bluetooth.getDevices();
    const storedId = localStorage.getItem('ekdnav_device_id');
    const dev = storedId
      ? devices.find(d => d.id === storedId)
      : devices.find(d => d.name && d.name.startsWith(DEVICE_PREFIX));
    if (!dev) {
      this.dispatchEvent(new CustomEvent('reconnect-needs-gesture'));
      throw new Error('No previously paired device found');
    }
    this.device = dev;
    return this.connect();
  }

  startReconnectBackoff() {
    this._setStatus(ConnectionStatus.RECONNECTING);
    this.stopReconnectBackoff();
    this.reconnectAttempts++;
    if (this.reconnectAttempts > 5) return;
    const delay = Math.min(Math.pow(2, this.reconnectAttempts - 1) * 1000, 30000);
    this.reconnectTimer = setTimeout(async () => {
      const inMock = typeof window !== 'undefined' && window.__MOCK_BLUETOOTH__;
      if (inMock) return;
      if (this._reconnecting) return;
      this._reconnecting = true;
      try {
        await this.reconnect();
      } catch {
        this.startReconnectBackoff();
      } finally {
        this._reconnecting = false;
      }
    }, delay);
  }

  stopReconnectBackoff() {
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
  }

  startHeartbeat(intervalMs) {
    this.stopHeartbeat();
    if (!this.connected && !(typeof window !== 'undefined' && window.__MOCK_BLUETOOTH__)) return;
    this._heartbeatTimer = setInterval(() => {
      if (!this.protocol) return;
      const frame = this.protocol.encodeSettingsRead(0xA5, 0xA4, 1);
      this.write(frame).catch(e => { (window.__ekdnavLogs ||= []).push({ t: Date.now(), type: 'error', msg: e?.message || 'Unknown error' }); });
    }, intervalMs);
  }

  stopHeartbeat() {
    if (this._heartbeatTimer) {
      clearInterval(this._heartbeatTimer);
      this._heartbeatTimer = null;
    }
  }

  async write(data) {
    if (typeof window !== 'undefined' && window.__MOCK_BLUETOOTH__) {
      const copy = new Uint8Array(data.byteLength);
      copy.set(new Uint8Array(data.buffer || data));
      (window.__bluetoothWrites ||= []).push(copy);
      bleLog('mock-write', 'Frame queued (mock)', data);
      // Auto-respond with mock display response for init sequence testing
      if (data.length >= 7 && data[0] === 0x55 && data[1] === 0xAA) {
        const cmd = data[4];
        const sub = data[5];
        const param = data[6];
        const resp = sub === 0x01
          ? this._buildMockResponse(cmd, param, data[7] || 1)
          : this._buildMockAck(cmd, param);
        if (resp) setTimeout(() => this.emit('display-data', resp), 10);
      }
      return;
    }
    if (!this.txChar) return Promise.reject(new Error('Not connected'));
    if (this._status !== ConnectionStatus.CONNECTED) return Promise.resolve({ ok: false, reason: 'disconnected' });
    bleLog('write', 'Writing frame', data);
    const writeResult = this.writeQueue.then(async () => {
      try {
        await this.txChar.writeValueWithResponse(data);
        bleLog('ack', 'Frame written OK', data);
        return { ok: true };
      } catch (err) {
        bleLog('error', `Write failed: ${err.message}`, data);
        this._setStatus(ConnectionStatus.DISCONNECTED);
        return { ok: false, reason: err.message };
      }
    });
    this.writeQueue = writeResult.catch(e => { (window.__ekdnavLogs ||= []).push({ t: Date.now(), type: 'error', msg: e?.message || 'Unknown error' }); });
    return writeResult;
  }

  waitForAck(cmd, param, timeout = 2000) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.off('display-data', handler);
        reject(new Error(`ACK timeout for cmd=0x${cmd.toString(16)} param=0x${param.toString(16)}`));
      }, timeout);
      const handler = (bytes) => {
        if (bytes.length < 7 || bytes[0] !== 0x55 || bytes[1] !== 0xAA) return;
        const rCmd = bytes[4];
        const rSub = bytes[5];
        const rParam = bytes[6];
        if (rCmd !== cmd && rCmd !== 0x11) return;
        if (rParam !== param) return;
        if (rSub !== 0x04 && rSub !== 0x05) return;
        clearTimeout(timer);
        this.off('display-data', handler);
        resolve(bytes.slice(7, 7 + bytes[2]));
      };
      this.on('display-data', handler);
    });
  }

  async writeWithAck(frame, cmd, param, timeout = 2000) {
    await this.write(frame);
    return this.waitForAck(cmd, param, timeout);
  }

  async disconnect() {
    bleLog('info', 'Disconnecting...');
    this._manualDisconnect = true;
    this._setStatus(ConnectionStatus.DISCONNECTED);
    this.stopHeartbeat();
    this.stopReconnectBackoff();
    if (this.device && this.device.gatt.connected) {
      this.device.gatt.disconnect();
    }
    this.connected = false;
    this.device = null;
    this.server = null;
    this.service = null;
    this.txChar = null;
    this.rxChar = null;
    bleLog('info', 'Disconnected');
  }
}

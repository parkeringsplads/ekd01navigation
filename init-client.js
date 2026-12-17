// AES-128 key for bike display handshake (ECB mode).
// This is a hardware protocol key, not a security boundary.
// Key is embedded in every EKD01 display at manufacture.
// NOTE: AES-ECB is deterministic (same input = same output).
// This is acceptable for hardware handshake but not for user data.
// If the display firmware is updated to support it, switch to AES-GCM.
const AES_KEY = new Uint8Array([50, 67, 84, 68, 85, 52, 48, 113, 78, 121, 67, 103, 84, 106, 98, 49]);

const AES_SBOX = [0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16];

function aesKeyExpansion(key) {
  const rcon = [0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0x1b,0x36];
  const w = new Uint8Array(176);
  for (let i = 0; i < 16; i++) w[i] = key[i];
  for (let i = 4; i < 44; i++) {
    let temp = [w[(i-1)*4], w[(i-1)*4+1], w[(i-1)*4+2], w[(i-1)*4+3]];
    if (i % 4 === 0) {
      const t = temp[0];
      temp[0] = AES_SBOX[temp[1]] ^ rcon[i/4-1];
      temp[1] = AES_SBOX[temp[2]];
      temp[2] = AES_SBOX[temp[3]];
      temp[3] = AES_SBOX[t];
    }
    for (let j = 0; j < 4; j++) w[i*4+j] = w[(i-4)*4+j] ^ temp[j];
  }
  return w;
}
function aesAddRoundKey(state, w, r) { for (let i = 0; i < 16; i++) state[i] ^= w[r*16+i]; }
function aesSubBytes(state) { for (let i = 0; i < 16; i++) state[i] = AES_SBOX[state[i]]; }
function aesShiftRows(state) {
  const t = state[1]; state[1]=state[5];state[5]=state[9];state[9]=state[13];state[13]=t;
  const t2 = [state[2],state[6],state[10],state[14]]; state[2]=state[10];state[6]=state[14];state[10]=t2[0];state[14]=t2[1];
  const t3 = state[15]; state[15]=state[11];state[11]=state[7];state[7]=state[3];state[3]=t3;
}
function aesMixColumns(state) {
  for (let c = 0; c < 4; c++) {
    const i = c*4; const a = [state[i],state[i+1],state[i+2],state[i+3]];
    state[i] = gf2(a[0],2)^gf2(a[1],3)^a[2]^a[3];
    state[i+1] = a[0]^gf2(a[1],2)^gf2(a[2],3)^a[3];
    state[i+2] = a[0]^a[1]^gf2(a[2],2)^gf2(a[3],3);
    state[i+3] = gf2(a[0],3)^a[1]^a[2]^gf2(a[3],2);
  }
}
function gf2(a, b) {
  let r = 0;
  for (let i = 0; i < 8; i++) { if (b & 1) r ^= a; const h = a & 0x80; a = (a << 1) & 0xFF; if (h) a ^= 0x1b; b >>= 1; }
  return r;
}
function aesEncryptBlock(plaintext, key) {
  const w = aesKeyExpansion(key);
  const state = new Uint8Array(plaintext);
  aesAddRoundKey(state, w, 0);
  for (let round = 1; round < 10; round++) { aesSubBytes(state); aesShiftRows(state); aesMixColumns(state); aesAddRoundKey(state, w, round); }
  aesSubBytes(state); aesShiftRows(state); aesAddRoundKey(state, w, 10);
  return state;
}

async function aesEncrypt(plaintext) {
  const result = new Uint8Array(plaintext.length);
  for (let i = 0; i < plaintext.length; i += 16) {
    const block = aesEncryptBlock(plaintext.slice(i, i+16), AES_KEY);
    result.set(block, i);
  }
  return result;
}

export class InitClient extends EventTarget {
  constructor(bluetooth, protocol) {
    super();
    this.bluetooth = bluetooth;
    this.protocol = protocol;
    this._pending = null;
    this._seqCounter = 0;
    this.info = {};
    this._initialized = false;
    this._handleDisplayData = (bytes) => this._onDisplayData(bytes);
  }

  on(event, fn) { this.addEventListener(event, fn); }

  _emit(event, ...args) { this.dispatchEvent(new CustomEvent(event, { detail: args.length === 1 ? args[0] : args })); }

  get initialized() { return this._initialized; }

  STEPS = [
    { name: 'read-system', cmd: 0x10, sub: 0x01, param: 0x00, payload: [0x04], process: (r, info) => { info.challenge = r; } },
    { name: 'read-device-name', cmd: 0xA5, sub: 0x01, param: 0x88, payload: [0x18], essential: false, process: (r, info) => { info.deviceName = this._decodeString(r); } },
    { name: 'read-model-name', cmd: 0xA5, sub: 0x01, param: 0x18, payload: [0x18], essential: false, process: (r, info) => { info.modelName = this._decodeString(r); } },
    { name: 'read-nav-status', cmd: 0xF1, sub: 0x01, param: 0x01, payload: [0x1A], essential: false, process: (r, info) => { info.navStatus = r; } },
    { name: 'sync-time', cmd: 0x10, sub: 0x02, param: 0x3E, payload: 'timestamp', essential: false, process: () => {} },
    { name: 'sys-write-42', cmd: 0x10, sub: 0x02, param: 0x42, payload: [0xA0, 0x8C, 0x00, 0x00], essential: false, process: () => {} },
    { name: 'sys-write-46', cmd: 0x10, sub: 0x02, param: 0x46, payload: [0xAA, 0x6A, 0x24, 0x6A], essential: false, process: () => {} },
    { name: 'read-assist-level', cmd: 0xA5, sub: 0x01, param: 0xA4, payload: [0x02], essential: false, process: (r, info) => { info.assistLevel = r[0]; } },
    { name: 'read-light-status', cmd: 0xA5, sub: 0x01, param: 0xE0, payload: [0x01], essential: false, process: (r, info) => { info.lightOn = r[0] === 1; } },
    { name: 'read-model-repeat1', cmd: 0xA5, sub: 0x01, param: 0x18, payload: [0x18], essential: false, process: () => {} },
    { name: 'read-model-repeat2', cmd: 0xA5, sub: 0x01, param: 0x18, payload: [0x18], essential: false, process: () => {} },
    { name: 'read-battery', cmd: 0xA6, sub: 0x01, param: 0x1C, payload: [0x18], essential: false, process: (r, info) => { info.batteryInfo = r; } },
    { name: 'read-light-repeat', cmd: 0xA5, sub: 0x01, param: 0xE0, payload: [0x01], essential: false, process: () => {} },
    { name: 'read-model-repeat3', cmd: 0xA5, sub: 0x01, param: 0x18, payload: [0x18], essential: false, process: () => {} },
    { name: 'read-model-repeat4', cmd: 0xA5, sub: 0x01, param: 0x18, payload: [0x18], essential: false, process: () => {} },
  ];

  _decodeString(bytes) {
    let s = '';
    for (const b of bytes) {
      if (b === 0) break;
      s += String.fromCharCode(b);
    }
    return s;
  }

  _matchResponse(responseBytes, step) {
    if (responseBytes.length < 7) return null;
    if (responseBytes[0] !== 0x55 || responseBytes[1] !== 0xAA) return null;
    const rCmd = responseBytes[3];
    const rSub = responseBytes[5];
    const rParam = responseBytes[6];
    if (rCmd !== step.cmd) return null;
    if (rParam !== step.param) return null;
    if (rSub !== step.sub && rSub !== 0x04) return null;
    return responseBytes.slice(7, 7 + responseBytes[2]);
  }

  async _runStep(step) {
    let payload = step.payload;
    if (payload === 'timestamp') {
      const now = Math.floor(Date.now() / 1000);
      payload = [now & 0xFF, (now >> 8) & 0xFF, (now >> 16) & 0xFF, (now >> 24) & 0xFF];
    }
    const frame = this.protocol.frame(step.cmd, step.sub, step.param, payload);
    await this._sendAndWait(frame, step);
  }

  async initialize() {
    if (typeof crypto === 'undefined' || !crypto.subtle) {
      throw new Error('Web Crypto API not available');
    }

    this._initialized = false;
    this.info = {};
    this._challenge = null;
    this.bluetooth.on('display-data', this._handleDisplayData);

    // Step 1: Read system to get 4-byte challenge (same as STEPS[0], done here before AES handshake)
    this._log('info', 'Reading challenge...');
    const readStep = { name: 'read-challenge', cmd: 0x10, sub: 0x01, param: 0x00, payload: [0x04] };
    const challengeResp = await this._sendAndWait(this.protocol.frame(0x10, 0x01, 0x00, [0x04]), readStep);
    this._challenge = challengeResp;
    this._log('info', `Challenge: ${Array.from(challengeResp).map(b => b.toString(16).padStart(2,'0')).join(' ')}`);

    // Step 2: AES-ECB encrypt challenge → handshake payload
    this._log('info', 'Computing handshake...');
    const plaintext = new Uint8Array(16);
    plaintext.set(challengeResp.slice(0, 4));
    const ciphertext = await aesEncrypt(plaintext);
    this._log('info', `Handshake: ${Array.from(ciphertext).map(b => b.toString(16).padStart(2,'0')).join(' ')}`);

    // Step 3: Send handshake
    const hsStep = { name: 'handshake', cmd: 0x10, sub: 0x20, param: 0x00 };
    const hsFrame = this.protocol.frame(0x10, 0x20, 0x00, ciphertext);
    const hsResp = await this._sendAndWait(hsFrame, hsStep);
    const hsOk = hsResp && hsResp[0] === 0;
    if (!hsOk) {
      throw new Error(`Handshake rejected (code=${hsResp ? hsResp[0] : 'no response'})`);
    }
    this._log('info', 'Handshake accepted!');

    // Step 4: Informational read steps (non-fatal, skip STEPS[0] which was already done above)
    for (let i = 1; i < this.STEPS.length; i++) {
      const step = this.STEPS[i];
      try {
        await this._runStep(step);
      } catch (err) {
        if (step.essential !== false) throw err;
        this._log('warn', `Skipped ${step.name}: ${err.message}`);
      }
    }

    this.bluetooth.off('display-data', this._handleDisplayData);
    this._initialized = true;
    this._emit('initialized', this.info);
    return this.info;
  }

  _log(type, msg, data) {
    if (typeof window === 'undefined') return;
    (window.__ekdnavLogs ||= []).push({ t: Date.now(), type, msg, hex: data ? Array.from(new Uint8Array(data)).map(b => b.toString(16).padStart(2, '0')).join(' ') : '' });
    if (window.__ekdnavLogs.length > 500) window.__ekdnavLogs.shift();
  }

  async _sendAndWait(frame, step) {
    for (let attempt = 0; attempt < 2; attempt++) {
      try {
        const payload = await new Promise((resolve, reject) => {
          const timer = setTimeout(() => {
            this._pending = null;
            reject(new Error(`Timeout: ${step.name}`));
          }, 2000);
          const seq = ++this._seqCounter;
          this._pending = { resolve, reject, timer, step, seq };
          this.bluetooth.write(frame).catch(err => {
            clearTimeout(timer);
            this._pending = null;
            reject(err);
          });
        });
        if (step.process && payload && payload.length > 0) {
          step.process(payload, this.info);
        }
        return payload;
      } catch (err) {
        this._log('error', `init step ${step.name} failed: ${err.message}`);
        if (attempt === 1) throw err;
      }
    }
  }

  _onDisplayData(bytes) {
    if (!this._pending) return;
    const payload = this._matchResponse(bytes, this._pending.step);
    if (payload !== null) {
      if (this._pending.seq !== this._seqCounter) {
        this._pending = null;
        return;
      }
      clearTimeout(this._pending.timer);
      const resolve = this._pending.resolve;
      this._pending = null;
      resolve(payload);
    }
  }
}

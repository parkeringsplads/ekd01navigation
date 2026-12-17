export class PairingManager extends EventTarget {
  constructor(bluetooth) {
    super();
    this.bluetooth = bluetooth;
    this.video = null;
    this.canvas = null;
    this.ctx = null;
    this.stream = null;
    this.scanTimer = null;
    this._decodedMac = null;
  }

  on(event, fn) { this.addEventListener(event, fn); }
  emit(event, ...args) { this.dispatchEvent(new CustomEvent(event, { detail: args.length === 1 ? args[0] : args })); }

  async start() {
    this.stopCamera();
    this.video = document.getElementById('qr-video');
    this.canvas = document.getElementById('qr-canvas');
    this.ctx = this.canvas.getContext('2d');
    this._decodedMac = null;

    // Reset QR result display
    document.getElementById('qr-result').classList.add('hidden');
    document.getElementById('qr-status').classList.remove('hidden');
    document.getElementById('qr-status').textContent = 'Align QR code within frame';

    // Show retry button (hidden until first failure)
    document.getElementById('btn-retry-camera').classList.add('hidden');

    this.bindManualInput();

    if (!navigator.mediaDevices?.getUserMedia || window.__SKIP_CAMERA__) {
      this.showManualFallback('Camera not available. Enter MAC manually.');
      return;
    }

    await this.startCamera();
  }

  async startCamera() {
    document.getElementById('qr-status').textContent = 'Requesting camera permission...';

    try {
      this.stream = await navigator.mediaDevices.getUserMedia({
        video: { facingMode: 'environment' },
      });
      this.video.srcObject = this.stream;
      await this.video.play();
      document.getElementById('qr-status').textContent = 'Align QR code within frame';
      this.startScanLoop();
    } catch (err) {
      document.getElementById('qr-status').textContent =
        err.name === 'NotAllowedError'
          ? 'Camera permission denied. Grant access in your browser settings and try again.'
          : `Camera error: ${err.message}`;
      document.getElementById('manual-mac-input').classList.remove('hidden');
      document.getElementById('btn-retry-camera').classList.remove('hidden');
    }
  }

  showManualFallback(msg) {
    document.getElementById('qr-status').textContent = msg;
    document.getElementById('manual-mac-input').classList.remove('hidden');
  }

  bindManualInput() {
    if (this._listenersBound) return;
    this._listenersBound = true;
    document.getElementById('btn-manual-mac').addEventListener('click', () => {
      document.getElementById('manual-mac-input').classList.remove('hidden');
    });

    document.getElementById('btn-mac-connect').addEventListener('click', () => this.connectWithMac());
    document.getElementById('btn-qr-connect').addEventListener('click', () => {
      if (this._decodedMac) this.startPickerFlow(this._decodedMac);
    });
    document.getElementById('mac-input').addEventListener('keydown', (e) => {
      if (e.key === 'Enter') this.connectWithMac();
    });

    document.getElementById('btn-retry-camera').addEventListener('click', () => {
      document.getElementById('btn-retry-camera').classList.add('hidden');
      document.getElementById('manual-mac-input').classList.add('hidden');
      this.startCamera();
    });
  }

  startScanLoop() {
    const scan = async () => {
      if (!this.video || !this.ctx || !this.video.videoWidth) {
        this.scanTimer = setTimeout(scan, 500);
        return;
      }
      this.canvas.width = this.video.videoWidth;
      this.canvas.height = this.video.videoHeight;
      this.ctx.drawImage(this.video, 0, 0);

      try {
        const imageData = this.ctx.getImageData(0, 0, this.canvas.width, this.canvas.height);
        const code = await this.decodeQR(imageData);
        if (code) {
          this._decodedMac = code;
          this.onQRScanned(code);
          // Stop camera stream but keep result visible
          if (this.stream) {
            this.stream.getTracks().forEach(t => t.stop());
            this.stream = null;
          }
          if (this.scanTimer) {
            clearTimeout(this.scanTimer);
            this.scanTimer = null;
          }
          return;
        }
      } catch(e) { (window.__ekdnavLogs ||= []).push({ t: Date.now(), type: 'error', msg: e?.message || 'Unknown error' }); }

      this.scanTimer = setTimeout(scan, 200);
    };
    this.scanTimer = setTimeout(scan, 200);
  }

  async decodeQR(imageData) {
    // jsQR is loaded dynamically if available, otherwise fallback
    if (typeof jsQR !== 'undefined') {
      const code = jsQR(imageData.data, imageData.width, imageData.height);
      if (code && /^([0-9A-Fa-f]{2}[:]){5}[0-9A-Fa-f]{2}$/i.test(code.data.trim())) {
        return code.data.trim().toUpperCase();
      }
    }
    return null;
  }

  onQRScanned(mac) {
    // Hide camera viewfinder, show connection confirmation
    document.getElementById('qr-viewfinder').classList.add('hidden');
    document.getElementById('qr-device-mac').textContent = `Found: ${mac}`;
    document.getElementById('btn-qr-connect').textContent = `Connect to ${mac}`;
    document.getElementById('qr-result').classList.remove('hidden');
    document.getElementById('qr-status').classList.add('hidden');
    if (navigator.vibrate) navigator.vibrate(50);
  }

  stopCamera() {
    if (this.video) {
      this.video.srcObject = null;
    }
    if (this.stream) {
      this.stream.getTracks().forEach(t => t.stop());
      this.stream = null;
    }
    if (this.scanTimer) {
      clearTimeout(this.scanTimer);
      this.scanTimer = null;
    }
  }

  stop() {
    this.stopCamera();
    this._decodedMac = null;
  }

  async startPickerFlow(mac) {
    document.getElementById('qr-status').textContent = mac ? `Connecting to ${mac}...` : 'Connecting...';
    try {
      const device = await this.bluetooth.requestDevice();
      await this.bluetooth.connect();
      this.emit('paired');
    } catch (err) {
      document.getElementById('qr-status').textContent = `Connection failed: ${err.message}`;
    }
  }

  async connectWithMac() {
    const mac = document.getElementById('mac-input').value.trim().toUpperCase();
    if (!/^([0-9A-F]{2}[:]){5}[0-9A-F]{2}$/.test(mac)) {
      document.getElementById('qr-status').textContent = 'Invalid MAC format (AA:BB:CC:DD:EE:FF)';
      return;
    }
    await this.startPickerFlow(mac);
  }
}

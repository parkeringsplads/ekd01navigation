export class Protocol {
  constructor() {
    this.seq = 0;
  }

  SYNC = [0x55, 0xAA];

  // BTSNOOP phone→display dual checksum
  // cs1 = (0xFE - (sum & 0xFF)) & 0xFF  — low byte
  // cs2 = (0x100 - ((sum >> 8) & 0xFF)) & 0xFF  — carry byte
  calcChecksums(bytes) {
    let sum = 0;
    for (const b of bytes) sum += b;
    const cs1 = (0xFE - (sum & 0xFF)) & 0xFF;
    const cs2 = ((0x100 - ((sum >> 8) & 0xFF)) & 0xFF);
    return [cs1, cs2];
  }

  // Wrap header+payload into phone→display frame with dual checksum
  // Format (from BTSNOOP): [0x55, 0xAA, len(payload), 0x11, target, sub, param, payload..., cs1, cs2]
  frame(target, sub, param, payload) {
    const p = payload || [];
    const hdr = [this.SYNC[0], this.SYNC[1], p.length, 0x11, target, sub, param];
    const pre = new Uint8Array([...hdr, ...p]);
    const [cs1, cs2] = this.calcChecksums(pre);
    const buf = new Uint8Array(pre.length + 2);
    buf.set(pre, 0);
    buf[pre.length] = cs1;
    buf[pre.length + 1] = cs2;
    return buf;
  }

  // Maneuver codes
  MANEUVER = {
    STRAIGHT: 1,
    LEFT: 2,
    RIGHT: 3,
    SLIGHT_LEFT: 4,
    SLIGHT_RIGHT: 5,
    SHARP_LEFT: 6,
    SHARP_RIGHT: 7,
    UTURN: 8,
    ARRIVE: 10,
  };

  // Map ORS maneuver type+modifier → display code
  orsToDisplay(type, modifier) {
    if (type === 'arrive') return this.MANEUVER.ARRIVE;
    if (type === 'continue' || type === 'depart') return this.MANEUVER.STRAIGHT;
    if (type === 'roundabout' || type === 'roundabout exit') return this.mapRoundabout(modifier);
    if (type === 'turn' || type === 'new name') {
      if (!modifier) return this.MANEUVER.STRAIGHT;
      switch (modifier) {
        case 'left': return this.MANEUVER.LEFT;
        case 'right': return this.MANEUVER.RIGHT;
        case 'slight left': return this.MANEUVER.SLIGHT_LEFT;
        case 'slight right': return this.MANEUVER.SLIGHT_RIGHT;
        case 'sharp left': return this.MANEUVER.SHARP_LEFT;
        case 'sharp right': return this.MANEUVER.SHARP_RIGHT;
        case 'uturn': return this.MANEUVER.UTURN;
        case 'straight': return this.MANEUVER.STRAIGHT;
        default: return this.MANEUVER.STRAIGHT;
      }
    }
    return this.MANEUVER.STRAIGHT;
  }

  mapRoundabout(modifier) {
    if (modifier === 'left') return this.MANEUVER.LEFT;
    if (modifier === 'right') return this.MANEUVER.RIGHT;
    return this.MANEUVER.STRAIGHT;
  }

  // Encode navigation frame — phone→display format from BTSNOOP
  // [0x55,0xAA,0x12, 0x11,0xF1,0x03,0x00, seq,0x02, curDist3,curMan, nextDist3,nextMan, nnextDist3,nnextMan, totalDist4, cs1, cs2]
  encodeNav(currentDist, currentManeuver, nextDist, nextManeuver, nnextDist, nnextManeuver, totalDist) {
    const payload = [
      this.seq++,        // sequence
      0x02,              // sub-cmd navigation data
      currentDist & 0xFF, (currentDist >> 8) & 0xFF, (currentDist >> 16) & 0xFF,
      currentManeuver,
      nextDist & 0xFF, (nextDist >> 8) & 0xFF, (nextDist >> 16) & 0xFF,
      nextManeuver,
      nnextDist & 0xFF, (nnextDist >> 8) & 0xFF, (nnextDist >> 16) & 0xFF,
      nnextManeuver,
      totalDist & 0xFF, (totalDist >> 8) & 0xFF, (totalDist >> 16) & 0xFF, (totalDist >> 24) & 0xFF,
    ];
    return this.frame(0xF1, 0x03, 0x00, payload);
  }

  // Encode nav stop command — phone→display format (BTSNOOP: 0xF1, 0x02, 0x02, [0x00])
  encodeNavStop() {
    return this.frame(0xF1, 0x02, 0x02, [0x00]);
  }

  // Encode settings write — phone→display format
  encodeSettingsWrite(target, offset, data) {
    const payload = Array.isArray(data) ? data :
                    (typeof data === 'number' ? [data] : Array.from(data));
    return this.frame(target, 0x02, offset, payload);
  }

  // Encode settings read — phone→display format
  encodeSettingsRead(target, offset, expectedSize) {
    return this.frame(target, 0x01, offset, [expectedSize]);
  }
}

// Last nav-frame state, used to replay the current instruction to the display
// right after a reconnect (PROTOCOL.md §8.6). The web app is navigation-agnostic,
// so any module that pushes nav data should record it here via setNavState().

const FRESHNESS_WINDOW_MS = 30_000;

let lastState = null;
let lastUpdate = 0;

export function setNavState(state) {
  lastState = state;
  lastUpdate = Date.now();
}

/** Returns the last recorded nav state if it is fresh enough to replay, else null. */
export function getNavStateIfFresh() {
  if (!lastState) return null;
  if (Date.now() - lastUpdate > FRESHNESS_WINDOW_MS) return null;
  return lastState;
}

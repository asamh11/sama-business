/**
 * Prevents a late initial getSession() snapshot from overwriting a newer Auth event.
 * The gate is scoped to one mounted auth effect and is not persistent state.
 */
export function createAuthSessionGate() {
  let active = true;
  let authEventReceived = false;

  return {
    registerAuthEvent(): boolean {
      if (!active) return false;
      authEventReceived = true;
      return true;
    },
    mayApplyInitialSession(): boolean {
      return active && !authEventReceived;
    },
    dispose(): void {
      active = false;
    },
  };
}

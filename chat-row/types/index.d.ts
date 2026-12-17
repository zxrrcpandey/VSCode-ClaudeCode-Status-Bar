export type Reading = {
  /** Tokens the next message re-sends; absent before the first response. */
  tokens?: number
  /** When the prompt cache runs out, in `$.clock.now()`'s milliseconds. */
  expiresAt?: number
  /** Percent used of the 5 hour and the weekly window. */
  fiveHour?: number
  week?: number
}

declare module 'claude-code' {
  interface PluginState {
    'pulse-chat-row': { reading: Shaped<Reading>; isHidden: boolean }
  }
}

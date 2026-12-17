import { atom, read, update } from 'claude-code'
import type { Register, SessionMeasureInput } from 'claude-code'

import type { Reading } from '../types'

// Past this size one reload is worth a word. The same point as Claude Pulse's
// claudePulse.awayWarnTokens.
const BIG = 200_000
// Minutes left on the cache when a big chat says so in colour.
const SOON = 15

const reading = atom({ plugin: 'pulse-chat-row', key: 'reading' } as const, {}, {
  shape: 'reading-1',
})
const isHidden = atom({ plugin: 'pulse-chat-row', key: 'isHidden' } as const, false)

type Figures = Pick<SessionMeasureInput, 'context' | 'rateLimits' | 'promptCache'>

const toReading = (u: Figures): Reading => {
  const used = (kind: string) =>
    u.rateLimits.find(one => one.kind === kind)?.percentUsed
  const all = {
    tokens: u.promptCache?.recacheTokens,
    expiresAt: u.promptCache?.expiresAt,
    fiveHour: used('five_hour'),
    week: used('seven_day'),
  }

  // A state value is JSON: a figure the engine does not have is left out.
  return Object.fromEntries(
    Object.entries(all).filter(([, v]) => v !== undefined),
  ) as Reading
}

const size = (n: number) =>
  n >= 999_500 ? `${(n / 1e6).toFixed(1)}M` : `${Math.round(n / 1000)}k`

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    const now = toReading(await $.session.usage())
    await update($, reading, () => now)
    // The minutes left go down with nothing else happening.
    $.clock.every(60_000, () => $.ui.invalidate('ui.render'))

    return started
  })

  on('session.measure', async ($, e, next) => {
    const now = toReading(e)
    await update($, reading, () => now)

    return next(e)
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    const r = await read($, reading)

    if (e.props.hasSurvey || r.tokens === undefined || (await read($, isHidden))) {
      return next(e)
    }

    const { Box, Button, Text } = $.ui.resolve(e)
    const left =
      r.expiresAt === undefined
        ? 0
        : Math.ceil((r.expiresAt - (await $.clock.now())) / 60_000)
    const isBig = r.tokens >= BIG
    const isSoon = isBig && left > 0 && left <= SOON && !e.props.isWorking
    const parts = [`${size(r.tokens)} tokens`]

    if (!e.props.isWorking) {
      parts.push(
        left > 0
          ? `cheap to continue for ${left} min`
          : 'gone cold: the next message reloads it',
      )
    }
    if (r.fiveHour !== undefined) parts.push(`5 h ${Math.round(r.fiveHour)}%`)
    if (r.week !== undefined) parts.push(`week ${Math.round(r.week)}%`)

    return (
      <Box gap="sm">
        <Text dimColor={!isSoon} color={isSoon ? 'warning' : undefined}>
          {parts.join(' · ')}
        </Text>
        {isBig && left > 0 && !e.props.isWorking && (
          <Button
            key="compact"
            label="Compact…"
            onPress={async () => {
              // A command counts only at the start of an empty box. `insert`,
              // not `replace`: where no box can be read the draft comes back
              // empty, and it is not this button's to throw away.
              const draft = await $.prompt.read()
              if (draft.text.trim() === '') {
                await $.prompt.fill({ text: '/compact ', mode: 'insert' })
              } else {
                $.ui.toast('Send or clear your draft first, then press Compact')
              }
            }}
          />
        )}
        <Button
          key="hide"
          label="Hide"
          onPress={() => update($, isHidden, () => true)}
        />
      </Box>
    )
  })
}

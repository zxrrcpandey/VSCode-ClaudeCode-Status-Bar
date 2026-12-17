import { expect, mock, test } from 'claude-code/testing'

const BAND = {
  plugin: 'pulse-chat-row',
  component: 'AbovePrompt',
  props: {
    hasSurvey: false,
    isCollapsed: false,
    isWorking: false,
    maxRows: 10,
    bodyColumns: 100,
    scroll: { offset: 0, bodyRows: 10 },
    view: {},
  },
} as const
const MIN = 60_000
const SURFACES = ['terminal', 'vscode'] as const

const figures = (tokens: number, expiresAt: number) => ({
  context: { windowTokens: 1_000_000 },
  rateLimits: [
    { kind: 'five_hour', percentUsed: 41.6 },
    { kind: 'seven_day', percentUsed: 12 },
  ],
  promptCache: { isWarm: true, ttl: '1h', expiresAt, recacheTokens: tokens },
  changed: ['promptCache'],
}) as const

test('a big chat counts down, offers to compact, then says it is cold', async ($, on) => {
  const clock = mock.clock(on)
  const filled: string[] = []
  let draft = ''
  on('session.measure', (_, e) => ({ changed: e.changed }))
  on('prompt.read', () => ({ value: { text: draft, cursor: draft.length } }) as never)
  on('prompt.fill', (_, e) => {
    filled.push(e.text)

    return { isFilled: true, text: e.text, cursor: e.text.length }
  })
  on('ui.toast', () => ({ value: undefined }) as never)
  await $.session.measure(figures(410_000, clock.now() + 12 * MIN) as never)

  for (const surface of SURFACES) {
    const ui = await $.ui.mount({ ...BAND, surface })
    expect((await ui.find({ type: 'Text', text: /tokens/ }))?.text).toBe(
      '410k tokens · cheap to continue for 12 min · 5 h 42% · week 12%',
    )
    draft = ''
    await ui.press({ key: 'compact' })
    draft = 'half a thought'
    await ui.press({ key: 'compact' })
    await ui.unmount()
  }
  expect(filled).toEqual(['/compact ', '/compact '])

  await clock.advance(13 * MIN)
  const ui = await $.ui.mount({ ...BAND, surface: 'vscode' })
  expect((await ui.find({ type: 'Text', text: /gone cold/ }))?.text).toBeDefined()
  expect(await ui.find({ key: 'compact' })).toBeUndefined()
  await ui.unmount()
})

test('a small chat gets no button, and Hide hides the row', async ($, on) => {
  const clock = mock.clock(on)
  on('session.measure', (_, e) => ({ changed: e.changed }))
  await $.session.measure(figures(60_000, clock.now() + 50 * MIN) as never)
  const ui = await $.ui.mount({ ...BAND, surface: 'vscode' })
  expect(await ui.find({ key: 'compact' })).toBeUndefined()
  await ui.press({ key: 'hide' })
  await ui.unmount()
  const again = await $.ui.mount({ ...BAND, surface: 'vscode' })
  expect(await again.find({ type: 'Text', text: /tokens/ })).toBeUndefined()
  await again.unmount()
})

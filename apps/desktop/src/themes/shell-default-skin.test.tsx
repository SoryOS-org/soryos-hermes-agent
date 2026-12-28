import { act, cleanup, render } from '@testing-library/react'
import { afterEach, beforeEach, expect, it } from 'vitest'

import { $shellChoice } from '@/store/shell-variant'

import { type ThemeContextValue, ThemeProvider, useTheme } from './context'

const SKIN_KEY = 'hermes-desktop-theme-v2'

let seen: ThemeContextValue | null = null

function Probe() {
  seen = useTheme()

  return null
}

const mount = () =>
  render(
    <ThemeProvider>
      <Probe />
    </ThemeProvider>
  )

beforeEach(() => {
  window.localStorage.clear()
  $shellChoice.set(null)
})

afterEach(() => {
  cleanup()
  $shellChoice.set(null)
  seen = null
})

it('keeps Portal as the redesign default without persisting a skin', () => {
  mount()
  expect(seen?.themeName).toBe('portal')
  expect(seen?.defaultThemeName).toBe('portal')
  expect(seen?.mode).toBe('system')

  act(() => $shellChoice.set(false))
  expect(seen?.themeName).toBe('soryos')
  expect(seen?.defaultThemeName).toBe('soryos')

  act(() => $shellChoice.set(true))
  expect(seen?.themeName).toBe('portal')
  expect(window.localStorage.getItem(SKIN_KEY)).toBeNull()
})

it('keeps an explicit pick in both shells', () => {
  mount()
  act(() => seen?.setTheme('everforest'))
  expect(seen?.themeName).toBe('everforest')

  act(() => $shellChoice.set(false))
  expect(seen?.themeName).toBe('everforest')
  expect(seen?.defaultThemeName).toBe('soryos')
})

it('offers Portal only in the redesign', () => {
  mount()
  expect(seen?.availableThemes[0]?.name).toBe('portal')

  act(() => $shellChoice.set(false))
  expect(seen?.availableThemes[0]?.name).toBe('soryos')
  expect(seen?.availableThemes.map(theme => theme.name)).not.toContain('portal')
})

it('keeps an explicit Portal pick scoped to the redesign', () => {
  mount()
  act(() => seen?.setTheme('portal'))
  const stored = window.localStorage.getItem(SKIN_KEY)

  act(() => $shellChoice.set(false))
  expect(seen?.themeName).toBe('soryos')
  expect(window.localStorage.getItem(SKIN_KEY)).toBe(stored)

  act(() => $shellChoice.set(true))
  expect(seen?.themeName).toBe('portal')
})

it('refuses the Portal skin as an explicit classic pick', () => {
  $shellChoice.set(false)
  mount()
  act(() => seen?.setTheme('portal'))
  expect(seen?.themeName).toBe('soryos')
})

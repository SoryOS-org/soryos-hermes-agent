import { EMOJI_FALLBACK, THAI_SANS_FALLBACK } from './font-stacks'
import { SORYOS_DARK_COLORS, SORYOS_LIGHT_COLORS } from './soryos-palette'
import type { DesktopTheme } from './types'

// Hermes Portal layout with SoryOS's native GTK palette. The layout and artwork
// stay Portal-specific; surface colors and the blue accent match the OS.
export const portalTheme: DesktopTheme = {
  name: 'portal',
  label: 'SoryOS Portal',
  description: 'SoryOS system colors with the Hermes Portal layout',
  colors: SORYOS_LIGHT_COLORS,
  darkColors: SORYOS_DARK_COLORS,
  typography: {
    fontSans: `"Mona Sans", ${THAI_SANS_FALLBACK}, system-ui, sans-serif, ${EMOJI_FALLBACK}`,
    fontUrl: '',
    lineHeight: '1.5',
    letterSpacing: '0'
  },
  // Preserve Portal's artwork and shell integration while matching its canvas
  // to the SoryOS GTK window/card surfaces in each appearance.
  customCSS: `
    :root {
      --ui-bg-chrome: var(--theme-background-seed);
      --ui-bg-elevated: var(--theme-elevated-seed);
      --portal-skin-window: #f3f3f6;
    }
    :root.dark {
      --portal-skin-window: #1f1f23;
    }
    :root[data-shell='portal']:not([data-portal-accent]) {
      --portal-raw-blue: var(--theme-primary);
      --portal-raw-blue-ink-dark: #3295ff;
      --portal-raw-accent: var(--theme-primary);
      --portal-raw-accent-on: var(--dt-primary-foreground);
      --portal-raw-accent-ink-light: #0759ac;
      --portal-raw-accent-ink-dark: #3295ff;
    }
  `
}

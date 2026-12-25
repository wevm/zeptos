/**
 * The playground's zyzz config: Geist and Geist Mono with the Geist type scale, and shadcn's
 * dark neutral tokens, the look of shadcn's AI Elements. zyzz reads theme data as literals, so the
 * Geist presets are copied from zyzz/default's `tokens` rather than spread from them. Styles import
 * `style` and `variants` from here.
 * @module
 */
import { defineConfig, defineVars } from 'zyzz'

const base = defineVars({
  breakpoint: { lg: '64rem', xl: '80rem' },
  // The shadcn dark neutral tokens, as hex, with no hue anywhere: an error reads in the foreground
  // color beside its alert icon instead of in red. A `/N` opacity in a class becomes its own token
  // here, since zyzz reads theme data as literals. The page is always dark.
  color: {
    accent: '#262626',
    background: '#0a0a0a',
    border: '#ffffff1a',
    borderHalf: '#ffffff0d',
    card: '#171717',
    destructive: '#fafafa',
    destructiveTint: '#262626',
    foreground: '#fafafa',
    foreground5: '#fafafa0d',
    foreground10: '#fafafa1a',
    input: '#ffffff26',
    input30: '#ffffff0d',
    input50: '#ffffff13',
    link: '#fafafa',
    muted: '#262626',
    mutedForeground: '#a1a1a1',
    mutedForeground10: '#a1a1a11a',
    mutedForeground70: '#a1a1a1b3',
    ok: '#fafafa',
    popover: '#171717',
    primary: '#e5e5e5',
    primary80: '#e5e5e5cc',
    primaryForeground: '#171717',
    ring: '#737373',
    ring30: '#7373734d',
    sidebar: '#0a0a0a',
    sidebarAccent: '#262626',
    sidebarBorder: '#ffffff1a',
    sidebarForeground70: '#fafafab3',
  },
  container: { '2xl': '42rem', '3xl': '48rem', '4xl': '56rem', '7xl': '80rem' },
  // `zyzz` reads theme data as literals, so the stack repeats in each preset.
  fontFamily: {
    mono: '"Geist Mono", ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace',
    sans: 'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif',
  },
  fontSize: { base: '1rem' },
  fontWeight: { medium: 500, semibold: 600 },
  // The shadcn scale: `--radius` is 0.625rem, and each step multiplies it.
  radius: {
    '2xl': '1.125rem',
    '3xl': '1.375rem',
    lg: '0.625rem',
    md: '0.5rem',
    sm: '0.375rem',
    xl: '0.875rem',
  },
  spacing: {
    '0': '0rem',
    '0.5': '0.125rem',
    '1': '0.25rem',
    '1.5': '0.375rem',
    '2': '0.5rem',
    '2.5': '0.625rem',
    '3': '0.75rem',
    '3.5': '0.875rem',
    '4': '1rem',
    '5': '1.25rem',
    '6': '1.5rem',
    '7': '1.75rem',
    '8': '2rem',
    '9': '2.25rem',
    '10': '2.5rem',
    '11': '2.75rem',
    '12': '3rem',
    '14': '3.5rem',
    '16': '4rem',
    '20': '5rem',
    '24': '6rem',
    '28': '7rem',
    '32': '8rem',
    '36': '9rem',
    '40': '10rem',
    '48': '12rem',
    '64': '16rem',
    '72': '18rem',
    '80': '20rem',
    '96': '24rem',
  },
  typography: {
    button: {
      '12': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '12px',
        fontWeight: 500,
        letterSpacing: '0px',
        lineHeight: '16px',
      },
      '14': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '14px',
        fontWeight: 500,
        letterSpacing: '0px',
        lineHeight: '20px',
      },
    },
    copy: {
      '13': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '13px',
        fontWeight: 400,
        letterSpacing: '0px',
        lineHeight: '18px',
        mono: {
          fontFamily:
            '"Geist Mono", ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", "Courier New", monospace',
          fontSize: '13px',
          fontWeight: 400,
          letterSpacing: '0px',
          lineHeight: '18px',
        },
      },
      '14': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '14px',
        fontWeight: 400,
        letterSpacing: '0px',
        lineHeight: '20px',
        strong: {
          fontFamily:
            'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
          fontSize: '14px',
          fontWeight: 550,
          letterSpacing: '0px',
          lineHeight: '20px',
        },
      },
      '16': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '16px',
        fontWeight: 400,
        letterSpacing: '0px',
        lineHeight: '24px',
        strong: {
          fontFamily:
            'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
          fontSize: '16px',
          fontWeight: 550,
          letterSpacing: '0px',
          lineHeight: '24px',
        },
      },
    },
    heading: {
      '14': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '14px',
        fontWeight: 600,
        letterSpacing: '-.28px',
        lineHeight: '20px',
      },
      '16': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '16px',
        fontWeight: 600,
        letterSpacing: '-.32px',
        lineHeight: '24px',
        subtle: {
          fontFamily:
            'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
          fontSize: '16px',
          fontWeight: 500,
          letterSpacing: '-.32px',
          lineHeight: '24px',
        },
      },
      '20': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '20px',
        fontWeight: 600,
        letterSpacing: '-.4px',
        lineHeight: '26px',
        subtle: {
          fontFamily:
            'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
          fontSize: '20px',
          fontWeight: 500,
          letterSpacing: '-.4px',
          lineHeight: '26px',
        },
      },
      '24': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '24px',
        fontWeight: 600,
        letterSpacing: '-.96px',
        lineHeight: '32px',
        subtle: {
          fontFamily:
            'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
          fontSize: '24px',
          fontWeight: 500,
          letterSpacing: '-.96px',
          lineHeight: '32px',
        },
      },
      '32': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '32px',
        fontWeight: 600,
        letterSpacing: '-1.28px',
        lineHeight: '40px',
        subtle: {
          fontFamily:
            'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
          fontSize: '32px',
          fontWeight: 500,
          letterSpacing: '-1.28px',
          lineHeight: '40px',
        },
      },
    },
    label: {
      '12': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '12px',
        fontWeight: 400,
        letterSpacing: '0px',
        lineHeight: '16px',
        mono: {
          fontFamily:
            '"Geist Mono", ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", "Courier New", monospace',
          fontSize: '12px',
          fontWeight: 400,
          letterSpacing: '0px',
          lineHeight: '16px',
        },
        strong: {
          fontFamily:
            'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
          fontSize: '12px',
          fontWeight: 500,
          letterSpacing: '0px',
          lineHeight: '16px',
        },
      },
      '13': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '13px',
        fontWeight: 400,
        letterSpacing: '0px',
        lineHeight: '16px',
        mono: {
          fontFamily:
            '"Geist Mono", ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", "Courier New", monospace',
          fontSize: '13px',
          fontWeight: 400,
          letterSpacing: '0px',
          lineHeight: '20px',
        },
        strong: {
          fontFamily:
            'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
          fontSize: '13px',
          fontWeight: 500,
          letterSpacing: '0px',
          lineHeight: '16px',
        },
      },
      '14': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '14px',
        fontWeight: 400,
        letterSpacing: '0px',
        lineHeight: '20px',
        mono: {
          fontFamily:
            '"Geist Mono", ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", "Courier New", monospace',
          fontSize: '14px',
          fontWeight: 400,
          letterSpacing: '0px',
          lineHeight: '20px',
        },
        strong: {
          fontFamily:
            'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
          fontSize: '14px',
          fontWeight: 500,
          letterSpacing: '0px',
          lineHeight: '20px',
        },
      },
      '16': {
        fontFamily:
          'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
        fontSize: '16px',
        fontWeight: 400,
        letterSpacing: '0px',
        lineHeight: '20px',
        strong: {
          fontFamily:
            'Geist, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", "Noto Sans", Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji"',
          fontSize: '16px',
          fontWeight: 500,
          letterSpacing: '0px',
          lineHeight: '20px',
        },
      },
    },
  },
})

/** The style and variants builders, and the theme variables, of zyzz. */
export const { style, variants, vars } = defineConfig({ vars: base })

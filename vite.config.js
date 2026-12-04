import { defineConfig } from 'vite'

function tightenBuildCsp() {
  return {
    name: 'tighten-build-csp',
    apply: 'build',
    transformIndexHtml(html) {
      const rawUrl = process.env.VITE_SUPABASE_URL
      if (!rawUrl) return html
      try {
        const origin = new URL(rawUrl).origin
        return html.replace('https://*.supabase.co', origin)
      } catch {
        return html
      }
    },
  }
}

export default defineConfig({
  base: '/trackapartLV/',
  plugins: [tightenBuildCsp()],
  // Vite's default modulepreload polyfill is an inline <script> in the built
  // index.html, which the CSP meta tag's script-src (no 'unsafe-inline')
  // would block. All target browsers support native modulepreload, so skip it.
  build: {
    modulePreload: { polyfill: false },
  },
})

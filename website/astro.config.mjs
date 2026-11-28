import { defineConfig } from "astro/config";
import starlight from "@astrojs/starlight";

export default defineConfig({
  site: "https://stitch.c.mov",
  redirects: {
    "/agents": "/agents/overview.raw.md",
  },
  integrations: [
    starlight({
      title: "STITCH++",
      description: "API fuzzing for libraries in ten languages, built for coding agents.",
      social: [{ icon: "github", label: "GitHub", href: "https://github.com/hgarrereyn/STITCHplusplus" }],
      editLink: { baseUrl: "https://github.com/hgarrereyn/STITCHplusplus/edit/main/website/" },
      customCss: [
        "@fontsource-variable/inter",
        "@fontsource-variable/jetbrains-mono",
        "./src/styles/custom.css",
        "./src/styles/landing.css",
      ],
      expressiveCode: {
        themes: ["github-dark-default", "github-light-default"],
        // No window chrome: shell commands and output read as plain blocks.
        defaultProps: { frame: "none" },
        styleOverrides: {
          borderRadius: "0.625rem",
          borderColor: "var(--sl-color-hairline-light)",
          codeBackground: "var(--stitch-surface)",
          codeFontFamily: "var(--sl-font-mono)",
          codeFontSize: "0.8125rem",
          codeLineHeight: "1.7",
          codePaddingBlock: "0.875rem",
          codePaddingInline: "1.125rem",
          uiFontFamily: "var(--sl-font)",
          frames: {
            frameBoxShadowCssValue: "none",
            editorBackground: "var(--stitch-surface)",
            editorTabBarBackground: "var(--stitch-surface)",
            editorActiveTabBackground: "var(--stitch-surface)",
            editorActiveTabIndicatorTopColor: "transparent",
            editorActiveTabIndicatorBottomColor: "var(--sl-color-accent)",
            editorTabBarBorderBottomColor: "var(--sl-color-hairline-light)",
            terminalBackground: "var(--stitch-surface)",
            terminalTitlebarBackground: "var(--stitch-surface)",
            terminalTitlebarBorderBottomColor: "var(--sl-color-hairline-light)",
            terminalTitlebarDotsOpacity: "0",
            inlineButtonBackground: "var(--sl-color-gray-5)",
            inlineButtonBorder: "var(--sl-color-hairline-light)",
            tooltipSuccessBackground: "var(--sl-color-accent)",
          },
        },
      },
      head: [
        // Restore the tutorial language before the page paints.
        {
          tag: "script",
          content:
            "try{var l=localStorage.getItem('stitch-lang');if(l)document.documentElement.dataset.stitchLang=l}catch(e){}",
        },
        { tag: "meta", attrs: { name: "twitter:card", content: "summary" } },
        { tag: "meta", attrs: { property: "og:image", content: "https://stitch.c.mov/og-image.png" } },
        { tag: "meta", attrs: { property: "og:image:width", content: "600" } },
        { tag: "meta", attrs: { property: "og:image:height", content: "600" } },
        { tag: "meta", attrs: { property: "og:image:alt", content: "STITCH++ program graph connecting typed API endpoints" } },
        { tag: "meta", attrs: { name: "twitter:image", content: "https://stitch.c.mov/og-image.png" } },
        { tag: "meta", attrs: { name: "twitter:image:alt", content: "STITCH++ program graph connecting typed API endpoints" } },
      ],
      components: {
        PageTitle: "./src/components/PageTitle.astro",
        Hero: "./src/components/Hero.astro",
        ThemeSelect: "./src/components/ThemeSelect.astro",
        Footer: "./src/components/Footer.astro",
      },
      sidebar: [
        {
          label: "For humans",
          items: [
            { label: "Overview", slug: "guide" },
            { label: "Install", slug: "guide/install" },
            {
              label: "Tutorial: a key-value store",
              items: [
                { label: "1. The library", slug: "guide/tutorial/library" },
                { label: "2. Create a project", slug: "guide/tutorial/project" },
                { label: "3. Write stubs", slug: "guide/tutorial/stubs" },
                { label: "4. Build and probe", slug: "guide/tutorial/probe" },
                { label: "5. Checks and data types", slug: "guide/tutorial/checks" },
                { label: "6. Fuzz and triage", slug: "guide/tutorial/triage" },
                { label: "7. Reproducers and coverage", slug: "guide/tutorial/reproducers" },
              ],
            },
            { label: "Concepts", slug: "guide/concepts" },
          ],
        },
        {
          label: "For agents",
          items: [
            // The agent guide (skill/stitch/reference/), rendered by scripts/sync-reference.mjs.
            // Each page links to its raw Markdown at /agents/<name>.raw.md.
            ...["overview", "stubs", "probe", "triage", "reproducers", "coverage", "stitch-toml", "cli"].map((name) => ({
              label: `${name}.md`,
              slug: `agents/${name}.md`,
            })),
            {
              label: "Languages",
              collapsed: true,
              items: ["cpp", "objc", "python", "javascript", "java", "go", "rust", "ruby", "swift", "lean"].map((name) => ({
                label: `${name}.md`,
                slug: `agents/${name}.md`,
              })),
            },
          ],
        },
        {
          label: "Reference",
          items: [
            { label: "CLI", slug: "reference/cli" },
            { label: "stitch.toml", slug: "reference/stitch-toml" },
            { label: "Languages", collapsed: true, items: [{ autogenerate: { directory: "reference/languages" } }] },
          ],
        },
      ],
    }),
  ],
});

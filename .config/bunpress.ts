import type { BunPressConfig, NavItem } from '@stacksjs/bunpress'

const themeCss = await Bun.file(new URL('../docs/.theme/den.css', import.meta.url)).text()

const REPO = 'https://github.com/den-shell/den'

const featuresMenu: NavItem = {
  text: 'Features',
  activeMatch: '^/(features|BUILTINS|SCRIPTING|THEMES|LINE_EDITING|TAB_COMPLETION|AUTOCOMPLETION|GIT_COMPLETION|MID_WORD_COMPLETION|HISTORY_SUBSTRING_SEARCH|EXTENDED_FEATURES)',
  columns: 3,
  items: [
    {
      text: 'Shell Core',
      items: [
        {
          text: 'Features Overview',
          link: '/features/overview',
          icon: '⚡',
          description: 'Core shell capabilities and shell comparison',
        },
        {
          text: 'Structured Data',
          link: '/features/structured-data',
          icon: '📊',
          description: 'JSON, CSV, TOML, YAML, and table transforms in pipes',
        },
        {
          text: 'Pipelines & Redirections',
          link: '/features/pipelines',
          icon: '🔀',
          description: 'Concurrent stages, redirections, and job control',
        },
        {
          text: 'Scripting & Expansions',
          link: '/SCRIPTING',
          icon: '📜',
          description: 'POSIX & zsh scripting, arrays, functions, and traps',
        },
      ],
    },
    {
      text: 'Interactive',
      items: [
        {
          text: 'Line Editing',
          link: '/LINE_EDITING',
          icon: '⌨️',
          description: 'Emacs & Vi keymaps, syntax highlighting, kill-ring',
        },
        {
          text: 'Tab Completion',
          link: '/TAB_COMPLETION',
          icon: '🧭',
          description: 'Navigable grid menu, git & mid-word completion',
        },
        {
          text: 'History Search',
          link: '/HISTORY_SUBSTRING_SEARCH',
          icon: '🔎',
          description: 'Fuzzy, prefix, and substring history search',
        },
        {
          text: 'Themes & Prompt',
          link: '/THEMES',
          icon: '🎨',
          description: 'Async git prompt, runtime modules, and color packs',
        },
      ],
    },
    {
      text: 'Extend',
      items: [
        {
          text: '163 Built-in Commands',
          link: '/BUILTINS',
          icon: '🎯',
          description: 'Complete reference for every built-in command',
        },
        {
          text: 'Extended Features',
          link: '/EXTENDED_FEATURES',
          icon: '🧩',
          description: 'WASM plugins, AI completions, LSP, remote sessions',
        },
        {
          text: 'Plugin Development',
          link: '/PLUGIN_DEVELOPMENT',
          icon: '🔧',
          description: 'Build WebAssembly and native Den extensions',
        },
      ],
    },
  ],
  footer: {
    text: 'All features →',
    link: '/features/overview',
    note: '163 builtins, 1.92 MB single binary.',
  },
}

const guidesMenu: NavItem = {
  text: 'Guides',
  activeMatch: '^/(intro|install|usage|config|guide|QUICK_REFERENCE|ADVANCED|advanced|BASH_MIGRATION|ZSH_MIGRATION|MIGRATION|TROUBLESHOOTING)',
  columns: 2,
  items: [
    {
      text: 'Get Started',
      items: [
        {
          text: 'Introduction',
          link: '/intro',
          icon: '👋',
          description: 'Why Den exists and what ships out of the box',
        },
        {
          text: 'Installation',
          link: '/install',
          icon: '📦',
          description: 'Pantry, Homebrew, install script, binaries & source',
        },
        {
          text: 'Quick Start',
          link: '/guide/quick-start',
          icon: '🚀',
          description: 'Hands-on tour of your first interactive session',
        },
        {
          text: 'Configuration',
          link: '/config',
          icon: '⚙️',
          description: '~/.denenv, ~/.denrc, and declarative den.jsonc',
        },
      ],
    },
    {
      text: 'Migrate & Operate',
      items: [
        {
          text: 'From zsh',
          link: '/ZSH_MIGRATION',
          icon: '🔄',
          description: 'den import-zsh and zsh compatibility reference',
        },
        {
          text: 'From Bash',
          link: '/BASH_MIGRATION',
          icon: '🐚',
          description: 'Smooth transition for Bash users and scripts',
        },
        {
          text: 'Quick Reference',
          link: '/QUICK_REFERENCE',
          icon: '⚡',
          description: 'Keyboard shortcuts and everyday cheat sheet',
        },
        {
          text: 'Troubleshooting',
          link: '/TROUBLESHOOTING',
          icon: '🛠️',
          description: 'Solutions for common setup and terminal issues',
        },
      ],
    },
  ],
  footer: {
    text: 'Start with Installation →',
    link: '/install',
    note: 'Up and running in under a minute.',
  },
}

const docsSidebar = [
  {
    text: 'Getting Started',
    items: [
      { text: 'Introduction', link: '/intro' },
      { text: 'Installation', link: '/install' },
      { text: 'Quick Start', link: '/guide/quick-start' },
      { text: 'Usage', link: '/usage' },
      { text: 'Configuration', link: '/config' },
      { text: 'Quick Reference', link: '/QUICK_REFERENCE' },
    ],
  },
  {
    text: 'Core Features',
    items: [
      { text: 'Features Overview', link: '/features/overview' },
      { text: 'Structured Data Pipelines', link: '/features/structured-data' },
      { text: 'Pipelines', link: '/features/pipelines' },
      { text: 'Redirections', link: '/features/redirections' },
      { text: 'Job Control', link: '/features/job-control' },
      { text: 'Expansions', link: '/features/expansions' },
      { text: 'Scripting', link: '/SCRIPTING' },
      { text: 'Builtins Reference', link: '/BUILTINS' },
      { text: 'Themes & Prompt', link: '/THEMES' },
      { text: 'Full Feature Guide', link: '/FEATURES' },
    ],
  },
  {
    text: 'Interactive & Completion',
    items: [
      { text: 'Line Editing', link: '/LINE_EDITING' },
      { text: 'Tab Completion', link: '/TAB_COMPLETION' },
      { text: 'Autocompletion', link: '/AUTOCOMPLETION' },
      { text: 'Git Completion', link: '/GIT_COMPLETION' },
      { text: 'Mid-word Completion', link: '/MID_WORD_COMPLETION' },
      { text: 'History Substring Search', link: '/HISTORY_SUBSTRING_SEARCH' },
    ],
  },
  {
    text: 'Extending Den',
    items: [
      { text: 'Extended Features', link: '/EXTENDED_FEATURES' },
      { text: 'Custom Commands', link: '/guide/custom-commands' },
      { text: 'Custom Builtins & Plugins', link: '/advanced/custom-builtins' },
      { text: 'Plugin Development', link: '/PLUGIN_DEVELOPMENT' },
    ],
  },
  {
    text: 'Advanced',
    items: [
      { text: 'Advanced Usage', link: '/ADVANCED' },
      { text: 'Advanced Configuration', link: '/advanced/configuration' },
      { text: 'Shell Integration', link: '/advanced/shell-integration' },
      { text: 'Performance Tuning', link: '/advanced/performance' },
    ],
  },
  {
    text: 'Migration & Help',
    items: [
      { text: 'zsh Compatibility', link: '/ZSH_MIGRATION' },
      { text: 'Bash Migration', link: '/BASH_MIGRATION' },
      { text: 'Migration Guide', link: '/MIGRATION' },
      { text: 'Troubleshooting', link: '/TROUBLESHOOTING' },
    ],
  },
  {
    text: 'Performance & Internals',
    items: [
      { text: 'Benchmarks', link: '/BENCHMARKS' },
      { text: 'Algorithms', link: '/ALGORITHMS' },
      { text: 'Data Structures', link: '/DATA_STRUCTURES' },
      { text: 'CPU Optimization', link: '/CPU_OPTIMIZATION' },
      { text: 'Memory Optimization', link: '/MEMORY_OPTIMIZATION' },
      { text: 'Concurrency', link: '/CONCURRENCY' },
      { text: 'Profiling', link: '/profiling' },
    ],
  },
  {
    text: 'Develop & Contribute',
    items: [
      { text: 'Architecture', link: '/ARCHITECTURE' },
      { text: 'API Reference', link: '/API' },
      { text: 'Testing', link: '/TESTING' },
      { text: 'CI/CD', link: '/CI_CD' },
      { text: 'Dependencies', link: '/DEPENDENCIES' },
      { text: 'Contributing', link: '/CONTRIBUTING' },
      { text: 'License', link: '/license' },
    ],
  },
]

function footerColumn(label: string, links: Array<{ text: string, link: string }>): string {
  return [
    '<span class="BPFooter-col">',
    `<span class="BPFooter-col-label">${label}</span>`,
    ...links.map(({ text, link }) => `<a href="${link}">${text}</a>`),
    '</span>',
  ].join('')
}

const footerMessage = [
  '<span class="BPFooter-cols">',
  footerColumn('Get Started', [
    { text: 'Introduction', link: '/intro' },
    { text: 'Installation', link: '/install' },
    { text: 'Quick Start', link: '/guide/quick-start' },
    { text: 'Configuration', link: '/config' },
    { text: 'Quick Reference', link: '/QUICK_REFERENCE' },
  ]),
  footerColumn('Features', [
    { text: 'Features Overview', link: '/features/overview' },
    { text: 'Structured Data', link: '/features/structured-data' },
    { text: 'Builtins Reference', link: '/BUILTINS' },
    { text: 'Line Editing', link: '/LINE_EDITING' },
    { text: 'Extended Features', link: '/EXTENDED_FEATURES' },
  ]),
  footerColumn('Resources', [
    { text: 'Benchmarks', link: '/BENCHMARKS' },
    { text: 'From zsh', link: '/ZSH_MIGRATION' },
    { text: 'From Bash', link: '/BASH_MIGRATION' },
    { text: 'Architecture', link: '/ARCHITECTURE' },
    { text: 'GitHub Repository', link: REPO },
  ]),
  '</span>',
  '<span class="BPFooter-note">Released under the <a href="/license">MIT License</a>.</span>',
].join('')

const config: BunPressConfig = {
  verbose: false,
  docsDir: './docs',
  outDir: './docs/dist',

  // Exclude legacy duplicate stubs and template boilerplate from the built site
  srcExclude: [
    'README.md',
    'guide/introduction.md',
    'guide/installation.md',
    'guide/configuration.md',
    'guide/scripting.md',
    'builtins/reference.md',
    'showcase.md',
    'sponsors.md',
    'stargazers.md',
    'partners.md',
    'postcardware.md',
    'team.md',
  ],

  title: 'Den Shell',
  description: 'A modern, POSIX & zsh-compatible shell written in Zig with 2.4 ms startup, 1.92 MB binary, 163 built-in commands, and native structured data pipelines.',
  lang: 'en-US',
  url: 'https://den-shell.org',

  fonts: {
    google: [
      'Inter:wght@400;500;600;700',
      'Space Grotesk:wght@500;600;700',
      'JetBrains Mono:wght@400;500;600;700',
    ],
    display: 'swap',
  },

  head: [
    ['link', { rel: 'icon', href: '/images/favicon.svg', type: 'image/svg+xml' }],
    ['link', { rel: 'apple-touch-icon', href: '/images/logo.png' }],
    ['link', { rel: 'mask-icon', href: '/images/logo-mini.svg', color: '#f25c19' }],
    ['meta', { name: 'theme-color', content: '#f25c19' }],
    ['meta', { property: 'og:type', content: 'website' }],
    ['meta', { property: 'og:site_name', content: 'Den Shell' }],
    ['meta', { property: 'og:image', content: 'https://den-shell.org/images/og-image.png' }],
    ['meta', { name: 'twitter:card', content: 'summary_large_image' }],
    ['meta', { name: 'twitter:image', content: 'https://den-shell.org/images/og-image.png' }],
  ],

  markdown: {
    syntaxHighlightTheme: 'github-dark',
    languageAliases: {
      den: 'bash',
      zsh: 'bash',
    },
    features: {
      codeGroups: true,
    },
  },

  search: {
    enabled: true,
  },

  sitemap: {
    enabled: true,
    baseUrl: 'https://den-shell.org',
  },

  robots: {
    enabled: true,
  },

  themeConfig: {
    logo: '/images/logo.png',
    siteTitle: 'Den',

    colors: {
      primary: '#f25c19',
    },

    css: themeCss,

    socialLinks: [
      { icon: 'github', link: REPO },
    ],

    editLink: {
      pattern: `${REPO}/edit/main/docs/:path`,
      text: 'Edit this page on GitHub',
    },

    lastUpdated: true,

    footer: {
      message: footerMessage,
      copyright: 'Copyright © 2024-present Chris Breuer & Den Contributors',
    },

    nav: [
      guidesMenu,
      featuresMenu,
      { text: 'Builtins', link: '/BUILTINS', activeMatch: '^/BUILTINS' },
      { text: 'Benchmarks', link: '/BENCHMARKS', activeMatch: '^/(BENCHMARKS|ALGORITHMS|DATA_STRUCTURES|CPU_OPTIMIZATION|MEMORY_OPTIMIZATION|CONCURRENCY|profiling)' },
    ],

    sidebar: {
      '/': docsSidebar,
    },
  },

  cloud: {
    driver: 'cloudflare',
    project: 'den-shell',
    branch: 'main',
    domain: 'den-shell.org',
    attachWww: true,
    dnsProvider: {
      provider: 'porkbun',
    },
  },
}

export default config

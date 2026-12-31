import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import starlightGitHubAlerts from 'starlight-github-alerts';
import starlightLinksValidator from 'starlight-links-validator';
import starlightLlmsTxt from 'starlight-llms-txt';

export default defineConfig({
  site: 'https://datamonsterr.github.io',
  base: '/agOS',
  integrations: [starlight({
    title: 'agOS',
    social: [{ icon: 'github', label: 'GitHub', href: 'https://github.com/datamonsterr/agOS' }],
    editLink: { baseUrl: 'https://github.com/datamonsterr/agOS/edit/main/docs/' },
    sidebar: ['Start', 'Guides', 'Architecture', 'Reference', 'Project'].map(label => ({
      label, items: [{ autogenerate: { directory: label.toLowerCase() } }],
    })),
    customCss: ['./src/styles/custom.css'],
    pagefind: true,
    components: {
      Search: './src/components/Search.astro',
      PageTitle: './src/components/PageTitle.astro',
    },
    plugins: [
      starlightGitHubAlerts(),
      starlightLinksValidator({ errorOnFallbackPages: false, errorOnInconsistentLocale: true }),
      starlightLlmsTxt({ projectName: 'agOS' }),
    ],
  })],
});

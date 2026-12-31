import { defineCollection } from 'astro:content';
import { z } from 'astro/zod';
import { docsLoader } from '@astrojs/starlight/loaders';
import { docsSchema } from '@astrojs/starlight/schema';

export const collections = {
  docs: defineCollection({
    loader: docsLoader(),
    schema: docsSchema({
      extend: z.object({
        kind: z.enum(['overview', 'tutorial', 'how-to', 'explanation', 'reference', 'specification', 'changelog']).default('reference'),
        tags: z.array(z.string()).default([]),
        section: z.enum(['start', 'guides', 'architecture', 'reference', 'goals', 'project']).optional(),
        goal: z.string().optional(),
      }),
    }),
  }),
};

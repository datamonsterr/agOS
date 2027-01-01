---
title: Add a page
description: Add a Starlight page, choose search tags and check the published output.
kind: how-to
tags: [docs, contributing, search, architecture]
sidebar: { order: 4 }
---

Work under `docs/src/content/docs/`. Put a tutorial in `start/`, a procedure in `guides/`, an explanation in `architecture/` or a lookup table in `reference/`. The sidebar reads each folder automatically.

## Choose the search fields

Create a Markdown file with a short, stable filename. For example:

```yaml
---
title: Inspect a box
description: List running boxes and capture a screenshot.
kind: how-to
tags: [boxes, screen]
sidebar: { order: 4 }
---
```

`kind` defaults to `reference`. `section` defaults to the folder. Use short lowercase tags shared with related pages. PageTitle exposes these fields to Pagefind. Headings become links in search results. Include the site prefix in Markdown links, as in `[CLI](/agOS/reference/cli/)`.

For a new section, add its folder to the sidebar in `docs/astro.config.mjs`, the section enum in `docs/src/content.config.ts` and the filter list in `docs/src/components/Search.astro`.

## Goals and their charts

The [Goals](/agOS/goals/) pages come from `docs/goals/`: targets in `goals.json`, one line for each measurement in `results.jsonl`, and a page for each goal.
Only append to `results.jsonl`. The order of the lines does not matter: the time decides which result is the newest, and Git keeps the lines of two branches. The build refuses a broken line, and two lines with the same time, host, goal and metric. A line that does not fit the metric in `goals.json` any more is no error: it does not count. The status rules and their tests are in `docs/scripts/goals.mjs`.
A merge to `main` builds the site again, so a new result is in the charts a few minutes later.

## Check the output

```sh
cd docs
npm ci
npm run dev
```

Use Node 24. Stop the server, then run `npm run build && npm run preview`. Check the sidebar entry and filter a search by its tag. Full-text search needs the built index.

`scripts/sync.mjs` runs before dev and build. Edit the root `SPEC.md`, `CHANGELOG.md` or `version.txt`, or `docs/milestones.md`, to change generated project pages or progress data. Restart dev after changing a source. Never edit generated pages or JSON by hand.

# Test an app by hand

**Must:** an agent tries its change in a real browser and leaves nothing behind, so fast that it has no reason to skip the test.

**Measured:** new worktree, box, web server on port 3000, page in Chromium, click, see the result, delete all. Each worktree has its own
random text and colour, and must see its own. When something is left (goal G6), the round failed.

- `one`: the worst of 10 or more.
- `three`: three at once, until the last has ended. The worst of 5 or more.

## Why these targets

- `one` 2.5 s is a sum. An exploratory run took 3.7 s, in these parts:

  | Part | Then | Budget |
  |---|---|---|
  | Worktree | 0.16 s | 0.16 s |
  | Box | 0.57 s | 0.50 s (G5) |
  | Server | 0.63 s | 0.30 s |
  | Page in Chromium | 1.35 s | 1.20 s |
  | Click and see | 0.36 s | 0.10 s (G2) |
  | Delete all | 0.60 s | 0.24 s (G6, and 0.04 s for the worktree) |

- `three` 4 s is our choice: 1.6 times the target for one. The only exploratory run took 8.2 s, and nobody has measured its parts yet.
- For scale: the median answer of an agent takes 38 s ([TraceLab](https://arxiv.org/abs/2606.30560)).

## Limits of this number

The app is one small page. A real build comes on top.

## Ideas

- Goals G2, G5 and G6 are parts of this one.
- A Chromium profile that is ready in the skeleton of the box, and fewer services in Chromium.
- For three at once: look at memory first. One box with Chromium held 438 MB in an exploratory run.

## Tried

Nothing yet.

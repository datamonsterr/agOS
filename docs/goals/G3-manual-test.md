# Test an app by hand

**Must:** an agent tries its change in a real browser and leaves nothing behind, in less time than it needs to think about it.

**Measured:** new worktree, box, web server on port 3000, page in Chromium, click, see the result, delete all. Then three at once.

## Why this target

- The first measurement was 3.7 s. Chromium took 1.35 s, the server 0.63 s, the end 0.60 s and the box 0.57 s.
- An agent's model needs 5.7 s for the median answer ([TraceLab](https://arxiv.org/abs/2606.30560)). At 2.5 s, the test is
  never the slow part.
- Three at once took 8.2 s. Chromium needs about 400 MB in each box, so three fill the 2 GB test VM.

## Limits of this number

The app is one small page. A real build comes on top.

## Ideas

- Goals G2, G5 and G6 are parts of this one.
- A Chromium profile that is ready in the skeleton of the box, and fewer services in Chromium.
- One Chromium that waits in a spare box.

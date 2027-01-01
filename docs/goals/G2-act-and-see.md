# Act and see

**Must:** an agent clicks and gets a picture of the result so fast that it never needs a `sleep`.

**Measured:** through one running `agos box mcp`, in sessions of five and 20 times or more, with pictures of 1440x900.

- `see`: p95 from the click until a screenshot shows the new colour. The page picks a random colour, so an old picture cannot pass.
- `shot`: p95 of one screenshot. A click before it, which is not timed, gives the page a new colour that the picture must show.

## Why these targets

- `see` 100 ms: a person sees an answer in 0.1 s as instant
  ([Nielsen Norman Group](https://www.nngroup.com/articles/website-response-times/)). It is possible: FastCUA needs 38.5 ms at the median from a
  click to a screenshot, though it does not promise that the picture shows the result already. The usual runtimes need 2 to 3 s, with
  their fixed waits ([cua-speedrun](https://arxiv.org/abs/2609.40284), appendix B).
- `shot` 50 ms is half of `see`. The other half is for the click and for the app to draw.
- An exploratory run had p95 125 ms for a screenshot and 349 ms for click and result. That run looked for the colour with the slower
  command line, not through the MCP server.

## Limits of this number

The page changes its colour at once. A real app needs its own time on top.

## Ideas

- The MCP server starts `xdotool` and `scrot` for each step. Keep one X connection open in the server instead.
- Send the event with XTEST, and wait for XDamage, not for a fixed time.
- A faster PNG level, or encode only what changed.
- One tool that acts and gives the picture back, so that the agent needs one turn and not two.

## Tried

Nothing yet.

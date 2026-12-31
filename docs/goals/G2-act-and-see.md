# Act and see

**Must:** an agent clicks and gets a picture of the result so fast that it never needs a `sleep`.

**Measured:** through one running `agos box mcp`: from the click request until a screenshot answer shows the changed colour.

## Why this target

- FastCUA needs 38.5 ms from a click to its screenshot. The usual runtimes need 2 to 3 seconds
  ([cua-speedrun](https://arxiv.org/abs/2609.40284), appendix B).
- The first measurement here was 349 ms: 112 ms for the click alone and 125 ms for a screenshot.
- 100 ms is also the limit at which a person sees an answer as instant
  ([Nielsen Norman Group](https://www.nngroup.com/articles/website-response-times/)).

## Limits of this number

The page changes its colour at once. A real app needs its own time on top.

## Ideas

- The MCP server starts `xdotool` and `scrot` for each step. Keep one X connection open in the server instead.
- Send the event with XTEST, and wait for XDamage, not for a fixed time.
- A faster PNG level, or encode only what changed.
- One tool that acts and gives the picture back, so that the agent needs one turn and not two.

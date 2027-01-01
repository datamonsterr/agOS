This machine runs agOS. To try an app, a server or a web page, use a box: a small Linux with a screen of
its own, one for each Git worktree. `agos box --help` says how. Install and break there what you want.
It goes away by itself, and only its downloads stay on the machine. To show a person what you made, record a
video of your steps: `agos box record`.

Missing a tool? `agos search NAME` finds packages; `nix shell nixpkgs#<pkg> -c ...` runs one without
changing the machine. For Python tools and wheels, use `uv` (configured with
`UV_PYTHON_PREFERENCE=only-managed` so native wheels use host `nix-ld` libraries).

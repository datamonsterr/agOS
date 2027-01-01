This stick installs agOS on computers. https://github.com/datamonsterr/agOS

Start a computer from it. The first time, it asks what to install. After that,
it installs the same on each other computer by itself.

agos/answers.json    What to install. The stick writes it after the first
                     install. You can also write it by hand before. Example:

    {
      "version": 1,
      "name": "agos-1",
      "timezone": "Europe/Berlin",
      "ssh_keys": ["ssh-ed25519 AAAA... me@laptop"],
      "bundle": ["ssh", "claude-code"]
    }

                     The first machine gets this name, and the next ones
                     agos-2, agos-3 and so on. Delete the file to get the
                     questions back.
agos/machines.json   The names that are in use.
agos/secrets.json    Only if you chose to keep them here: the password of the
                     Wi-Fi and the key of Tailscale. Who finds the stick
                     can read them.
agos/install.log     The log of an install that failed.
*.pub                Put the public half of your SSH key here, and the
                     installer offers it.

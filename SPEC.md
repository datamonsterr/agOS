# agOS specification

agOS is a Linux distribution for a **fleet of computers on which coding agents work alone**: many at once, for hours, each in its
own Git worktree.

| Word | Meaning |
|---|---|
| [Blood](https://github.com/anomalyco/blood) | The language of the config. `agos apply` makes a config live |
| Base system | The part that a release brings ready-made: kernel, drivers, services. The config adds the rest |
| `agos-check` | The test that a running system must pass, or it goes back |
| Box | A small agOS with its own screen, in which an agent tries things (S8) |
| [GOAT 2](https://github.com/goat-si/goat) | The program that starts the agents. "GOAT" is the same |
| [T3OS](https://github.com/pingdotgg/t3os) | A Linux for one agent machine, from which we learned |

**Goal:** by 2027-03-14, three of the owner's machines run agOS. An agent changes a machine in 2 seconds and can undo any change.
A person is needed only to sign in and to erase a disk.

Each section is a user story with its acceptance criteria. ✅ has a passing test · ✋ passes too, by hand · ⬜ not built yet. Seconds are for the reference box:
Intel i3-4160 from 2014, 8 GB RAM, SSD, BIOS. CI has slower computers, so there a limit below 20 s is doubled.

## S1. Fast loop for agents that build agOS

**As an agent that builds agOS**, I want the result of my edit in seconds and all failures at once, so that I can try many ideas with nobody there.

| | Done when | |
|---|---|---|
| S1.1 | `dev/vm` boots a VM and checks it in 45 s or less, when nothing must be downloaded | ✅ |
| S1.2 | `dev/vm` applies an edit of the config to the running VM and checks it in 3 s or less. When the base system changes too: 15 s, or 60 s when Blood has to compile `schema/` or `compose/` again | ✅ |
| S1.3 | One run shows every failure. A bad config says everything that is wrong with it and how to fix it, and writes nothing | ✅ |
| S1.4 | A pull request that makes edit to live more than 10% slower fails, when new VMs show it again. Both versions take turns on the same computer, because seconds from two runs cannot be compared | ✅ |
| S1.5 | Agents in two worktrees run `dev/check` and `dev/vm` at the same time, and each gets the result of its own code | ✅ |
| S1.6 | `dev/try` keeps a commit that passes all checks and is faster, takes back any other, and writes one line to a log. So an agent can look for speed all night | ✅ |

## S2. Our own core (`core/`)

**As the owner**, I want agOS to have a small core of its own that comes ready-made, so that no machine compiles or evaluates anything.

| | Done when | |
|---|---|---|
| S2.1 | The NixOS core is in this repository, without most of what agOS does not use. Removing that changed no byte of the finished systems | ✅ |
| S2.2 | No machine compiles a package. They come from the official cache, and Claude Code and Blood as ready-made downloads | ✅ |
| S2.3 | A weekly update merges upstream into our fork and keeps our changes. A conflict stops it | ✅ |
| S2.4 | A machine installs the finished **base system** of a release: kernel, drivers, services. It needs no account, checks who signed it, keeps its config, and never evaluates Nix | ✅ |
| S2.5 | Tools, services, users, network and SSH are in Blood. The number of Nix modules in `core/` never goes up | ⬜ |
| S2.6 | The base system takes 1.8 GB or less on the disk, with Blood and all that a box needs to start. The browser is in the config. A new part has to be worth its size | ✅ |

## S3. Blood configures the machine (`config/`, `schema/`, `compose/`)

**As an agent**, I want to change everything on my machine in Blood, live in seconds and with a way back, so that a mistake costs
nothing. Today a rebuild takes 10 s, a bad change locks everybody out, and each computer has other tools and settings.

| | Done when | |
|---|---|---|
| S3.1 | Edit to live takes 2 s or less for a tool, service, container, port or setting | ⬜ |
| S3.2 | A program in a config that is not in the package index fails the check, with the closest names | ✅ |
| S3.3 | `agos undo` takes back a change of the config in 1 s or less, and a new base system in 5 s. It survives a restart | ✅ |
| S3.4 | Two agents that change things at once both succeed | ⬜ |
| S3.5 | A power cut at any step leaves the old or the new system. A Blood `verify` model covers every order of steps | ⬜ |
| S3.6 | **Home profiles:** the config also holds the user's shell, Git, editor and agent settings. All machines share a profile, and one machine can change a part of it. It never destroys a file that it did not write, and goes back like the system | ⬜ |
| S3.7 | For 20 config tasks, agents need at least 30% fewer tokens than with Nix, and succeed as often. We publish both | ⬜ |
| S3.8 | **You can change everything that NixOS can:** any nixpkgs package, a patched package, a service, a user, a file in `/etc`, a kernel module, a firewall rule, a timer, a container, and a different value on one machine. A test does each one in Blood only | ⬜ |
| S3.9 | You can put your own settings in a function with types and tests, and use it on many machines. A wrong value fails before anything changes | ✅ |

## S4. Made for agents (from T3OS)

**As an agent**, I want an answer at once, yes or no, so that my work never waits for a person. Today a password, a permission
question or a login stops it until morning.

| | Done when | |
|---|---|---|
| S4.1 | SSH takes a key and no password. An agent never waits for a `sudo` password | ✅ |
| S4.2 | Every tool in the config starts, and so does a program that was not made for NixOS | ✅ |
| S4.3 | It never sleeps, has 524,288 file watchers, and keeps `/tmp` on disk | ✅ |
| S4.4 | A program of an agent, a container of root or a service of the config that eats all memory dies, and a login still works | ✅ |
| S4.5 | An agent runs a Podman container without root | ✅ |
| S4.6 | The `agos` commands, services and boxes work without `sudo` | ⬜ |
| S4.7 | In one week on the fleet, people were needed only to sign in and to erase a disk. `agos log --people` lists each time | ⬜ |
| S4.8 | `claude -p` and `codex exec` run a command without a question, also for a user who has set nothing | ✅ |
| S4.9 | What the table below refuses fails in 1 s or less, and the message names the line of the config that would allow it | ⬜ |

A "no" names the line of the config that would allow it, and an agent may propose that line in a pull request.

| Where | An agent may, without asking | Refused at once | Needs a person |
|---|---|---|---|
| In its box | Everything: be root, install, use the browser, the internet and any port | More memory than the box has | |
| On its machine | `sudo`, change the config, undo, start services and jobs | A key that its project does not list. Deleting work that is not pushed. Keeping a system that fails `agos-check` | Erasing a disk |
| On the fleet | Send a change that passed on its own machine. Undo on another machine | A change that no machine has passed | Signing in |
| On GitHub | Branches, pull requests, and merging when `ci` is green | Pushing to `main`, or merging a red one | |

## S5. Repairs itself

**As the owner**, I want a machine to take back a bad change by itself, so that nobody has to walk to it.

| | Done when | |
|---|---|---|
| S5.1 | After a switch, another machine must be able to log in. If none can, the old system is back in 90 s or less, also when the program that switched was killed. A machine that is alone tests itself. Could nobody log in before the switch either, it warns and nothing goes back | ⬜ |
| S5.2 | `agos undo --on MACHINE` takes 10 s or less from any other machine, also when its config, its `agos` command, a store path or its SSH server is broken. Then the agent there fixes the config and applies it again | ⬜ |
| S5.3 | A service of an agent goes on after its session, and the machine can say who started it and why. GOAT 2 is such a service, with its version in the config: a switch or one killed agent ends no other agent, and an update of GOAT 2 waits until no agent works | ⬜ |
| S5.4 | A new system becomes the default only after it started and passed `agos-check`. Before that, the last good one starts by itself, with UEFI and with BIOS | ⬜ |
| S5.5 | After a hang, it restarts in 60 s or less. A broken watchdog turns itself off | ⬜ |
| S5.6 | A new kernel starts when no agent works, with S5.4 as the way back. We do not use kexec | ⬜ |
| S5.7 | `agos repair` finds every damaged store path and gets it again from the cache, the release or another machine | ⬜ |

## S6. Shares and cleans up

**As one of many agents on a small computer**, I want my fair share of it and a disk that never fills up, so that the build of
another agent does not end my work.

| | Done when | |
|---|---|---|
| S6.1 | One agent runs 16 workers and three run 4 each: every agent gets at least half of its fair share, and SSH answers in 1 s or less | ⬜ |
| S6.2 | Four jobs that need more memory than there is wait in a queue. None is killed, and all finish at least 20% sooner than without the queue | ⬜ |
| S6.3 | Below 15% free disk, it deletes old systems, boxes, caches and build folders until 25% is free, and logs each one | ⬜ |
| S6.4 | It never deletes the running system, the last good one, or work that is not in Git on a server. That includes files that Git ignores, such as `.env` | ⬜ |
| S6.5 | An agent that waits for 10 minutes gives back half of its memory, and answers again in 1 s or less | ⬜ |
| S6.6 | A second worktree of a project with 500 MB of dependencies is ready in 5 s or less, without network, and takes 50 MB or less | ⬜ |

## S7. Sign-in and keys on all machines

**As the owner**, I want to change a key in one place and have it on every machine, so that three machines need one Claude sign-in
a year, one GitHub sign-in and three Codex codes.

| | Done when | |
|---|---|---|
| S7.1 | An agent uses a key of its project in 1 s or less, and the key is not in what it reads: `agos key run NAME -- COMMAND` | ⬜ |
| S7.2 | A test key is in no repository, store, log, agent session or box as plain text, also after a command printed its whole environment | ⬜ |
| S7.3 | A changed key works on every running machine in 30 s or less, without a new system, and on one that was off 60 s after it starts. `agos undo` never brings an old key back | ⬜ |
| S7.4 | `agos forget MACHINE` locks a machine out of the network and of all new keys in 60 s or less, and lists every key that it knew until each is replaced | ⬜ |
| S7.5 | One command shows every login of all machines, and says 14 days ahead what ends. When the provider gives no date, it shows a real test from the last 24 hours | ⬜ |
| S7.6 | One page has all sign-ins that wait, on all machines, and makes each code when you open it. One that fails or shows a captcha stops no other | ⬜ |
| S7.7 | A login that renews itself is refused in the repository of keys, with the kind to use instead | ⬜ |

| Kind | Examples | On all machines? |
|---|---|---|
| Never changes by itself | API keys, the one-year token of `claude setup-token`, a GitHub token that does not expire | **Yes.** Encrypted in a private repository, in the [sops](https://github.com/getsops/sops) format. Each machine opens it with its own key |
| Renews itself | Codex, the normal Claude login | **No.** When one machine renews it, all copies stop working. One sign-in for each machine, by code and without a browser there |
| Belongs to one machine | SSH keys, browser sessions | **No.** Each machine makes its own. The config lists the public halves |

## S8. Boxes (`boxes/`)

**As an agent**, I want a small agOS with a screen of its own for each worktree, where I install, click and break things, so that
nothing is left behind, and no two agents fight for a screen or a port. It is not a wall against an attacker: the agent outside of
it is root.

| | Done when | |
|---|---|---|
| S8.1 | A box with a screen is ready in 2 s or less, without root and without a download, and uses 80 MB or less | ✅ |
| S8.2 | An agent takes a screenshot in 0.5 s or less, clicks, types and drags, like in T3OS. A page moves at 30 frames a second, also when nobody watches. You can watch and take over | ✅ |
| S8.3 | An agent installs a graphical app from nixpkgs, npm, pip and an AppImage, starts it and sees its window. Chromium keeps its sandbox. Only the Nix store and the package caches of the machine keep the download | ✅ |
| S8.4 | Two boxes of one project both use port 3000, and each moves only its own mouse. Files in the worktree belong to the agent, and `git commit` works | ✅ |
| S8.5 | After a box is thrown away, its agent is killed, its start fails or the power is cut, no process, mount, port, container or file of it is left | ✅ |
| S8.6 | A restart of GOAT, an update, a cleanup, or `podman system reset` by another agent ends no box. When a box has no memory left, only its biggest program ends, and the agent hears why | ✅ |
| S8.7 | CI publishes the box as an image, for computers that keep their own Linux. Stock Podman runs it without root, and `agos-check` passes in it, except for what needs a whole machine. It has no Claude Code, whose license does not allow that: the box gets it from its maker | ⬜ |
| S8.8 | A project in the config names the tools, memory, ports, keys and start command of its box, and each new worktree gets them | ⬜ |
| S8.9 | `agos box record` makes a video of what an agent did, from single pictures: each step has a subtitle, the pointer moves to its place, keys and actions show in a corner and fade away, and the view goes near a click, a marked area or a new message. Ten steps render in 10 s or less, into 2 MB or less, and no picture goes to the agent | ✅ |
| S8.10 | `agos box run --ubuntu` starts an Ubuntu 26.04 box in 2 s or less, without root or a download. S8.2, S8.4, S8.5 and S8.6 hold in it too | ⬜ |
| S8.11 | In the Ubuntu box, an agent installs an `apt` package, a `.deb`, and a Python package that fails on Nix. A second box reuses the downloads | ⬜ |
| S8.12 | CI builds, tests and signs the image of the Ubuntu box from pinned versions. It contains no keys or logins, and it arrives with the agOS update | ⬜ |
| S8.13 | Given a project that fails on Nix, an agent picks the Ubuntu box without being told, and finishes the task | ⬜ |

## S9. CI, releases and updates

**As the owner**, I want changes, releases and updates that test and install themselves, so that all machines stay new without me.

| | Done when | |
|---|---|---|
| S9.1 | Each job of a pull request ends in 4 minutes or less, and each eval, which compares its speed with `main`, in 8, with the job `rules` before it and not counting the wait for a free computer. Then one list shows every failure. Docs start no OS build, and `main` does not test the same files again | ✅ |
| S9.2 | A machine with `auto_update` installs a release in 15 minutes or less, and goes back if `agos-check` fails | ⬜ |
| S9.3 | Merging the release pull request makes the release with its signed base systems, the changelog, the version in the README and the docs page | ⬜ |
| S9.4 | Once a week, new nixpkgs and Blood versions arrive as tested pull requests | ⬜ |
| S9.5 | Every night, an empty computer installs the newest release as a machine does. When that, a release, an update or the docs fail, an issue says so until they work again | ⬜ |

## S10. Real machines

**As the owner**, I want an empty machine to join the fleet with one question, and a good change to reach all machines, so that they
stay the same.

| | Done when | |
|---|---|---|
| S10.1 | An empty machine runs agOS 15 minutes or less after the installer starts. A person confirms the disk, and nothing else | ✋ |
| S10.2 | One minute after its first start, it has its tools, home profile and API keys. A stick that somebody finds later opens nothing | ⬜ |
| S10.3 | A change that passed on one machine runs on every other running machine in 60 s or less, and on the others 2 minutes after their start. Each checks it and goes back by itself. One command shows the version of each | ⬜ |
| S10.4 | On the GTX 1060 machine, `nvidia-smi` works outside and inside a box | ⬜ |
| S10.5 | **Without a stick:** `installer/remote USER@HOST` puts agOS over SSH on a machine that runs another Linux. A person confirms the disk, and nothing else. It loads and checks all that it needs before it erases the disk. Until then, every failure, hang or lost connection brings the old Linux back. After that, an agOS that nobody can reach gives way to the installer, which answers SSH | ✋ |
| S10.6 | That machine is away for 15 minutes or less, plus the copy of the files. It keeps its name, SSH host key, tailnet login, and GOAT with its threads and logins. A rule picks the files, and what stays behind is in a list before the erase. Work that is not in Git on a server is never on that list | ✋ |
| S10.7 | That stick installs the next machine with no question, or one key when its disk has data, and never erases agOS by itself | ✋ |

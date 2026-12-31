# agOS specification

agOS is a Linux distribution for a **fleet of computers on which coding agents work alone**. It has its
own core, forked from NixOS. You configure it in Blood. Ready-made packages come from nixpkgs.

**Goal:** by 2027-03-14, three of the owner's machines run agOS. An agent changes a machine in
2 seconds and can undo any change. A person is needed only to sign in and to erase a disk.

## Use case

You have a few computers, old and new. On each one runs GOAT 2
or a similar program. It starts many agents at once, each in its own Git worktree, and they work for
hours with nobody there. From that follows what agOS must do:

| Agents need | Without agOS | Section |
|---|---|---|
| To try things: install an app, open a browser, look at it, fix it, throw it away | Leftovers fill the machine, and two agents fight for one screen and one port | S8 Boxes |
| To change the machine itself, also when they make mistakes | A rebuild takes 10 s, and a bad change locks everybody out | S3, S5 |
| Never to wait for an answer | A password, a permission question or a login stops the work until morning | S4, S7 |
| To share a small computer | One build takes all memory and ends the other agents | S6 |
| The same machine everywhere | Tools, settings and keys differ on each computer | S3, S7, S10 |

**How we work:** each criterion below has a test that reports its ID. An agent works in a `/goal`
session until `dev/goals M0` passes, and a person decides only what this file does not. Rules that a
script can check are in `dev/rules`, not in text.

**The metric: edit to live.** Seconds from a saved edit to a running system that passed
`agos-check`, 95 of 100 times, on the reference box: Intel i3-4160 from 2014, 8 GB RAM, SSD, BIOS.

| Step | NixOS today | Tried by hand | Target |
|---|---|---|---|
| Check the config | none | 0.04 s | 0.1 s |
| Make the new system | 8.2 s | 1.1 s | 0.5 s |
| Switch to it | 2.0 s | 2.0 s | 0.9 s |
| Check the machine | none | 1.2 s | 0.5 s |
| **Edit to live** | **10.2 s, unchecked** | **4.3 s** | **2 s** |

✅ has a passing test · ✋ passes a test that is too long for a pull request, so somebody runs it by hand · ⬜ not built yet

## Milestones

| | Date | Done when |
|---|---|---|
| **M0 Fast loop and fork** | 2027-01-03 | S1.1 to S1.3, S2.1 to S2.3, S4.1 to S4.5, S9.1 |
| **M1 Blood builds the system, and agents get boxes** | 2027-01-31 | S1, S2.4, S2.6, S3, S5.1 to S5.3, S8.1 to S8.6 |
| **M2 First real machine** | 2027-02-21 | S4.6, S5, S6, S7, S8, S9, S10.1, S10.2, S10.5, S10.6 |
| **M3 Fleet** | 2027-03-14 | S2, S4, S10 |

## S1. Fast loop for agents that build agOS

| | Done when | |
|---|---|---|
| S1.1 | `dev/vm` boots a VM and checks it in 45 s or less, when nothing must be downloaded | ✅ |
| S1.2 | `dev/vm` applies an edit of the config to the running VM and checks it in 3 s or less. When the base system changes too: 15 s | ✅ |
| S1.3 | One run shows every failure. A bad config says everything that is wrong with it and how to fix it, and writes nothing | ✅ |
| S1.4 | A pull request that makes edit to live 10% slower fails. Both versions take turns on the same computer, because seconds from two runs cannot be compared | ✅ |
| S1.5 | Agents in two worktrees run `dev/check` and `dev/vm` at the same time, and each gets the result of its own code | ✅ |
| S1.6 | `dev/try` keeps a commit that passes all checks and is faster, takes back any other, and writes one line to a log. So an agent can look for speed all night | ✅ |

## S2. Our own core (`core/`)

| | Done when | |
|---|---|---|
| S2.1 | The NixOS core is in this repository, with only the modules that agOS uses. Removing the rest changed no byte of the finished systems | ✅ |
| S2.2 | No machine compiles a package. They come from the official cache, and Claude Code and Blood as ready-made downloads | ✅ |
| S2.3 | A weekly update merges upstream into our fork and keeps our changes. A conflict stops it | ✅ |
| S2.4 | CI builds one signed **base system** for each release: kernel, drivers, services. A machine downloads it without an account, checks who signed it, keeps its config, and never evaluates Nix | ✅ |
| S2.5 | Tools, services, users, network and SSH are in Blood. The number of Nix modules in `core/` never goes up | ⬜ |
| S2.6 | The base system takes 1.8 GB or less on the disk, with everything for boxes and Blood. A new part has to be worth its size | ✅ |

## S3. Blood configures the machine (`config/`, `schema/`, `compose/`)

Blood reads the config, takes the base system, and makes a new one with your tools, services and
settings. It writes the files itself and no Nix code, so there is nothing to translate and nothing
to evaluate. Packages are the same store paths as in NixOS, so new nixpkgs versions keep working.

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

A service that our core does not have is a few lines of Blood: the program, its user, its files. Or it
runs as a container. NixOS modules from outside our core are not an option, because then a machine
needs the Nix language again. A patched package or a new kernel is built once by CI, and not by each
machine.

## S4. Made for agents (from T3OS)

| | Done when | |
|---|---|---|
| S4.1 | SSH takes a key and no password. An agent never waits for a `sudo` password | ✅ |
| S4.2 | Every tool in the config starts, and so does a program that was not made for NixOS | ✅ |
| S4.3 | It never sleeps, has 524,288 file watchers, and keeps `/tmp` on disk | ✅ |
| S4.4 | A program that eats all memory dies, and SSH still answers | ✅ |
| S4.5 | An agent runs a Podman container without root | ✅ |
| S4.6 | The `agos` commands, services and boxes work without `sudo` | ⬜ |
| S4.7 | In one week on the fleet, people were needed only to sign in and to erase a disk. `agos log --people` lists each time | ⬜ |

**No question ever waits for a person.** agOS answers at once, yes or no. A "no" names the line of the
config that would allow it, and an agent may propose that line in a pull request.

| Where | An agent may, without asking | Refused at once | Needs a person |
|---|---|---|---|
| In its box | Everything: be root, install, use the browser, the internet and any port | More memory than the box has | |
| On its machine | `sudo`, change the config, undo, start services and jobs | A key that its project does not list. Deleting work that is not pushed. Keeping a system that fails `agos-check` | Erasing a disk |
| On the fleet | Send a change that passed on its own machine. Undo on another machine | A change that no machine has passed | Signing in |
| On GitHub | Branches, pull requests, and merging when `ci` is green | Pushing to `main`, or merging a red one | |

## S5. Repairs itself

| | Done when | |
|---|---|---|
| S5.1 | After a switch, another machine must be able to log in. If none can, the old system is back in 90 s or less, also when the program that switched was killed. A machine that is alone tests itself | ⬜ |
| S5.2 | `agos undo --on MACHINE` takes 10 s or less from any other machine, also when its config, its `agos` command, a store path or its SSH server is broken. Then the agent there fixes the config and applies it again | ⬜ |
| S5.3 | A service of an agent goes on after its session, and the machine can say who started it and why. GOAT 2 is such a service, with its version in the config: an update, a switch or one killed program ends no other agent | ⬜ |
| S5.4 | A new system becomes the default only after it started and passed `agos-check`. Before that, the last good one starts by itself, with UEFI and with BIOS | ⬜ |
| S5.5 | After a hang, it restarts in 60 s or less. A broken watchdog turns itself off | ⬜ |
| S5.6 | A new kernel starts when no agent works, with S5.4 as the way back. We do not use kexec | ⬜ |
| S5.7 | `agos repair` finds every damaged store path and gets it again from the cache, the release or another machine | ⬜ |

## S6. Shares and cleans up

| | Done when | |
|---|---|---|
| S6.1 | One agent runs 16 workers and three run 4 each: every agent gets at least half of its fair share, and SSH answers in 1 s or less | ⬜ |
| S6.2 | Four jobs that need more memory than there is wait in a queue. None is killed, and all finish at least 20% sooner than without the queue | ⬜ |
| S6.3 | Below 15% free disk, it deletes old systems, boxes, caches and build folders until 25% is free, and logs each one | ⬜ |
| S6.4 | It never deletes the running system, the last good one, or work that is not in Git on a server. That includes files that Git ignores, such as `.env` | ⬜ |
| S6.5 | An agent that waits for 10 minutes gives back half of its memory, and answers again in 1 s or less | ⬜ |
| S6.6 | A second worktree of a project with 500 MB of dependencies is ready in 5 s or less, without network, and takes 50 MB or less | ⬜ |

## S7. Sign-in and keys on all machines

You change a key in one place, and every machine has it. What may be copied depends on its kind:

| Kind | Examples | On all machines? |
|---|---|---|
| Never changes by itself | API keys, the one-year token of `claude setup-token`, a GitHub token that does not expire | **Yes.** Encrypted in a private repository, in the [sops](https://github.com/getsops/sops) format. Each machine opens it with its own key |
| Renews itself | Codex, the normal Claude login | **No.** When one machine renews it, all copies stop working. One sign-in for each machine, by code and without a browser there |
| Belongs to one machine | SSH keys, browser sessions | **No.** Each machine makes its own. The config lists the public halves |

So four machines need one Claude sign-in a year, one GitHub sign-in and four Codex codes.

| | Done when | |
|---|---|---|
| S7.1 | An agent uses a key of its project in 1 s or less, without seeing it: `agos key run NAME -- COMMAND` | ⬜ |
| S7.2 | A test key is in no repository, store, log, agent session or box as plain text, also after a command printed its whole environment | ⬜ |
| S7.3 | A changed key works on every running machine in 30 s or less, without a new system, and on the others 60 s after their start. `agos undo` never brings an old key back | ⬜ |
| S7.4 | `agos forget MACHINE` locks a machine out of the network and of all new keys in 60 s or less, and lists every key that it knew until each is replaced | ⬜ |
| S7.5 | One command shows every login of all machines, and says 14 days ahead what ends. When the provider gives no date, it shows a real test from the last 24 hours | ⬜ |
| S7.6 | One page has all sign-ins that wait, on all machines, and makes each code when you open it. One that fails or shows a captcha stops no other | ⬜ |
| S7.7 | A login that renews itself is refused in the repository of keys, with the kind to use instead | ⬜ |

## S8. Boxes (`boxes/`)

A session works in its Git worktree on the machine. For all that could leave something behind, it gets
a **box**: a small agOS in rootless Podman, with a screen of its own.

| Question | Answer | Because |
|---|---|---|
| One box for what? | For each session, started when the agent first needs it | With one for a project, two agents move the same mouse and want the same port. With one for a command, the installed app is gone each time |
| What does the project say? | Its tools, memory, keys and start command, in the config | Every new session gets the same box |
| What is shared? | The Nix store, read-only, and the package caches | So a box needs no image and no download. An app that is installed once is there for all |
| Where do apps come from? | `agos box add NAME` for nixpkgs, and npm, pip and AppImages as on any Linux | The list of packages of the machine has the store paths, so the first app is there in 3 s. To read nixpkgs takes 17 s |
| What is private? | Home, browser profile, `/tmp`, network, ports, screen | Agents do not meet |
| Where is the work? | In the worktree, on the machine | So a box can always be thrown away |
| When does it go? | With its worktree, or 30 minutes after its last use | Sessions stop and go on |
| Who runs it? | A systemd unit of its own, with a memory limit | A box that GOAT starts would end when GOAT restarts |

Measured on the reference box: ready in 0.5 s, 1.1 s for the first one after a start, 30 MB of memory,
a screenshot in 0.2 s, thrown away in 0.5 s with nothing left. With Chromium: 200 MB, tried by hand.

| | Done when | |
|---|---|---|
| S8.1 | A box with a screen is ready in 2 s or less, without root and without a download, and uses 80 MB or less | ✅ |
| S8.2 | An agent takes a screenshot in 0.5 s or less, clicks, types and drags, like in T3OS. A page moves at 30 frames a second, also when nobody watches. You can watch and take over | ✅ |
| S8.3 | An agent installs a graphical app from nixpkgs, npm, pip and an AppImage, starts it and sees its window. Chromium keeps its sandbox. The machine is the same as before | ✅ |
| S8.4 | Two boxes of one project both use port 3000, and each moves only its own mouse. Files in the worktree belong to the agent, and `git commit` works | ✅ |
| S8.5 | After a box is thrown away, its agent is killed, its start fails or the power is cut, no process, mount, port, container or file of it is left | ✅ |
| S8.6 | A restart of GOAT, an update, a cleanup, or `podman system reset` by another agent ends no box. When a box has no memory left, only its biggest program ends, and the agent hears why | ✅ |
| S8.7 | CI publishes the box as an image, for computers that keep their own Linux. Stock Podman runs it without root, and `agos-check` passes in it, except for what needs a whole machine. It has no Claude Code, whose license does not allow that: the box gets it from its maker | ⬜ |

A box keeps agents apart and the machine clean. It is not a wall against an attacker: the agent
outside of it is root.

## S9. CI, releases and updates

| | Done when | |
|---|---|---|
| S9.1 | A pull request gets every failure at once, in 4 minutes or less. Docs start no OS build, and nothing is tested twice | ✅ |
| S9.2 | A machine with `auto_update` installs a release in 15 minutes or less, and goes back if `agos-check` fails | ⬜ |
| S9.3 | Merging the release pull request makes the release, the changelog, the version in the README and the docs page | ⬜ |
| S9.4 | Once a week, new nixpkgs and Blood versions arrive as tested pull requests | ⬜ |

## S10. Real machines

| | Done when | |
|---|---|---|
| S10.1 | An empty machine runs agOS 15 minutes or less after the installer starts. A person confirms the disk, and nothing else | ⬜ |
| S10.2 | One minute after its first start, it has its tools, home profile and API keys. A stick that somebody finds later opens nothing | ⬜ |
| S10.3 | A change that passed on one machine runs on every other running machine in 60 s or less, and on the others 2 minutes after their start. Each checks it and goes back by itself. One command shows the version of each | ⬜ |
| S10.4 | On the GTX 1060 machine, `nvidia-smi` works outside and inside a box | ⬜ |
| S10.5 | **Without a stick:** one command, `installer/remote USER@HOST`, puts agOS over SSH on a machine that runs another Linux, with nobody there. A person confirms the disk, and nothing else. It loads and checks all that it needs before it erases the disk. Until then, every failure, hang or lost connection brings the old Linux back. After that it needs no connection, and an agOS that nobody can reach gives way to the installer, which answers SSH | ⬜ |
| S10.6 | That machine is away for 15 minutes or less, and the time that the copy of the files takes. It comes back with its name, SSH host key, tailnet login, and GOAT with its threads and logins. No agent picks files: a rule does, and all that it leaves behind is in a list before the disk is erased. Work that is not in Git on a server is never on that list | ⬜ |
| S10.7 | The stick that installed one machine installs the next one with no question, or with one key when its disk has data. It never erases a machine that runs agOS by itself | ⬜ |

## Decisions

| Decision | Because |
|---|---|
| Fork the NixOS core, not the packages | The core decides the speed. 100,000 packages are already built in the official cache, and a changed one would compile on your machine |
| Build in two parts: a base from CI, and the machine's own part in Blood | Only this removes the Nix evaluation from the machine. The language alone does not: one change took 3.67 s to evaluate from Nix, and 3.64 s from JSON |
| Move from Nix to Blood step by step | The system boots and passes its tests after every step |
| The tools of a config have a folder of their own, before the one of the base | Adding them to the folder of the base copies its 2,500 links. That took 0.29 s, and this takes 0.04 s |
| Services of a config are in a folder that systemd reads before its own (`units` in the system) | Adding them to the folder of the base copies its 440 links. The switch looks only at what we made, so NixOS's own, which takes 2 s, runs only for a new base |
| Open ports have their own chain in the firewall | One write changes all of them in 0.03 s. A reload of the firewall takes 0.7 s |
| The boot menu names the default system, and not one version of it | So a change or an undo writes one link and never the boot loader |
| A config runs in the virtual machine that Blood has for tests | To build it as a program, each machine would need 2 GB of C compiler. This way it also cannot read a file, the clock or the network, so the same config always means the same machine |
| CI lists the 77,000 packages that the official cache has, once for each nixpkgs version | A config names any of them, and the machine downloads it. To make this list, Nix needs 2 minutes and 12 GB of memory. A machine finds a name in it in 0.01 s |
| Services in Blood only, no NixOS modules from outside | Every change stays live in seconds. The cost: we write the few lines for a service that nixpkgs has a module for |
| Agents merge when `ci` is green | A person who approves each change is the slowest part. Any change can be taken back |
| Two repositories | This public one has the system. A private one has your machines and encrypted keys, and names the agOS release that they run |
| Keep the Nix store and its daemon | They give undo, cleanup and signed downloads. They are not the slow part |
| systemd stays | Services, limits, queues and logs that agents already know |
| The files of a config are in the system that it made | An update applies them to the next base system, and an agent that repairs a machine reads what it should be |
| Two bases that name no machine, for UEFI and for BIOS | The installer copies a finished system, and the new machine evaluates nothing. Its name, SSH keys and time zone come from its config, like its tools |
| Machines from the installer have the firmware for the parts of a PC only, and a release has it in a file of its own | All of `linux-firmware` takes 785 MB, and this takes 426 MB. The official cache does not have our smaller one, and few releases change it, so a machine downloads that file only when it has another firmware |
| The console logs in by itself on a machine from the installer | There is no password that somebody could type. Who has the keyboard could start another system anyway |
| Each machine downloads GOAT 2, T3 Code and Orca from their makers, into the home of the agent | They change more often than agOS, and their names and licenses belong to others. The machine takes only the files that agOS was tested with |
| Each machine downloads Claude Code from its maker | Its license does not let us give it away. Nix on the machine takes only the file that CI has tested |
| Podman stays stock | We only need our own box. We fork it when we have a patch that it needs |
| Agents work on the machine, and only try things in a box | GOAT starts them there, in worktrees that must outlive a box |
| The stick is the configuration of the installer | Another computer, a server or an account would have to exist first. The first install writes the answers on the stick, and you can edit them on any computer |
| The installer never evaluates Nix, and its page is a web page in Chromium | The stick has a finished system, so an install needs a copy and one small config. Chromium also draws without a graphics driver, and an agent can test the page |
| Agents are root | Questions stop the work. The cost: an agent can read every key on its machine |
| A machine without a stick starts the installer once from its old boot menu, in memory | The old Linux stays the default until the disk is erased, so a restart is the way back. t3os was put on a machine this way in December 2026. There, an image was made for the disk of each machine and tried in a VM, which took hours, and an agent chose what to restore. Here the installer is the same for all machines, and rules choose |
| All downloads and the check of the config come while the old Linux still works. The installer checks them again in memory | A slow line does not make the machine be away for longer, and most failures need no restart |
| The files of the user go to the computer that runs the command, and small ones stay in memory too | A power cut after the erase loses nothing, and GOAT is back without a connection |

## Parts

We looked at about 60 projects in December 2026, and tried to refute each choice. Before you add
something, look here. "Take" is used as it is. "Copy" is an idea or a few files, with their license.

| Part | | For | Why, and what to watch |
|---|---|---|---|
| [Podman](https://github.com/podman-container-tools/podman) with `--rootfs FOLDER:O` | Take | S8 | A box without an image. A failed start leaves a mount until `podman rm` (its issue 30256) |
| [TigerVNC](https://github.com/TigerVNC/tigervnc) and openbox | Take | S8 | One program is screen and viewer. Without a viewer, apps that wait for each frame get one a second, so keep a silent one connected |
| [T3OS](https://github.com/pingdotgg/t3os) desktop tools | Copy | S8.2 | Mouse, keyboard and the MCP server, with the hard cases solved. MIT. Codex finds the server by itself. Claude Code needs `claude mcp add` for each user: a server for the whole machine would turn off all others |
| [agent-box](https://github.com/0xferrous/agent-box) | Copy | S8.4 | The mounts that make Git and Nix work in a box |
| The list of desktop libraries in nixpkgs (`appimageTools`) | Take | S8.3 | What AppImages expect. Boxes give it to all programs that are not from nixpkgs. Most of it comes with Chromium, so it is no extra download. `libxcb-cursor` is missing there, and Qt 6 needs it |
| [Playwright](https://github.com/microsoft/playwright-cli) | Take | S8.2 | Page text costs fewer tokens than pictures. Only in a box, and turn Chromium's sandbox on: it is off there |
| [sops](https://github.com/getsops/sops), age, and `sops-install-secrets` of [sops-nix](https://github.com/Mic92/sops-nix) | Take | S7 | No server and no Nix evaluation. Keys stay out of the system, or undo would bring an old one back |
| [clan](https://clan.lol) vars | Copy | S7 | The config says how each key is made and when it ends |
| [Tailscale](https://tailscale.com) with tags | Take | S5.2, S10 | A second door when the SSH server is broken. A machine without a tag drops out after 180 days |
| [deploy-rs](https://github.com/serokell/deploy-rs) | Copy | S5.1 | Keep a system only after a login from outside. A systemd timer does it here |
| Boot counting of systemd-boot, one-time entries of GRUB | Take | S5.4 | Both are in our core. GRUB needs a small ext4 `/boot` |
| One file in a GitHub release as a Nix cache | Take | S2.4 | No server and no account. Without Claude Code in it |
| systemd slices with a queue (`ConcurrencySoftMax`) | Take | S6.1, S6.2 | Counts jobs and not memory, and a job that waits for its own job can stop for ever |
| zswap instead of zram | Try | S6.5 | Moves the memory of waiting agents to the disk and counts it for the right one. First repeat S4.4 with it |
| [sccache](https://github.com/mozilla/sccache) | Take | S6.6 | Shares compiled Rust between worktrees. In client mode, or it leaves the memory limits |
| [pi-autoresearch](https://github.com/davebcn87/pi-autoresearch) | Copy | S1.6 | Checks before "keep", repeat when the gain is near the noise, a log that survives a revert |
| [zizmor](https://github.com/zizmorcore/zizmor) | Take | S9 | Finds unsafe workflows |

**Not used:** comin, colmena, home-manager and disko (they evaluate Nix on the machine or do more than
we need), secret servers (one more thing that must be up), distrobox and toolbx (they join the machine
instead of keeping it clean), microvm.nix (512 MB for each), earlyoom, systemd-oomd and other
schedulers (they end agents or ignore their shares), snapshots of the test VM (they break when the
store changes), CI caches (the official cache already has almost everything).

**Not solved yet:** a hang before systemd starts (S5.5) · how a box gets a key that its agent does not
see (S7.1) · which rule ends the jobs of an agent that was killed. Its box ends 30 minutes after the
last use.

**Learned from:** [finix](https://github.com/finix-community/finix),
[not-os](https://github.com/cleverca22/not-os) and [NixNG](https://github.com/nix-community/NixNG)
(own cores on nixpkgs packages), [system-manager](https://github.com/numtide/system-manager)
(services without NixOS).

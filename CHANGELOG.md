# Changelog

## [0.3.0](https://github.com/datamonsterr/agOS/compare/v0.2.0...v0.3.0) (2027-01-02)


### Features

* a home profile runs services of its user, and steps after a change ([#92](https://github.com/datamonsterr/agOS/issues/92)) ([4da8ff3](https://github.com/datamonsterr/agOS/commit/4da8ff39827885d5ff84f0ae5208c6bd8d0c66d8))
* a home profile sets the shell, variables and project environments ([#56](https://github.com/datamonsterr/agOS/issues/56)) ([87d486d](https://github.com/datamonsterr/agOS/commit/87d486da670c1a0c04d267088022b702813ee0fb))
* a home profile writes the settings of any program, and brings whole folders ([#29](https://github.com/datamonsterr/agOS/issues/29)) ([ae62e47](https://github.com/datamonsterr/agOS/commit/ae62e47475c5b17d536b27f472e3902a0e69d482))
* a machine can be made of parts, and only what changed goes live ([#32](https://github.com/datamonsterr/agOS/issues/32)) ([697294a](https://github.com/datamonsterr/agOS/commit/697294a242a71afecfbfbce5fe193b0853186537))
* a profile in the config sets up Git and files in the home folder ([#25](https://github.com/datamonsterr/agOS/issues/25)) ([9689093](https://github.com/datamonsterr/agOS/commit/96890936332459788e59bc17e30c620395075a81))
* a service gets a key by its name, and the new one after a change ([#72](https://github.com/datamonsterr/agOS/issues/72)) ([16f8849](https://github.com/datamonsterr/agOS/commit/16f88499aa7af268a4eb4a396f1c0a31ad748598))
* add Chromium CDP endpoint, port forwarding, and opt-in browser profiles to boxes ([#45](https://github.com/datamonsterr/agOS/issues/45)) ([7742970](https://github.com/datamonsterr/agOS/commit/7742970d78c9d10c37c7792a68318e759d121d48))
* add PostgreSQL 18 and Redis databases for projects ([#115](https://github.com/datamonsterr/agOS/issues/115)) ([ef31cd6](https://github.com/datamonsterr/agOS/commit/ef31cd6b1b785c37c0222377aeadca61c93cb86d))
* agos box record makes a small demo video of what an agent did ([#28](https://github.com/datamonsterr/agOS/issues/28)) ([5528292](https://github.com/datamonsterr/agOS/commit/5528292823ee1be856c26d64dd232b7778328f71))
* agOS installs itself on a machine, from a USB stick or over SSH ([#27](https://github.com/datamonsterr/agOS/issues/27)) ([c422db8](https://github.com/datamonsterr/agOS/commit/c422db8a7af677ca6ad4bfdb4ee6c9e13f14ae98))
* apply environment variables, time zone, and language across the machine ([#91](https://github.com/datamonsterr/agOS/issues/91)) ([d7df13e](https://github.com/datamonsterr/agOS/commit/d7df13e6da004134e0e967451bda864bb18e7ac7))
* back up folders and databases on a schedule and restore individual files ([#94](https://github.com/datamonsterr/agOS/issues/94)) ([2604102](https://github.com/datamonsterr/agOS/commit/26041022e352bf5e4b75cba09ed383f54899e338))
* build for arm64 and run AppImages without FUSE ([#122](https://github.com/datamonsterr/agOS/issues/122)) ([ddd40f5](https://github.com/datamonsterr/agOS/commit/ddd40f53d0e019dcd46ef537b898a652525388a9))
* declarative multi-account SSH config, known_hosts, and per-folder Git signing ([#48](https://github.com/datamonsterr/agOS/issues/48)) ([6f9c840](https://github.com/datamonsterr/agOS/commit/6f9c840c0f4218e1ee205b61f19026f8f9800c50))
* export rootless Podman DOCKER_HOST and add docker-compose ([#46](https://github.com/datamonsterr/agOS/issues/46)) ([1c1d20b](https://github.com/datamonsterr/agOS/commit/1c1d20bfbbd335ca5e392bff45a0c7318d1e2741))
* files in /etc with an owner, kernel settings, modules, folders and device rules go live in a switch ([#55](https://github.com/datamonsterr/agOS/issues/55)) ([9d81b37](https://github.com/datamonsterr/agOS/commit/9d81b3798be1cd2c22ab7aac53f65e4585a9523e))
* install agent plugins, skills and folders from pinned archives ([#102](https://github.com/datamonsterr/agOS/issues/102)) ([2af8921](https://github.com/datamonsterr/agOS/commit/2af89212394f02f039da382f039c8f32bc5bdb03))
* one place sets up Claude Code, Codex and OpenCode ([#71](https://github.com/datamonsterr/agOS/issues/71)) ([a4165d8](https://github.com/datamonsterr/agOS/commit/a4165d8a29bf6065d881e1263de41717761e527c))
* port ranges, UDP and sources in the config, and published container ports stay closed until it opens them ([#76](https://github.com/datamonsterr/agOS/issues/76)) ([56d35d0](https://github.com/datamonsterr/agOS/commit/56d35d0f9249fecb8a2e853363ed7f8b964fbfd4))
* run a container image as a service and undo an upgrade offline ([#95](https://github.com/datamonsterr/agOS/issues/95)) ([bb4731d](https://github.com/datamonsterr/agOS/commit/bb4731d991a91c3e1130d78ba8ea07077f66403b))
* services with sockets, watched paths, variables and a hook for failures ([#41](https://github.com/datamonsterr/agOS/issues/41)) ([c5fc57f](https://github.com/datamonsterr/agOS/commit/c5fc57f8b5169e0a6f51c3e8de5c0d1c9d4dfe4b))
* set Nix caches, limits and build machines in the config, checked before anything changes ([#90](https://github.com/datamonsterr/agOS/issues/90)) ([5e0eb92](https://github.com/datamonsterr/agOS/commit/5e0eb9216d2ee546f22a2dd0873ae147b210fbd2))
* support archive downloads and unattended OpenCode ([#49](https://github.com/datamonsterr/agOS/issues/49)) ([3137973](https://github.com/datamonsterr/agOS/commit/3137973c0121401371dcefbabd7dcb6ad5e7c856))
* support phone testing, device groups, arm64 binfmt, and opt-in box devices ([#50](https://github.com/datamonsterr/agOS/issues/50)) ([9bef0e8](https://github.com/datamonsterr/agOS/commit/9bef0e86fe28922112a1880f0c24a453e6ede504))
* the plan of an install over SSH names the container ports that agOS keeps closed ([#93](https://github.com/datamonsterr/agOS/issues/93)) ([cdc0e4c](https://github.com/datamonsterr/agOS/commit/cdc0e4c035952263cce4a206e465b5062b8b871a))
* trust custom certificates, add host names and choose fonts on the machine and in new boxes ([#101](https://github.com/datamonsterr/agOS/issues/101)) ([2358f23](https://github.com/datamonsterr/agOS/commit/2358f2316e1132a367256d763e506813eb3c8abb))
* zero-option Omarchy-style offline installer with preinstalled agents, MCPs, and auto-updates ([#126](https://github.com/datamonsterr/agOS/issues/126)) ([13a3b9d](https://github.com/datamonsterr/agOS/commit/13a3b9d2543f6bf158e51d539adf051b10b93fe0))


### Bug Fixes

* a broken list of open ports leaves the firewall closed ([#30](https://github.com/datamonsterr/agOS/issues/30)) ([88c9d79](https://github.com/datamonsterr/agOS/commit/88c9d795dc4c981e50c4dbe93bf43436b6f3d23c))
* a download that fails does not make a machine give up a release ([#34](https://github.com/datamonsterr/agOS/issues/34)) ([3ef3103](https://github.com/datamonsterr/agOS/commit/3ef3103372faf056e82237074ef86874ae3b7d0e))
* a slow start of a test VM does not refuse a pull request any more ([#24](https://github.com/datamonsterr/agOS/issues/24)) ([4031227](https://github.com/datamonsterr/agOS/commit/403122797f6316051ce1949ffbfb46e93e686e7f))
* add host /bin/bash, expand nix-ld libs, and set PLAYWRIGHT_BROWSERS_PATH ([#44](https://github.com/datamonsterr/agOS/issues/44)) ([7c56592](https://github.com/datamonsterr/agOS/commit/7c56592af225087b4e6f3742b86cb193098cd978))
* agos apply gets Claude Code without asking the caches first ([#62](https://github.com/datamonsterr/agOS/issues/62)) ([4f12f29](https://github.com/datamonsterr/agOS/commit/4f12f294b23cdb591e48d70dd59c2f24da1585ab))
* agos apply no longer hangs now and then while it downloads Claude Code ([#61](https://github.com/datamonsterr/agOS/issues/61)) ([f719f1b](https://github.com/datamonsterr/agOS/commit/f719f1b72c80cd5a800d2bd784327f3044f349dc))
* agos apply no longer locks you out or goes back now and then ([#65](https://github.com/datamonsterr/agOS/issues/65)) ([657ce76](https://github.com/datamonsterr/agOS/commit/657ce76676814e72094ce2b0e630ed9aa18a3de6))
* an apply no longer goes back when a removed job ends at that moment ([#117](https://github.com/datamonsterr/agOS/issues/117)) ([f23710b](https://github.com/datamonsterr/agOS/commit/f23710b892fde33b5d3da1db1faabfa677b48163))
* building the stick no longer hangs now and then, and its test passes in every country ([#73](https://github.com/datamonsterr/agOS/issues/73)) ([7fa411e](https://github.com/datamonsterr/agOS/commit/7fa411e3922296f959d3c5e842b3d1ce63ea2321))
* dev/check passes on another computer, so dev/try keeps commits there ([#38](https://github.com/datamonsterr/agOS/issues/38)) ([e2ffb77](https://github.com/datamonsterr/agOS/commit/e2ffb771e09f831b41322bc792d54ac694f3c5de))
* dev/vm never talks to the VM of another worktree ([#36](https://github.com/datamonsterr/agOS/issues/36)) ([bbaa427](https://github.com/datamonsterr/agOS/commit/bbaa4272e24c6bd30144b7c6543528b7399c51c7))
* dev/vm reaches only its own VM, also after the launcher of the VM died ([#39](https://github.com/datamonsterr/agOS/issues/39)) ([57ec101](https://github.com/datamonsterr/agOS/commit/57ec1010bb9fe6114b7cfdc778a9f356bf9a433f))
* the lock of a switch is there from the start of the machine ([#83](https://github.com/datamonsterr/agOS/issues/83)) ([dce98dc](https://github.com/datamonsterr/agOS/commit/dce98dc07b51c5de249ee2859d174cce14fc7ae8))
* validate home/ssh/config with ssh -G before switching ([#60](https://github.com/datamonsterr/agOS/issues/60)) ([c9d3d6c](https://github.com/datamonsterr/agOS/commit/c9d3d6c3f4740964db586a5ae00153050f9c99b9))

## [0.2.0](https://github.com/datamonsterr/agOS/compare/v0.1.0...v0.2.0) (2026-12-31)


### Features

* a box installs apps from nixpkgs, npm, pip and AppImages, and two agents work in one project ([#12](https://github.com/datamonsterr/agOS/issues/12)) ([6b4e347](https://github.com/datamonsterr/agOS/commit/6b4e3470a36eff64bdb0f46808fc5d3a43fa0999))
* a config can have services, timers, files in /etc and open ports ([#14](https://github.com/datamonsterr/agOS/issues/14)) ([eef0c86](https://github.com/datamonsterr/agOS/commit/eef0c868a236de739c00c50de4f97fda66f86eed))
* a config can name every package of the official cache, and agos search finds them ([#9](https://github.com/datamonsterr/agOS/issues/9)) ([9e8e3d6](https://github.com/datamonsterr/agOS/commit/9e8e3d60c9d6a3fae281af577e8b9c9a386e8a41))
* a machine installs a finished, signed base system from a release ([#19](https://github.com/datamonsterr/agOS/issues/19)) ([a0a7a13](https://github.com/datamonsterr/agOS/commit/a0a7a1357606900c86ed8ef2d4ca2a9966a50d06))
* agents see and use the screen of their box, and people can watch ([#8](https://github.com/datamonsterr/agOS/issues/8)) ([9c2b4aa](https://github.com/datamonsterr/agOS/commit/9c2b4aa59c482519a1f95858918fcae99b8909bb))
* agos apply makes a change of the tools live in 2 seconds, and agos undo takes it back ([#5](https://github.com/datamonsterr/agOS/issues/5)) ([5c96a6d](https://github.com/datamonsterr/agOS/commit/5c96a6d49749f0fb670f36be43897bd827938833))
* agos box gives each worktree a small agOS with its own screen ([#4](https://github.com/datamonsterr/agOS/issues/4)) ([8493a54](https://github.com/datamonsterr/agOS/commit/8493a544e56e1c8f646d9f1daf8b33d2fc7287d2))
* complete milestone 0: agents run without questions, and what breaks on main raises an alarm ([#20](https://github.com/datamonsterr/agOS/issues/20)) ([8d97a88](https://github.com/datamonsterr/agOS/commit/8d97a88be4d9eed2f72acb26fbaf2f92fe401d05))
* each machine downloads Claude Code from its maker, and the base system has a size limit ([#13](https://github.com/datamonsterr/agOS/issues/13)) ([5a69400](https://github.com/datamonsterr/agOS/commit/5a69400bdd9c8d43624c350ed3bf12c97169d2b4))
* nothing ends a box but its own agent ([#18](https://github.com/datamonsterr/agOS/issues/18)) ([8d6045c](https://github.com/datamonsterr/agOS/commit/8d6045c170f6a7d32056d5a451f247b5f0086b4b))
* the base system is 2 GB smaller, and a config is evaluated without a C compiler ([#10](https://github.com/datamonsterr/agOS/issues/10)) ([532516d](https://github.com/datamonsterr/agOS/commit/532516d2af69ec6469868bb41020071773bb567e))

## 0.1.0 (2026-12-31)


### Features

* a pull request that makes agOS slower to change is refused ([#3](https://github.com/datamonsterr/agOS/issues/3)) ([6fbd5a5](https://github.com/datamonsterr/agOS/commit/6fbd5a5adbe98a5762f9d969730130f8fcb87c92))
* agOS on its own core, configured in Blood ([7bafee2](https://github.com/datamonsterr/agOS/commit/7bafee21db8048c8da3c43236cafc1fa1a98dc83))
* configure machines in Blood ([dc2f717](https://github.com/datamonsterr/agOS/commit/dc2f717bd86ebf16692309dc10fcfba518840898))
* fork the NixOS core ([5843ab2](https://github.com/datamonsterr/agOS/commit/5843ab2dabf46264108e417c422af9671733baad))

## 0.0.0 (2026-12-30)

The first draft.

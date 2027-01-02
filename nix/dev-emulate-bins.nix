# Tiny offline test binaries for dev/tests/emulate.sh:
# - arm64-id: static aarch64 ELF printing uid/euid/gid/egid and optionally reading argv[1].
# - arm64-sleep: static aarch64 ELF writing argv[1], sleeping 4s, then writing argv[2].
# - arm64-builder: static aarch64 ELF Nix derivation builder writing "built-by-arm64-<argv[1]>\n" to $out.
# - tiny.AppImage: native x86_64 ELF with AI\x02 magic that runs AppRun only when APPIMAGE_EXTRACT_AND_RUN=1.
{
  pkgs,
}:
let
  genArm64 = pkgs.writeText "gen-arm64-bins.py" ''
    import os, stat, struct, sys

    out_dir = sys.argv[1]
    VADDR = 0x400000

    class Asm:
        def __init__(self):
            self.items = []  # ("ins", word) | ("fix", kind, reg_or_cond, label) | ("bytes", b)
            self.labels = {}

        def label(self, name):
            self.labels[name] = len(self.items)

        def emit(self, word):
            self.items.append(("ins", word))

        def data(self, raw):
            # Pad to 4-byte boundary so instructions after stay aligned.
            self.items.append(("bytes", raw))

        def movz(self, rd, imm, shift=0):
            self.emit(0xD2800000 | ((shift // 16) << 21) | ((imm & 0xFFFF) << 5) | rd)

        def movn(self, rd, imm, shift=0):
            self.emit(0x92800000 | ((shift // 16) << 21) | ((imm & 0xFFFF) << 5) | rd)

        def mov(self, rd, rn):
            self.emit(0xAA0003E0 | (rn << 16) | rd)

        def add_imm(self, rd, rn, imm):
            assert 0 <= imm < 4096
            self.emit(0x91000000 | (imm << 10) | (rn << 5) | rd)

        def sub_imm(self, rd, rn, imm):
            assert 0 <= imm < 4096
            self.emit(0xD1000000 | (imm << 10) | (rn << 5) | rd)

        def add(self, rd, rn, rm):
            self.emit(0x8B000000 | (rm << 16) | (rn << 5) | rd)

        def sub(self, rd, rn, rm):
            self.emit(0xCB000000 | (rm << 16) | (rn << 5) | rd)

        def udiv(self, rd, rn, rm):
            self.emit(0x9AC00800 | (rm << 16) | (rn << 5) | rd)

        def msub(self, rd, rn, rm, ra):
            self.emit(0x9B008000 | (rm << 16) | (ra << 10) | (rn << 5) | rd)

        def cmp_imm(self, rn, imm):
            assert 0 <= imm < 4096
            self.emit(0xF100001F | (imm << 10) | (rn << 5))

        def ldr(self, rt, rn, imm=0):
            assert imm >= 0 and imm % 8 == 0
            self.emit(0xF9400000 | ((imm // 8) << 10) | (rn << 5) | rt)

        def str(self, rt, rn, imm=0):
            assert imm >= 0 and imm % 8 == 0
            self.emit(0xF9000000 | ((imm // 8) << 10) | (rn << 5) | rt)

        def ldrb(self, rt, rn, imm=0):
            self.emit(0x39400000 | (imm << 10) | (rn << 5) | rt)

        def strb(self, rt, rn, imm=0):
            self.emit(0x39000000 | (imm << 10) | (rn << 5) | rt)

        def svc(self):
            self.emit(0xD4000001)

        def ret(self):
            self.emit(0xD65F03C0)

        def adr(self, rd, lbl):
            self.items.append(("fix", "adr", rd, lbl))

        def b(self, lbl):
            self.items.append(("fix", "b", 0, lbl))

        def bl(self, lbl):
            self.items.append(("fix", "bl", 0, lbl))

        def bcond(self, cond, lbl):
            self.items.append(("fix", "bcond", cond, lbl))

        def cbz(self, rt, lbl):
            self.items.append(("fix", "cbz", rt, lbl))

        def cbnz(self, rt, lbl):
            self.items.append(("fix", "cbnz", rt, lbl))

        def tbnz(self, rt, bit, lbl):
            self.items.append(("fix", "tbnz", (rt, bit), lbl))

        def stp_fp_lr(self):
            self.emit(0xA9BF7BFD)

        def ldp_fp_lr(self):
            self.emit(0xA8C17BFD)

        def build(self):
            # Compute byte offsets of every item.
            offsets = []
            pos = 0
            for item in self.items:
                offsets.append(pos)
                if item[0] == "bytes":
                    pos += len(item[1])
                else:
                    pos += 4
            label_off = {k: offsets[v] for k, v in self.labels.items()}
            out = bytearray()
            for i, item in enumerate(self.items):
                if item[0] == "ins":
                    out += struct.pack("<I", item[1])
                elif item[0] == "bytes":
                    out += item[1]
                else:
                    _, kind, arg, lbl = item
                    diff = label_off[lbl] - offsets[i]
                    if kind == "adr":
                        assert -(1 << 20) <= diff < (1 << 20)
                        immlo = diff & 3
                        immhi = (diff >> 2) & 0x7FFFF
                        word = 0x10000000 | (immlo << 29) | (immhi << 5) | arg
                    elif kind == "b":
                        assert diff % 4 == 0
                        word = 0x14000000 | ((diff // 4) & 0x03FFFFFF)
                    elif kind == "bl":
                        assert diff % 4 == 0
                        word = 0x94000000 | ((diff // 4) & 0x03FFFFFF)
                    elif kind == "bcond":
                        assert diff % 4 == 0
                        word = 0x54000000 | (((diff // 4) & 0x7FFFF) << 5) | arg
                    elif kind == "cbz":
                        assert diff % 4 == 0
                        word = 0xB4000000 | (((diff // 4) & 0x7FFFF) << 5) | arg
                    elif kind == "cbnz":
                        assert diff % 4 == 0
                        word = 0xB5000000 | (((diff // 4) & 0x7FFFF) << 5) | arg
                    elif kind == "tbnz":
                        rt, bit = arg
                        assert diff % 4 == 0
                        word = 0x37000000 | (((bit >> 5) & 1) << 31) | ((bit & 31) << 19) | (((diff // 4) & 0x3FFF) << 5) | rt
                    else:
                        raise ValueError(kind)
                    out += struct.pack("<I", word)
            return bytes(out)

    COND_EQ, COND_NE, COND_GE, COND_LT, COND_GT, COND_LE = 0, 1, 10, 11, 12, 13

    def write_elf(name, code_bytes):
        ehdr_size = 64
        phdr_size = 56
        code_off = ehdr_size + phdr_size
        total = code_off + len(code_bytes)
        ehdr = struct.pack(
            "<16sHHIQQQIHHHHHH",
            b"\x7fELF\x02\x01\x01" + b"\x00" * 9,
            2, 183, 1,
            VADDR + code_off,
            ehdr_size, 0, 0,
            ehdr_size, phdr_size, 1, 0, 0, 0,
        )
        # PT_LOAD, PF_R | PF_X (5)
        phdr = struct.pack("<IIQQQQQQ", 1, 5, 0, VADDR, VADDR, total, total, 0x1000)
        path = os.path.join(out_dir, name)
        with open(path, "wb") as f:
            f.write(ehdr + phdr + code_bytes)
        os.chmod(path, stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)

    def emit_cstr(a, name, s):
        raw = s.encode("ascii")
        pad = (4 - (len(raw) % 4)) % 4
        a.label(name)
        a.data(raw + b"\x00" * pad)
        return len(raw)

    def helper_write_cstr(a, lbl, length):
        a.movz(0, 1)
        a.adr(1, lbl)
        a.movz(2, length)
        a.movz(8, 64)
        a.svc()

    def helper_write_u64_fn(a):
        # Writes decimal value of x0 to stdout (fd 1). Clobbers x0..x6, x8.
        a.label("fn_write_u64")
        a.sub_imm(31, 31, 32)  # sp -= 32
        a.add_imm(1, 31, 32)   # x1 = end ptr
        a.movz(2, 0)           # len = 0
        a.movz(3, 10)          # base = 10
        a.label("wu_loop")
        a.udiv(4, 0, 3)        # q = n / 10
        a.msub(5, 4, 3, 0)     # r = n - q * 10
        a.add_imm(5, 5, ord("0"))
        a.sub_imm(1, 1, 1)
        a.strb(5, 1, 0)
        a.add_imm(2, 2, 1)
        a.mov(0, 4)
        a.cbnz(0, "wu_loop")
        a.movz(0, 1)
        a.movz(8, 64)
        a.svc()
        a.add_imm(31, 31, 32)
        a.ret()

    def helper_strlen_fn(a):
        # x0 = ptr -> x0 = len (clobbers x1, x2)
        a.label("fn_strlen")
        a.mov(1, 0)
        a.movz(0, 0)
        a.label("sl_loop")
        a.ldrb(2, 1, 0)
        a.cbz(2, "sl_done")
        a.add_imm(1, 1, 1)
        a.add_imm(0, 0, 1)
        a.b("sl_loop")
        a.label("sl_done")
        a.ret()

    # 1. arm64-id: prints "arm64-uid=<uid> euid=<euid> gid=<gid> egid=<egid> token=42\n"
    # If argv[1] is present, opens argv[1] O_RDONLY, reads up to 128 bytes, prints "file=<data>\n" or "file=ERR\n".
    def make_arm64_id():
        a = Asm()
        a.add_imm(19, 31, 0)   # x19 = initial sp (argc, argv[])
        a.sub_imm(31, 31, 256)

        # Print "arm64-uid="
        helper_write_cstr(a, "s_uid", len("arm64-uid="))
        a.movz(8, 174); a.svc(); a.bl("fn_write_u64")

        helper_write_cstr(a, "s_euid", len(" euid="))
        a.movz(8, 175); a.svc(); a.bl("fn_write_u64")

        helper_write_cstr(a, "s_gid", len(" gid="))
        a.movz(8, 176); a.svc(); a.bl("fn_write_u64")

        helper_write_cstr(a, "s_egid", len(" egid="))
        a.movz(8, 177); a.svc(); a.bl("fn_write_u64")

        helper_write_cstr(a, "s_tok", len(" token=42\n"))

        # Check argc >= 2
        a.ldr(20, 19, 0)
        a.cmp_imm(20, 2)
        a.bcond(COND_LT, "id_exit_ok")

        # openat(AT_FDCWD, argv[1], O_RDONLY, 0)
        a.movn(0, 99)      # -100
        a.ldr(1, 19, 16)   # argv[1]
        a.movz(2, 0)       # O_RDONLY
        a.movz(3, 0)
        a.movz(8, 56)      # openat
        a.svc()
        a.tbnz(0, 63, "id_open_err")
        a.mov(21, 0)       # fd

        # read(fd, sp, 128)
        a.mov(0, 21)
        a.add_imm(1, 31, 0)
        a.movz(2, 128)
        a.movz(8, 63)      # read
        a.svc()
        a.mov(22, 0)       # bytes read

        # close(fd)
        a.mov(0, 21)
        a.movz(8, 57)
        a.svc()

        helper_write_cstr(a, "s_file", len("file="))
        a.tbnz(22, 63, "id_nl")
        a.movz(0, 1)
        a.add_imm(1, 31, 0)
        a.mov(2, 22)
        a.movz(8, 64)
        a.svc()
        a.label("id_nl")
        helper_write_cstr(a, "s_nl", 1)
        a.label("id_exit_ok")
        a.movz(0, 0)
        a.movz(8, 93)
        a.svc()

        a.label("id_open_err")
        helper_write_cstr(a, "s_ferr", len("file=ERR\n"))
        a.movz(0, 2)
        a.movz(8, 93)
        a.svc()

        helper_write_u64_fn(a)
        emit_cstr(a, "s_uid", "arm64-uid=")
        emit_cstr(a, "s_euid", " euid=")
        emit_cstr(a, "s_gid", " gid=")
        emit_cstr(a, "s_egid", " egid=")
        emit_cstr(a, "s_tok", " token=42\n")
        emit_cstr(a, "s_file", "file=")
        emit_cstr(a, "s_nl", "\n")
        emit_cstr(a, "s_ferr", "file=ERR\n")
        write_elf("arm64-id", a.build())

    # 2. arm64-sleep: writes "started-42\n" to argv[1], sleeps 4s, writes "finished-42\n" to argv[2]
    def make_arm64_sleep():
        a = Asm()
        a.add_imm(19, 31, 0)
        a.sub_imm(31, 31, 32)  # timespec on stack
        a.ldr(20, 19, 0)
        a.cmp_imm(20, 3)
        a.bcond(COND_LT, "slp_bad")

        # write started-42\n to argv[1]
        a.movn(0, 99)
        a.ldr(1, 19, 16)
        a.movz(2, 577)     # O_WRONLY | O_CREAT | O_TRUNC
        a.movz(3, 0o644)
        a.movz(8, 56)
        a.svc()
        a.tbnz(0, 63, "slp_bad")
        a.mov(21, 0)
        a.mov(0, 21)
        a.adr(1, "s_started")
        a.movz(2, len("started-42\n"))
        a.movz(8, 64)
        a.svc()
        a.mov(0, 21)
        a.movz(8, 57)
        a.svc()

        # nanosleep({4, 0}, NULL)
        a.movz(9, 4)
        a.str(9, 31, 0)
        a.movz(9, 0)
        a.str(9, 31, 8)
        a.add_imm(0, 31, 0)
        a.movz(1, 0)
        a.movz(8, 101)
        a.svc()

        # write finished-42\n to argv[2]
        a.movn(0, 99)
        a.ldr(1, 19, 24)
        a.movz(2, 577)
        a.movz(3, 0o644)
        a.movz(8, 56)
        a.svc()
        a.tbnz(0, 63, "slp_bad")
        a.mov(21, 0)
        a.mov(0, 21)
        a.adr(1, "s_finished")
        a.movz(2, len("finished-42\n"))
        a.movz(8, 64)
        a.svc()
        a.mov(0, 21)
        a.movz(8, 57)
        a.svc()

        a.movz(0, 0)
        a.movz(8, 93)
        a.svc()

        a.label("slp_bad")
        a.movz(0, 1)
        a.movz(8, 93)
        a.svc()

        emit_cstr(a, "s_started", "started-42\n")
        emit_cstr(a, "s_finished", "finished-42\n")
        write_elf("arm64-sleep", a.build())

    # 3. arm64-builder: finds "out=" in envp, writes "built-by-arm64-<argv[1]>\n" to $out
    def make_arm64_builder():
        a = Asm()
        a.add_imm(19, 31, 0)   # sp
        a.ldr(20, 19, 0)       # argc
        # envp = sp + 16 + argc * 8
        a.add(21, 20, 20)
        a.add(21, 21, 21)
        a.add(21, 21, 21)      # argc * 8
        a.add(21, 19, 21)
        a.add_imm(21, 21, 16)  # x21 = &envp[0]

        a.label("env_loop")
        a.ldr(22, 21, 0)       # envp[i]
        a.cbz(22, "bld_fail")
        a.ldrb(9, 22, 0); a.cmp_imm(9, ord("o")); a.bcond(COND_NE, "env_next")
        a.ldrb(9, 22, 1); a.cmp_imm(9, ord("u")); a.bcond(COND_NE, "env_next")
        a.ldrb(9, 22, 2); a.cmp_imm(9, ord("t")); a.bcond(COND_NE, "env_next")
        a.ldrb(9, 22, 3); a.cmp_imm(9, ord("=")); a.bcond(COND_NE, "env_next")
        a.add_imm(23, 22, 4)   # x23 = value of $out
        a.b("env_found")
        a.label("env_next")
        a.add_imm(21, 21, 8)
        a.b("env_loop")

        a.label("env_found")
        a.movn(0, 99)          # AT_FDCWD
        a.mov(1, 23)
        a.movz(2, 577)         # O_WRONLY | O_CREAT | O_TRUNC
        a.movz(3, 0o644)
        a.movz(8, 56)          # openat
        a.svc()
        a.tbnz(0, 63, "bld_fail")
        a.mov(24, 0)           # fd

        # write "built-by-arm64-"
        a.mov(0, 24)
        a.adr(1, "s_prefix")
        a.movz(2, len("built-by-arm64-"))
        a.movz(8, 64)
        a.svc()

        # if argc >= 2, write argv[1]
        a.cmp_imm(20, 2)
        a.bcond(COND_LT, "bld_nl")
        a.ldr(25, 19, 16)
        a.mov(0, 25)
        a.bl("fn_strlen")
        a.mov(2, 0)
        a.mov(0, 24)
        a.mov(1, 25)
        a.movz(8, 64)
        a.svc()

        a.label("bld_nl")
        a.mov(0, 24)
        a.adr(1, "s_nl")
        a.movz(2, 1)
        a.movz(8, 64)
        a.svc()

        a.mov(0, 24)
        a.movz(8, 57)
        a.svc()

        a.movz(0, 0)
        a.movz(8, 93)
        a.svc()

        a.label("bld_fail")
        a.movz(0, 1)
        a.movz(8, 93)
        a.svc()

        helper_strlen_fn(a)
        emit_cstr(a, "s_prefix", "built-by-arm64-")
        emit_cstr(a, "s_nl", "\n")
        write_elf("arm64-builder", a.build())

    os.makedirs(out_dir, exist_ok=True)
    make_arm64_id()
    make_arm64_sleep()
    make_arm64_builder()
  '';

  appimageSrc = pkgs.writeText "tiny-appimage.c" ''
    #define _GNU_SOURCE
    #include <errno.h>
    #include <fcntl.h>
    #include <stdint.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/stat.h>
    #include <sys/wait.h>
    #include <unistd.h>

    static const char FOOTER_MAGIC[] = "AGOSAPPIMAGE0002";

    static void rm_dir(const char *dir, const char *file) {
      unlink(file);
      rmdir(dir);
    }

    int main(int argc, char **argv) {
      const char *mode = getenv("APPIMAGE_EXTRACT_AND_RUN");
      if (!mode || strcmp(mode, "1") != 0) {
        fprintf(stderr, "AppImages require FUSE to run (set APPIMAGE_EXTRACT_AND_RUN=1)\n");
        return 1;
      }

      int fd = open("/proc/self/exe", O_RDONLY);
      if (fd < 0) {
        perror("open /proc/self/exe");
        return 1;
      }
      struct stat st;
      if (fstat(fd, &st) < 0 || st.st_size < 24) {
        fprintf(stderr, "invalid AppImage size\n");
        close(fd);
        return 1;
      }
      uint64_t payload_len = 0;
      char magic[16];
      if (pread(fd, &payload_len, 8, st.st_size - 24) != 8 ||
          pread(fd, magic, 16, st.st_size - 16) != 16 ||
          memcmp(magic, FOOTER_MAGIC, 16) != 0 ||
          payload_len == 0 || payload_len > (uint64_t)(st.st_size - 24)) {
        fprintf(stderr, "missing AppImage payload\n");
        close(fd);
        return 1;
      }

      char dir[] = "/tmp/appimage_extracted_XXXXXX";
      if (!mkdtemp(dir)) {
        perror("mkdtemp");
        close(fd);
        return 1;
      }
      char apprun[256];
      snprintf(apprun, sizeof(apprun), "%s/AppRun", dir);
      int out = open(apprun, O_WRONLY | O_CREAT | O_TRUNC, 0700);
      if (out < 0) {
        perror("open AppRun");
        rmdir(dir);
        close(fd);
        return 1;
      }
      char *buf = malloc((size_t)payload_len);
      if (!buf || pread(fd, buf, (size_t)payload_len, st.st_size - 24 - (off_t)payload_len) != (ssize_t)payload_len) {
        fprintf(stderr, "failed reading AppImage payload\n");
        free(buf);
        close(out);
        rm_dir(dir, apprun);
        close(fd);
        return 1;
      }
      close(fd);
      ssize_t w = write(out, buf, (size_t)payload_len);
      free(buf);
      close(out);
      if (w != (ssize_t)payload_len) {
        fprintf(stderr, "failed writing AppRun\n");
        rm_dir(dir, apprun);
        return 1;
      }

      pid_t pid = fork();
      if (pid < 0) {
        perror("fork");
        rm_dir(dir, apprun);
        return 1;
      }
      if (pid == 0) {
        char **args = calloc((size_t)argc + 1, sizeof(char *));
        if (!args) _exit(1);
        args[0] = apprun;
        for (int i = 1; i < argc; i++) args[i] = argv[i];
        execv(apprun, args);
        _exit(127);
      }
      int status = 0;
      while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
      rm_dir(dir, apprun);
      if (WIFEXITED(status)) return WEXITSTATUS(status);
      return 1;
    }
  '';
in
pkgs.stdenv.mkDerivation {
  name = "agos-dev-emulate-bins";
  dontUnpack = true;
  dontStrip = true;
  nativeBuildInputs = [ pkgs.python3 ];
  buildPhase = ''
    mkdir -p "$out/bin"
    python3 ${genArm64} "$out/bin"
    $CC -O2 -Wall -Wextra -Werror -o "$out/bin/tiny.AppImage" ${appimageSrc}
    python3 - "$out/bin/tiny.AppImage" <<'PY'
    import struct, sys
    path = sys.argv[1]
    payload = b"#!/bin/sh\necho appimage-$((6 * 7))\n"
    with open(path, "r+b") as f:
        # Standard AppImage type-2 magic bytes at ELF e_ident[8..11].
        f.seek(8)
        f.write(b"AI\x02")
        f.seek(0, 2)
        f.write(payload)
        f.write(struct.pack("<Q", len(payload)))
        f.write(b"AGOSAPPIMAGE0002")
    PY
    chmod 0755 "$out/bin/tiny.AppImage"
  '';
}

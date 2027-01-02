# Tiny UEFI guest images for dev/tests/vm.sh (U12), using the exact kernel of the base.
{
  lib,
  pkgs,
  kernel,
  modulesTree,
}:
let
  busybox = pkgs.pkgsStatic.busybox;

  powerbtn =
    pkgs.runCommand "agos-vm-powerbtn"
      {
        nativeBuildInputs = [ pkgs.pkgsStatic.stdenv.cc ];
      }
      ''
        cat > powerbtn.c <<'EOF'
        #include <fcntl.h>
        #include <linux/input.h>
        #include <stdio.h>
        #include <sys/reboot.h>
        #include <unistd.h>

        int main(void) {
            char path[64];
            int fds[16];
            int nfds = 0;
            for (int i = 0; i < 16; i++) {
                snprintf(path, sizeof(path), "/dev/input/event%d", i);
                int fd = open(path, O_RDONLY | O_NONBLOCK);
                if (fd >= 0) fds[nfds++] = fd;
            }
            if (nfds == 0) return 1;
            struct input_event ev;
            for (;;) {
                for (int i = 0; i < nfds; i++) {
                    while (read(fds[i], &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
                        if (ev.type == EV_KEY && ev.code == KEY_POWER && ev.value == 1) {
                            const char msg[] = "ACPI_POWER_BUTTON_RECEIVED\n";
                            (void)write(STDOUT_FILENO, msg, sizeof(msg) - 1);
                            sync();
                            reboot(RB_POWER_OFF);
                            return 0;
                        }
                    }
                }
                usleep(50000);
            }
        }
        EOF
        $CC -static -O2 -Wall -Wextra powerbtn.c -o $out
      '';

  modules = pkgs.makeModulesClosure {
    rootModules = [
      "virtio_pci"
      "virtio_blk"
      "virtio_net"
      "virtio_scsi"
      "e1000"
      "e1000e"
      "ahci"
      "libahci"
      "ata_piix"
      "sd_mod"
      "nvme"
      "button"
      "evdev"
      "vfat"
      "fat"
      "nls_cp437"
      "nls_iso8859-1"
      "efivarfs"
      "af_packet"
    ];
    kernel = modulesTree;
    firmware = pkgs.runCommand "agos-no-firmware" { } "mkdir -p $out/lib/firmware";
    allowMissing = true;
  };

  initrd =
    pkgs.runCommand "agos-vm-guest-initrd"
      {
        nativeBuildInputs = [
          pkgs.cpio
          pkgs.gzip
          pkgs.kmod
        ];
      }
      ''
        mkdir -p root/bin root/sbin root/dev root/proc root/sys root/run root/mnt root/tmp \
          root/www/cgi-bin root/lib/modules

        cp ${busybox}/bin/busybox root/bin/busybox
        for cmd in sh awk basename cat chmod dd dmesg echo grep ifconfig insmod ip ls mkdir modprobe mount \
          printf route sleep sync tr udhcpc uname wget httpd blkid findfs cut head tail; do
          root/bin/busybox --list | grep -Fxq "$cmd" || { echo "busybox missing applet: $cmd" >&2; exit 1; }
          ln -s busybox root/bin/$cmd
        done
        cp ${powerbtn} root/bin/powerbtn
        chmod 755 root/bin/powerbtn

        cp -a ${modules}/lib/modules/. root/lib/modules/
        test -n "$(find root/lib/modules -name 'modules.dep')"

        cat > root/bin/udhcpc.sh <<'EOF'
        #!/bin/sh
        case "$1" in
          deconfig)
            ifconfig "$interface" 0.0.0.0 up
            ;;
          bound|renew)
            ifconfig "$interface" "$ip" ''${subnet:+netmask "$subnet"} up
            if [ -n "$router" ]; then
              for gw in $router; do
                route add default gw "$gw" dev "$interface" 2>/dev/null || true
              done
            fi
            ;;
        esac
        EOF
        chmod 755 root/bin/udhcpc.sh

        cat > root/www/cgi-bin/info <<'EOF'
        #!/bin/sh
        printf 'Content-Type: text/plain\r\n\r\n'
        printf 'guest=ok\n'
        printf 'boot_id=%s\n' "$(cat /proc/sys/kernel/random/boot_id)"
        printf 'kernel=%s\n' "$(uname -r)"
        printf 'uefi=%s\n' "$(cat /run/uefi 2>/dev/null || echo no)"
        printf 'efivar=%s\n' "$(cat /run/efivar 2>/dev/null || echo missing)"
        printf 'disk_marker=%s\n' "$(cat /mnt/persisted.txt 2>/dev/null || echo missing)"
        printf 'mem_kb=%s\n' "$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
        printf 'ignore_power=%s\n' "$(cat /run/ignore_power 2>/dev/null || echo 0)"
        EOF
        chmod 755 root/www/cgi-bin/info

        cat > root/init <<'EOF'
        #!/bin/sh
        export PATH=/bin:/sbin
        mount -t proc proc /proc
        mount -t sysfs sysfs /sys
        mount -t devtmpfs devtmpfs /dev
        mkdir -p /run /tmp /mnt

        for mod in virtio_pci virtio_blk virtio_net button evdev fat vfat nls_cp437 nls_iso8859-1 efivarfs af_packet; do
          modprobe "$mod" 2>/dev/null || true
        done
        if [ ! -b /dev/vda1 ]; then
          for mod in ahci libahci ata_piix sd_mod virtio_scsi nvme; do
            modprobe "$mod" 2>/dev/null || true
          done
        fi
        if [ "$(ls /sys/class/net | grep -cv '^lo$')" = "0" ]; then
          for mod in e1000 e1000e; do
            modprobe "$mod" 2>/dev/null || true
          done
        fi

        # Detect UEFI and persist a custom NV EFI variable (vendor GUID, single write() syscall).
        UEFI=no
        EFIVAR=missing
        VAR_PATH=/sys/firmware/efi/efivars/AgosVmTest-c4a7f2b0-9e1d-4c8b-8a3f-1b2c3d4e5f6a
        BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)
        if [ -d /sys/firmware/efi ]; then
          UEFI=yes
          mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
          if [ -e "$VAR_PATH" ]; then
            EFIVAR=$(dd bs=1 skip=4 if="$VAR_PATH" 2>/dev/null || echo read-error)
          else
            printf '\007\000\000\000efi-persisted-%s' "$BOOT_ID" > /tmp/efivar.bin
            if dd if=/tmp/efivar.bin of="$VAR_PATH" bs=4096 count=1 2>/tmp/efivar.err; then
              EFIVAR=$(dd bs=1 skip=4 if="$VAR_PATH" 2>/dev/null || echo read-error)
            else
              echo "EFIVAR_WRITE_ERR $(cat /tmp/efivar.err 2>/dev/null || true)"
              EFIVAR=write-failed
            fi
          fi
        fi
        printf '%s' "$UEFI" > /run/uefi
        printf '%s' "$EFIVAR" > /run/efivar

        # Mount the writable ESP partition and persist a disk marker (flushed for SIGKILL tests).
        for _ in 1 2 3 4 5 6 7 8 9 10; do
          DEV=$(findfs LABEL=AGOS-GUEST 2>/dev/null || true)
          [ -n "$DEV" ] && break
          for cand in /dev/vda1 /dev/sda1 /dev/nvme0n1p1; do
            [ -b "$cand" ] && DEV=$cand && break
          done
          [ -n "$DEV" ] && break
          sleep 0.2
        done
        if [ -n "$DEV" ]; then
          mount -t vfat "$DEV" /mnt 2>/dev/null || true
          if [ ! -e /mnt/persisted.txt ]; then
            printf 'disk-marker-%s\n' "$BOOT_ID" > /mnt/persisted.txt 2>/dev/null || true
            sync
          fi
        fi

        IGNORE_POWER=0
        if grep -qw agos_ignore_power=1 /proc/cmdline || [ -e /mnt/ignore-power ]; then
          IGNORE_POWER=1
        fi
        printf '%s' "$IGNORE_POWER" > /run/ignore_power

        # Bring up networking via DHCP on any non-loopback NIC.
        ifconfig lo 127.0.0.1 up
        for net in /sys/class/net/*; do
          iface=$(basename "$net")
          [ "$iface" = "lo" ] && continue
          ifconfig "$iface" up 2>&1 || true
          udhcpc -n -q -t 5 -T 1 -i "$iface" -s /bin/udhcpc.sh 2>&1 || echo "UDHCPC_ERR $iface"
        done
        echo "GUEST_NET=$(ifconfig 2>&1 | tr '\n' ' ')"
        echo "GUEST_ROUTE=$(route -n 2>&1 | tr '\n' ' ')"

        # Listen on 18121, 18122 and 18126 so port-change and deaf-stop tests work with one guest image.
        httpd -f -p 18121 -h /www 2>&1 &
        httpd -f -p 18122 -h /www 2>&1 &
        httpd -f -p 18126 -h /www 2>&1 &
        echo "GUEST_READY boot_id=$BOOT_ID uefi=$UEFI efivar=$EFIVAR ignore_power=$IGNORE_POWER"

        # Call the test server on QEMU's user-net host gateway (retry briefly).
        (
          echo "GUEST_SELF=$(wget -qO- -T 2 http://127.0.0.1:18121/cgi-bin/info 2>&1 | tr '\n' ' ' || echo err)"
          MARKER=$(cat /mnt/persisted.txt 2>/dev/null || echo missing)
          HOST_GW=$(route -n 2>/dev/null | awk '$1 == "0.0.0.0" { print $2; exit }')
          for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
            if [ -n "$HOST_GW" ] && wget -q -T 2 -O /tmp/server-reply \
              "http://$HOST_GW:18120/hello?boot_id=$BOOT_ID&uefi=$UEFI&efivar=$EFIVAR&marker=$MARKER&ignore_power=$IGNORE_POWER"; then
              echo "GUEST_CALLBACK_OK $(cat /tmp/server-reply)"
              break
            fi
            [ -z "$HOST_GW" ] && HOST_GW=$(route -n 2>/dev/null | awk '$1 == "0.0.0.0" { print $2; exit }')
            sleep 0.3
          done
        ) &

        # Wait for input event devices and listen for ACPI power button unless told to ignore it.
        if [ "$IGNORE_POWER" = "0" ]; then
          for _ in 1 2 3 4 5 6 7 8 9 10; do
            [ -e /dev/input/event0 ] && break
            sleep 0.2
          done
          /bin/powerbtn &
        else
          echo "GUEST_IGNORING_POWER_BUTTON"
        fi

        while :; do
          sleep 60
        done
        EOF
        chmod 755 root/init

        (cd root && find . | LC_ALL=C sort | cpio -o -H newc --quiet | gzip -1 > $out)
      '';

  makeGuest =
    name: extraOpts:
    pkgs.runCommand "agos-vm-${name}"
      {
        nativeBuildInputs = [
          pkgs.dosfstools
          pkgs.gptfdisk
          pkgs.mtools
          pkgs.qemu-utils
        ];
      }
      ''
        mkdir -p esp/EFI/BOOT esp/loader/entries
        cp ${pkgs.systemd}/lib/systemd/boot/efi/systemd-bootx64.efi esp/EFI/BOOT/BOOTX64.EFI
        cp ${kernel}/bzImage esp/kernel
        cp ${initrd} esp/initrd

        cat > esp/loader/loader.conf <<'EOF'
        default tiny.conf
        timeout 0
        EOF
        cat > esp/loader/entries/tiny.conf <<EOF
        title agOS tiny guest
        linux /kernel
        initrd /initrd
        options console=ttyS0 loglevel=4 panic=1 ${extraOpts}
        EOF

        truncate -s 64M esp.img
        mkfs.vfat --invariant -F 32 -n AGOS-GUEST esp.img
        mcopy -s -m -i esp.img esp/* ::

        truncate -s 66M disk.raw
        sgdisk -n 1:2048:+64M -t 1:ef00 -c 1:AGOS-GUEST disk.raw >/dev/null
        dd if=esp.img of=disk.raw bs=512 seek=2048 conv=notrunc status=none
        qemu-img convert -f raw -O qcow2 disk.raw $out
      '';
in
pkgs.linkFarm "agos-vm-guest" {
  "guest.qcow2" = makeGuest "guest.qcow2" "";
  "guest-deaf.qcow2" = makeGuest "guest-deaf.qcow2" "agos_ignore_power=1";
}

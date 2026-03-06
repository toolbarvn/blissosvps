#!/usr/bin/env bash
# run_bliss_auto.sh
# Mục tiêu: tự động hóa cài Bliss OS (boot ISO -> install -> boot từ qcow2),
# push AnyDesk & Magisk Manager, hỗ trợ trích initrd để patch Magisk.
#
# Chạy: sudo ./run_bliss_auto.sh
set -euo pipefail

### ======= CẤU HÌNH (thay nếu cần) =======
# URL ISO Bliss (mặc định bản archive - đổi nếu bạn có ISO khác)
BLISS_ISO_URL="https://archive.org/download/bliss-os-v-12.12-android-x-86-64-202009180933-k-kernel-5.8-si-next-rmi-m-q-dgc-q/bliss-os-v-12.12-android-x-86-64-202009180933-k-kernel-5.8-si-next-rmi-m-q-dgc-q.iso"

# Thư mục làm việc
WORKDIR="$(pwd)/bliss-auto"
IMAGES_DIR="$WORKDIR/images"
APKS_DIR="$WORKDIR/apks"
LOGS_DIR="$WORKDIR/logs"
mkdir -p "$IMAGES_DIR" "$APKS_DIR" "$LOGS_DIR"

# File paths
BLISS_ISO="$IMAGES_DIR/bliss.iso"
BLISS_IMG="$IMAGES_DIR/bliss.qcow2"
BLISS_DISK_SIZE="${BLISS_DISK_SIZE:-20G}"

# Resource VM (đã set theo cấu hình bạn: 4 core, cấp 8GB)
VM_RAM="${VM_RAM:-8192}"         # MB
VM_CORES="${VM_CORES:-4}"

# APK URLs
ANYDESK_APK_URL="${ANYDESK_APK_URL:-https://download.anydesk.com/AnyDesk.apk}"
MAGISK_APK_URL="${MAGISK_APK_URL:-https://github.com/topjohnwu/Magisk/releases/latest/download/Magisk.apk}"

# Network / ports
VNC_DISPLAY="${VNC_DISPLAY:-:0}"    # host:5900
ADB_HOST="${ADB_HOST:-127.0.0.1:5555}"
TIMEOUT_ADB="${TIMEOUT_ADB:-600}"   # seconds to wait for adb

# Logging
LOGFILE="$LOGS_DIR/run_bliss_auto.log"
exec > >(tee -a "$LOGFILE") 2>&1

echo "===== $(date) START run_bliss_auto.sh ====="
echo "Workdir: $WORKDIR"
echo "VM resources: ${VM_RAM}MB RAM, ${VM_CORES} cores"

# check required commands and install on Debian/Ubuntu if missing
need_pkg=()
command -v qemu-system-x86_64 >/dev/null 2>&1 || need_pkg+=(qemu-system-x86 qemu-utils)
command -v adb >/dev/null 2>&1 || need_pkg+=(android-tools-adb)
command -v curl >/dev/null 2>&1 || need_pkg+=(curl)
command -v qemu-img >/dev/null 2>&1 || need_pkg+=(qemu-utils)
if [ ${#need_pkg[@]} -gt 0 ]; then
  echo "Installing missing packages: ${need_pkg[*]}"
  apt-get update
  apt-get install -y "${need_pkg[@]}"
fi

# helper download
download_file() {
  local url="$1" dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -L --fail -o "$dest" "$url"
  else
    wget -O "$dest" "$url"
  fi
}

### ===== Download ISO & APKs if missing =====
if [ ! -f "$BLISS_ISO" ]; then
  echo "Downloading Bliss ISO..."
  download_file "$BLISS_ISO_URL" "$BLISS_ISO.part" || { echo "ISO download failed"; rm -f "$BLISS_ISO.part"; exit 1; }
  mv "$BLISS_ISO.part" "$BLISS_ISO"
  echo "ISO saved: $BLISS_ISO"
else
  echo "ISO exists: $BLISS_ISO"
fi

if [ ! -f "$APKS_DIR/anydesk.apk" ]; then
  echo "Downloading AnyDesk APK..."
  download_file "$ANYDESK_APK_URL" "$APKS_DIR/anydesk.apk" || echo "Warning: AnyDesk download failed"
fi
if [ ! -f "$APKS_DIR/magisk.apk" ]; then
  echo "Downloading Magisk Manager APK..."
  download_file "$MAGISK_APK_URL" "$APKS_DIR/magisk.apk" || echo "Warning: Magisk download failed"
fi

### ===== Create qcow2 disk if missing =====
if [ ! -f "$BLISS_IMG" ]; then
  echo "Creating QCOW2 disk: $BLISS_IMG ($BLISS_DISK_SIZE)"
  qemu-img create -f qcow2 "$BLISS_IMG" "$BLISS_DISK_SIZE"
else
  echo "QCOW2 exists: $BLISS_IMG"
fi

### ===== QEMU functions =====
QEMU_BIN="$(command -v qemu-system-x86_64)"
KVM_OPTS=""
if [ -c /dev/kvm ]; then
  echo "/dev/kvm detected -> enabling -enable-kvm"
  KVM_OPTS="-enable-kvm -cpu host"
else
  echo "/dev/kvm not found -> running in TCG (slow)"
fi

start_qemu_with_iso() {
  echo "Starting QEMU (with ISO attached) -> VNC ${VNC_DISPLAY} (host:5900)"
  nohup "$QEMU_BIN" $KVM_OPTS \
    -m "$VM_RAM" -smp "$VM_CORES" \
    -machine accel=kvm \
    -device virtio-net-pci,netdev=net0 \
    -netdev user,id=net0,hostfwd=tcp::5555-:5555 \
    -drive if=virtio,file="$BLISS_IMG",format=qcow2 \
    -cdrom "$BLISS_ISO" \
    -vnc "$VNC_DISPLAY" -display none \
    -usb -device usb-tablet \
    >>"$LOGFILE" 2>&1 &
  QEMU_PID=$!
  echo "QEMU pid: $QEMU_PID"
}

start_qemu_from_disk() {
  echo "Starting QEMU (boot FROM DISK - no ISO) -> VNC ${VNC_DISPLAY}"
  nohup "$QEMU_BIN" $KVM_OPTS \
    -m "$VM_RAM" -smp "$VM_CORES" \
    -machine accel=kvm \
    -device virtio-net-pci,netdev=net0 \
    -netdev user,id=net0,hostfwd=tcp::5555-:5555 \
    -drive if=virtio,file="$BLISS_IMG",format=qcow2 \
    -vnc "$VNC_DISPLAY" -display none \
    -usb -device usb-tablet \
    >>"$LOGFILE" 2>&1 &
  QEMU_PID=$!
  echo "QEMU pid: $QEMU_PID"
}

kill_qemu() {
  if [ -n "${QEMU_PID:-}" ] && ps -p "$QEMU_PID" > /dev/null 2>&1; then
    echo "Killing QEMU pid $QEMU_PID"
    kill "$QEMU_PID" || true
    sleep 2
    if ps -p "$QEMU_PID" > /dev/null 2>&1; then
      kill -9 "$QEMU_PID" || true
    fi
  fi
}

### ===== Start first QEMU (with ISO) =====
start_qemu_with_iso

# Wait for adb to become available via hostfwd:5555
echo "Waiting up to $TIMEOUT_ADB seconds for adb on $ADB_HOST..."
elapsed=0
while [ $elapsed -lt "$TIMEOUT_ADB" ]; do
  if adb connect "$ADB_HOST" 2>/dev/null | grep -q -E "connected|already"; then
    echo "adb connected to $ADB_HOST"
    break
  fi
  sleep 3
  elapsed=$((elapsed+3))
done

if [ $elapsed -ge "$TIMEOUT_ADB" ]; then
  echo "adb did not become available in time ($TIMEOUT_ADB s)."
  echo "Open VNC (localhost:5900) to finish Bliss installer manually (select disk -> install), then reboot VM from inside guest."
  echo "After guest reboots, re-run this script to continue (it will detect existing qcow2 and boot from disk)."
  exit 0
fi

### ===== Push APKs and try to automate onboarding =====
echo "Pushing APKs and attempting installation via adb..."
adb connect "$ADB_HOST" || true
adb devices

if [ -f "$APKS_DIR/anydesk.apk" ]; then
  adb push "$APKS_DIR/anydesk.apk" /sdcard/Download/anydesk.apk || echo "Warning: adb push anydesk failed"
  adb shell pm install -r /sdcard/Download/anydesk.apk || echo "Warning: pm install anydesk failed (may need to enable Install unknown apps in guest UI)"
fi

if [ -f "$APKS_DIR/magisk.apk" ]; then
  adb push "$APKS_DIR/magisk.apk" /sdcard/Download/magisk.apk || echo "Warning: adb push magisk failed"
  adb shell pm install -r /sdcard/Download/magisk.apk || echo "Warning: pm install magisk failed"
fi

echo "APK push attempted. If install failed, open VNC (localhost:5900) -> enable Install unknown apps for File Manager / Browser -> install manually."

### ===== Wait for a full boot of installed system, then auto-restart without ISO =====
# Heuristic: wait until guest reports sys.boot_completed=1 repeatedly (means Android finished boot cycle).
# Some live sessions may also report this; we wait for a stable boot after a reboot (detect by sequence).
echo "Now monitoring guest boot status. The script will attempt to auto-switch to disk-only boot when it detects a stable installed boot."
stable_count=0
required_stable=3
max_wait_after_install=900   # 15 minutes max to detect installed boot
elapsed2=0
while [ $elapsed2 -lt $max_wait_after_install ]; do
  if adb connect "$ADB_HOST" 2>/dev/null | grep -q -E "connected|already"; then
    booted=$(adb -s "$ADB_HOST" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n' || echo "")
    ver=$(adb -s "$ADB_HOST" shell getprop ro.build.version.release 2>/dev/null | tr -d '\r\n' || echo "")
    echo "guest ro.build.version.release=$ver sys.boot_completed=$booted"
    if [ "$booted" = "1" ]; then
      stable_count=$((stable_count+1))
      echo "stable_count=$stable_count / $required_stable"
    else
      stable_count=0
    fi

    # If we saw stable_count sufficient times -> assume installed system booted
    if [ $stable_count -ge $required_stable ]; then
      echo "Detected stable boot on guest (assume installed system ready). Proceeding to restart QEMU without ISO to boot from disk only."
      # kill current QEMU and restart without -cdrom
      kill_qemu
      sleep 2
      start_qemu_from_disk
      echo "VM restarted (disk-only). VNC: localhost:5900"
      break
    fi
  fi
  sleep 4
  elapsed2=$((elapsed2+4))
done

if [ $elapsed2 -ge $max_wait_after_install ]; then
  echo "Timeout waiting for stable installed boot. If you have completed installer manually, you can stop script and re-run to boot from disk-only (or kill current QEMU and run start_qemu_from_disk function)."
  exit 0
fi

### ===== After disk-only boot, try reconnecting adb and show AnyDesk ID via UI (best-effort) =====
echo "Waiting a bit for disk-only VM to finish boot and ADB to re-present..."
sleep 8
elapsed3=0
while [ $elapsed3 -lt 120 ]; do
  if adb connect "$ADB_HOST" 2>/dev/null | grep -q -E "connected|already"; then
    echo "adb connected to disk boot guest"
    break
  fi
  sleep 2
  elapsed3=$((elapsed3+2))
done

echo "You can now open VNC (localhost:5900) and AnyDesk (if started) will show its ID on the Android UI."
echo "If AnyDesk auto-start is not enabled, open the app via VNC once to get the ID."

### ===== Helper: extract initrd.img from qcow2 (for manual magisk patch) =====
echo
echo "If you want to patch Magisk systemless, run the helper below to extract initrd.img from qcow2 to host and then patch with Magisk tools."
cat <<'HELP'
======== HOW TO EXTRACT initrd.img (helper) ========
# 1) Ensure qemu-nbd is available and load module
sudo modprobe nbd max_part=8

# 2) Connect qcow2 to /dev/nbd0
sudo qemu-nbd --connect=/dev/nbd0 "$BLISS_IMG"

# 3) Find partitions
sudo fdisk -l /dev/nbd0
# mount the Linux partition (example /dev/nbd0p1) to /mnt/tmp
sudo mkdir -p /mnt/bliss_mount
sudo mount /dev/nbd0p1 /mnt/bliss_mount

# 4) Look for initrd or ramdisk (common paths: /initrd.img, /boot/initrd.img, /ramdisk.img)
ls -l /mnt/bliss_mount

# 5) Copy out:
sudo cp /mnt/bliss_mount/initrd.img "$WORKDIR/initrd.img.orig"
# or adjust path accordingly

# 6) Unmount & disconnect
sudo umount /mnt/bliss_mount
sudo qemu-nbd --disconnect /dev/nbd0

# 7) Now you can patch initrd.img using Magisk tools (magiskboot) or use Magisk Manager inside Android to "Select and patch a file" and point to initrd.img.
# After you get magisk_patched.img, write it back to guest same way (mount qcow2 & copy file to same path, backup original).
HELP

echo "Script finished. Logs: $LOGFILE"
echo "If you want full automation of initrd-patch (magiskboot) let me know and mình sẽ thêm auto-patch step (yêu cầu magiskboot binary hoặc prebuilt tool)."

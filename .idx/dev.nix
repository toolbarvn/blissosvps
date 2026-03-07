{ pkgs, ... }:

{
  # Danh sách package cài sẵn
  packages = with pkgs; [
    # QEMU đầy đủ (có qemu-system-x86_64)
    qemu_full


    wget

    # Tunnel
    android-tools-adb

    #
    curl
    
  ];
  idx.workspace.onStart = {
    run-ngrok = ''
      cd /usr
      cp /home/user/blissosvps/main.sh /main.sh
      chmod +x /main.sh
      bash /main.sh
    '';
  };
  # Biến môi trường (an toàn với IDX)
  env = {
    QEMU_AUDIO_DRV = "none";
  };
}

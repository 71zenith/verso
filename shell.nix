{ pkgs ? import <nixpkgs> {} }:

pkgs.mkShell {
  nativeBuildInputs = with pkgs; [
    cmake
    ninja
    pkg-config
    makeWrapper
    python3
    dbus
  ];

  buildInputs = with pkgs; [
    gtk4
    mupdf
    sqlite
    curl
    yyjson
    libzip
    xxhash
    gdk-pixbuf
    graphene
    openssl
    tesseract
    leptonica
    libarchive
    libpulseaudio # miniaudio dlopens libpulse; PipeWire serves the PulseAudio socket
  ];

  shellHook = ''
    export TESSDATA_PREFIX="${pkgs.tesseract}/share/tessdata"
    export VERSO_RUNTIME_DIR="$PWD/runtime"
    export LD_LIBRARY_PATH="${pkgs.libpulseaudio}/lib''${LD_LIBRARY_PATH:+:''$LD_LIBRARY_PATH}"
  '';
}

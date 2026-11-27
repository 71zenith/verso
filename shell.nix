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
  ];

  shellHook = ''
    export TESSDATA_PREFIX="${pkgs.tesseract}/share/tessdata"
    export VERSO_RUNTIME_DIR="$PWD/runtime"
  '';
}

{
  description = "verso: fast, scriptable Wayland document reader";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
      nativeDeps = with pkgs; [
        cmake
        ninja
        pkg-config
        makeWrapper
      ];
      libDeps = with pkgs; [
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
      versoPkg = pkgs.stdenv.mkDerivation {
        pname = "verso";
        version = "0.2.0";
        src = self;

        nativeBuildInputs = nativeDeps;
        buildInputs = libDeps;

        cmakeFlags = [
          "-DCMAKE_BUILD_TYPE=Release"
        ];

        postFixup = ''
          wrapProgram $out/bin/verso \
            --set-default TESSDATA_PREFIX "${pkgs.tesseract}/share/tessdata" \
            --set-default VERSO_RUNTIME_DIR "$out/share/verso/runtime" \
            --prefix LD_LIBRARY_PATH : "${pkgs.libpulseaudio}/lib"
        '';

        meta = with pkgs.lib; {
          description = "Daemonized Wayland document reader for PDF, EPUB, and CBZ";
          platforms = platforms.linux;
          mainProgram = "verso";
        };
      };
    in {
      packages.${system} = {
        default = versoPkg;
        verso = versoPkg;
      };

      apps.${system}.default = {
        type = "app";
        program = "${versoPkg}/bin/verso";
      };

      devShells.${system}.default = pkgs.mkShell {
        nativeBuildInputs = nativeDeps ++ [ pkgs.python3 pkgs.dbus ];
        buildInputs = libDeps;
        shellHook = ''
          export TESSDATA_PREFIX="${pkgs.tesseract}/share/tessdata"
          export VERSO_RUNTIME_DIR="$PWD/runtime"
        '';
      };
    };
}

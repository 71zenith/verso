{
  description = "verso: document reader for PDF, EPUB and CBZ";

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
      pythonDeps = with pkgs.python312.pkgs; [
        click
        httpx
        numpy
        pymupdf
        soundfile
        xxhash
      ];
      ttsBaker = pkgs.python312.pkgs.buildPythonApplication {
        pname = "verso-tts-baker";
        version = "0.2.0";
        src = ./tools/verso_tts_baker;
        format = "pyproject";
        nativeBuildInputs = [ pkgs.python312.pkgs.hatchling ];
        propagatedBuildInputs = pythonDeps;
        doCheck = false;
        # TTS engines are imported lazily and are optional at install time.
        dontCheckRuntimeDeps = true;
      };
      versoPkg = pkgs.stdenv.mkDerivation {
        pname = "verso";
        version = "0.4.0";
        src = self;

        nativeBuildInputs = nativeDeps;
        buildInputs = libDeps;

        cmakeFlags = [
          "-DCMAKE_BUILD_TYPE=Release"
        ];

        postFixup = ''
          install -Dm644 ${./assets/icon.png} $out/share/icons/hicolor/500x500/apps/verso.png
          install -Dm755 ${ttsBaker}/bin/verso-bake $out/bin/verso-bake
          wrapProgram $out/bin/verso \
            --set-default TESSDATA_PREFIX "${pkgs.tesseract}/share/tessdata" \
            --set-default VERSO_RUNTIME_DIR "$out/share/verso/runtime" \
            --prefix LD_LIBRARY_PATH : "${pkgs.libpulseaudio}/lib"
        '';

        meta = with pkgs.lib; {
          description = "Document reader for PDF, EPUB and CBZ";
          platforms = platforms.linux;
          mainProgram = "verso";
        };
      };
    in {
      packages.${system} = {
        default = versoPkg;
        verso = versoPkg;
        verso-tts-baker = ttsBaker;
      };

      apps.${system} = {
        default = {
          type = "app";
          program = "${versoPkg}/bin/verso";
        };
        verso-bake = {
          type = "app";
          program = "${ttsBaker}/bin/verso-bake";
        };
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

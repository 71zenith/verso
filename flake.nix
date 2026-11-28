{
  description = "verso: document reader for PDF, EPUB and CBZ";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
      # Google Sans is proprietary and not freely redistributable; Inter (OFL-1.1) ships as the closest freely-licensed substitute.
      # Helix Mono (OFL-1.1, HelixDB) is the genuine upstream family fetched from pinned upstream URLs at build time.
      fonts = let
        gf = "https://raw.githubusercontent.com/google/fonts/5026800714d07231937d92eb4cceabf06e05d74e/ofl/inter";
        hm = "https://raw.githubusercontent.com/HelixDB/helix-mono/3b8e6d6292ded6948700b1d6169b0a3e128a1529";
        f = url: hash: pkgs.fetchurl { inherit url; sha256 = hash; };
      in {
        inter = f "${gf}/Inter%5Bopsz%2Cwght%5D.ttf" "sha256-KRYKgP9J3cqyyXcRJH4IsfqyekhKMpzouBPYINxVkDE=";
        interItalic = f "${gf}/Inter-Italic%5Bopsz%2Cwght%5D.ttf" "sha256-rNmOZHlXgbIFjwexhHXg7O4qD+K0Kkni+eN9DWv2bOY=";
        interLicense = f "${gf}/OFL.txt" "sha256-W5MhpCmM/razQ1QWShw6/D2xFFaZhMUCubNdmI/VjFc=";
        helixRegular = f "${hm}/fonts/ttf/HelixMono-Regular.ttf" "sha256-mTVYqqp7N+wdAqWGWuVdBlzHUThXukNnWefFvjNSDT0=";
        helixMedium = f "${hm}/fonts/ttf/HelixMono-Medium.ttf" "sha256-tOfMTcDT7nGc5clmktZkfMaSkY8M3hXq5sdKoDvusEs=";
        helixSemiBold = f "${hm}/fonts/ttf/HelixMono-SemiBold.ttf" "sha256-Hx+PZ5FbkYH3QilWSDWDzWNsWuTLVHHhP65/7mtHILo=";
        helixBold = f "${hm}/fonts/ttf/HelixMono-Bold.ttf" "sha256-/ebEj/OEsR/MR0MN7oI5im1ueVinnsqRrSEIGNT7bNQ=";
        helixItalic = f "${hm}/fonts/ttf/HelixMono-Italic.ttf" "sha256-3DceBw+ItUXOazIcVKeZSXlLltdd/3bV468FsdRfNY4=";
        helixBoldItalic = f "${hm}/fonts/ttf/HelixMono-BoldItalic.ttf" "sha256-/Mia3aXHBs1Yf5NlTp57cGxU/UgHOsm3PVDL0/C3Ti4=";
        helixLicense = f "${hm}/OFL.txt" "sha256-MPDBNuPIjkItB5Gs2XI4hw+QVKlym8NM8v8NTtjKxK0=";
      };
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
        version = "0.3.0";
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
        version = "0.5.0";
        src = self;

        nativeBuildInputs = nativeDeps;
        buildInputs = libDeps;

        cmakeFlags = [
          "-DCMAKE_BUILD_TYPE=Release"
        ];

        postFixup = ''
          install -Dm644 ${./assets/icon.png} $out/share/icons/hicolor/500x500/apps/verso.png
          # Install the bundled UI fonts where fontconfig scans $out/share/fonts.
          install -Dm644 ${fonts.inter} $out/share/fonts/verso/Inter-Variable.ttf
          install -Dm644 ${fonts.interItalic} $out/share/fonts/verso/Inter-Italic-Variable.ttf
          install -Dm644 ${fonts.helixRegular} $out/share/fonts/verso/HelixMono-Regular.ttf
          install -Dm644 ${fonts.helixMedium} $out/share/fonts/verso/HelixMono-Medium.ttf
          install -Dm644 ${fonts.helixSemiBold} $out/share/fonts/verso/HelixMono-SemiBold.ttf
          install -Dm644 ${fonts.helixBold} $out/share/fonts/verso/HelixMono-Bold.ttf
          install -Dm644 ${fonts.helixItalic} $out/share/fonts/verso/HelixMono-Italic.ttf
          install -Dm644 ${fonts.helixBoldItalic} $out/share/fonts/verso/HelixMono-BoldItalic.ttf
          install -Dm644 ${fonts.interLicense} $out/share/doc/verso/fonts/Inter-OFL.txt
          install -Dm644 ${fonts.helixLicense} $out/share/doc/verso/fonts/HelixMono-OFL.txt
          install -Dm755 ${ttsBaker}/bin/verso-bake $out/bin/verso-bake
          wrapProgram $out/bin/verso \
            --set-default TESSDATA_PREFIX "${pkgs.tesseract}/share/tessdata" \
            --set-default VERSO_RUNTIME_DIR "$out/share/verso/runtime" \
            --prefix LD_LIBRARY_PATH : "${pkgs.libpulseaudio}/lib" \
            --prefix LD_LIBRARY_PATH : "${pkgs.curl-impersonate}/lib" \
            --prefix LD_LIBRARY_PATH : "${pkgs.curl}/lib"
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
          export CURL_IMPERSONATE_INCLUDE="${pkgs.curl-impersonate.dev}/include"
          export CURL_IMPERSONATE_LIB="${pkgs.curl-impersonate}/lib/libcurl-impersonate.so"
          export LD_LIBRARY_PATH="${pkgs.curl-impersonate}/lib:${pkgs.curl}/lib:${pkgs.libarchive}/lib${if builtins.getEnv "LD_LIBRARY_PATH" == "" then "" else ":" + builtins.getEnv "LD_LIBRARY_PATH"}"
        '';
      };
    };
}

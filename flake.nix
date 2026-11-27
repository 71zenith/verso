{
  description = "verso: daemonized Wayland-native GTK 4 + MuPDF + Janet Lisp reader";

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
      ];
      versoPkg = pkgs.stdenv.mkDerivation {
        pname = "verso";
        version = "0.1.0";
        src = self;

        nativeBuildInputs = nativeDeps;
        buildInputs = libDeps;

        cmakeFlags = [
          "-DCMAKE_BUILD_TYPE=Release"
        ];

        postFixup = ''
          wrapProgram $out/bin/verso \
            --set-default TESSDATA_PREFIX "${pkgs.tesseract}/share/tessdata" \
            --set-default VERSO_RUNTIME_DIR "$out/share/verso/runtime"
        '';

        meta = with pkgs.lib; {
          description = "Daemonized Wayland GTK 4 + MuPDF + Janet Lisp document reader";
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
        nativeBuildInputs = nativeDeps ++ [ pkgs.python3 ];
        buildInputs = libDeps;
        shellHook = ''
          export TESSDATA_PREFIX="${pkgs.tesseract}/share/tessdata"
          export VERSO_RUNTIME_DIR="$PWD/runtime"
        '';
      };
    };
}

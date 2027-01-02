{
  description = "DSH Go Linux desktop application";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      # Linux binaries are not published for every mobile release.
      pname = "dsh-go";
      version = "2.3.0";
      src = pkgs.fetchurl {
        url = "https://github.com/ccch1mneyyy/dsh-Go/releases/download/v${version}/dsh-go-linux-x64-${version}.AppImage";
        hash = "sha256-EgoKoGXqjkhexkHDc7gydXQImYDMUj/UCvFlfOrqULs=";
      };
      contents = pkgs.appimageTools.extract { inherit pname version src; };
    in
    {
      packages.x86_64-linux = rec {
        default = dsh-go;
        dsh-go = pkgs.appimageTools.wrapType2 {
          inherit pname version src;
          extraPkgs = p: [
            p.libepoxy
            p.libgcrypt
          ];
          extraInstallCommands = ''
            cp -r ${contents}/usr/share "$out/share"
            desktop="$out/share/applications/io.github.ccch1mneyyy.dsh_go.desktop"
            chmod u+w "$desktop"
            substituteInPlace "$desktop" \
              --replace-fail "Categories=Development;Utility;Network;" "Categories=Development;" \
              --replace-fail "Exec=dsh_go" "Exec=$out/bin/${pname}"
          '';
          meta = {
            description = "DeepSeek Harness desktop companion";
            homepage = "https://github.com/ccch1mneyyy/dsh-Go";
            license = pkgs.lib.licenses.agpl3Only;
            mainProgram = pname;
            platforms = [ "x86_64-linux" ];
          };
        };
      };
    };
}

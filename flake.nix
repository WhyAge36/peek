{
  description = "peek: minimal QuickLook viewer for the command line";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "aarch64-darwin" "x86_64-darwin" ];
      forAll = f: nixpkgs.lib.genAttrs systems (s: f nixpkgs.legacyPackages.${s});
      mkPeek = pkgs: pkgs.swiftPackages.stdenv.mkDerivation {
        pname = "peek";
        version = "0.1.0";
        src = ./.;
        nativeBuildInputs = [ pkgs.swiftPackages.swift ];
        buildPhase = "swiftc -O peek.swift -o peek";
        installPhase = "install -Dm755 peek $out/bin/peek";
        meta.mainProgram = "peek";
      };
    in {
      packages = forAll (pkgs: { default = mkPeek pkgs; });
      apps = forAll (pkgs: {
        default = { type = "app"; program = "${mkPeek pkgs}/bin/peek"; };
      });
      overlays.default = final: prev: { peek = mkPeek final; };
    };
}

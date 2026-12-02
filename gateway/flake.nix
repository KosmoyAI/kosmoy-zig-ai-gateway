{
  inputs = {
    flake-utils.url = "github:numtide/flake-utils";
    nixpkgs = { url = "github:nixos/nixpkgs/nixpkgs-unstable"; };
    devenv.url = "github:cachix/devenv";
  };

  nixConfig = {
    extra-trusted-public-keys ="devenv.cachix.org-1:w1cLUi8dv3hnoSPGAuibQv+f9TZLr6cv/Hm9XgU50cw=";
    extra-substituters = "https://devenv.cachix.org";
  };

  outputs = { self, nixpkgs, ... }@inputs:
    inputs.flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
      in
      {
        devShells.default = inputs.devenv.lib.mkShell {
          inherit inputs;
          pkgs = pkgs;
          modules = [
            ./devenv.nix
          ];
        };

        formatter = pkgs.nixfmt;
      }
    );
}

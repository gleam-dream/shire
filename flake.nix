{
  description = "Development environment for shire";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    treefmt-nix.url = "github:numtide/treefmt-nix";
    treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";
    # It keeps its own nixpkgs: the PDF is compared byte for byte, so the
    # compiler that writes it has to be the one that it was tested with.
    design-layer.url = "github:lostbean/design-layer/main";
  };

  outputs =
    {
      nixpkgs,
      flake-utils,
      treefmt-nix,
      design-layer,
      ...
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        design = design-layer.apps.${system};

        treefmtEval = treefmt-nix.lib.evalModule pkgs {
          projectRootFile = "flake.nix";
          settings.global.excludes = [
            "**/build/**"
          ];
          programs.gleam.enable = true;
          programs.nixfmt.enable = true;
          # The guides keep their own line breaks, and `scripts/excerpts` compares
          # them with the code.
          programs.prettier.enable = true;
          programs.prettier.includes = [
            "*.yml"
            "*.yaml"
          ];
          programs.prettier.excludes = [ "*.md" ];
        };
      in
      {
        devShells.default = pkgs.mkShell {
          packages = with pkgs; [
            git
            lefthook
            gleam
            beam29Packages.erlang
            beam29Packages.rebar3
            postgresql_17
          ];
        };

        formatter = treefmtEval.config.build.wrapper;

        # The design of the energy supplier, written in Typst. After a change of
        # it, run `design-render` and `design-units`, then `design-check`.
        apps.design-render = design.render;
        apps.design-units = design.units;
        apps.design-check = design.check;
        apps.design-context = design.context;
        apps.design-review = design.review;

        checks.formatting = treefmtEval.config.build.check ./.;

        # The design compiles, its PDF and the AGENTS.md of each package are
        # those that it gives, and its links lead somewhere.
        checks.design = pkgs.runCommand "design" { } ''
          cp -R ${./consumers/energy} energy
          chmod -R u+w energy
          export HOME=$TMPDIR
          ${design.check.program} energy/docs/design energy
          touch $out
        '';
      }
    );
}

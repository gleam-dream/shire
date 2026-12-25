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
          # Opening the shell links the skills of the pinned design layer, which
          # teach the notation, into `.agents/skills` and `.claude/skills`.
          inputsFrom = [ design-layer.devShells.${system}.skills ];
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

        # The designs of the consumers, written in Typst. After a change of
        # one, run `design-render` and `design-units`, then `design-check`.
        apps.design-render = design.render;
        apps.design-units = design.units;
        apps.design-check = design.check;
        apps.design-context = design.context;
        apps.design-review = design.review;
        apps.design-skills = design.skills;

        checks.formatting = treefmtEval.config.build.check ./.;

        # Each design compiles, its PDF and its AGENTS.md files are those that it
        # gives, and its links lead somewhere.
        checks.design = pkgs.runCommand "design" { } ''
          cp -R ${./consumers} consumers
          chmod -R u+w consumers
          export HOME=$TMPDIR
          for name in energy ledger reservations; do
            ${design.check.program} consumers/$name/docs/design consumers/$name
          done
          touch $out
        '';
      }
    );
}

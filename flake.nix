{
  description = "War1gus with the Stratagus engine and War1gusAI";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Gitlinks pin the two forks. Build the same flakes standalone or in-tree.
    self.submodules = true;
    stratagus = {
      url = "path:./stratagus";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    war1gus-ai = {
      url = "path:./scripts/ai/war1gus";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, stratagus, war1gus-ai, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      engine = stratagus.packages.${system}.default;
      ai = war1gus-ai.packages.${system}.default;
      launcher = pkgs.callPackage ./package.nix { stratagus = engine; };
      # Keep the Julia build out of the C++ edit/compile loop.
      game = pkgs.symlinkJoin {
        name = "war1gus";
        paths = [ launcher ];
        nativeBuildInputs = [ pkgs.makeWrapper ];
        postBuild = ''
          wrapProgram "$out/bin/war1gus" --set-default WAR1GUS_AI_BINARY ${ai}/bin/War1gusAI
          desktop=share/applications/war1gus.desktop
          rm "$out/$desktop"
          substitute "${launcher}/$desktop" "$out/$desktop" --replace-fail '${launcher}/bin/' "$out/bin/"
        '';
        meta.mainProgram = "war1gus";
      };
    in {
      packages.${system} = {
        default = game;
        war1gus = game;
        stratagus = engine;
        war1gus-ai = ai;
        inherit launcher;
      };

      apps.${system} = {
        default = {
          type = "app";
          program = "${game}/bin/war1gus";
          meta.description = "Play War1gus";
        };
        war1tool = {
          type = "app";
          program = "${launcher}/bin/war1tool";
          meta.description = "Extract original Warcraft data";
        };
      };

      devShells.${system}.default = pkgs.mkShell {
        inputsFrom = [ launcher ];
        packages = [ engine pkgs.ninja pkgs.gdb ] ++ launcher.runtimeTools;
        CMAKE_PREFIX_PATH = pkgs.lib.makeSearchPath "" [
          engine pkgs.libpng.dev pkgs.libpng pkgs.zlib.dev pkgs.zlib
        ];
      };

      checks.${system} = {
        inherit launcher;
        runtime = pkgs.runCommand "war1gus-runtime-check" { } ''
          assets=${launcher}/share/games/stratagus/war1gus
          export HOME="$TMPDIR/home" XDG_DATA_HOME="$TMPDIR/user data"
          data="$XDG_DATA_HOME/stratagus/data.War1gus"
          ${game}/bin/war1gus --help | grep -F -- --league-evaluate
          test ! -e "$data"
          mkdir -p "$data/scripts"
          touch "$data/war1data"
          echo generated > "$data/scripts/wc1-config.lua"
          echo outdated > "$data/scripts/ai.lua"
          touch -r "$assets/scripts/ai.lua" "$data/scripts/ai.lua"
          chmod a-w "$data/scripts/ai.lua"
          ${game}/bin/war1gus --help > /dev/null
          grep -Fx outdated "$data/scripts/ai.lua"
          ${pkgs.cmake}/bin/cmake -DWAR1GUS_SOURCE_DIR="$assets" -DWAR1GUS_DATA_DIR="$data" -P ${./cmake/sync-runtime.cmake}
          cmp "$data/scripts/ai.lua" "$assets/scripts/ai.lua"
          grep -Fx generated "$data/scripts/wc1-config.lua"
          touch "$out"
        '';
        # Load just the native Lua bindings, without requiring copyrighted data.
        ai-protocol = pkgs.runCommand "war1gus-ai-protocol" { } ''
          export HOME="$TMPDIR" XDG_STATE_HOME="$TMPDIR/state"
          export SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy WAR1GUS_AI_TRAIN_DEVICE=cpu
          export WAR1GUS_AI_BINARY=${ai}/bin/War1gusAI
          ${engine}/bin/stratagus -b -r -d ${launcher}/share/games/stratagus/war1gus \
            -c ${./nix/check-ai.lua} | tee log
          grep -Fx 'AI decision received' log
          touch "$out"
        '';
      };
    };
}
